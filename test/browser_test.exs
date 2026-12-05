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
    assert ["Time", "all p99" | _] = lines
    assert result["before"]["points"] in 450..500
    assert result["after"]["step"] < result["before"]["step"]

    compared = chart("range=30d&compare=previous")
    assert compared["errors"] == []
    assert "all p99 (previous)" in compared["before"]["series"]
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
    assert Enum.sort(result["legend"]) == Enum.sort(["Time" | Enum.map(tags, &(&1 <> " mean"))])
  end

  defp chart(query) do
    script = Path.expand("browser/chart.js", __DIR__)
    url = "http://localhost:4123/dashboard/lookback?nav=phoenix&" <> query
    {out, 0} = System.cmd("node", [script, url], env: [{"SHOT", System.get_env("SHOT", "")}])
    Jason.decode!(out)
  end
end
