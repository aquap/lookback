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

  defp chart(query) do
    script = Path.expand("browser/chart.js", __DIR__)
    url = "http://localhost:4123/dashboard/lookback?nav=phoenix&" <> query
    {out, 0} = System.cmd("node", [script, url], env: [{"SHOT", System.get_env("SHOT", "")}])
    Jason.decode!(out)
  end
end
