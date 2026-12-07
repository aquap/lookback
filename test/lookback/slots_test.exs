defmodule Lookback.SlotsTest do
  # One rule classifies every slot: a row is its value; no row while Lookback
  # was recording is zero; no row otherwise is not recording. Each test checks
  # one scenario at every reader: chart, query/2 and its points.
  use ExUnit.Case

  import Telemetry.Metrics

  alias Lookback.{Chart, Flusher, Store}

  @moduletag :tmp_dir

  @h0 1_800_000_000 - rem(1_800_000_000, 86_400)
  @metrics [counter("t.a.count"), distribution("t.a.ms", event_name: [:t, :a], measurement: :ms)]

  defp start(dir) do
    start_supervised!(
      {Lookback,
       otp_app: :lookback,
       store: :file,
       host_metrics: false,
       migrations: false,
       path: dir,
       ticker: false,
       metrics: @metrics}
    )
  end

  defp sync, do: :sys.get_state(Flusher.name(Lookback))

  defp event(n \\ 1) do
    for _ <- 1..n, do: :telemetry.execute([:t, :a], %{ms: 5})
    sync()
  end

  defp tick(t), do: Flusher.tick(Lookback, at: t)

  defp chart(name, from, to, now \\ nil) do
    headers = for h <- Lookback.headers(), h.name == name, do: h
    closed = Lookback.closed() + 60

    Chart.payload(Lookback.config(), headers, from, to, now || closed,
      recorded: Lookback.recorded(),
      closed_until: closed
    )
  end

  defp query(metric, from, to, opts \\ []),
    do: elem(Lookback.query(metric, [from: from, to: to] ++ opts), 1)

  defp recorded(step, from, to) do
    for {t, row} <-
          Lookback.store(Lookback.config(), :range, [Lookback.recorded(), step, from, to]),
        do: {t - from, row && trunc(row.count)}
  end

  test "a quiet series after a restart reads zero, not a gap", %{tmp_dir: dir} do
    start(dir)
    tick(@h0)
    event()
    tick(@h0 + 60)
    stop_supervised!(Lookback)
    start(dir)
    for m <- 2..4, do: tick(@h0 + m * 60)

    counter = chart(~w(t a count), @h0, @h0 + 180)
    assert hd(counter.series).cols.rate == [0.0167, 0.0, 0.0]
    assert counter.coverage == [1.0, 1.0, 1.0]

    # Distributions have no value to draw, but the minutes were recorded.
    ms = chart(~w(t a ms), @h0, @h0 + 180)
    assert [p50, nil, nil] = hd(ms.series).cols.p50
    assert p50 > 0
    assert ms.coverage == [1.0, 1.0, 1.0]

    q = query("t.a.count", @h0, @h0 + 180, points: 3)
    assert %{coverage: 1.0, total: 1} = hd(q.series)
    assert Enum.map(hd(q.series).points, &elem(&1, 1)) == [%{count: 1}, %{count: 0}, %{count: 0}]
  end

  test "time Lookback did not record is a gap everywhere", %{tmp_dir: dir} do
    start(dir)
    tick(@h0)
    event()
    tick(@h0 + 60)
    # Stops during the minute at h0 + 60 and starts again two minutes later,
    # so the minute at h0 + 120 is never recorded.
    stop_supervised!(Lookback)
    start(dir)
    tick(@h0 + 240)
    event()
    tick(@h0 + 300)

    c = chart(~w(t a count), @h0, @h0 + 300)
    assert c.coverage == [1.0, 1.0, nil, 1.0, 1.0]
    assert hd(c.series).cols.rate == [0.0167, 0.0, nil, 0.0, 0.0167]

    q = query("t.a.count", @h0, @h0 + 300, points: 5)
    points = Enum.map(hd(q.series).points, &elem(&1, 1))
    assert points == [%{count: 1}, %{count: 0}, nil, %{count: 0}, %{count: 1}]
    assert hd(q.series).coverage == 0.8
  end

  test "a display bucket's coverage counts its missing minutes", %{tmp_dir: dir} do
    start(dir)
    tick(@h0)
    event()
    tick(@h0 + 60)
    event()
    # The minute at h0 + 60 is never closed.
    tick(@h0 + 180)
    event()
    tick(@h0 + 240)

    # A day on the 1-minute tier: three minutes per display bucket.
    assert %{step: 90, coverage: [0.67 | _]} = chart(~w(t a count), @h0, @h0 + 86_400, @h0 + 240)
  end

  test "a restart within a minute counts that minute once", %{tmp_dir: dir} do
    start(dir)
    tick(@h0)

    for m <- 1..4 do
      event()
      tick(@h0 + m * 60)
    end

    event(2)
    stop_supervised!(Lookback)
    start(dir)
    event(3)
    tick(@h0 + 300)
    event()
    tick(@h0 + 360)

    # The minute at h0 + 360 is never closed; nine of ten minutes are recorded.
    for m <- [480, 540, 600] do
      event()
      tick(@h0 + m)
    end

    [h] = for h <- Lookback.headers(), h.name == ~w(t a count), do: h

    assert [{_, %{count: count, coverage: 9}}] =
             Lookback.store(Lookback.config(), :range, [h, 600, @h0, @h0 + 600])

    assert count == 13

    assert [{_, %{coverage: 9}}] =
             Lookback.store(Lookback.config(), :range, [Lookback.recorded(), 600, @h0, @h0 + 600])
  end

  test "totals count only the slots that start inside the window", %{tmp_dir: dir} do
    start(dir)
    tick(@h0)
    event(5)
    tick(@h0 + 60)
    event()
    tick(@h0 + 120)
    tick(@h0 + 180)

    # A day's display buckets are three minutes wide and start at h0.
    assert %{total: 1} = hd(query("t.a.count", @h0 + 60, @h0 + 86_460).series)
    assert %{total: 1} = hd(query("t.a.count", @h0 + 60, @h0 + 3_660).series)
  end

  test "the newest coarse bucket is merged from the closed minutes", %{tmp_dir: dir} do
    start(dir)
    tick(@h0)

    for m <- 1..7 do
      event()
      tick(@h0 + m * 60)
    end

    # Three days back from now picks the 10-minute tier, whose bucket at h0 is still open.
    c = chart(~w(t a count), @h0, @h0 + 600, @h0 + 3 * 86_400)
    assert %{tier: 600, coverage: [1.0]} = c
    assert hd(c.series).count == 7
  end

  test "the recorded counter holds the seconds recorded in the first minute", %{tmp_dir: dir} do
    start(dir)
    %{booted: booted} = sync()
    minute = div(booted, 60) * 60
    tick(minute + 60)
    assert [{0, seconds}] = recorded(60, minute, minute + 60)
    assert seconds == minute + 60 - booted
  end

  test "an upgrade rebuilds the recorded counter from the rows already on disk", %{
    tmp_dir: dir
  } do
    # Minutes in the past: only time before this boot is rebuilt.
    h0 = div(System.os_time(:second), 60) * 60 - 600
    start(dir)
    tick(h0)

    for m <- 1..3 do
      event()
      tick(h0 + m * 60)
    end

    id = Lookback.recorded().id
    series_dir = Lookback.config().dir
    stop_supervised!(Lookback)

    # Files from before the recorded counter existed.
    File.rm!(Store.File.path(series_dir, id))
    start(dir)
    # One series is read per message.
    Enum.find(Stream.repeatedly(&sync/0), &(&1.backfill == nil))

    assert [{0, 60}, {60, 60}, {120, 60}] = recorded(60, h0, h0 + 180)
  end
end
