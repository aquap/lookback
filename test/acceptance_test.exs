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
    assert Enum.max(Enum.reject(p99, &is_nil/1)) == 1_500.0
    assert [%{kind: :mark, label: "load test"}] = Enum.filter(year.markers, &(&1.kind == :mark))

    from = div(now - 10 * @day, @day) * @day
    render_hook(view, "lookback:zoom", %{"from" => from, "to" => from + @day})

    assert_push_event view,
                      "lookback:data",
                      %{id: @chart, tier: 600, start: ^from, step: 600} = day

    assert %{cols: %{p50: p50}} = Enum.find(day.series, &(&1.label == "all"))
    assert length(p50) == 144
  end
end
