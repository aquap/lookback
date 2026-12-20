defmodule Lookback.RecordingTest do
  use ExUnit.Case

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Lookback.Flusher

  @endpoint TestApp.Endpoint
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!({TestApp.Telemetry, otp_app: :lookback, path: dir, ticker: false})
    :ok
  end

  defp request(ms, status) do
    duration = System.convert_time_unit(ms, :millisecond, :native)
    conn = %Plug.Conn{status: status}

    :telemetry.execute([:phoenix, :router_dispatch, :stop], %{duration: duration}, %{
      route: "/users/:id",
      conn: conn
    })

    :telemetry.execute([:phoenix, :endpoint, :stop], %{duration: duration}, %{conn: conn})
  end

  test "requests recorded through telemetry appear on the page once their minute closes" do
    t0 = div(System.os_time(:second), 60) * 60 - 30 * 60
    Flusher.tick(Lookback, at: t0)

    for i <- 1..10 do
      for ms <- [10, 20, 30, 40], do: request(ms, 200)
      request(500, 500)
      Flusher.tick(Lookback, at: t0 + i * 60)
    end

    {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?nav=phoenix&range=1h")

    assert_push_event view,
                      "lookback:data",
                      %{id: "phoenix-router_dispatch-stop-duration", tier: 60} = latency

    # The page's own request registers /dashboard/:page as well.
    assert ["all" | _] = labels = Enum.map(latency.series, & &1.label)
    assert "/users/:id" in labels

    # Ten requests a minute are too few for a p99, so the route opens on its mean.
    assert %{cols: %{mean: _}, measure: :mean, sparse: false} =
             Enum.find(latency.series, &(&1.label == "/users/:id"))

    assert_push_event view, "lookback:data", %{id: "phoenix-endpoint-stop-count"} = count
    rates = Map.new(count.series, fn s -> {s.label, Enum.reject(s.cols.rate, &is_nil/1)} end)
    # Four and one a minute read per minute, not as 0.0667 and 0.0167 a second.
    # The minute closed by the first tick was recorded before any request: zero,
    # not a gap.
    assert count.unit == "per minute"
    assert rates["2xx"] == [0.0 | List.duplicate(4.0, 10)]
    assert rates["5xx"] == [0.0 | List.duplicate(1.0, 10)]

    render_hook(view, "lookback:measure", %{
      "chart" => "phoenix-router_dispatch-stop-duration",
      "measure" => "p50"
    })

    assert_push_event view,
                      "lookback:data",
                      %{
                        id: "phoenix-router_dispatch-stop-duration",
                        series: [%{measure: :p50} | _]
                      } = latency

    p50 =
      Enum.find(latency.series, &(&1.label == "/users/:id")).cols.p50 |> Enum.reject(&is_nil/1)

    assert length(p50) == 10
    assert Enum.all?(p50, &(abs(&1 - 30) / 30 <= 0.05))
  end

  test "LiveDashboard's Metrics page opens with the last hour" do
    t0 = div(System.os_time(:second), 60) * 60 - 10 * 60
    Flusher.tick(Lookback, at: t0)

    for i <- 1..3 do
      for ms <- [10, 20, 30], do: request(ms, 200)
      Flusher.tick(Lookback, at: t0 + i * 60)
    end

    # The page gets the latency distribution as a summary and the status
    # counter as a sum, the kinds it draws over time.
    [latency, count | _] = Lookback.Metrics.metrics()
    assert %Telemetry.Metrics.Summary{} = latency
    assert %Telemetry.Metrics.Sum{} = count

    history = Lookback.metrics_history(latency)
    assert [%{label: "/users/:id", time: time, measurement: mean} | _] = history
    assert time == t0 * 1_000_000
    assert mean == 20.0

    # A sum adds the values, so one point per minute carries that minute's count.
    assert Enum.map(Lookback.metrics_history(count), & &1.measurement) == [3, 3, 3]

    # The page would count each point of a counter as one event and put each
    # point of a distribution in its histogram, so those kinds get none.
    [latency_dist, counter | _] = Lookback.Metrics.default()
    assert Lookback.metrics_history(latency_dist) == []
    assert Lookback.metrics_history(counter) == []

    {:ok, view, _html} = live(build_conn(), "/dashboard/metrics?nav=phoenix")
    html = render(view)
    # LiveDashboard renders each seeded point as a span carrying its label.
    assert html =~ ~s(data-x="/users/:id")
    assert html =~ ~s(data-metric="summary")
    refute html =~ ~s(data-metric="distribution")
    refute html =~ ~s(data-metric="counter")
  end

  test "the Lookback page orders and labels its tabs as LiveDashboard's Metrics page does", %{
    tmp_dir: dir
  } do
    stop_supervised!(TestApp.Telemetry)

    metrics =
      Lookback.Metrics.vm() ++
        Lookback.Metrics.phoenix() ++ [Telemetry.Metrics.summary("app.op.duration")]

    start_supervised!(
      {TestApp.Telemetry, otp_app: :lookback, path: dir, ticker: false, metrics: metrics}
    )

    {:ok, view, _html} = live(build_conn(), "/dashboard/lookback")
    html = render(view)

    tabs =
      Regex.scan(~r/class="nav-link[^"]*">\s*([^<]+?)\s*</, html, capture: :all_but_first)

    assert tabs == [["App"], ["Phoenix"], ["VM"]]
    # The page opens on the first tab, and each chart's name sits inside its card.
    assert html =~ ~r/banner-card-title">\s*app.op.duration/
  end

  test "raised errors count by the status the client received" do
    t0 = div(System.os_time(:second), 60) * 60 - 10 * 60
    Flusher.tick(Lookback, at: t0)
    Enum.each(~w(ok ok raise missing missing sent throw), &fail/1)
    Flusher.tick(Lookback, at: t0 + 60)

    [_, count, exceptions | _] = Lookback.Metrics.metrics()
    counts = Map.new(Lookback.metrics_history(count), &{&1.label, &1.measurement})
    # The throw gives the client a 500 but emits no endpoint.stop.
    assert %{"2xx" => 2, "4xx" => 2, "5xx" => 2} = counts

    by_tags = Lookback.metrics_history(exceptions) |> Enum.group_by(& &1.label, & &1.measurement)
    assert by_tags["/fail/:kind 5xx"] |> Enum.sum() == 2
    assert by_tags["/fail/:kind 4xx"] |> Enum.sum() == 2

    {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?nav=phoenix&range=1h")

    # Counted in the window: 2xx 2, 4xx 2, 5xx 2 (the raise and the sent 500).
    # "all" sums them.
    assert_push_event view, "lookback:data", %{id: "phoenix-endpoint-stop-count"} = status
    assert status.total == 6
    shares = Map.new(status.series, &{&1.label, {&1.count, &1.share}})
    assert %{"all" => {6, nil}, "2xx" => {2, s2}, "5xx" => {2, s5}} = shares
    assert_in_delta s2, 2 / 6, 1.0e-9
    assert_in_delta s5, 2 / 6, 1.0e-9

    # The route's requests: 3 completed (latency count) plus 4 exceptions.
    assert_push_event view,
                      "lookback:data",
                      %{id: "phoenix-router_dispatch-exception-count"} = exc

    # The route's 5xx share: 2 raised 5xx plus 1 sent 500, over 7 requests,
    # on the 5xx row only; the sent 5xx chart shows the same share.
    assert exc.share_label == "5xx share"
    shares = Map.new(exc.series, &{&1.label, &1.share})
    assert %{"/fail/:kind 5xx" => s, "/fail/:kind 4xx" => nil} = shares
    assert_in_delta s, 3 / 7, 1.0e-9

    assert_push_event view,
                      "lookback:data",
                      %{id: "phoenix-router_dispatch-sent_5xx-count"} = sent

    assert [%{label: "/fail/:kind", count: 1, share: ^s}] = sent.series
  end

  test "queries and database time per request, including queries in tasks, by route", %{
    tmp_dir: dir
  } do
    stop_supervised!(TestApp.Telemetry)

    metrics =
      Lookback.Metrics.phoenix() ++
        Lookback.Metrics.requests([TestApp.Repo]) ++ Lookback.Metrics.repo(TestApp.Repo)

    start_supervised!(
      {TestApp.Telemetry, otp_app: :lookback, path: dir, ticker: false, metrics: metrics}
    )

    t0 = div(System.os_time(:second), 60) * 60 - 10 * 60
    Flusher.tick(Lookback, at: t0)
    for _ <- 1..3, do: fail("queries")
    Flusher.tick(Lookback, at: t0 + 60)

    names = [[:phoenix, :request, :queries], [:phoenix, :request, :db_time]]
    [queries, db_time] = Enum.filter(Lookback.Metrics.metrics(), &(&1.name in names))
    assert [%{label: "/fail/:kind", measurement: 5.0}] = Lookback.metrics_history(queries)
    assert [%{measurement: ms}] = Lookback.metrics_history(db_time)
    assert_in_delta ms, 10, 10 * 0.05

    # Each distribution also records the untagged "all" series.
    for name <- ~w(phoenix.request.queries phoenix.request.db_time) do
      {:ok, result} = Lookback.query(name, from: t0, to: t0 + 120)
      counts = Map.new(result.series, &{&1.label, &1.count})
      assert counts == %{"all" => 3, "/fail/:kind" => 3}, name
    end

    # Query times keep percentiles per table.
    {:ok, result} = Lookback.query("test_app.repo.query.query_time", from: t0, to: t0 + 120)
    posts = Enum.find(result.series, &(&1.label == "posts"))
    assert %{p50: %{mean: p50}, p90: _, p99: _} = posts.measures
    assert is_float(p50)

    # As LiveDashboard's Metrics page gets it from `metrics: Lookback.Metrics`.
    query_time =
      Enum.find(
        Lookback.Metrics.metrics(),
        &(&1.name == [:test_app, :repo, :query, :query_time])
      )

    sources = Lookback.metrics_history(query_time) |> Enum.map(& &1.label) |> Enum.sort()
    assert sources == ~w(authors comments posts raw tags)

    # The host's own untagged summary (as phx.new generates it) reads the
    # per-source series combined into one.
    host =
      Telemetry.Metrics.summary("test_app.repo.query.query_time", unit: {:native, :millisecond})

    assert [%{measurement: _}] = Lookback.metrics_history(host)
  end

  test "metrics_history answers the host's vm summaries from Lookback's last values", %{
    tmp_dir: dir
  } do
    stop_supervised!(TestApp.Telemetry)

    start_supervised!(
      {TestApp.Telemetry,
       otp_app: :lookback, path: dir, ticker: false, metrics: Lookback.Metrics.vm()}
    )

    t0 = div(System.os_time(:second), 60) * 60 - 10 * 60
    Flusher.tick(Lookback, at: t0)
    :telemetry.execute([:vm, :memory], %{total: 4_096_000})
    Flusher.tick(Lookback, at: t0 + 60)

    host = Telemetry.Metrics.summary("vm.memory.total", unit: {:byte, :kilobyte})
    assert [%{measurement: 4096.0}] = Lookback.metrics_history(host)
  end

  defp fail(kind) do
    try do
      get(build_conn(), "/fail/#{kind}")
    catch
      _, _ -> :raised
    end
  end

  test "metrics_history returns [] when Lookback is not running" do
    stop_supervised!(TestApp.Telemetry)
    assert Lookback.metrics_history(hd(Lookback.Metrics.default())) == []
  end
end
