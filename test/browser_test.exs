defmodule Lookback.BrowserTest do
  # Drives the chart hook in headless Chromium, the part LiveViewTest cannot see.
  use ExUnit.Case

  alias Lookback.Test.History

  @moduletag :browser
  @moduletag :tmp_dir
  @hour 3_600
  @day 86_400

  setup %{tmp_dir: dir} do
    start_supervised!({TestApp.Telemetry, otp_app: :lookback, path: dir, ticker: false})
    start_supervised!({Bandit, plug: TestApp.Endpoint, port: 4_123, ip: :loopback})
    :ok
  end

  test "the chart draws an envelope and a drag zoom loads finer rows" do
    now = System.os_time(:second)

    metric =
      Enum.find(
        Lookback.Metrics.default(),
        &(&1.name == [:phoenix, :router_dispatch, :stop, :duration])
      )

    row = fn t ->
      %{
        count: 100,
        sum: 2_000.0,
        min: 1.0,
        max: 90.0,
        p50: 20.0,
        p90: 30.0,
        p99: 40 + 20 * :math.sin(t / @day * 6.28),
        p999: 80.0
      }
    end

    History.write(Lookback, metric, %{}, @hour, (now - 400 * @day)..now, row)
    History.write(Lookback, metric, %{}, 600, (now - 30 * @day)..now, row)

    result = chart("range=13mo")

    assert result["errors"] == []
    lines = Enum.reject(result["before"]["series"], &String.ends_with?(&1, "(low)"))
    assert ["Time", "all" | _] = lines
    # One point per local day.
    assert result["before"]["points"] in 396..398
    assert result["after"]["step"] < result["before"]["step"]

    compared = chart("range=30d&compare=previous")
    assert compared["errors"] == []
    assert "all (previous)" in compared["before"]["series"]
  end

  test "markup in tag values and mark labels is drawn as text, under a nonce-only CSP" do
    import Telemetry.Metrics
    stop_supervised!(TestApp.Telemetry)
    metric = summary("test.op.duration", tags: [:t])

    start_supervised!(
      {TestApp.Telemetry,
       otp_app: :lookback, ticker: false, host_metrics: false, metrics: [metric]}
    )

    now = System.os_time(:second)
    row = fn _t -> %{count: 10, sum: 50.0, min: 1.0, max: 9.0} end

    tags = [
      ~s|<img src=x onerror="window.injected='tag'">|,
      ~s|"><script>window.injected='s'</script>|
    ]

    for t <- tags, do: History.write(Lookback, metric, %{t: t}, 60, (now - 3_000)..now, row)
    Lookback.mark(~s|<img src=x onerror="window.injected='mark'">|)
    :sys.get_state(Lookback.Flusher.name(Lookback))

    script = Path.expand("browser/inject.js", __DIR__)
    {out, 0} = System.cmd("node", [script, "http://localhost:4123/dashboard/lookback?range=1h"])
    result = Jason.decode!(out)

    assert result["policy"] =~ "script-src 'nonce-"
    assert result["violations"] == []
    assert result["errors"] == []
    assert result["injected"] == nil
    assert result["elements"] == 0
    for t <- tags, do: assert(result["text"] =~ t)
  end

  test "table rows highlight and isolate lines, markers explain and centre, double-click steps back",
       %{tmp_dir: dir} do
    now = System.os_time(:second)
    deploy = now - 3 * @day
    stop_supervised!(TestApp.Telemetry)
    File.mkdir_p!(Path.join(dir, "lookback"))
    {:ok, [], 0} = Lookback.Events.open(Path.join(dir, "lookback"))
    Lookback.Events.append(Path.join(dir, "lookback"), [{deploy, :deploy, %{vsn: "1.2.0"}}])

    start_supervised!(
      {TestApp.Telemetry, otp_app: :lookback, path: dir, ticker: false, store: :file}
    )

    metric =
      Enum.find(
        Lookback.Metrics.default(),
        &(&1.name == [:phoenix, :router_dispatch, :stop, :duration])
      )

    for {route, p} <- [{"/a", 40.0}, {"/b", 20.0}] do
      History.write(Lookback, metric, %{route: route}, 600, (now - 8 * @day)..now, fn _ ->
        %{count: 600, sum: 6_000.0, min: 1.0, max: 90.0, p50: 10.0, p90: 15.0, p99: p, p999: 80.0}
      end)
    end

    url = "http://localhost:4123/dashboard/lookback?nav=phoenix&range=7d"
    script = Path.expand("browser/interact.js", __DIR__)
    {out, 0} = System.cmd("node", [script, url, to_string(deploy)])
    result = Jason.decode!(out)

    assert result["errors"] == []
    faded = fn s -> String.length(s["stroke"]) == 9 and String.ends_with?(s["stroke"], "33") end
    assert [b] = Enum.filter(result["hovered"], &(&1["label"] == "/b"))
    refute faded.(b)
    assert Enum.any?(result["hovered"], &(&1["label"] == "/a" and faded.(&1)))

    assert Enum.all?(result["isolated"], &(&1["show"] == String.starts_with?(&1["label"], "/b")))
    assert Enum.find(result["restored"], &(&1["label"] == "/a"))["show"]

    assert result["measure"]["groups"] == ["min", "p50", "p90", "p99", "p99.9", "mean", "max"]
    assert result["measure"]["mixed"]

    assert %{"radios" => radios, "header" => 2} = result["column"]
    assert Enum.all?(radios, &(&1 in [2, -1]))
    assert Enum.all?(result["quick"], &(&1 == [1, 1]))
    assert result["quickFinal"] == [1, 1]
    assert result["partial"] == %{"checked" => false, "indeterminate" => true}
    assert length(result["all"]) == length(radios)

    assert result["tip"] =~ "release 1.2.0"
    [from, to] = result["centred"]
    assert abs((from + to) / 2 - deploy) < 0.1 * (to - from)
    assert result["back"] == result["before"]
  end

  test "markers of one kind at one moment draw one label, and labels stay inside the plot",
       %{tmp_dir: dir} do
    now = System.os_time(:second)
    run = now - 3 * @day
    stop_supervised!(TestApp.Telemetry)
    log = Path.join(dir, "lookback")
    File.mkdir_p!(log)
    {:ok, [], 0} = Lookback.Events.open(log)

    # A release whose migrate run inserts 30 versions within seconds; 40 long-labelled
    # marks an hour apart (about 6 px at 7d) need far more label rows than the plot has.
    migrations = for i <- 1..30, do: {run + i, :migration, %{repo: "Repo", version: "#{i}"}}

    marks =
      for i <- 1..40,
          do: {now - 2 * @day + i * @hour, :mark, %{label: "mark #{i} of the load test"}}

    release = {run, :deploy, %{vsn: "1.2.0"}}
    Lookback.Events.append(log, [release | migrations] ++ marks)

    start_supervised!(
      {TestApp.Telemetry, otp_app: :lookback, path: dir, ticker: false, store: :file}
    )

    metric =
      Enum.find(
        Lookback.Metrics.default(),
        &(&1.name == [:phoenix, :router_dispatch, :stop, :duration])
      )

    # A route beside "all", so the chart has several series whether or not the
    # page's own requests have registered theirs by the time it mounts.
    for tags <- [%{}, %{route: "/posts"}] do
      History.write(Lookback, metric, tags, 600, (now - 8 * @day)..now, fn _ ->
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
      end)
    end

    url = "http://localhost:4123/dashboard/lookback?nav=phoenix&range=7d"
    script = Path.expand("browser/markers.js", __DIR__)
    {out, 0} = System.cmd("node", [script, url, to_string(run)])
    result = Jason.decode!(out)

    assert result["errors"] == []
    texts = Enum.map(result["labels"], & &1["text"])
    assert "30 migrations" in texts
    refute Enum.any?(texts, &(&1 =~ ~r/^migration /))
    assert Enum.any?(texts, &(&1 =~ ~r/^mark /))
    assert length(Enum.uniq(texts)) < 30
    for l <- result["labels"], do: assert(l["y"] < result["plot"]["bottom"])
    assert result["tip"] =~ "30 migrations"
    assert result["tip"] =~ "migration 1 to migration 30"
    # The release at the same moment is listed too, on its own row.
    assert [_, _] = String.split(result["tip"], "\n")
    assert result["tip"] =~ "release 1.2.0"
    # The table's checkboxes line up with the plot's left edge.
    assert abs(result["align"]) < 1
    # While hovering, the line above the table names the time of the bold values,
    # and an empty one reads "–".
    assert Enum.any?(result["notes"], &(&1 =~ "bold values at"))
    refute "no samples" in result["bold"]
  end

  test "a line joins across minutes with no events and breaks where rows are missing" do
    import Telemetry.Metrics
    stop_supervised!(TestApp.Telemetry)
    metric = summary("test.op.duration")

    start_supervised!(
      {TestApp.Telemetry,
       otp_app: :lookback, ticker: false, host_metrics: false, metrics: [metric]}
    )

    t0 = div(System.os_time(:second), 60) * 60 - 30 * 60

    row = fn t ->
      if rem(div(t - t0, 60), 5) == 0,
        do: %{count: 2, sum: 8.0, min: 1.0, max: 7.0},
        else: %{count: 0, sum: 0}
    end

    # Ten minutes recorded, five missing (the app was down), ten recorded.
    History.write(Lookback, metric, %{}, 60, t0..(t0 + 9 * 60), row)
    History.write(Lookback, metric, %{}, 60, (t0 + 15 * 60)..(t0 + 24 * 60), row)

    script = Path.expand("browser/gaps.js", __DIR__)
    url = "http://localhost:4123/dashboard/lookback?nav=test&range=1h"

    {out, 0} =
      System.cmd("node", [script, url, "test-op-duration"],
        env: [{"SHOT", System.get_env("SHOT", "")}]
      )

    assert %{"lines" => lines, "errors" => []} = Jason.decode!(out)

    # Values every fifth minute. The coloured line breaks at every empty
    # minute; its grey twin joins across them, but not across the five
    # missing minutes or past the last value.
    assert lines["mean"] =~ ~r/^n*vnnnnvnnnnnnnnnvnnnnvn*$/
    assert lines["mean (no events)"] =~ ~r/^n*vuuuuvnnnnnnnnnvuuuuvn*$/

    # Hovering says which: no samples while recording, or not recording.
    joined = lines["mean (no events)"]
    quiet = :binary.match(joined, "u") |> elem(0)
    {down, _} = :binary.match(joined, "vnnnnnnnnnv")

    {out, 0} =
      System.cmd("node", [script, url, "test-op-duration"],
        env: [{"HOVER", "#{quiet},#{down + 7}"}]
      )

    assert %{"hovered" => [q, d]} = Jason.decode!(out)
    assert q["heading"] =~ "no samples"
    refute "no samples" in q["cells"]
    assert "–" in q["cells"]
    assert d["heading"] =~ "not recording"
  end

  test "a range change redraws the grey shading for the new window" do
    import Telemetry.Metrics
    stop_supervised!(TestApp.Telemetry)
    metric = summary("test.op.duration")

    start_supervised!(
      {TestApp.Telemetry,
       otp_app: :lookback, ticker: false, host_metrics: false, metrics: [metric]}
    )

    # Recorded from 50 to 20 minutes ago; not recording before or since.
    now = System.os_time(:second)
    row = fn t -> %{count: 10, sum: 50.0 + rem(t, 7), min: 1.0, max: 9.0} end
    History.write(Lookback, metric, %{}, 60, (now - 50 * 60)..(now - 20 * 60), row)

    script = Path.expand("browser/shading.js", __DIR__)
    url = "http://localhost:4123/dashboard/lookback?nav=test"
    {out, 0} = System.cmd("node", [script, url, "test-op-duration"])

    assert %{"hour" => hour, "clicked" => clicked, "fresh" => fresh, "spill" => spill} =
             Jason.decode!(out)

    # The clear span is half the 1h chart and a twelfth of the 6h one.
    assert hour =~ ~r/^g+[.g]+g+$/
    assert fresh =~ ~r/^g{150,}[.g]*\.{5,}[.g]*g+$/
    assert clicked == fresh
    # No shading beside the plot, though the first bucket starts before the window.
    assert spill == 0
  end

  test "a custom window keeps its button across tabs, follows the latest data from the right edge, and revisited tabs do not jump" do
    now = System.os_time(:second)
    metric = hd(Lookback.Metrics.default())

    row = fn t ->
      %{
        count: 10,
        sum: 100.0,
        min: 1.0,
        max: 20.0,
        p50: 9.0 + rem(t, 5),
        p90: 15.0,
        p99: 19.0,
        p999: 20.0
      }
    end

    History.write(Lookback, metric, %{}, 60, (now - 6 * @hour)..(now - 120), row)

    script = Path.expand("browser/window.js", __DIR__)
    url = "http://localhost:4123/dashboard/lookback?nav=phoenix&range=6h"
    {out, 0} = System.cmd("node", [script, url, "phoenix-router_dispatch-stop-duration", "vm"])
    result = Jason.decode!(out)

    assert result["errors"] == []
    # Marker buttons wrap under the first of them.
    assert result["rows"] > 1
    assert length(result["starts"]) == 1
    # A drag inside the last six hours, read without a date when it falls today
    # (two times), or with one in the browser's order ("19 Dec" or "Dec 19")
    # when it crosses midnight.
    date = "(\\d+ \\w+ |\\w+ \\d+ )?"
    assert result["dragged"] =~ ~r/^#{date}\d\d:\d\d – #{date}\d\d:\d\d$/
    assert result["otherTab"]["label"] == result["dragged"]
    assert result["otherTab"]["url"] =~ ~r/nav=vm.*from=\d+.*to=\d+/
    assert result["back"]["label"] == nil
    assert result["back"]["url"] =~ "range=6h"
    assert result["edge"]["label"] =~ ~r/^\d+ hours? ago – now$/
    assert result["edge"]["url"] =~ ~r/last=\d+/

    # Ends at or past the right edge follow now; an end past the left edge is
    # the window's start. No drag moves the chart on the page.
    drags = result["drags"]
    for d <- ~w(flick nearEdge short), do: assert(drags[d]["url"] =~ ~r/last=\d+/, d)
    assert drags["left"]["url"] =~ ~r/from=\d+.*to=\d+/
    assert Enum.all?(Map.values(drags), &(&1["moved"] == 0))
    # Cards keep their place while a tab seen before loads, and on a first
    # visit no visible card moves.
    assert result["moved"] <= 2
    assert result["firstVisitMoved"] == 0
    # A range click fades the chart until its data is drawn.
    assert result["fade"] == %{"loading" => "0.5", "drawn" => ""}
    # The zoom history survives a reload.
    assert [first_back, range] = result["history"]
    assert first_back == result["firstZoom"]
    assert range =~ "range=6h"
    # A click beside a checkbox ticks it, and the tick survives a reload.
    assert result["ticked"]["outside"]
    assert result["ticked"]["clicked"]
    assert result["ticked"]["reloaded"]
  end

  defp chart(query) do
    script = Path.expand("browser/chart.js", __DIR__)
    url = "http://localhost:4123/dashboard/lookback?nav=phoenix&" <> query
    {out, 0} = System.cmd("node", [script, url], env: [{"SHOT", System.get_env("SHOT", "")}])
    Jason.decode!(out)
  end

  test "a chart with nothing recorded draws when its first minute closes" do
    import Telemetry.Metrics
    stop_supervised!(TestApp.Telemetry)
    metric = summary("test.op.duration")

    start_supervised!(
      {TestApp.Telemetry,
       otp_app: :lookback, ticker: false, host_metrics: false, metrics: [metric]}
    )

    # Two minutes back: a row stamped with the current second falls outside a
    # window that ends now.
    minute = div(System.os_time(:second), 60) * 60 - 120
    Lookback.Flusher.tick(Lookback, at: minute)

    script = Path.expand("browser/first_point.js", __DIR__)
    url = "http://localhost:4123/dashboard/lookback?range=1h"

    port =
      Port.open({:spawn_executable, System.find_executable("node")}, [
        :binary,
        {:line, 65_536},
        args: [script, url, "test-op-duration"]
      ])

    assert_receive {^port, {:data, {:eol, "ready"}}}, 15_000

    :telemetry.execute([:test, :op], %{duration: 5})
    Lookback.Flusher.tick(Lookback, at: minute + 60)
    for pid <- live_views(), do: send(pid, :refresh)
    Port.command(port, "go\n")

    assert_receive {^port, {:data, {:eol, out}}}, 15_000
    result = Jason.decode!(out)
    assert result["errors"] == []
    assert result["drawn"], result["text"]
  end

  defp live_views do
    for pid <- Process.list(),
        {:dictionary, d} <- [Process.info(pid, :dictionary)],
        match?({Phoenix.LiveDashboard.PageLive, _, _}, d[:"$initial_call"]),
        do: pid
  end
end
