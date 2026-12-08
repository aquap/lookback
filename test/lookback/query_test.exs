defmodule Lookback.QueryTest do
  use ExUnit.Case

  alias Lookback.Test.History

  @moduletag :tmp_dir
  @day 86_400
  @metric "phoenix.router_dispatch.stop.duration"

  defp start(dir) do
    start_supervised!(
      {Lookback, otp_app: :lookback, path: dir, store: :file, ticker: false, host_metrics: false}
    )

    :ok
  end

  defp metric(name), do: Enum.find(Lookback.Metrics.default(), &(Enum.join(&1.name, ".") == name))

  defp row(count, p99) do
    fn _ ->
      %{
        count: count,
        sum: count * p99 / 3,
        min: 1.0,
        max: p99,
        p50: p99 / 3,
        p90: p99 / 2,
        p99: p99,
        p999: p99
      }
    end
  end

  # Two weeks of 10-minute rows: /posts/:id tripled its p99 this week.
  defp seed(now) do
    m = metric(@metric)

    History.write(
      Lookback,
      m,
      %{route: "/posts/:id"},
      600,
      (now - 14 * @day)..(now - 7 * @day),
      row(5_000, 100.0)
    )

    History.write(
      Lookback,
      m,
      %{route: "/posts/:id"},
      600,
      (now - 7 * @day)..now,
      row(5_000, 300.0)
    )

    History.write(Lookback, m, %{route: "/"}, 600, (now - 14 * @day)..now, row(4_000, 50.0))
    Lookback.mark("load test")
    :sys.get_state(Lookback.Flusher.name(Lookback))
  end

  test "a window with compare, ranked by change, with measures, points and markers", %{
    tmp_dir: dir
  } do
    start(dir)
    now = System.os_time(:second)
    seed(now)

    assert {:ok, r} =
             Lookback.query(@metric, from: now - 7 * @day, to: now + 5, compare: :week, points: 7)

    assert %{kind: :distribution, tier: 600, compare: :week, rank: "by change in p99 vs week"} = r
    assert [%{label: "/posts/:id"} = posts, %{label: "/"} = root] = r.series
    assert_in_delta posts.change, 2.0, 0.05
    assert_in_delta root.change, 0.0, 0.01
    assert_in_delta posts.measures.p99.mean, 300.0, 300 * 0.01
    assert_in_delta posts.compare.measures.p99.mean, 100.0, 1.0
    assert rem(posts.count, 5_000) == 0 and posts.count >= 7 * 144 * 5_000 - 5_000
    assert length(posts.points) in 7..8
    assert [{%DateTime{}, %{count: _, p99: p99}} | _] = posts.points
    assert_in_delta p99, 300.0, 3.0
    assert [%{kind: :mark, label: "load test"}] = r.markers
  end

  test "errors are returned: not running, and an unknown metric lists the names", %{tmp_dir: dir} do
    assert Lookback.query(@metric) == {:error, :not_running}
    start(dir)
    seed(System.os_time(:second))
    assert {:error, {:unknown_metric, names}} = Lookback.query("nope")
    assert @metric in names
  end

  test "a compare whose window would reach past the longest tier is an error", %{tmp_dir: dir} do
    start(dir)
    now = System.os_time(:second)
    seed(now)
    # 400 days of hourly rows: a year earlier (364 days) leaves 36 days.
    assert {:ok, _} = Lookback.query(@metric, from: now - 36 * @day, to: now, compare: :year)

    assert {:error, {:compare_window_too_long, :year, 3_110_400}} =
             Lookback.query(@metric, from: now - 90 * @day, to: now, compare: :year)
  end

  test "a copied directory reads with dir: and nothing in it changes", %{tmp_dir: dir} do
    start(dir)
    now = System.os_time(:second)
    seed(now)
    opts = [from: now - 7 * @day, to: now + 5, compare: :week, tags: %{route: "/posts/:id"}]
    {:ok, live} = Lookback.query(@metric, opts)
    stop_supervised!(Lookback)

    copy = Path.join(dir, "copy")
    File.cp_r!(Path.join(dir, "lookback"), copy)
    before = snapshot(copy)

    assert {:ok, read} = Lookback.query(@metric, [dir: copy] ++ opts)
    assert Enum.map(read.series, & &1.label) == ["/posts/:id"]
    assert read.series == live.series
    assert [%{label: "load test"}] = Enum.filter(read.markers, &(&1.kind == :mark))
    assert snapshot(copy) == before

    # A directory with no events log is read without creating one.
    File.rm!(Path.join(copy, "events.log"))
    assert {:ok, %{markers: []}} = Lookback.query(@metric, [dir: copy] ++ opts)
    refute File.exists?(Path.join(copy, "events.log"))
  end

  test "a status-class counter has an \"all\" series and totals", %{tmp_dir: dir} do
    start(dir)
    now = System.os_time(:second)
    m = metric("phoenix.endpoint.stop.count")

    for {sc, n} <- [{"2xx", 60}, {"5xx", 6}] do
      History.write(Lookback, m, %{status_class: sc}, 60, (now - 1_800)..(now - 120), fn _ ->
        %{count: n}
      end)
    end

    assert {:ok, r} = Lookback.query("phoenix.endpoint.stop.count", from: now - 3_600, to: now)
    totals = Map.new(r.series, &{&1.label, &1.total})
    assert totals["all"] == totals["2xx"] + totals["5xx"]
    assert totals["5xx"] * 10 == totals["2xx"]
  end

  defp snapshot(dir) do
    for path <- Path.wildcard(Path.join(dir, "**/*")), into: %{} do
      stat = File.stat!(path, time: :posix)
      {path, {stat.size, stat.mtime, File.regular?(path) && :erlang.md5(File.read!(path))}}
    end
  end

  test "coverage counts time with no rows as uncovered, so a gap shows", %{tmp_dir: dir} do
    start(dir)
    now = div(System.os_time(:second), 600) * 600
    m = metric(@metric)
    # Recorded for the second day of a two-day window only, as if started then.
    History.write(Lookback, m, %{route: "/"}, 600, (now - @day)..(now - 600), row(10, 50.0))
    :sys.get_state(Lookback.Flusher.name(Lookback))

    assert {:ok, %{series: [%{coverage: coverage} | _]}} =
             Lookback.query(@metric, from: now - 2 * @day, to: now, points: 48)

    assert_in_delta coverage, 0.5, 0.05
  end

  describe "coverage of a window ending now counts only minutes that have closed" do
    # An hour of 1-minute rows up to the last closed minute, less `gap`.
    defp recent(gap) do
      t = div(System.os_time(:second), 60) * 60
      m = metric(@metric)

      for r <- [(t - 3_600)..(t - 1_860)//60, (t - 1_800 + gap * 60)..(t - 60)//60],
          r.first <= r.last,
          do: History.write(Lookback, m, %{route: "/"}, 60, r, row(10, 50.0))

      :ok = Lookback.Flusher.tick(Lookback, at: t)
      {:ok, %{series: [%{coverage: coverage} | _]}} = Lookback.query(@metric, from: t - 3_600)
      coverage
    end

    test "a healthy window reads 1.0", %{tmp_dir: dir} do
      start(dir)
      assert recent(0) == 1.0
    end

    test "a real gap still lowers it", %{tmp_dir: dir} do
      start(dir)
      assert recent(15) == 0.75
    end
  end

  describe "coverage of a series that first appears inside the window" do
    # Lookback records the last `minutes` of an hour; the 5xx series has rows
    # only for the last 10 minutes, as if the first 5xx came then.
    defp late_5xx(minutes) do
      t = div(System.os_time(:second), 60) * 60 - 120
      for m <- (t - minutes * 60 + 60)..t//60, do: :ok = Lookback.Flusher.tick(Lookback, at: m)
      name = "phoenix.endpoint.stop.count"
      rows = fn _ -> %{count: 1} end
      History.write(Lookback, metric(name), %{status_class: "5xx"}, 60, (t - 600)..(t - 60), rows)
      {:ok, %{series: series}} = Lookback.query(name, from: t - 3_600, to: t)
      Map.new(series, &{&1.label, &1.coverage})
    end

    test "reads 1.0 when Lookback recorded the whole window", %{tmp_dir: dir} do
      start(dir)
      assert %{"5xx" => 1.0} = late_5xx(60)
    end

    test "reads what Lookback recorded when it started inside the window", %{tmp_dir: dir} do
      start(dir)
      assert %{"5xx" => 0.17} = late_5xx(10)
    end
  end

  test "time before the oldest kept rows counts against coverage on a long window",
       %{tmp_dir: dir} do
    start(dir)
    t = div(System.os_time(:second), 3_600) * 3_600

    History.write(
      Lookback,
      metric(@metric),
      %{route: "/"},
      3_600,
      (t - 30 * @day)..(t - 3_600),
      row(10, 50.0)
    )

    :sys.get_state(Lookback.Flusher.name(Lookback))

    assert {:ok, %{series: [%{coverage: coverage}]}} =
             Lookback.query(@metric, from: t - 500 * @day, to: t)

    assert_in_delta coverage, 30 / 500, 0.005
  end

  test "a window of two rows per bucket is read as low and high pairs", %{tmp_dir: dir} do
    start(dir)
    # 720 one-minute rows in 12 hours make 2-minute buckets, each one 10 and one 30.
    to = div(System.os_time(:second), 120) * 120 - 120
    from = to - 12 * 3_600

    History.write(Lookback, metric(@metric), %{}, 60, from..(to - 60), fn t ->
      row(1_000, if(rem(div(t, 60), 2) == 0, do: 10.0, else: 30.0)).(t)
    end)

    {:ok, %{series: [all | _]}} =
      Lookback.query(@metric, from: DateTime.from_unix!(from), to: DateTime.from_unix!(to))

    assert %{mean: 30.0, peak: 30.0} = all.measures.p99
  end
end
