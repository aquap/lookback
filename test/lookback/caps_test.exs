defmodule Lookback.CapsTest do
  use ExUnit.Case

  import ExUnit.CaptureLog
  import Telemetry.Metrics

  alias Lookback.Flusher

  @moduletag :tmp_dir

  defp start(dir, metrics, opts \\ []) do
    start_supervised!(
      {Lookback,
       [
         otp_app: :lookback,
         store: :file,
         host_metrics: false,
         path: dir,
         ticker: false,
         metrics: metrics
       ] ++
         opts}
    )
  end

  defp sync, do: :sys.get_state(Flusher.name(Lookback))

  defp labels do
    Lookback.headers() |> Enum.map(& &1.tags) |> Enum.sort()
  end

  defp event(meta) do
    :telemetry.execute([:test, :op], %{duration: 1}, meta)
    sync()
  end

  test "a metric at its cap folds new tag values into other", %{tmp_dir: dir} do
    start(dir, [counter("test.op.count", tags: [:user])], max_series_per_metric: 3)
    log = capture_log(fn -> for u <- 1..6, _ <- 1..2, do: event(%{user: u}) end)

    assert labels() == [
             %{"user" => "1"},
             %{"user" => "2"},
             %{"user" => "3"},
             %{"user" => "other"}
           ]

    assert [%{code: :series_cap, details: %{metric: "test.op.count"}}] = Lookback.warnings()
    assert log =~ "series_cap"

    # Users 5 and 6 go straight to other without a call to the Flusher.
    series = :sys.get_state(Flusher.name(Lookback)).series
    assert map_size(Map.delete(series, {:recorded, {}})) == 4
  end

  test "the per-metric cap can be set on the metric", %{tmp_dir: dir} do
    metric =
      counter("test.op.count", tags: [:user], reporter_options: [lookback: [max_series: 1]])

    start(dir, [metric])
    capture_log(fn -> for u <- 1..3, do: event(%{user: u}) end)
    assert labels() == [%{"user" => "1"}, %{"user" => "other"}]
  end

  test "routes are a known domain, exempt from the per-metric cap", %{tmp_dir: dir} do
    start(dir, [counter("test.op.count", tags: [:route])], max_series_per_metric: 1)
    conn = %Plug.Conn{private: %{phoenix_router: TestApp.Router}}

    log =
      capture_log(fn ->
        for route <- ["/dashboard", "/dashboard/:page", "/nope", "/nope"],
            _ <- 1..2,
            do: event(%{route: route, conn: conn})
      end)

    assert labels() == [
             %{"route" => "/dashboard"},
             %{"route" => "/dashboard/:page"},
             %{"route" => "unmatched"}
           ]

    assert [%{code: :unknown_route}] = Lookback.warnings()
    assert log =~ "/nope"
  end

  test "the global cap counts every metric", %{tmp_dir: dir} do
    start(
      dir,
      [counter("test.op.count", tags: [:user]), summary("test.op.duration", tags: [:user])],
      max_series: 3
    )

    capture_log(fn -> for u <- 1..3, _ <- 1..2, do: event(%{user: u}) end)
    assert [%{code: :global_cap}] = Lookback.warnings()
    assert length(labels()) == 5
  end

  test "a changed definition starts a new series and keeps the old one", %{tmp_dir: dir} do
    start(dir, [summary("test.op.duration")])
    event(%{})
    stop_supervised!(Lookback)

    start(dir, [summary("test.op.duration", unit: {:native, :millisecond})])
    capture_log(fn -> event(%{}) end)

    assert [%{code: :definition_changed, details: %{metric: "test.op.duration"}}] =
             Lookback.warnings()

    assert Lookback.headers() |> Enum.map(& &1.unit) |> Enum.sort() == ["millisecond", "unit"]
  end

  test "an old definition's file is deleted once unwritten for longer than its longest tier",
       %{tmp_dir: dir} do
    start(dir, [summary("test.op.duration")])
    event(%{})
    [old] = Lookback.headers()
    path = Lookback.Store.File.path(Lookback.config().dir, old.id)
    stop_supervised!(Lookback)

    start(dir, [summary("test.op.duration", unit: {:native, :millisecond})])
    capture_log(fn -> event(%{}) end)
    now = System.os_time(:second)

    Lookback.Flusher.tick(Lookback, at: div(now, 60) * 60)
    assert File.exists?(path)

    File.touch!(path, now - 401 * 86_400)
    Lookback.Flusher.tick(Lookback, at: div(now, 86_400) * 86_400 + 86_400 + 60)
    refute File.exists?(path)
    assert [%{unit: "millisecond"}] = Lookback.headers()
  end

  test "the caps decision: global cap first, per-metric cap only outside known domains" do
    caps = &Lookback.Flusher.caps/4
    assert caps.(%{total: 300}, "h", %{route: "/"}, {300, 50}) == {:overflow, :global_cap}

    assert caps.(%{"h" => 50, total: 10}, "h", %{user: "1"}, {300, 50}) ==
             {:overflow, :series_cap}

    assert caps.(%{"h" => 50, total: 10}, "h", %{route: "/"}, {300, 50}) == :create
    assert caps.(%{total: 10}, "h", %{user: "1"}, {300, 50}) == :create
  end
end
