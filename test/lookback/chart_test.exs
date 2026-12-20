defmodule Lookback.ChartTest do
  use ExUnit.Case

  import Telemetry.Metrics

  alias Lookback.Test.History

  @moduletag :tmp_dir
  @metric distribution("test.op.duration")

  setup %{tmp_dir: dir} do
    start_supervised!(
      {Lookback,
       otp_app: :lookback, host_metrics: false, path: dir, ticker: false, metrics: [@metric]}
    )

    :ok
  end

  defp payload(from, to, now) do
    Lookback.Chart.payload(Lookback.config(), Lookback.headers(), from, to, now)
  end

  test "quantiles from too few samples are left out" do
    now = div(System.os_time(:second), 3_600) * 3_600
    from = now - 3_600

    History.write(Lookback, @metric, %{}, 60, from..(now - 60), fn t ->
      count = if t < from + 1_800, do: 50, else: 500

      %{
        count: count,
        sum: count * 1.0,
        min: 1.0,
        max: 9.0,
        p50: 2.0,
        p90: 5.0,
        p99: 8.0,
        p999: 9.0
      }
    end)

    %{series: [%{cols: cols}]} = payload(from, now, now)
    {few, many} = Enum.split(cols.p99, 30)
    assert Enum.all?(few, &is_nil/1) and Enum.all?(many, &(&1 == 8.0))
    assert Enum.all?(cols.p50, &(&1 == 2.0))
    assert Enum.all?(cols.p999, &is_nil/1)
  end

  test "each display bucket carries the share of its time that was recorded" do
    now = div(System.os_time(:second), 3_600) * 3_600
    from = now - 60 * 86_400

    History.write(Lookback, @metric, %{}, 3_600, from..(now - 3_600), fn t ->
      coverage = if t == from, do: 30, else: 60

      %{
        count: 1,
        sum: 1.0,
        min: 1.0,
        max: 1.0,
        p50: 1.0,
        p90: 1.0,
        p99: nil,
        p999: nil,
        coverage: coverage
      }
    end)

    %{tier: 3_600, coverage: [first | rest]} = payload(from, now, now)
    assert first < 1.0
    assert Enum.all?(Enum.reject(rest, &is_nil/1), &(&1 == 1.0))
  end

  test "at 13 months each display bucket is one day from local midnight, 23 or 25 hours across a clock change" do
    now = div(System.os_time(:second), 3_600) * 3_600
    from = now - 396 * 86_400
    row = %{count: 1, sum: 1.0, min: 1.0, max: 1.0, p50: 1.0, p90: 1.0, p99: nil, p999: nil}
    History.write(Lookback, @metric, %{}, 3_600, from..(now - 3_600), fn _ -> row end)

    %{starts: starts} =
      Lookback.Chart.payload(Lookback.config(), Lookback.headers(), from, now, now)

    assert Enum.all?(starts, &(rem(&1, 86_400) == 0))

    Calendar.put_time_zone_database(Lookback.Test.Zones)
    on_exit(fn -> Calendar.put_time_zone_database(Calendar.UTCOnlyTimeZoneDatabase) end)
    config = Map.put(Lookback.config(), :timezone, "Test/Amsterdam")

    %{starts: starts, coverage: coverage} =
      Lookback.Chart.payload(config, Lookback.headers(), from, now, now)

    for t <- starts,
        do:
          assert(
            %{hour: 0, minute: 0} = DateTime.shift_zone!(DateTime.from_unix!(t), "Test/Amsterdam")
          )

    lengths =
      starts
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.map(fn [a, b] -> b - a end)
      |> MapSet.new()

    assert lengths == MapSet.new([82_800, 86_400, 90_000])
    assert length(coverage) == length(starts)
  end

  test "a change from zero is new; without values in both windows there is none" do
    col = {:p99, false}
    assert Lookback.Chart.change(:counter, %{count: 3}, %{count: 0}, col) == :new
    assert Lookback.Chart.change(:counter, %{count: 0}, %{count: 0}, col) == nil
    assert Lookback.Chart.change(:counter, %{count: 6}, %{count: 4}, col) == 0.5
    assert Lookback.Chart.change(:distribution, %{cols: %{p99: [3.0]}}, nil, col) == nil

    assert Lookback.Chart.change(
             :distribution,
             %{cols: %{p99: [nil, 2.0]}},
             %{cols: %{p99: [1.0]}},
             col
           ) == 1.0
  end

  describe "pure functions on a payload" do
    alias Lookback.Chart

    defp series(label, tags, count, cols),
      do: %{label: label, tags: tags, count: count, sum: nil, cols: cols}

    test "choose keeps all plus the top ranked, in rank order, or the chosen labels" do
      p = %{
        kind: :counter,
        step: 60,
        tier: 60,
        paired: false,
        columns: [:count],
        series:
          [series("all", %{}, 60, %{count: [60]})] ++
            for(n <- 1..12, do: series("r#{n}", %{"route" => "r#{n}"}, n, %{count: [n]}))
      }

      {chosen, ranked} = Chart.choose(p, nil, "none")
      assert hd(ranked) == "all"
      assert Enum.map(chosen.series, & &1.label) == ~w(all r12 r11 r10 r9 r8 r7 r6 r5 r4)
      {chosen, _} = Chart.choose(p, ["r1", "r12"], "none")
      assert Enum.map(chosen.series, & &1.label) == ~w(r12 r1)
    end

    test "series with equal totals rank by label, whatever order they arrive in" do
      p = %{kind: :counter, step: 60, tier: 60, paired: false, columns: [:count]}
      [a, b] = [series("/a", %{}, 0, %{count: [0]}), series("/b", %{}, 0, %{count: [0]})]
      assert {_, ["/a", "/b"]} = Chart.choose(Map.put(p, :series, [b, a]), nil, "none")
    end

    test "measure keeps each series' chosen column and marks sparse ones" do
      p = %{
        kind: :distribution,
        columns: [:p50, :p99],
        series: [
          series("a", %{}, 1, %{p50: [1.0, 2.0], p99: [5.0, nil]}),
          series("b", %{}, 1, %{p50: [3.0], p99: [nil]})
        ]
      }

      [a, b] = Chart.measure(p, %{"a" => "p50"}).series
      assert %{measure: :p50, cols: %{p50: _}, stats: %{"p50" => [2.0, 2.0]}} = a
      assert %{measure: :p99, sparse: true, available: ["p50"]} = b

      # One series chosen of several keeps the per-series form.
      assert [%{measure: :p50}] =
               Chart.measure(%{p | series: [hd(p.series)]}, %{"a" => "p50"}, 2).series
    end

    test "a series with no p99 in the window, but a mean, defaults to the mean, and its compare follows" do
      kept = series("posts", %{}, 1, %{mean: [0.5, 0.6], p99: [nil, nil]})
      live = series("users", %{}, 1, %{mean: [0.4, 0.4], p99: [nil, 2.0]})

      p = %{
        kind: :distribution,
        columns: [:p99, :mean],
        series: [kept, live],
        compare: %{series: [%{kept | cols: %{mean: [0.5, 0.5], p99: [nil, 3.0]}}, live]}
      }

      assert [%{label: "posts", measure: :mean}, %{label: "users", measure: :p99}] =
               Chart.measure(p, %{}).series

      assert [%{label: "posts", measure: :mean}, %{measure: :p99}] =
               Chart.measure(p, %{}).compare.series

      # A chosen measure is kept even when it is empty.
      assert [%{measure: :p99, sparse: true}, _] = Chart.measure(p, %{"posts" => "p99"}).series
    end

    test "share divides by the counts of the basis per route" do
      p = %{
        series: [
          series("r 5xx", %{"route" => "r", "status_class" => "5xx"}, 2, %{}),
          series("r 4xx", %{"route" => "r", "status_class" => "4xx"}, 2, %{})
        ]
      }

      metric = counter("phoenix.router_dispatch.exception.count", tags: [:route, :status_class])

      counts = fn
        {_, "5xx"} -> %{"r" => 2}
        [_, _, :sent_5xx, _] -> %{"r" => 1}
        [_, _, :stop, _] -> %{"r" => 4}
        [_, _, :exception, _] -> %{"r" => 4}
      end

      shared = Chart.share(p, Lookback.Metrics.share(metric), counts)
      assert shared.share_label == "5xx share"
      assert Enum.map(shared.series, & &1.share) == [3 / 8, nil]
    end
  end
end
