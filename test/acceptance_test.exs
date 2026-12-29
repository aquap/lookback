defmodule Lookback.AcceptanceTest do
  use ExUnit.Case

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Lookback.Test.History

  @endpoint TestApp.Endpoint
  @hour 3_600
  @day 86_400
  @chart "phoenix-router_dispatch-stop-duration"

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!({TestApp.Telemetry, otp_app: :lookback, path: dir, ticker: false})
    :ok
  end

  test "13 months of request latency, then a zoom into one day" do
    now = System.os_time(:second)

    metric =
      Enum.find(
        Lookback.Metrics.default(),
        &(&1.name == [:phoenix, :router_dispatch, :stop, :duration])
      )

    spike_at = div(now - 200 * @day, @hour) * @hour

    hourly = fn t ->
      p99 =
        if t == spike_at, do: 1_500.0, else: 40.0 + 20.0 * :math.sin(2 * :math.pi() * t / @day)

      %{
        count: 3_600,
        sum: 72_000.0,
        min: 2.0,
        max: p99 * 1.5,
        p50: 20.0,
        p90: 30.0,
        p99: p99,
        p999: p99 * 1.2
      }
    end

    History.write(Lookback, metric, %{}, @hour, (now - 400 * @day)..now, hourly)
    History.write(Lookback, metric, %{}, 600, (now - 30 * @day)..now, hourly)

    Lookback.mark("load test")
    :sys.get_state(Lookback.Flusher.name(Lookback))
    {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?nav=phoenix&range=13mo")

    assert_push_event view, "lookback:data", %{id: @chart, tier: @hour} = year
    assert %{cols: %{p99: p99}} = Enum.find(year.series, &(&1.label == "all"))
    assert length(p99) <= 1_000
    # The 1,500 ms peak reads 1.5 with the axis in seconds.
    assert year.unit == "s"
    assert Enum.max(Enum.reject(p99, &is_nil/1)) == 1.5
    assert [%{kind: :mark, label: "load test"}] = Enum.filter(year.markers, &(&1.kind == :mark))

    from = div(now - 10 * @day, @day) * @day
    render_hook(view, "lookback:zoom", %{"from" => from, "to" => from + @day})

    assert_push_event view,
                      "lookback:data",
                      %{id: @chart, tier: 600, start: ^from, step: 600} = day

    day = p50(view, day)
    assert %{cols: %{p50: p50}} = Enum.find(day.series, &(&1.label == "all"))
    assert length(p50) == 144
    # While zoomed, no range is shown as selected; the window's own button
    # holds it, and the tabs carry it.
    html = render(view)
    assert html =~ ~s(data-from="#{from}" data-to="#{from + @day}")
    refute html =~ ~r/btn-primary btn-sm"[^>]*>13mo/
    assert html =~ ~r/href="[^"]*nav=vm[^"]*from=#{from}&amp;to=#{from + @day}/
  end

  test "a custom window lives in the address and survives a tab switch" do
    {:ok, view, _html} =
      live(build_conn(), "/dashboard/lookback?nav=phoenix&range=24h&compare=week")

    assert_push_event view, "lookback:data", %{id: @chart}
    now = System.os_time(:second)

    render_hook(view, "lookback:zoom", %{"from" => now - 7_200, "to" => now - 3_600})
    path = assert_patch(view)

    assert path =~ "from=#{now - 7_200}" and path =~ "to=#{now - 3_600}" and
             path =~ "compare=week"

    {:ok, other, _html} = live(build_conn(), String.replace(path, "nav=phoenix", "nav=vm"))
    assert render(other) =~ ~s(data-from="#{now - 7_200}")
    refute render(other) =~ ~r/btn-primary btn-sm"[^>]*>24h/

    # A preset drops the custom window.
    other |> element("a", "7d") |> render_click()
    path = assert_patch(other)
    assert path =~ "range=7d"
    refute path =~ "from="
  end

  test "a selection reaching the right edge keeps following the latest data" do
    minute = div(System.os_time(:second), 60) * 60 - 120
    Lookback.Flusher.tick(Lookback, at: minute)
    {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?nav=phoenix&range=24h")
    assert_push_event view, "lookback:data", %{id: @chart}

    now = System.os_time(:second)
    render_hook(view, "lookback:zoom", %{"from" => now - 3_600, "to" => now, "edge" => true})
    assert assert_patch(view) =~ ~r/last=36\d\d\b/
    assert_push_event view, "lookback:data", %{id: @chart}
    assert render(view) =~ ~r/data-last="36\d\d"/

    Lookback.Flusher.tick(Lookback, at: minute + 60)
    send(view.pid, :refresh)
    assert_push_event view, "lookback:data", %{id: @chart}

    # The edge of a fixed window is not the latest data.
    render_hook(view, "lookback:zoom", %{"from" => now - 3_600, "to" => now - 1_800})
    assert_patch(view)

    render_hook(view, "lookback:zoom", %{
      "from" => now - 3_000,
      "to" => now - 1_800,
      "edge" => true
    })

    assert assert_patch(view) =~ "to=#{now - 1_800}"
  end

  test "a range view redraws when a minute closes; a zoomed view does not" do
    path = "/dashboard/lookback?nav=phoenix&range=1h"
    # Two minutes back: a row stamped with the current second would fall
    # outside a window that ends now.
    minute = div(System.os_time(:second), 60) * 60 - 120
    Lookback.Flusher.tick(Lookback, at: minute)
    get(build_conn(), path)

    {:ok, view, _html} = live(build_conn(), path)
    assert_push_event view, "lookback:data", %{id: @chart}

    send(view.pid, :refresh)
    refute_push_event view, "lookback:data", %{id: @chart}, 50

    next = minute + 60
    Lookback.Flusher.tick(Lookback, at: next)
    send(view.pid, :refresh)
    assert_push_event view, "lookback:data", %{id: @chart} = live
    live = p50(view, live)
    assert Enum.any?(live.series, &Enum.any?(&1.cols.p50, fn v -> v != nil end))

    render_hook(view, "lookback:zoom", %{"from" => next - 600, "to" => next})
    assert_push_event view, "lookback:data", %{id: @chart}
    Lookback.Flusher.tick(Lookback, at: next + 60)
    send(view.pid, :refresh)
    refute_push_event view, "lookback:data", %{id: @chart}, 50
  end

  test "a minute's first requests draw their mean, being too few for a p99" do
    minute = div(System.os_time(:second), 60) * 60 - 120
    Lookback.Flusher.tick(Lookback, at: minute)
    for _ <- 1..3, do: get(build_conn(), "/fail/sent")
    Lookback.Flusher.tick(Lookback, at: minute + 60)

    {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?nav=phoenix&range=1h")
    assert_push_event view, "lookback:data", %{id: @chart, empty: nil, series: series}
    assert %{measure: :mean, sparse: false} = Enum.find(series, &(&1.label == "/fail/:kind"))
  end

  test "percentiles stay within the minute's min and max" do
    import Telemetry.Metrics
    stop_supervised!(TestApp.Telemetry)
    metrics = [distribution("test.same.value"), distribution("test.spread.value")]

    start_supervised!(
      {TestApp.Telemetry,
       otp_app: :lookback, ticker: false, host_metrics: false, metrics: metrics}
    )

    minute = div(System.os_time(:second), 60) * 60 - 120
    Lookback.Flusher.tick(Lookback, at: minute)
    # 4 and 69 sit in buckets whose midpoints are 3.85 and 70.17.
    for _ <- 1..200, do: :telemetry.execute([:test, :same], %{value: 4}, %{})
    for v <- [4, 69], _ <- 1..100, do: :telemetry.execute([:test, :spread], %{value: v}, %{})
    Lookback.Flusher.tick(Lookback, at: minute + 60)

    {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?range=1h")
    assert_push_event view, "lookback:data", %{id: "test-same-value", series: [same]}
    assert_push_event view, "lookback:data", %{id: "test-spread-value", series: [spread]}

    values = fn series, col -> Enum.reject(series.cols[col], &is_nil/1) end
    for col <- [:p50, :p90, :p99], do: assert(values.(same, col) == [4.0])
    assert values.(spread, :p50) == [4.0]
    assert values.(spread, :p99) == [69.0]
  end

  test "the newest closed minute is drawn at 30 days, where the window exceeds the tier's rows" do
    import Telemetry.Metrics
    stop_supervised!(TestApp.Telemetry)
    metric = counter("test.op.count")

    start_supervised!(
      {TestApp.Telemetry,
       otp_app: :lookback, ticker: false, host_metrics: false, metrics: [metric]}
    )

    minute = div(System.os_time(:second), 60) * 60 - 120
    Lookback.Flusher.tick(Lookback, at: minute)
    :telemetry.execute([:test, :op], %{count: 1}, %{})
    Lookback.Flusher.tick(Lookback, at: minute + 60)

    {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?range=30d")
    assert_push_event view, "lookback:data", %{id: "test-op-count", empty: nil}
  end

  test "a metric with nothing recorded says so" do
    {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?nav=vm&range=1h")
    assert_push_event view, "lookback:data", %{id: "vm-memory-total", empty: %{since: nil}}
  end

  test "compare overlays last week's window on the same grid" do
    now = System.os_time(:second)

    metric =
      Enum.find(
        Lookback.Metrics.default(),
        &(&1.name == [:phoenix, :router_dispatch, :stop, :duration])
      )

    History.write(Lookback, metric, %{}, 600, (now - 20 * @day)..now, fn t ->
      p50 = if t < now - 3 * @day, do: 10.0, else: 20.0
      %{count: 600, sum: 0.0, min: 1.0, max: 50.0, p50: p50, p90: 30.0, p99: 40.0, p999: 45.0}
    end)

    {:ok, view, _html} =
      live(build_conn(), "/dashboard/lookback?nav=phoenix&range=24h&compare=week")

    assert_push_event view, "lookback:data", %{id: @chart, tier: 600} = p
    %{compare: compare} = p = p50(view, p)

    %{cols: %{p50: current}} = Enum.find(p.series, &(&1.label == "all"))
    %{cols: %{p50: last_week}} = Enum.find(compare.series, &(&1.label == "all"))
    assert current |> Enum.reject(&is_nil/1) |> Enum.uniq() == [20.0]
    assert last_week |> Enum.reject(&is_nil/1) |> Enum.uniq() == [10.0]
    assert length(last_week) == length(current)
  end

  test "a tagged chart shows the top 10 series and the table's checkboxes replace them" do
    now = System.os_time(:second)

    metric =
      Enum.find(
        Lookback.Metrics.default(),
        &(&1.name == [:phoenix, :router_dispatch, :stop, :duration])
      )

    for n <- 1..12 do
      History.write(Lookback, metric, %{route: "/r#{n}"}, 600, (now - 7 * @day)..now, fn _ ->
        %{
          count: 600,
          sum: n * 600.0,
          min: 1.0,
          max: 99.0,
          p50: 1.0,
          p90: 5.0,
          p99: n * 1.0,
          p999: 99.0
        }
      end)
    end

    {:ok, view, html} = live(build_conn(), "/dashboard/lookback?nav=phoenix&range=7d")
    # Titled as LiveDashboard's Metrics page titles it, with the tags in brackets.
    assert html =~ "phoenix.router_dispatch.stop.duration (route)"
    assert_push_event view, "lookback:data", %{id: @chart} = top
    assert length(top.series) == 10
    assert ["all", "/r12", "/r11" | _] = Enum.map(top.series, & &1.label)

    assert "/r1" in top.ranked and length(top.ranked) > 10
    render_hook(view, "lookback:series", %{"chart" => @chart, "labels" => ["/r1", "/r2"]})

    assert_push_event view, "lookback:data", %{id: @chart} = picked
    assert Enum.map(picked.series, & &1.label) |> Enum.sort() == ["/r1", "/r2"]

    # Each series picks its own measure; the others keep p99.
    render_hook(view, "lookback:measure", %{
      "chart" => @chart,
      "label" => "/r1",
      "measure" => "p50"
    })

    assert_push_event view, "lookback:data", %{id: @chart} = mixed
    assert %{"/r1" => :p50, "/r2" => :p99} == Map.new(mixed.series, &{&1.label, &1.measure})
    assert %{"p50" => [1.0, 1.0]} = Enum.find(mixed.series, &(&1.label == "/r2")).stats
    # 600 samples per 10-minute row; a 7-day window starts on a bucket boundary.
    assert %{count: count} = Enum.find(mixed.series, &(&1.label == "/r2"))
    assert rem(count, 600) == 0 and count >= 7 * 144 * 600

    # One ticked series still shows one measure per row and offers the rest;
    # the pick redraws only its own chart.
    %{proxy: {ref, _, _}} = view
    flush = fn f -> receive do: ({^ref, {:push_event, _, _}} -> f.(f)), after: (0 -> :ok) end
    flush.(flush)
    render_hook(view, "lookback:series", %{"chart" => @chart, "labels" => ["/r1"]})
    assert_push_event view, "lookback:data", %{id: @chart} = one
    refute_received {^ref, {:push_event, "lookback:data", _}}
    assert [%{label: "/r1", measure: :p50}] = one.series
    assert one.measures && length(one.ranked) > 10

    # No labels goes back to the top ranked.
    render_hook(view, "lookback:series", %{"chart" => @chart, "labels" => nil})
    assert_push_event view, "lookback:data", %{id: @chart} = reset
    assert Enum.map(reset.series, & &1.label) == Enum.map(top.series, & &1.label)
  end

  test "series rank by total time, or with compare by change, with every vs figure shown" do
    now = System.os_time(:second)
    metric = hd(Lookback.Metrics.default())

    row = fn count, p99 ->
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

    # A busy route at 40 ms carries more time than a quiet one at 2 s.
    History.write(
      Lookback,
      metric,
      %{route: "/slow"},
      600,
      (now - 14 * @day)..now,
      row.(5, 2_000.0)
    )

    History.write(
      Lookback,
      metric,
      %{route: "/busy"},
      600,
      (now - 14 * @day)..(now - 7 * @day),
      row.(5_000, 40.0)
    )

    # The busy route's p99 tripled this week.
    History.write(
      Lookback,
      metric,
      %{route: "/busy"},
      600,
      (now - 7 * @day)..now,
      row.(5_000, 120.0)
    )

    # A route that is new this week has nothing to compare.
    History.write(Lookback, metric, %{route: "/new"}, 600, (now - 7 * @day)..now, row.(500, 50.0))

    {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?nav=phoenix&range=7d")
    assert_push_event view, "lookback:data", %{id: @chart, rank: "by total time"} = plain
    assert ["all", "/busy", "/new", "/slow" | _] = Enum.map(plain.series, & &1.label)

    {:ok, view, _html} =
      live(build_conn(), "/dashboard/lookback?nav=phoenix&range=7d&compare=week")

    assert_push_event view, "lookback:data", %{id: @chart, rank: "by change in p99 vs week"} = cmp
    # /new has no values a week ago, and /slow's p99 is hidden (5 samples per
    # row), so both follow the changed series, by total time.
    assert ["all", "/busy", "/new", "/slow" | _] = Enum.map(cmp.series, & &1.label)
  end

  test "a toggle at 30d keeps the 10-minute rows" do
    now = System.os_time(:second)

    metric =
      Enum.find(
        Lookback.Metrics.default(),
        &(&1.name == [:phoenix, :router_dispatch, :stop, :duration])
      )

    row = fn _ ->
      %{
        count: 600,
        sum: 6_000.0,
        min: 1.0,
        max: 90.0,
        p50: 10.0,
        p90: 15.0,
        p99: 40.0,
        p999: 80.0
      }
    end

    History.write(Lookback, metric, %{}, @hour, (now - 40 * @day)..now, row)
    History.write(Lookback, metric, %{}, 600, (now - 30 * @day)..now, row)
    {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?nav=phoenix&range=30d")
    assert_push_event view, "lookback:data", %{id: @chart, tier: 600}

    # The 10-minute tier spans exactly 30 days, so a window drawn a second ago
    # no longer fits it.
    Process.sleep(1_100)
    view |> element("button", "marks") |> render_click()
    assert_push_event view, "lookback:data", %{id: @chart, tier: 600}
  end

  test "marker kinds toggle off and on" do
    Lookback.mark("load test")
    :sys.get_state(Lookback.Flusher.name(Lookback))
    get(build_conn(), "/dashboard/lookback")
    # The request's series register through the Flusher; the chart exists once they have.
    :sys.get_state(Lookback.Flusher.name(Lookback))
    {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?nav=phoenix&range=1h")
    assert_push_event view, "lookback:data", %{id: @chart, markers: [_ | _] = markers}
    assert Enum.any?(markers, &(&1.kind == :mark))

    view |> element("button", "marks") |> render_click()
    path = assert_patch(view)
    assert path =~ "hide=mark"
    assert_push_event view, "lookback:data", %{id: @chart, markers: markers}
    refute Enum.any?(markers, &(&1.kind == :mark))

    # A reload, or another tab, keeps the kind off.
    {:ok, reloaded, _html} = live(build_conn(), path)
    assert_push_event reloaded, "lookback:data", %{id: @chart, markers: markers}
    refute Enum.any?(markers, &(&1.kind == :mark))
    assert render(reloaded) =~ ~r/href="[^"]*hide=mark/
  end

  # The browser keeps the zooms a double-click steps back through (browser
  # test); with none left, the server goes from a custom window to the range.
  test "back from a custom window goes to the default range; a marker click turns compare off" do
    record_request()
    now = System.os_time(:second)

    {:ok, view, _html} =
      live(
        build_conn(),
        "/dashboard/lookback?nav=phoenix&from=#{now - 7_200}&to=#{now}&compare=week"
      )

    assert_push_event view, "lookback:data", %{id: @chart}
    render_hook(view, "lookback:back", %{})
    assert assert_patch(view) =~ "range=24h"
    assert_push_event view, "lookback:data", %{id: @chart, start: start}
    assert abs(start - (now - 86_400)) <= 1_200

    render_hook(view, "lookback:zoom", %{"from" => now - 3_600, "to" => now, "centre" => true})
    assert assert_patch(view) =~ "compare=none"
    assert_push_event view, "lookback:data", %{id: @chart} = centred
    refute Map.has_key?(centred, :compare)
  end

  test "series and measure picks kept by the browser come back on mount" do
    record_request()
    {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?nav=phoenix&range=1h")
    assert_push_event view, "lookback:data", %{id: @chart}

    render_hook(view, "lookback:restore", %{
      "chart" => @chart,
      "labels" => ["all"],
      "measures" => %{"*" => "p50"}
    })

    assert_push_event view, "lookback:data", %{id: @chart} = restored
    assert Enum.all?(restored.series, &(&1.label == "all"))
  end

  # The Flusher makes a route's series after its first request, which can take
  # longer than opening the page while Lookback is still starting.
  defp record_request do
    get(build_conn(), "/dashboard/lookback")
    :sys.get_state(Lookback.Flusher)
  end

  # Switches a chart with several series to p50 and returns the redrawn payload;
  # a chart with one series already carries every column.
  test "a release marker is named by :release, with the full value on hover", %{tmp_dir: dir} do
    stop_supervised!(TestApp.Telemetry)
    opts = [otp_app: :lookback, path: dir, ticker: false, store: :file]
    start_supervised!({TestApp.Telemetry, [release: "1111111aaaa"] ++ opts})
    stop_supervised!(TestApp.Telemetry)
    start_supervised!({TestApp.Telemetry, [release: "2222222bbbb"] ++ opts})

    now = System.os_time(:second)
    metric = hd(Lookback.Metrics.default())

    row = fn _t ->
      %{count: 10, sum: 100.0, min: 1.0, max: 20.0, p50: 9.0, p90: 15.0, p99: 19.0, p999: 20.0}
    end

    History.write(Lookback, metric, %{}, 60, (now - 1_800)..(now - 120), row)

    {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?nav=phoenix&range=1h")
    assert_push_event view, "lookback:data", %{id: @chart, markers: markers}

    label = "release #{Application.spec(:lookback, :vsn)} 2222222"

    assert [%{label: ^label, detail: "2222222bbbb"}] =
             Enum.filter(markers, &(&1.kind == :deploy))
  end

  defp p50(view, %{series: [_, _ | _]}) do
    render_hook(view, "lookback:measure", %{"chart" => @chart, "measure" => "p50"})

    assert_push_event view,
                      "lookback:data",
                      %{id: @chart, series: [%{measure: :p50} | _]} = payload

    payload
  end

  defp p50(_view, payload), do: payload

  test "the page keeps no garbage from building its charts" do
    now = System.os_time(:second)
    row = fn t -> %{last: 1.0e6 + rem(t, 97), min: 1.0, max: 2.0e6} end

    for m <- Lookback.Metrics.vm(),
        do: History.write(Lookback, m, %{}, 60, (now - 6 * @hour)..now, row)

    {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?nav=vm&range=6h")

    for _ <- 1..5 do
      send(view.pid, :load)
      for _ <- Lookback.Metrics.vm(), do: assert_push_event(view, "lookback:data", _)
    end

    render(view)
    # Without the collection the heap was 1.7 MB here; the live data is 50 KB.
    {:total_heap_size, words} = Process.info(view.pid, :total_heap_size)
    assert words * :erlang.system_info(:wordsize) < 200_000
  end

  test "compare year is unavailable for windows past 36 days" do
    {:ok, view, html} =
      live(build_conn(), "/dashboard/lookback?nav=phoenix&range=13mo&compare=year")

    assert html =~ ~s(title="needs a window of 36 days or less")
    refute render(view) =~ ~s(btn btn-primary btn-sm">year)
    {:ok, _view, html} = live(build_conn(), "/dashboard/lookback?nav=phoenix&range=30d")
    refute html =~ "needs a window of 36 days"
  end
end
