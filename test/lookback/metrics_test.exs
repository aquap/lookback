defmodule Lookback.MetricsTest do
  use ExUnit.Case

  defmodule Repo do
    def config, do: [telemetry_prefix: [:shop, :repo]]
  end

  setup do
    Application.put_env(:lookback, :ecto_repos, [Repo])
    on_exit(fn -> Application.delete_env(:lookback, :ecto_repos) end)
  end

  defp names(metrics), do: Enum.map(metrics, &Enum.join(&1.name, "."))

  test "the default includes the app's repos" do
    assert "shop.repo.query.total_time" in names(Lookback.Metrics.default(:lookback))
    refute "shop.repo.query.total_time" in names(Lookback.Metrics.default(:other_app))
  end

  test "metrics/0 is the list the running Lookback records" do
    metrics = [Telemetry.Metrics.counter("a.b.count")]

    start_supervised!(
      {Lookback,
       otp_app: :lookback,
       host_metrics: false,
       ticker: false,
       path: "tmp/metrics_test",
       metrics: metrics}
    )

    on_exit(fn -> File.rm_rf!("tmp/metrics_test") end)
    assert Lookback.Metrics.metrics() == metrics
  end
end
