defmodule Lookback.Flusher do
  @moduledoc false
  # Owns Lookback's ETS tables, counters and telemetry handlers. Each minute it
  # flips the parity flag, reads the half that just closed, merges it into the
  # coarser tiers and writes every closed row with one pwrite per file.

  use GenServer

  alias Lookback.{Bucket, Recorder, Series, Store, Warnings}

  @tiers [{60, 2_880}, {600, 4_320}, {3_600, 9_600}]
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
    series = :ets.new(:series, [:public, read_concurrency: true])
    last = :ets.new(:last, [:public, write_concurrency: true])
    parity = :atomics.new(1, [])
    :ets.insert(meta, {:config, config})

    specs = config.metrics |> Enum.with_index(fn m, i -> Recorder.spec(i, m) end) |> List.to_tuple()
    handlers = attach(config.name, specs, %{parity: parity, series: series, last: last, flusher: self()})

    state = %{
      config: config,
      meta: meta,
      series_table: series,
      last: last,
      parity: parity,
      specs: specs,
      handlers: handlers,
      series: %{},
      # Start of the minute currently being recorded, and a closed half still
      # waiting for its grace period.
      open: div(System.os_time(:second), 60) * 60,
      pending: nil,
      last_tick: nil,
      # Series whose file could not be created; retried each minute.
      disabled: []
    }

    if opts[:ticker] != false, do: schedule_boundary()
    {:ok, state, {:continue, :open}}
  end

  defp config(opts) do
    otp_app = Keyword.fetch!(opts, :otp_app)
    root = Keyword.get_lazy(opts, :path, fn -> :filename.basedir(:user_data, "lookback") end)
    app_dir = Enum.join([otp_app | List.wrap(opts[:instance])], "-")

    %{
      name: Keyword.fetch!(opts, :name),
      otp_app: otp_app,
      dir: Path.join(root, app_dir),
      metrics: Keyword.get_lazy(opts, :metrics, &Lookback.Metrics.default/0),
      tiers: Keyword.get(opts, :tiers, @tiers)
    }
  end

  defp attach(name, specs, config) do
    specs
    |> Tuple.to_list()
    |> Enum.group_by(& &1.metric.event_name)
    |> Enum.map(fn {event, specs} ->
      id = {name, event}
      :telemetry.detach(id)
      :ok = :telemetry.attach(id, event, &Recorder.handle_event/4, Map.put(config, :specs, specs))
      id
    end)
  end

  @impl true
  def handle_continue(:open, state) do
    dir = state.config.dir

    case File.mkdir_p(dir) do
      :ok -> File.chmod(dir, 0o700)
      {:error, reason} -> warn(state, :storage_unwritable, %{path: dir, reason: reason})
    end

    if ephemeral?(dir), do: warn(state, :ephemeral_path, %{path: dir})

    for {:ok, header} <- Store.File.headers(dir) do
      :ets.insert(state.meta, {{:series, header.id}, header})
    end

    {:noreply, state}
  end

  # Under the release, under the system temporary directory, or on a tmpfs or
  # overlay mount (a container's writable layer).
  defp ephemeral?(dir) do
    dir = Path.expand(dir)
    under? = &String.starts_with?(dir <> "/", Path.expand(&1) <> "/")
    under?.(to_string(:code.root_dir())) or under?.(System.tmp_dir!()) or mount_type(dir) in ["tmpfs", "overlay"]
  end

  defp mount_type(dir) do
    case File.read("/proc/mounts") do
      {:ok, mounts} ->
        mounts
        |> String.split("\n", trim: true)
        |> Enum.map(&String.split/1)
        |> Enum.filter(fn [_dev, point | _] -> String.starts_with?(dir <> "/", String.trim_trailing(point, "/") <> "/") end)
        |> Enum.max_by(fn [_dev, point | _] -> byte_size(point) end, fn -> nil end)
        |> case do
          [_dev, _point, type | _] -> type
          nil -> nil
        end

      {:error, _} ->
        nil
    end
  end

  defp warn(state, code, details), do: Warnings.raise(state.meta, code, details)

  @impl true
  def handle_call({:tick, t}, _from, state) do
    half = flip(state)
    {:reply, :ok, state |> advance(t) |> close(t - 60, half)}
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
        rows -> Store.File.put(state.config.dir, rows)
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_cast({:register, key, scale}, state) do
    {:noreply, if(Map.has_key?(state.series, key), do: state, else: register(state, key, scale))}
  end

  @impl true
  def handle_info(:boundary, state) do
    t = div(System.os_time(:second), 60) * 60
    half = flip(state)
    Process.send_after(self(), :close, @grace)
    schedule_boundary()
    {:noreply, %{advance(state, t) | pending: {t - 60, half}}}
  end

  def handle_info(:close, %{pending: {minute, half}} = state), do: {:noreply, close(state, minute, half)}
  def handle_info(:close, state), do: {:noreply, state}

  def handle_info({:handler_error, kind, reason}, state) do
    warn(state, :handler_error, %{error: Exception.format_banner(kind, reason)})
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.handlers, &:telemetry.detach/1)
    state = with %{pending: {minute, half}} <- state, do: close(state, minute, half)
    # The open minute and the open coarse buckets are written as partial rows.
    close(state, state.open, flip(state), true)
  end

  defp schedule_boundary do
    ms = System.os_time(:millisecond)
    Process.send_after(self(), :boundary, 60_000 - rem(ms, 60_000))
  end

  defp advance(state, t) do
    if state.last_tick && t < state.last_tick, do: warn(state, :clock_step, %{from: state.last_tick, to: t})
    %{state | open: t, last_tick: t}
  end

  # Flips the parity flag and returns the half that just closed.
  defp flip(%{parity: parity}) do
    old = :atomics.get(parity, 1)
    :atomics.put(parity, 1, 1 - old)
    old
  end

  defp register(state, {index, tag_tuple} = key, scale) do
    spec = elem(state.specs, index)
    tags = spec.metric.tags |> Enum.take(tuple_size(tag_tuple)) |> Enum.zip(Tuple.to_list(tag_tuple)) |> Map.new()
    case header(state, spec.metric, tags, System.os_time(:second)) do
      {:ok, header} ->
        {counters, atomics} = Recorder.new_arrays(spec)
        :ets.insert(state.series_table, {key, counters, atomics, scale, header.id})
        entry = %{spec: spec, header: header, refs: {counters, atomics, scale, header.id}, aggs: nil, last: nil}
        put_in(state.series[key], entry)

      {:error, _} ->
        # The handler skips the key until the next minute instead of casting each event.
        :ets.insert(state.series_table, {key, :disabled})
        update_in(state.disabled, &[key | &1])
    end
  end

  defp header(state, metric, tags, now) do
    id = Series.id(metric, tags)

    case :ets.lookup(state.meta, {:series, id}) do
      [{_, header}] ->
        {:ok, header}

      [] ->
        header = Series.header(metric, tags, state.config.tiers, now)

        case Store.File.create(state.config.dir, header) do
          :ok ->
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

    case Store.File.put(state.config.dir, rows) do
      :ok when rows != [] -> Warnings.clear(state.meta, :storage_unwritable)
      :ok -> :ok
      {:error, reason} -> warn(state, :storage_unwritable, %{path: state.config.dir, reason: reason})
    end

    Enum.each(state.disabled, &:ets.delete(state.series_table, &1))
    %{state | series: Map.new(series), pending: nil, disabled: []}
  end

  defp close_series(state, %{aggs: nil} = entry, minute, half, final?) do
    close_series(state, %{entry | aggs: rebuild(state, entry, minute)}, minute, half, final?)
  end

  defp close_series(state, %{spec: spec, header: header} = entry, minute, half, final?) do
    last = last_value(state, entry)
    bucket = Bucket.take(spec, entry.refs, half, last)
    if clamped?(bucket, header.histogram), do: warn(state, :value_clamped, %{metric: Enum.join(header.name, ".")})
    bucket = if spec.kind == :last_value, do: Bucket.sample_last(%{bucket | last: bucket.last || entry.last}), else: bucket

    {rows, aggs} =
      Enum.flat_map_reduce(header.tiers, entry.aggs, fn %{step: step}, aggs ->
        start = div(minute, step) * step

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

    {rows, %{entry | aggs: aggs, last: bucket.last}}
  end

  defp clamped?(%{min: min, max: max}, {low, gamma, buckets}) when min != nil,
    do: min < low or max > low * gamma ** (buckets - 1)

  defp clamped?(_bucket, _histogram), do: false

  # After a restart or crash, the open buckets of every tier are rebuilt from
  # the 1-minute rows already on disk, including a partial row for `minute`
  # written at shutdown, so a deploy does not cut a hole in the coarse tiers.
  defp rebuild(state, %{header: header, spec: spec}, minute) do
    [%{step: fine} | _] = header.tiers

    for %{step: step} <- header.tiers, into: %{} do
      start = div(minute, step) * step

      agg =
        for {_t, row} <- Store.File.range(state.config.dir, header, fine, start, minute + 60), row, reduce: nil do
          agg -> Bucket.merge(agg, Bucket.from_row(row, spec.kind))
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
