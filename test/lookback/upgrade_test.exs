defmodule Lookback.UpgradeTest do
  use ExUnit.Case

  import ExUnit.CaptureLog
  import Telemetry.Metrics

  alias Lookback.{Flusher, Header, Series}
  alias Lookback.Store.File, as: Store

  @moduletag :tmp_dir
  # The series of minutes recorded, which every instance writes.
  @recorded Lookback.Series.id(Lookback.Series.recorded(), %{})

  # A made-up version 0: the header bytes "LKBK", 0, then the attributes and
  # rows as one term.
  defmodule V0 do
    def write(path, attrs, rows) do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, [<<"LKBK", 0::little-16>>, :erlang.term_to_binary({attrs, rows})])
    end

    def header(path), do: with({:ok, {attrs, _}} <- read(path), do: {:ok, attrs})
    def rows(path, _attrs, _now), do: path |> read() |> elem(1) |> elem(1)

    def up({attrs, rows}),
      do: {attrs, Enum.map(rows, fn {s, t, r} -> {s, t, Map.put(r, :p999, r.p99)} end)}

    def events(<<bin::binary>>), do: :erlang.binary_to_term(bin)

    defp read(path) do
      <<"LKBK", 0::little-16, bin::binary>> = File.read!(path)
      {:ok, :erlang.binary_to_term(bin)}
    end
  end

  @tiers [{60, 120}, {600, 144}]
  @now div(System.os_time(:second), 600) * 600

  defp metric, do: distribution("app.request.duration", unit: {:native, :millisecond})

  defp start(dir, opts \\ []) do
    start_supervised!(
      {Lookback,
       [
         otp_app: :lookback,
         path: dir,
         store: :file,
         ticker: false,
         host_metrics: false,
         tiers: @tiers,
         metrics: [metric()],
         converters: %{0 => V0}
       ]
       |> Keyword.merge(opts)}
    )

    :sys.get_state(Flusher.name(Lookback))
  end

  defp row(p99),
    do: %{count: 200, sum: 2_000.0, min: 1.0, max: p99, p50: 10.0, p90: 20.0, p99: p99, p999: p99}

  defp series_dir(dir), do: Path.join([dir, "lookback", "series"])
  defp header, do: Series.header(metric(), %{}, @tiers, @now - 86_400)

  # An old file of the current version whose rows lack p90 and p999.
  defp write_short_layout(dir, rows) do
    h = header()

    old =
      Header.new(
        h
        |> Map.from_struct()
        |> Map.merge(%{fields: h.fields -- [{"p90", :f32}, {"p999", :f32}], tiers: @tiers})
      )

    app = Path.join(dir, "lookback")
    :ok = Store.create(app, old)
    :ok = Store.put(app, for({step, t, r} <- rows, do: {old, step, t, r}))
    old
  end

  defp copy_all(state) do
    for _ <- state.copy.jobs, do: send(Flusher.name(Lookback), :copy)
    :sys.get_state(Flusher.name(Lookback))
  end

  defp read(dir, h, step, from, to),
    do: Store.range(Path.join(dir, "lookback"), h, step, from, to)

  test "a file with another layout is set aside, recording starts in a new file, and its rows are copied with new rows winning",
       %{tmp_dir: dir} do
    old =
      write_short_layout(dir, [
        {600, @now - 1_200, row(100.0)},
        {600, @now - 600, row(200.0)},
        {60, @now - 120, row(300.0)}
      ])

    state = start(dir)
    assert File.exists?(Path.join(series_dir(dir), "#{old.id}.v1.lkb"))
    [{_, new}] = :ets.lookup(state.meta, {:series, old.id})
    assert new.fields == Lookback.Row.layout(:distribution)
    assert old.id in Lookback.copying()

    # The new file already has its own row for one of the old timestamps.
    :ok = Store.put(Path.join(dir, "lookback"), [{new, 600, @now - 600, row(999.0)}])

    capture_log(fn -> copy_all(state) end)
    refute File.exists?(Path.join(series_dir(dir), "#{old.id}.v1.lkb"))
    refute old.id in Lookback.copying()

    assert [{_, %{p99: 100.0, p90: nil, p999: nil}}, {_, %{p99: 999.0, p90: 20.0}}] =
             read(dir, new, 600, @now - 1_200, @now)

    assert [{_, %{p99: 300.0}}] = read(dir, new, 60, @now - 120, @now - 60)
  end

  test "a file with another tier schedule is copied into the new schedule, dropping rows beyond the new reach",
       %{tmp_dir: dir} do
    h = header()
    app = Path.join(dir, "lookback")
    :ok = Store.create(app, h)

    :ok =
      Store.put(app, [
        {h, 60, @now - 3_600, row(1.0)},
        {h, 60, @now - 120, row(2.0)},
        {h, 600, @now - 1_200, row(3.0)}
      ])

    tiers = [{60, 30}, {600, 144}, {3_600, 48}]
    state = start(dir, tiers: tiers)
    assert [{_, _, 1}] = state.copy.jobs
    capture_log(fn -> copy_all(state) end)
    [{_, new}] = :ets.lookup(state.meta, {:series, h.id})
    assert Enum.map(new.tiers, &{&1.step, &1.length}) == tiers

    assert [{_, %{p99: 2.0}}] =
             read(dir, new, 60, @now - 1_740, @now) |> Enum.filter(&elem(&1, 1))

    assert [{_, %{p99: 3.0}}] = read(dir, new, 600, @now - 1_200, @now - 600)
    assert series_dir(dir) |> File.ls!() |> List.delete("#{@recorded}.lkb") == ["#{h.id}.lkb"]

    # The same schedule at the next boot copies nothing.
    stop_supervised!(Lookback)
    assert start(dir, tiers: tiers).copy.jobs == []
  end

  test "a copy interrupted by a crash is repeated at the next boot", %{tmp_dir: dir} do
    old = write_short_layout(dir, [{600, @now - 1_200, row(100.0)}])
    start(dir)
    # Stopped before the copy ran: the old file is still aside.
    stop_supervised!(Lookback)
    assert File.exists?(Path.join(series_dir(dir), "#{old.id}.v1.lkb"))

    state = start(dir)
    assert [{_, _, 1}] = state.copy.jobs
    capture_log(fn -> copy_all(state) end)
    [{_, new}] = :ets.lookup(state.meta, {:series, old.id})
    assert [{_, %{p99: 100.0}}] = read(dir, new, 600, @now - 1_200, @now - 600)
    assert series_dir(dir) |> File.ls!() |> List.delete("#{@recorded}.lkb") == ["#{old.id}.lkb"]
  end

  test "rows recorded in the new file before a restart survive the repeated copy", %{
    tmp_dir: dir
  } do
    old = write_short_layout(dir, [{600, @now - 1_200, row(100.0)}])
    state = start(dir)
    [{_, new}] = :ets.lookup(state.meta, {:series, old.id})
    :ok = Store.put(Path.join(dir, "lookback"), [{new, 600, @now - 600, row(777.0)}])
    stop_supervised!(Lookback)

    state = start(dir)
    capture_log(fn -> copy_all(state) end)

    assert [{_, %{p99: 100.0}}, {_, %{p99: 777.0}}] =
             read(dir, new, 600, @now - 1_200, @now)
  end

  describe "a summary that is now a distribution" do
    defp query_time(kind, unit \\ {:native, :millisecond}),
      do:
        apply(Telemetry.Metrics, kind, [
          "app.repo.query.query_time",
          [tags: [:source], unit: unit]
        ])

    defp write_summary(dir, rows) do
      h = Series.header(query_time(:summary), %{source: "posts"}, @tiers, @now - 86_400)
      app = Path.join(dir, "lookback")
      :ok = Store.create(app, h)
      :ok = Store.put(app, for({step, t, r} <- rows, do: {h, step, t, r}))
      h
    end

    test "keeps its count, sum, min and max, with quantiles empty before the change", %{
      tmp_dir: dir
    } do
      summary = %{count: 10, sum: 50.0, min: 1.0, max: 9.0}
      old = write_summary(dir, [{600, @now - 1_200, summary}, {60, @now - 120, summary}])
      state = start(dir, metrics: [query_time(:distribution)])

      id = Series.id(query_time(:distribution), %{source: "posts"})
      assert [{^id, _, _}] = state.copy.jobs
      capture_log(fn -> copy_all(state) end)

      [{_, new}] = :ets.lookup(state.meta, {:series, id})
      assert new.kind == :distribution and new.created_at == old.created_at

      for {step, t} <- [{600, @now - 1_200}, {60, @now - 120}] do
        assert [{^t, row}] = read(dir, new, step, t, t + step)
        assert %{count: 10, sum: 50.0, min: 1.0, max: 9.0, p50: nil, p99: nil} = row
      end

      # Read as the page and query/2 read it: one series, mean kept.
      {:ok, result} = Lookback.query("app.repo.query.query_time", from: @now - 300, to: @now)

      assert [%{label: "posts", count: 10, measures: %{mean: %{mean: 5.0}, p99: nil}}] =
               Enum.reject(result.series, &(&1.label == "all"))

      assert series_dir(dir) |> File.ls!() |> List.delete("#{@recorded}.lkb") == ["#{id}.lkb"]
    end

    test "with another unit is left as an old definition", %{tmp_dir: dir} do
      old = write_summary(dir, [{600, @now - 1_200, %{count: 1, sum: 1.0, min: 1.0, max: 1.0}}])
      state = start(dir, metrics: [query_time(:distribution, {:native, :microsecond})])
      assert state.copy.jobs == []
      assert File.exists?(Path.join(series_dir(dir), "#{old.id}.lkb"))
    end
  end

  describe "a distribution whose range changed" do
    defp queue_time(range),
      do:
        distribution("app.repo.query.queue_time",
          unit: {:native, :millisecond},
          reporter_options: [lookback: [range: range]]
        )

    test "keeps its rows, quantiles included, with rows recorded since winning", %{
      tmp_dir: dir
    } do
      old = Series.header(queue_time({0.01, 60_000}), %{}, @tiers, @now - 86_400)
      app = Path.join(dir, "lookback")
      :ok = Store.create(app, old)
      :ok = Store.put(app, [{old, 600, @now - 1_200, row(9.0)}, {old, 60, @now - 120, row(9.0)}])

      state = start(dir, metrics: [queue_time({0.001, 60_000})])
      id = Series.id(queue_time({0.001, 60_000}), %{})
      assert id != old.id
      assert [{^id, _, _}] = state.copy.jobs

      [{_, new}] = :ets.lookup(state.meta, {:series, id})
      :ok = Store.put(app, [{new, 60, @now - 120, row(7.0)}])
      capture_log(fn -> copy_all(state) end)

      assert [{_, %{p50: 10.0, p99: 9.0}}] = read(dir, new, 600, @now - 1_200, @now - 600)
      assert [{_, %{p99: 7.0}}] = read(dir, new, 60, @now - 120, @now - 60)
      refute :definition_changed in Enum.map(Lookback.warnings(), & &1.code)
      assert series_dir(dir) |> File.ls!() |> List.delete("#{@recorded}.lkb") == ["#{id}.lkb"]
    end
  end

  describe "host memory, once two metrics and now one tagged by type" do
    defp old_memory(type),
      do: last_value("host.memory.#{type}", event_name: [:lookback, :host, :memory], unit: :byte)

    defp memory, do: Enum.find(Lookback.Host.metrics(), &(&1.name == [:host, :memory]))

    defp write_old_memory(dir, type, rows) do
      h = Series.header(old_memory(type), %{}, @tiers, @now - 86_400)
      app = Path.join(dir, "lookback")
      :ok = Store.create(app, h)
      :ok = Store.put(app, for({step, t, r} <- rows, do: {h, step, t, r}))
      h
    end

    defp gauge(v), do: %{last: v, min: v, max: v}

    test "keeps the history of used and total, with rows recorded since winning", %{tmp_dir: dir} do
      for {type, v} <- [used: 1.0e9, total: 4.0e9],
          do:
            write_old_memory(dir, type, [
              {600, @now - 1_800, gauge(v)},
              {600, @now - 1_200, gauge(v)}
            ])

      # Booted once already with the tagged metric: the new series has a row of its own.
      used = Series.header(memory(), %{type: "used"}, @tiers, @now - 3_600)
      :ok = Store.create(Path.join(dir, "lookback"), used)
      :ok = Store.put(Path.join(dir, "lookback"), [{used, 600, @now - 1_200, gauge(2.0e9)}])

      state = start(dir, metrics: [memory()])
      assert length(state.copy.jobs) == 2
      capture_log(fn -> copy_all(state) end)

      for {type, rows} <- [{"used", [1.0e9, 2.0e9]}, {"total", [4.0e9, 4.0e9]}] do
        id = Series.id(memory(), %{type: type})
        [{_, new}] = :ets.lookup(state.meta, {:series, id})

        assert for({_, %{last: v}} <- read(dir, new, 600, @now - 1_800, @now - 600), do: v) ==
                 rows
      end

      ids = for type <- ~w(total used), do: "#{Series.id(memory(), %{type: type})}.lkb"

      assert series_dir(dir) |> File.ls!() |> List.delete("#{@recorded}.lkb") |> Enum.sort() ==
               Enum.sort(ids)
    end

    test "is copied after a restart that came before the copy", %{tmp_dir: dir} do
      write_old_memory(dir, :total, [{600, @now - 1_200, gauge(4.0e9)}])
      start(dir, metrics: [memory()])
      stop_supervised!(Lookback)

      state = start(dir, metrics: [memory()])
      capture_log(fn -> copy_all(state) end)
      [{_, new}] = :ets.lookup(state.meta, {:series, Series.id(memory(), %{type: "total"})})
      assert [{_, %{last: 4.0e9}}] = read(dir, new, 600, @now - 1_200, @now - 600)
    end

    test "stays as it is while the old metric is still defined", %{tmp_dir: dir} do
      old = write_old_memory(dir, :used, [{600, @now - 1_200, gauge(1.0e9)}])
      state = start(dir, metrics: [memory(), old_memory(:used)])
      assert state.copy.jobs == []
      assert File.exists?(Path.join(series_dir(dir), "#{old.id}.lkb"))
    end
  end

  test "an older version goes through its converter", %{tmp_dir: dir} do
    h = header()
    attrs = Map.take(h, [:name, :tags, :kind, :unit, :histogram, :created_at, :definition_hash])

    V0.write(Path.join(series_dir(dir), "#{h.id}.lkb"), attrs, [
      {600, @now - 600, Map.delete(row(50.0), :p999)}
    ])

    state = start(dir)
    assert [{_, _, 0}] = state.copy.jobs
    capture_log(fn -> copy_all(state) end)
    [{_, new}] = :ets.lookup(state.meta, {:series, h.id})
    assert [{_, %{p99: 50.0, p999: 50.0}}] = read(dir, new, 600, @now - 600, @now)
  end

  test "a newer version is set aside, not copied, and warned about", %{tmp_dir: dir} do
    newer = Path.join(series_dir(dir), "abc.lkb")
    File.mkdir_p!(series_dir(dir))
    File.write!(newer, <<"LKBK", 7::little-16, 0::size(4_096 * 8)>>)

    state = capture_log(fn -> send(self(), start(dir)) end) && receive(do: (s -> s))
    assert state.copy.jobs == []
    assert File.exists?(Path.join(series_dir(dir), "abc.v7.lkb"))
    assert [%{details: %{reasons: %{unknown_version: 1}}}] = Lookback.warnings()
  end

  test "the pause doubles while the run queue is long, up to a minute, and halves when it falls" do
    busy = :erlang.system_info(:schedulers_online) + 1
    assert Flusher.pace(1_000, busy) == 2_000
    assert Flusher.pace(40_000, busy) == 60_000
    assert Flusher.pace(8_000, 0) == 4_000
    assert Flusher.pace(1_000, 0) == 1_000
  end

  test "copying uses the injected run queue to pace itself", %{tmp_dir: dir} do
    write_short_layout(dir, [{600, @now - 600, row(1.0)}])
    state = start(dir, run_queue: fn -> 1_000_000 end)
    state = capture_log(fn -> send(self(), copy_all(state)) end) && receive(do: (s -> s))
    assert state.copy.pause == 2_000
  end

  test "an older events.log is converted at boot", %{tmp_dir: dir} do
    app = Path.join(dir, "lookback")
    File.mkdir_p!(app)
    events = [{@now - 600, :mark, %{label: "before upgrade"}}]

    File.write!(Lookback.Events.path(app), [
      <<"LKBE", 0::little-16>>,
      :erlang.term_to_binary(events)
    ])

    start(dir)
    assert {:ok, [{_, :mark, %{label: "before upgrade"}} | _], 0} = Lookback.Events.open(app)
  end
end
