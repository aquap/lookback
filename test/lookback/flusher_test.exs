defmodule Lookback.FlusherTest do
  use ExUnit.Case

  import Telemetry.Metrics

  alias Lookback.Flusher
  alias Lookback.Store.File, as: Store

  @moduletag :tmp_dir

  @metrics [
    summary("test.op.duration"),
    counter("test.op.count"),
    last_value("test.gauge.value"),
    distribution("test.op.duration", reporter_options: [lookback: [range: {1, 1_000}]])
  ]

  setup %{tmp_dir: dir} do
    start_supervised!(
      {Lookback,
       otp_app: :lookback,
       store: :file,
       host_metrics: false,
       path: dir,
       ticker: false,
       metrics: @metrics}
    )

    %{dir: Path.join(dir, "lookback")}
  end

  defp header(kind, name) do
    Enum.find(Lookback.headers(), &(&1.kind == kind and &1.name == name))
  end

  # Emits `fun.(minute_index)` events for each minute from h0 and ticks after each.
  defp simulate(h0, minutes, fun) do
    :telemetry.execute([:test, :op], %{duration: 1})
    :telemetry.execute([:test, :gauge], %{value: 0})
    Flusher.tick(Lookback, at: h0)

    for i <- 0..(minutes - 1) do
      for v <- fun.(i), do: :telemetry.execute([:test, :op], %{duration: v})
      :telemetry.execute([:test, :gauge], %{value: i})
      Flusher.tick(Lookback, at: h0 + (i + 1) * 60)
    end
  end

  test "minutes roll up into 10-minute and hourly rows", %{dir: dir} do
    h0 = 1_800_000_000 - rem(1_800_000_000, 3_600)
    simulate(h0, 180, fn i -> [i + 1, i + 2] end)

    summary = header(:summary, ~w(test op duration))
    hours = Store.range(dir, summary, 3_600, h0, h0 + 3 * 3_600)

    for {{t, row}, h} <- Enum.with_index(hours) do
      assert t == h0 + h * 3_600
      first = h * 60
      assert %{count: 120, coverage: 60, min: min, max: max, sum: sum} = row
      assert min == first + 1
      assert max == first + 61
      assert sum == Enum.sum(for i <- first..(first + 59), do: 2 * i + 3)
    end

    tens = Store.range(dir, summary, 600, h0, h0 + 3_600)

    assert Enum.map(tens, fn {_, row} -> {row.count, row.coverage} end) ==
             List.duplicate({20, 10}, 6)

    counter = header(:counter, ~w(test op count))

    assert [{_, %{count: 120.0}}, {_, %{count: 120.0}}, {_, %{count: 120.0}}] =
             Store.range(dir, counter, 3_600, h0, h0 + 3 * 3_600)

    gauge = header(:last_value, ~w(test gauge value))

    assert [{_, %{last: 59.0, min: +0.0, max: 59.0}} | _] =
             Store.range(dir, gauge, 3_600, h0, h0 + 3_600)
  end

  test "a minute with no events still gets a row; gauges repeat, summaries leave gaps", %{
    dir: dir
  } do
    h0 = 1_800_000_000 - rem(1_800_000_000, 3_600)
    :telemetry.execute([:test, :op], %{duration: 1})
    :telemetry.execute([:test, :gauge], %{value: 0})
    Flusher.tick(Lookback, at: h0)
    :telemetry.execute([:test, :op], %{duration: 5})
    :telemetry.execute([:test, :gauge], %{value: 7})
    Flusher.tick(Lookback, at: h0 + 60)
    Flusher.tick(Lookback, at: h0 + 120)

    assert [{_, %{count: 1}}, {_, %{count: 0, sum: +0.0, min: nil, max: nil}}] =
             Store.range(dir, header(:summary, ~w(test op duration)), 60, h0, h0 + 120)

    assert [{_, %{last: 7.0}}, {_, %{last: 7.0}}] =
             Store.range(dir, header(:last_value, ~w(test gauge value)), 60, h0, h0 + 120)
  end

  test "distribution quantiles are within the configured relative error", %{dir: dir} do
    h0 = 1_800_000_000 - rem(1_800_000_000, 3_600)
    simulate(h0, 1, fn _ -> 1..1_000 end)
    [{_, row}] = Store.range(dir, header(:distribution, ~w(test op duration)), 60, h0, h0 + 60)

    for {q, exact} <- [p50: 500, p90: 900, p99: 990, p999: 999] do
      assert abs(row[q] - exact) / exact <= 0.05
    end
  end

  test "increments concurrent with ticks are counted exactly once", %{dir: dir} do
    h0 = 1_800_000_000 - rem(1_800_000_000, 3_600)
    :telemetry.execute([:test, :op], %{duration: 1})
    Flusher.tick(Lookback, at: h0)

    tasks =
      for _ <- 1..8,
          do:
            Task.async(fn ->
              for _ <- 1..5_000, do: :telemetry.execute([:test, :op], %{duration: 1})
            end)

    for i <- 1..20, do: Flusher.tick(Lookback, at: h0 + i * 60)
    Task.await_many(tasks, 30_000)
    for i <- 21..22, do: Flusher.tick(Lookback, at: h0 + i * 60)

    rows = Store.range(dir, header(:counter, ~w(test op count)), 60, h0, h0 + 22 * 60)
    assert rows |> Enum.map(fn {_, r} -> r.count end) |> Enum.sum() == 40_000
  end

  test "a restart mid-hour keeps the hour whole", %{tmp_dir: tmp, dir: dir} do
    h0 = div(System.os_time(:second), 3_600) * 3_600 - 3 * 3_600
    op = fn n -> for _ <- 1..n, do: :telemetry.execute([:test, :op], %{duration: 1}) end

    op.(1)
    Flusher.tick(Lookback, at: h0)
    for i <- 1..30, do: op.(2) && Flusher.tick(Lookback, at: h0 + i * 60)
    op.(3)

    # An orderly stop writes the open minute and the open hour as partial rows.
    stop_supervised!(Lookback)
    summary = Enum.find(Store.headers(dir), fn {:ok, h} -> h.kind == :summary end) |> elem(1)
    assert [{_, %{count: 63, coverage: 31}}] = Store.range(dir, summary, 3_600, h0, h0 + 3_600)

    start_supervised!(
      {Lookback,
       otp_app: :lookback,
       store: :file,
       host_metrics: false,
       path: tmp,
       ticker: false,
       metrics: @metrics}
    )

    # Its first event registers the series again and is dropped.
    op.(1)
    :sys.get_state(Flusher.name(Lookback))
    for i <- 31..60, do: op.(2) && Flusher.tick(Lookback, at: h0 + i * 60)

    assert [{_, %{count: 123, coverage: 60}}] = Store.range(dir, summary, 3_600, h0, h0 + 3_600)

    assert [{_, %{count: 5, coverage: 1}}] =
             Store.range(dir, summary, 60, h0 + 30 * 60, h0 + 31 * 60)
  end

  test "stopping releases the handler's persistent terms" do
    :telemetry.execute([:test, :op], %{duration: 1})
    table = :sys.get_state(Flusher.name(Lookback)).series_table
    assert recorder_terms(table) != []

    stop_supervised!(Lookback)
    assert recorder_terms(table) == []
  end

  defp recorder_terms(table),
    do: for({{Lookback.Recorder, ^table, _} = key, _} <- :persistent_term.get(), do: key)

  test "an unknown option is logged and ignored, and Lookback still starts", %{tmp_dir: dir} do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        start_supervised!(
          {Lookback,
           name: Lookback.Opts,
           otp_app: :lookback,
           path: dir,
           ticker: false,
           metrics: [],
           max_seris: 5},
          id: :opts
        )
      end)

    assert log =~ "Lookback ignores unknown options [:max_seris]"
    assert Lookback.config(Lookback.Opts).max_series == 300
  end
end
