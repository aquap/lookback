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
    :telemetry.execute([:phoenix, :router_dispatch, :stop], %{duration: duration}, %{route: "/users/:id", conn: conn})
  end

  test "requests recorded through telemetry appear on the page once their minute closes" do
    t0 = div(System.os_time(:second), 60) * 60 - 30 * 60

    # The first event of a new series registers it and is dropped.
    request(1, 200)
    Flusher.tick(Lookback, at: t0)

    for i <- 1..10 do
      for ms <- [10, 20, 30, 40], do: request(ms, 200)
      request(500, 500)
      Flusher.tick(Lookback, at: t0 + i * 60)
    end

    {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?nav=phoenix&range=1h")

    assert_push_event view, "lookback:data", %{id: "phoenix-router_dispatch-stop-duration", tier: 60} = latency
    # The page's own request registers /dashboard/:page as well.
    assert ["all" | _] = labels = Enum.map(latency.series, & &1.label)
    assert "/users/:id" in labels
    p50 = Enum.find(latency.series, &(&1.label == "/users/:id")).cols.p50 |> Enum.reject(&is_nil/1)
    assert length(p50) == 10
    assert Enum.all?(p50, &(abs(&1 - 30) / 30 <= 0.05))

    assert_push_event view, "lookback:data", %{id: "phoenix-router_dispatch-stop-count"} = count
    rates = Map.new(count.series, fn s -> {s.label, Enum.reject(s.cols.rate, &is_nil/1)} end)
    # Rates per second at 3 significant digits. Each series' first event only
    # registers it, so its first minute has a count of 0.
    assert rates["2xx"] == [0.0 | List.duplicate(0.0667, 10)]
    assert rates["5xx"] == [0.0 | List.duplicate(0.0167, 9)]
  end
end
