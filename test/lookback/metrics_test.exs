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

  test "metrics/0 is the list the running Lookback records, in kinds LiveDashboard draws" do
    import Telemetry.Metrics

    metrics = [
      counter("a.b.count", tags: [:k]),
      distribution("a.b.duration"),
      last_value("a.b.size")
    ]

    start_supervised!(
      {Lookback,
       otp_app: :lookback,
       host_metrics: false,
       ticker: false,
       path: "tmp/metrics_test",
       metrics: metrics}
    )

    on_exit(fn -> File.rm_rf!("tmp/metrics_test") end)
    assert [count, duration, size] = Lookback.Metrics.metrics()
    assert %Telemetry.Metrics.Sum{name: [:a, :b, :count], tags: [:k]} = count
    # LiveDashboard drops an event whose measurement is missing: each counts 1.
    assert count.measurement.(%{duration: 5}) == 1
    assert %Telemetry.Metrics.Summary{name: [:a, :b, :duration]} = duration
    assert size == List.last(metrics)
  end

  @tag :tmp_dir
  test "a queue time of a few microseconds, as SQLite checks out, is not clamped", %{
    tmp_dir: dir
  } do
    start_supervised!(
      {Lookback,
       otp_app: :lookback,
       host_metrics: false,
       ticker: false,
       path: dir,
       metrics: Lookback.Metrics.repo(Repo)}
    )

    us = &System.convert_time_unit(&1, :microsecond, :native)

    :telemetry.execute(
      [:shop, :repo, :query],
      %{queue_time: us.(2), query_time: us.(100), total_time: us.(102)},
      %{source: "posts"}
    )

    Lookback.Flusher.tick(Lookback, at: 1_700_000_040)
    assert Lookback.warnings() == []
  end
end
