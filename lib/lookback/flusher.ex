defmodule Lookback.Flusher do
  @moduledoc false
  # Owns Lookback's ETS tables, counters and telemetry handlers. Each minute it
  # flips the parity flag, reads the half that just closed, merges it into the
  # coarser tiers and writes every closed row with one pwrite per file.

  use GenServer

  require Logger

  alias Lookback.{Bucket, Events, Header, Migrations, Recorder, Series, Store, Upgrade, Warnings}

  @grace 2_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: name(opts[:name]))

  def name(lookback), do: Module.concat(lookback, Flusher)

  @doc """
  Closes the minute ending at `t` (a minute boundary), exactly as the ticker
  does, but without the grace period. For tests started with `ticker: false`.
  """
  def tick(lookback, at: t), do: GenServer.call(name(lookback), {:tick, t})

  @doc false
  # Writes closed rows, given as `{metric, tags, step, t, row}`, creating series as needed.
  def put(lookback, rows), do: GenServer.call(name(lookback), {:put, rows})

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    config = config(opts)
    meta = :ets.new(Lookback.table(config.name), [:named_table, :public, read_concurrency: true])
    # The keys registered for the handler. Their arrays are in persistent_term
    # under {Recorder, series, key}: telemetry handlers copy what they read from
    # ETS, and copying the same refs from several processes contends on their
    # reference counts. A new key costs no global GC; erasing one does.
    series = :ets.new(:series, [:public, read_concurrency: true])
    last = :ets.new(:last, [:public, write_concurrency: true])
    parity = :atomics.new(1, [])

    events =
      :ets.new(Lookback.table(config.name, :events), [
        :named_table,
        :ordered_set,
        :public,
        read_concurrency: true
      ])

    :ets.insert(meta, {:config, config})

    specs =
      config.metrics |> Enum.with_index(fn m, i -> Recorder.spec(i, m) end) |> List.to_tuple()

    groups = groups(specs)

    handlers =
      attach(config.name, groups, %{parity: parity, series: series, last: last, flusher: self()}) ++
        attach_requests(config)

    state = %{
      config: config,
      meta: meta,
      events: events,
      # Definition hashes of the current metrics: a stored series of the same
      # name with any other hash was written under an old definition.
      hashes: MapSet.new([Series.recorded() | config.metrics], &Series.definition_hash/1),
      # Names stored under an old definition, and the active series the caps
      # count (overall and per definition hash), recounted each minute.
      stale: MapSet.new(),
      counts: %{total: 0},
      aged_on: nil,
      series_table: series,
      last: last,
      parity: parity,
      specs: specs,
      groups: groups,
      handlers: handlers,
      series: %{},
      # Last time each known series had an event: from file mtimes at boot,
      # then from closed minutes. The caps count series seen within :quiet.
      seen: %{},
      # Handler keys registered with a series folded into "other"; forgotten
      # daily so that a value can take a slot that has freed since.
      folded: [],
      # Whether events are appended to events.log.
      events_log?: false,
      # Start of the minute currently being recorded, and a closed half still
      # waiting for its grace period.
      open: div(System.os_time(:second), 60) * 60,
      pending: nil,
      last_tick: nil,
      # Series whose file could not be created; retried each minute.
      disabled: [],
      no_os_mon: opts[:no_os_mon] == true,
      # The schema_migrations read in flight, and when the last one started.
      migrations: nil,
      migrations_at: nil,
      # Series files of another version or layout still to copy, and the pause
      # between two copies.
      copy: %{jobs: [], pause: 1_000, count: 0, started: nil},
      # When this instance started, for the seconds recorded in its first minute.
      booted: System.os_time(:second),
      # Series whose rows stand in for the recorded counter's history, with
      # the seconds found so far: rebuilt once, when that counter is new.
      backfill: nil
    }

    if config.ticker?, do: schedule_boundary()
    {:ok, state, {:continue, :open}}
  end

  # Test runs keep rows in memory: `mix test` has Mix loaded with env :test,
  # and a release does not include Mix at all.
  defp store(opts) do
    case opts[:store] || if(mix_test?(), do: :memory, else: :file) do
      :memory -> {Store.Memory, Lookback.table(opts[:name], :store)}
      :file -> {Store.File, nil}
    end
  end

  defp mix_test?, do: Code.ensure_loaded?(Mix) and apply(Mix, :env, []) == :test

  defp config(opts) do
    otp_app = opts[:otp_app]
    root = opts[:path] || :filename.basedir(:user_data, "lookback")
    app_dir = Enum.join([otp_app | List.wrap(opts[:instance])], "-")
    tiers = opts[:tiers]
    timezone = Lookback.Days.zone(opts[:timezone])

    %{
      name: opts[:name],
      otp_app: otp_app,
      dir: Path.join(root, app_dir),
      store: store(opts),
      metrics:
        opts[:metrics] ++
          if(opts[:host_metrics], do: Lookback.Host.metrics(), else: []),
      tiers: tiers,
      timezone: timezone,
      offset: Lookback.Days.offset(timezone),
      quiet: quiet(tiers),
      release: release(opts[:release]),
      pools: opts[:pools],
      ticker?: opts[:ticker],
      # Converters from older file format versions, by version.
      converters: opts[:converters],
      run_queue: opts[:run_queue],
      max_series: opts[:max_series],
      max_series_per_metric: opts[:max_series_per_metric],
      repos: if(opts[:migrations], do: Migrations.repos(otp_app), else: [])
    }
  end

  defp pools([]), do: %{}

  defp pools(pools),
    do: %{pool_sizes: Map.new(pools, fn {repo, size, _event} -> {inspect(repo), size} end)}

  # The host's release identifier, such as a commit SHA, as a short string.
  defp release(nil), do: nil

  defp release(value),
    do:
      value
      |> to_string()
      |> String.trim()
      |> binary_slice(0, 100)
      |> then(&if(&1 == "", do: nil, else: &1))

  # A value with no event for the span of the tier before the coarsest (30 days
  # by default) gives up its cap slot.
  defp quiet(tiers) do
    {step, length} = Enum.at(tiers, -2, List.last(tiers))
    step * length
  end

  # Specs grouped by event, then by shared tags: %{gid => {event, tags, tag_values, specs}}.
  defp groups(specs) do
    specs
    |> Tuple.to_list()
    |> Enum.group_by(& &1.metric.event_name)
    |> Enum.flat_map(fn {event, specs} ->
      for {tags, tv, specs} <- Recorder.groups(specs), do: {event, tags, tv, specs}
    end)
    |> Enum.with_index(fn group, gid -> {gid, group} end)
    |> Map.new()
  end

  defp attach(name, groups, config) do
    groups
    |> Enum.group_by(fn {_gid, {event, _, _, _}} -> event end, fn {gid, {_, tags, tv, specs}} ->
      {gid, tags, if(tv == (&Function.identity/1), do: :identity, else: tv), specs,
       Recorder.ops(specs), hd(specs).keep}
    end)
    |> Enum.map(fn {event, groups} ->
      id = {name, event}
      :telemetry.detach(id)

      :persistent_term.put({Recorder, id}, Map.put(config, :groups, groups))
      :ok = :telemetry.attach(id, event, &Recorder.handle_event/4, {Recorder, id})

      id
    end)
  end

  @doc false
  def pace(pause, run_queue) do
    if run_queue > :erlang.system_info(:schedulers_online),
      do: min(pause * 2, 60_000),
      else: max(div(pause, 2), 1_000)
  end

  # Creates the current file of each series to copy, so it records from the
  # first minute, and queues the copies. Returns jobs whose old header could
  # not be read as skipped. A current file left by a copy that a restart
  # interrupted is kept, with the rows it has recorded since.
  defp start_copies(state, jobs, current) do
    config = state.config

    {ok, failed} =
      Enum.split_with(jobs, fn {id, _, _} = job ->
        id in current or create_current(state, job)
      end)

    for {id, _, _} <- ok, do: :ets.insert(state.meta, {{:copying, id}, true})
    if ok != [] and config.ticker?, do: Process.send_after(self(), :copy, 1_000)

    copy = %{state.copy | jobs: ok, started: System.monotonic_time(:millisecond)}
    {%{state | copy: copy}, for({id, _, _} <- failed, do: {id, :corrupt})}
  end

  defp create_current(state, {id, _, _} = job) do
    config = state.config

    with {:ok, attrs} <- Upgrade.header(job, config.converters),
         header =
           Header.new(
             id: id,
             name: attrs.name,
             tags: attrs.tags,
             kind: attrs.kind,
             unit: attrs.unit,
             histogram: attrs.histogram,
             tiers: config.tiers,
             created_at: attrs.created_at,
             definition_hash: attrs.definition_hash,
             offset: config.offset
           ),
         :ok <- Store.File.create(config.dir, header) do
      :ets.insert(state.meta, {{:series, id}, header})
      true
    else
      _ -> false
    end
  end

  # Queries per request, when a metric lists the repos' query events.
  defp attach_requests(config) do
    case config.metrics
         |> Enum.flat_map(&(&1.reporter_options[:query_events] || []))
         |> Enum.uniq() do
      [] -> []
      events -> Lookback.Requests.attach(config.name, events)
    end
  end

  @impl true
  def handle_continue(:open, %{config: %{store: {Store.Memory, table}}} = state) do
    Store.Memory.new(table)
    open(state, [])
  end

  def handle_continue(:open, state) do
    dir = state.config.dir

    case File.mkdir_p(dir) do
      :ok -> File.chmod(dir, 0o700)
      {:error, reason} -> warn(state, :storage_unwritable, %{path: dir, reason: reason})
    end

    {state, log} =
      case Events.open(dir, state.config.converters) do
        {:ok, log, skipped} ->
          state = %{state | events_log?: true}
          if skipped > 0, do: warn(state, :events_skipped, %{count: skipped})
          {state, log}

        {:error, reason} ->
          Logger.warning(
            "Lookback cannot use events.log (#{inspect(reason)}); markers are kept in memory until the next boot"
          )

          {state, []}
      end

    if Lookback.Ephemeral.path?(dir), do: warn(state, :ephemeral_path, %{path: dir})

    :ok = Upgrade.carry_over(dir, state.config.metrics, state.config.tiers, state.config.offset)

    {jobs, aside} =
      Upgrade.plan(dir, state.config.converters, state.config.tiers, state.config.offset)

    {headers, skipped} = Enum.split_with(Store.File.headers(dir), &match?({:ok, _}, &1))
    {state, failed} = start_copies(state, jobs, MapSet.new(headers, &elem(&1, 1).id))

    # A file that cannot be read, or one written by a newer format version,
    # is not shown; one of a newer version waits aside for an upgrade.
    skipped = Enum.map(skipped, &{elem(&1, 1), elem(&1, 2)}) ++ aside ++ failed

    if skipped != [] do
      reasons = Enum.frequencies_by(skipped, &elem(&1, 1))
      warn(state, :series_skipped, %{count: length(skipped), reasons: reasons})
    end

    seen =
      for {:ok, header} <- headers, into: %{} do
        :ets.insert(state.meta, {{:series, header.id}, header})
        {header.id, Store.File.mtime(Store.File.path(dir, header.id))}
      end

    open(recount(%{state | seen: seen}), log)
  end

  defp open(state, log) do
    if state.no_os_mon, do: warn(state, :no_os_mon, %{})
    spec = Recorder.spec(:recorded, Series.recorded())
    new? = :ets.lookup(state.meta, {:series, Series.id(Series.recorded(), %{})}) == []
    others = for {{:series, _}, h} <- :ets.tab2list(state.meta), do: h
    {_, state} = create(state, {:recorded, {}}, spec, %{}, spec.scale)
    state = if new? and others != [], do: %{state | backfill: {others, %{}}}, else: state
    if state.backfill && state.copy.jobs == [], do: send(self(), :backfill)

    Enum.each(log, &insert_event(state, &1))
    app = state.config.otp_app
    vsn = to_string(Application.spec(app, :vsn))

    record_events(
      state,
      Events.boot_events(
        log,
        Events.parts(app),
        vsn,
        state.config.release,
        System.os_time(:second),
        pools(state.config.pools)
      )
    )

    {:noreply, state}
  end

  defp record_events(state, events) do
    if state.events_log?, do: Events.append(state.config.dir, events)

    for {_at, kind, data} = event <- events do
      insert_event(state, event)

      if kind != :boot,
        do: :telemetry.execute([:lookback, :event], %{}, Map.put(data, :kind, kind))
    end
  end

  defp insert_event(state, {at, kind, data}) do
    :ets.insert(state.events, {{at, System.unique_integer([:monotonic])}, kind, data})
  end

  defp warn(state, code, details) do
    if Warnings.raise(state.meta, code, details),
      do: record_events(state, [{System.os_time(:second), :warning, %{code: code}}])
  end

  @impl true
  def handle_call({:tick, t}, _from, state) do
    if repeat?(state, t) do
      {:reply, :ok, state}
    else
      if skipped?(state, t), do: warn(state, :clock_step, %{from: state.open, to: t})
      minute = closing(state, t)
      half = flip(state)
      {:reply, :ok, state |> advance(t) |> close(minute, half)}
    end
  end

  def handle_call({:put, rows}, _from, state) do
    now = System.os_time(:second)

    reply =
      Enum.reduce_while(rows, [], fn {metric, tags, step, t, row}, acc ->
        case header(state, metric, tags, now) do
          {:ok, header} -> {:cont, [{header, step, t, row} | acc]}
          error -> {:halt, error}
        end
      end)
      |> case do
        {:error, _} = error -> error
        rows -> store(state.config, :put, [rows])
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_cast({:mark, label, data}, state) do
    event = {System.os_time(:second), :mark, Map.put(data, :label, label)}

    if Events.fits?(event) do
      record_events(state, [event])
    else
      Logger.warning(
        "Lookback mark #{inspect(label)}: data too large for the events log, dropped"
      )

      record_events(state, [put_elem(event, 2, %{label: label})])
    end

    {:noreply, state}
  end

  # The first event of a key since boot, or one that arrived before its key
  # was registered: registers the key if needed, then records the event.
  def handle_cast({:register, gid, raw, scales, router, values}, state) do
    {_event, _tags, _tv, [spec | _] = specs} = state.groups[gid]
    cleaned = Recorder.normalise(spec, raw, nil)
    tuple = Recorder.normalise(spec, raw, router)

    state =
      if :ets.member(state.series_table, {gid, tuple}) or
           :ets.member(state.series_table, {:full, gid}) do
        state
      else
        if tuple != cleaned,
          do:
            warn(state, :unknown_route, %{
              route: hd(Tuple.to_list(cleaned) -- Tuple.to_list(tuple))
            })

        register(state, gid, tuple, scales)
      end

    entries =
      :persistent_term.get({Recorder, state.series_table, {gid, tuple}}, nil) ||
        :persistent_term.get({Recorder, state.series_table, {:full, gid}})

    try do
      parity = :atomics.get(state.parity, 1)
      Recorder.record(Recorder.ops(specs), entries, values, parity, state.last)
    catch
      kind, reason -> warn(state, :handler_error, %{error: Exception.format_banner(kind, reason)})
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({:boundary, deadline}, state) do
    t = div(System.os_time(:second), 60) * 60
    schedule_boundary()

    if repeat?(state, t) do
      {:noreply, state}
    else
      # Lateness in monotonic time: a forward clock step is not lateness.
      late = System.monotonic_time(:millisecond) - deadline

      cond do
        late > @grace -> warn(state, :flusher_late, %{seconds: div(late, 1_000)})
        skipped?(state, t) -> warn(state, :clock_step, %{from: state.open, to: t})
        true -> :ok
      end

      # A minute still waiting for its close is closed before the flip, or the
      # flip would reopen its half and its rows would land under a later minute.
      state = with %{pending: {minute, half}} <- state, do: close(state, minute, half)
      minute = closing(state, t)
      half = flip(state)
      Process.send_after(self(), :close, @grace)
      {:noreply, %{advance(state, t) | pending: {minute, half}}}
    end
  end

  def handle_info(:close, %{pending: {minute, half}} = state),
    do: {:noreply, close(state, minute, half)}

  def handle_info(:close, state), do: {:noreply, state}

  def handle_info({ref, results}, %{migrations: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])

    for {repo, {:error, error}} <- results,
        do:
          Logger.warning("Lookback could not read #{inspect(repo)} migrations: #{inspect(error)}")

    known =
      for {_, :migration, %{repo: r, version: v}} <-
            Lookback.events(0, :infinity, state.config.name),
          into: MapSet.new(),
          do: {r, v}

    record_events(state, Migrations.new_events(results, known))
    {:noreply, %{state | migrations: nil}}
  end

  def handle_info({:migrations_timeout, ref}, %{migrations: %Task{ref: ref} = task} = state) do
    Task.shutdown(task, :brutal_kill)
    Logger.warning("Lookback gave up reading schema_migrations after 10 s")
    {:noreply, %{state | migrations: nil}}
  end

  def handle_info({:migrations_timeout, _ref}, state), do: {:noreply, state}
  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  # One series' old rows per message; the pause doubles while the run queue
  # is longer than the number of schedulers, up to a minute, and halves when
  # it falls.
  def handle_info(:copy, %{copy: %{jobs: [{id, _, _} = job | rest]} = copy} = state) do
    config = state.config
    [{_, header}] = :ets.lookup(state.meta, {:series, id})

    case Upgrade.copy(job, header, config.dir, config.converters, System.os_time(:second)) do
      :ok ->
        :ok

      error ->
        Logger.warning("Lookback could not copy older history of a series: #{inspect(error)}")
    end

    :ets.delete(state.meta, {:copying, id})

    # The open coarse buckets were started before the old rows were back on
    # disk: rebuild them at the next close from the 1-minute rows.
    series =
      Map.new(state.series, fn
        {key, %{header: %{id: ^id}} = entry} -> {key, %{entry | aggs: nil}}
        other -> other
      end)

    state = %{state | series: series}

    copy = %{
      copy
      | jobs: rest,
        count: copy.count + 1,
        pause: pace(copy.pause, config.run_queue.())
    }

    cond do
      rest == [] ->
        seconds = div(System.monotonic_time(:millisecond) - copy.started, 1_000)
        Logger.info("Lookback copied older history of #{copy.count} series in #{seconds} s")
        if state.backfill, do: send(self(), :backfill)

      config.ticker? ->
        Process.send_after(self(), :copy, copy.pause)

      true ->
        :ok
    end

    {:noreply, %{state | copy: copy}}
  end

  def handle_info(:copy, state), do: {:noreply, state}

  # One series per message: the slots where it has rows were recorded. When
  # all are read, the recorded counter gets those slots from before this boot.
  def handle_info(:backfill, %{backfill: {[h | rest], acc}} = state) do
    acc =
      for %{step: step, length: length} <- h.tiers,
          {t, row} <-
            store(state.config, :range, [h, step, state.booted - step * length, state.booted]),
          row,
          reduce: acc,
          do: (acc -> Map.update(acc, {step, t}, row.coverage * 60, &max(&1, row.coverage * 60)))

    send(self(), :backfill)
    {:noreply, %{state | backfill: {rest, acc}}}
  end

  def handle_info(:backfill, %{backfill: {[], acc}, series: %{{:recorded, {}} => entry}} = state) do
    steps = MapSet.new(entry.header.tiers, & &1.step)

    rows =
      for {{step, t}, s} <- acc,
          step in steps,
          t + step <= Header.start(entry.header, step, state.booted),
          do: {entry.header, step, t, %{count: min(s, step), coverage: div(min(s, step), 60)}}

    store(state.config, :put, [rows])
    # Its open coarse buckets started without those rows: rebuild them at the next close.
    series = Map.put(state.series, {:recorded, {}}, %{entry | aggs: nil})
    {:noreply, %{state | backfill: nil, series: series}}
  end

  def handle_info(:backfill, state), do: {:noreply, state}

  def handle_info({:handler_error, kind, reason}, state) do
    warn(state, :handler_error, %{error: Exception.format_banner(kind, reason)})
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    for id <- state.handlers do
      :telemetry.detach(id)
      :persistent_term.erase({Recorder, id})
    end

    state = with %{pending: {minute, half}} <- state, do: close(state, minute, half)
    # The open minute and the open coarse buckets are written as partial rows.
    state = close(state, state.open, flip(state), true)

    # Every registered series was just written; its mtime goes back to its
    # last event, which is what the next boot reads as last seen.
    if match?({Store.File, _}, state.config.store) do
      for {_, %{header: %{id: id}}} <- state.series,
          do: File.touch(Store.File.path(state.config.dir, id), state.seen[id])
    end

    # Each erase runs a global GC scan: ~0.15 ms per key, measured.
    for {key} <- :ets.tab2list(state.series_table), do: forget(state, key)
  end

  defp store(config, fun, args), do: Lookback.store(config, fun, args)

  defp forget(state, key) do
    :ets.delete(state.series_table, key)
    :persistent_term.erase({Recorder, state.series_table, key})
  end

  defp schedule_boundary do
    ms = 60_000 - rem(System.os_time(:millisecond), 60_000)
    Process.send_after(self(), {:boundary, System.monotonic_time(:millisecond) + ms}, ms)
  end

  defp advance(state, t), do: %{state | open: t, last_tick: t}

  # The half that closes at boundary `t` holds the open minute's events, so it
  # is booked to that minute even when the clock jumped past later ones. Tests
  # start synthetic time at their first tick, so before it the minute is t - 60.
  defp closing(%{last_tick: nil}, t), do: t - 60
  defp closing(state, _t), do: state.open

  # A boundary past the next one: the clock jumped forward, and the minutes
  # in between have no rows.
  defp skipped?(%{last_tick: nil}, _t), do: false
  defp skipped?(state, t), do: t > state.open + 60

  # A boundary at or before the last one handled: the timer fired early, or
  # the clock stepped back. Closing again would overwrite closed rows, so the
  # open minute keeps recording until the clock passes the last boundary.
  defp repeat?(%{last_tick: last} = state, t) when last != nil and t <= last do
    if t < last, do: warn(state, :clock_step, %{from: last, to: t})
    true
  end

  defp repeat?(_state, _t), do: false

  # Flips the parity flag and returns the half that just closed.
  defp flip(%{parity: parity}) do
    old = :atomics.get(parity, 1)
    :atomics.put(parity, 1, 1 - old)
    old
  end

  # Known domains: tag keys whose values form a finite set known at boot.
  # Series tagged only by them are exempt from the per-metric cap.
  @known [:route, :method, :status_class]
  @known_names Enum.map(@known, &to_string/1)

  # Resolves the series of every metric in group `gid` for one tag tuple and
  # stores their arrays under one key for the handler.
  defp register(state, gid, tuple, scales) do
    {_event, _tags, _tv, specs} = state.groups[gid]

    {entries, state} =
      specs
      |> Enum.zip(scales)
      |> Enum.map_reduce(state, fn {spec, scale}, state ->
        {refs, state} = series_refs(state, spec, tuple, scale)

        {all, state} =
          if spec.all?, do: series_refs(state, spec, {}, scale), else: {{nil, :ok}, state}

        {{refs, all}, state}
      end)

    statuses = Enum.flat_map(entries, fn {{_, a}, {_, b}} -> [a, b] end)
    entries = entries |> Enum.map(fn {{r, _}, {a, _}} -> {r, a} end) |> List.to_tuple()

    # A key rejected by every metric's cap costs no memory: it shares one "full" entry.
    key =
      if Enum.all?(Enum.take_every(statuses, 2), &(&1 == :other)),
        do: {:full, gid},
        else: {gid, tuple}

    :ets.insert(state.series_table, {key})
    :persistent_term.put({Recorder, state.series_table, key}, entries)
    state = if :other in statuses, do: update_in(state.folded, &[key | &1]), else: state

    if :disabled in statuses, do: update_in(state.disabled, &[key | &1]), else: state
  end

  # The arrays for one metric's series: {refs, :ok | :other | :disabled}.
  defp series_refs(state, spec, tuple, scale) do
    tags =
      spec.metric.tags
      |> Enum.take(tuple_size(tuple))
      |> Enum.zip(Tuple.to_list(tuple))
      |> Map.new()

    key = {spec.index, tag_tuple(spec, tags)}

    cond do
      Map.has_key?(state.series, key) ->
        {{state.series[key].refs, :ok}, state}

      # A value seen within the quiet period still holds its slot.
      Map.get(state.seen, Series.id(spec.metric, tags), 0) >= quiet_since(state) ->
        create(state, key, spec, tags, scale)

      true ->
        hash = Series.definition_hash(spec.metric)
        limits = {state.config.max_series, spec.cap || state.config.max_series_per_metric}

        case caps(state.counts, hash, tags, limits) do
          {:overflow, code} ->
            overflow(state, spec, tags, scale, code)

          :create ->
            with {{_, :ok}, state} = result <- create(state, key, spec, tags, scale),
                 do: put_elem(result, 1, %{state | counts: count(state.counts, hash, tags)})
        end
    end
  end

  @doc false
  # Whether a new series of definition `hash` fits the caps: the global one,
  # and the per-metric one for series with a tag outside the known domains.
  def caps(counts, hash, tags, {max_series, max_per_metric}) do
    cond do
      counts.total >= max_series -> {:overflow, :global_cap}
      capped?(tags) and Map.get(counts, hash, 0) >= max_per_metric -> {:overflow, :series_cap}
      true -> :create
    end
  end

  defp count(counts, hash, tags) do
    counts = Map.update!(counts, :total, &(&1 + 1))
    if capped?(tags), do: Map.update(counts, hash, 1, &(&1 + 1)), else: counts
  end

  # Counts the series the caps count: those under a current definition, other
  # than "other", that have had an event within the quiet period. Last seen
  # survives restarts in file mtimes, so the caps hold across them.
  defp recount(state) do
    since = quiet_since(state)

    {current, old} =
      Enum.split_with(Lookback.headers(state.config.name), &(&1.definition_hash in state.hashes))

    counts =
      for h <- current,
          not other?(h.tags),
          Map.get(state.seen, h.id, 0) >= since,
          reduce: %{total: 0} do
        acc -> count(acc, h.definition_hash, h.tags)
      end

    %{state | counts: counts, stale: MapSet.new(old, & &1.name)}
  end

  # Series with a tag outside the known domains count against the per-metric cap.
  defp capped?(tags), do: Enum.any?(tags, fn {k, _} -> to_string(k) not in @known_names end)

  defp quiet_since(state), do: state.open - state.config.quiet

  defp other?(tags), do: tags != %{} and Enum.all?(tags, fn {_, v} -> v == "other" end)

  defp tag_tuple(spec, tags),
    do: spec.metric.tags |> Enum.take(map_size(tags)) |> Enum.map(&tags[&1]) |> List.to_tuple()

  # Folds the metric's new keys into its "other" series.
  defp overflow(state, spec, tags, scale, code) do
    warn(state, code, %{metric: Enum.join(spec.metric.name, ".")})
    other = Map.new(tags, fn {k, _} -> {k, "other"} end)
    key = {spec.index, tag_tuple(spec, other)}

    case state.series do
      %{^key => entry} ->
        {{entry.refs, :other}, state}

      _ ->
        with {{refs, _}, state} <- create(state, key, spec, other, scale),
             do: {{refs, :other}, state}
    end
  end

  defp create(state, key, spec, tags, scale) do
    case header(state, spec.metric, tags, System.os_time(:second)) do
      {:ok, header} ->
        {counters, atomics} = Recorder.new_arrays(spec)
        refs = {counters, atomics, scale, header.id}

        entry = %{spec: spec, header: header, refs: refs, aggs: nil, last: nil, events?: false}

        state = put_in(state.series[key], entry)
        {{refs, :ok}, put_in(state.seen[header.id], state.open)}

      {:error, _} ->
        # The handler skips this series until the group key is retried next minute.
        {{nil, :disabled}, state}
    end
  end

  defp header(state, metric, tags, now) do
    id = Series.id(metric, tags)

    case :ets.lookup(state.meta, {:series, id}) do
      [{_, header}] ->
        {:ok, header}

      [] ->
        header = Series.header(metric, tags, state.config.tiers, now, state.config.offset)

        case store(state.config, :create, [header]) do
          :ok ->
            if header.name in state.stale,
              do: warn(state, :definition_changed, %{metric: Enum.join(header.name, ".")})

            :ets.insert(state.meta, {{:series, id}, header})
            {:ok, header}

          {:error, reason} = error ->
            warn(state, :storage_unwritable, %{path: state.config.dir, reason: reason})
            error
        end
    end
  end

  defp close(state, minute, half, final? \\ false) do
    {rows, series} =
      Enum.map_reduce(state.series, [], fn {key, entry}, acc ->
        {rows, entry} = close_series(state, entry, minute, half, final?)
        {rows, [{key, entry} | acc]}
      end)

    rows = List.flatten(rows)

    case store(state.config, :put, [rows]) do
      :ok when rows != [] ->
        Warnings.clear(state.meta, :storage_unwritable)

      :ok ->
        :ok

      {:error, reason} ->
        warn(state, :storage_unwritable, %{path: state.config.dir, reason: reason})
    end

    Enum.each(state.disabled, &forget(state, &1))
    :ets.insert(state.meta, {:closed, minute})
    seen = for {_, %{events?: true, header: h}} <- series, into: state.seen, do: {h.id, minute}

    # Daily work and migration reads follow the clock, which is past the
    # minute closed after a forward jump.
    now = max(minute, state.open - 60)

    %{state | series: Map.new(series), seen: seen, pending: nil, disabled: []}
    |> check_migrations(now)
    |> daily(now)
    |> recount()
  end

  # Hourly, and as soon as a repo is running, read schema_migrations in a task
  # so a slow database never holds up the ticker.
  defp check_migrations(%{migrations: nil, migrations_at: at} = state, minute)
       when state.config.repos != [] and (at == nil or minute - at >= 3_600) do
    case Migrations.running(state.config.repos) do
      [] ->
        state

      repos ->
        task = Task.async(fn -> Migrations.read(repos) end)
        Process.send_after(self(), {:migrations_timeout, task.ref}, 10_000)
        %{state | migrations: task, migrations_at: minute}
    end
  end

  defp check_migrations(state, _minute), do: state

  # Once a day: keys folded into "other" are forgotten, so their next event
  # registers again and takes a slot if one has freed; and files are aged out.
  defp daily(%{aged_on: day} = state, minute) when day == div(minute, 86_400), do: state

  defp daily(state, minute) do
    Enum.each(state.folded, &forget(state, &1))
    state = %{state | folded: [], aged_on: div(minute, 86_400)}
    if match?({Store.File, _}, state.config.store), do: age_out(state, minute), else: state
  end

  # Deletes series files whose rows are all past retention.
  defp age_out(state, minute) do
    gone = Store.File.age_out(state.config.dir, minute, &retention(state, &1))
    Enum.each(gone, &:ets.delete(state.meta, {:series, &1}))
    %{state | seen: Map.drop(state.seen, gone)}
  end

  defp retention(state, id) do
    tiers =
      case :ets.lookup(state.meta, {:series, id}) do
        [{_, header}] -> Enum.map(header.tiers, &{&1.step, &1.length})
        [] -> state.config.tiers
      end

    tiers |> Enum.map(fn {step, length} -> step * length end) |> Enum.max()
  end

  defp close_series(state, %{aggs: nil} = entry, minute, half, final?) do
    close_series(state, %{entry | aggs: rebuild(state, entry, minute)}, minute, half, final?)
  end

  defp close_series(state, %{spec: spec, header: header} = entry, minute, half, final?) do
    last = last_value(state, entry)
    bucket = Bucket.take(spec, entry.refs, half, last)

    bucket =
      if spec.index == :recorded,
        do: %{bucket | count: seconds(state, minute, final?)},
        else: bucket

    if clamped?(bucket, header.histogram),
      do: warn(state, :value_clamped, %{metrics: [Enum.join(header.name, ".")]})

    bucket =
      if spec.kind == :last_value,
        do: Bucket.sample_last(%{bucket | last: bucket.last || entry.last}),
        else: bucket

    {rows, aggs} =
      Enum.flat_map_reduce(header.tiers, entry.aggs, fn %{step: step}, aggs ->
        start = Header.start(header, step, minute)

        {stale, agg} =
          case aggs do
            %{^step => {^start, agg}} -> {[], agg}
            %{^step => {old, agg}} -> {[{old, agg}], nil}
            _ -> {[], nil}
          end

        agg = Bucket.merge(agg, bucket)
        row = &{header, step, &1, Bucket.row(&2, spec.kind, header.histogram, div(step, 60))}
        rows = for {t, a} <- stale, a, do: row.(t, a)

        if final? or minute + 60 == start + step,
          do: {rows ++ [row.(start, agg)], Map.delete(aggs, step)},
          else: {rows, Map.put(aggs, step, {start, agg})}
      end)

    {rows, %{entry | aggs: aggs, last: bucket.last, events?: bucket.count > 0}}
  end

  # Seconds of `minute` this instance recorded: from boot, and on the final
  # write until now. A clock outside the minute counts it whole.
  defp seconds(state, minute, final?) do
    start = if state.booted in minute..(minute + 59), do: state.booted, else: minute
    stop = if final?, do: System.os_time(:second), else: minute + 60
    if stop in (start + 1)..(minute + 60)//1, do: stop - start, else: minute + 60 - start
  end

  # Zero is below any log-scale range but is a real value (a request with no
  # queries), so it does not count as clamped.
  defp clamped?(%{min: min, max: max}, {low, gamma, buckets}) when min != nil,
    do: (min < low and min > 0) or max > low * gamma ** (buckets - 1)

  defp clamped?(_bucket, _histogram), do: false

  # After a restart or crash, the open buckets of every tier are rebuilt from
  # the 1-minute rows already on disk, including a partial row for `minute`
  # written at shutdown, so a deploy does not cut a hole in the coarse tiers.
  defp rebuild(state, %{header: header, spec: spec}, minute) do
    [%{step: fine} | _] = header.tiers

    for %{step: step} <- header.tiers, into: %{} do
      start = Header.start(header, step, minute)

      agg =
        for {t, row} <- store(state.config, :range, [header, fine, start, minute + 60]),
            row,
            reduce: nil do
          # The row of `minute` itself was written at shutdown: its data joins
          # this instance's, but the minute is counted once, by this instance.
          agg ->
            Bucket.merge(agg, %{
              Bucket.from_row(row, spec.kind)
              | coverage: if(t == minute, do: 0, else: row.coverage)
            })
        end

      {step, {start, agg}}
    end
  end

  defp last_value(_state, %{spec: %{kind: kind}}) when kind != :last_value, do: nil

  defp last_value(state, %{refs: {_, _, _, id}}) do
    case :ets.lookup(state.last, id) do
      [{_, v}] -> v
      [] -> nil
    end
  end
end
