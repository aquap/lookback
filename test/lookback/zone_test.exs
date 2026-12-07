defmodule Lookback.ZoneTest do
  use ExUnit.Case

  import ExUnit.CaptureLog
  import Telemetry.Metrics

  alias Lookback.Flusher
  alias Lookback.Store.File, as: Store

  @moduletag :tmp_dir
  @metric summary("test.op.duration")

  setup do
    Calendar.put_time_zone_database(Lookback.Test.Zones)
    on_exit(fn -> Calendar.put_time_zone_database(Calendar.UTCOnlyTimeZoneDatabase) end)
  end

  defp start(dir, timezone) do
    start_supervised!(
      {Lookback,
       otp_app: :lookback,
       store: :file,
       host_metrics: false,
       path: dir,
       ticker: false,
       timezone: timezone,
       metrics: [@metric]}
    )

    :sys.get_state(Flusher.name(Lookback))
  end

  defp hours(dir, from, to) do
    [h] = Lookback.headers()

    for {t, row} <- Store.range(Path.join(dir, "lookback"), h, 3_600, from, to),
        row,
        do: {t, row.count}
  end

  test "in a UTC+05:30 zone hours start at :30 UTC, and a zone change moves them onto the new grid",
       %{tmp_dir: dir} do
    # Two local hours, in the past so that the copy keeps them.
    h0 = div(System.os_time(:second), 3_600) * 3_600 - 10 * 3_600 + 1_800
    start(dir, "Test/Kolkata")
    :telemetry.execute([:test, :op], %{duration: 1})
    Flusher.tick(Lookback, at: h0)

    for i <- 1..120 do
      :telemetry.execute([:test, :op], %{duration: 1})
      Flusher.tick(Lookback, at: h0 + i * 60)
    end

    assert [%{offset: 19_800}] = Lookback.headers()
    assert hours(dir, h0, h0 + 3 * 3_600) == [{h0, 60}, {h0 + 3_600, 60}]

    # The chart's display buckets start on the same grid.
    now = h0 + 7_200

    %{start: start} =
      Lookback.Chart.payload(Lookback.config(), Lookback.headers(), now - 7 * 86_400, now, now)

    assert rem(start, 3_600) == 1_800

    stop_supervised!(Lookback)
    state = start(dir, nil)
    recorded = Lookback.Series.id(Lookback.Series.recorded(), %{})
    assert [{_, _, 1}] = Enum.reject(state.copy.jobs, &(elem(&1, 0) == recorded))

    capture_log(fn ->
      for _ <- state.copy.jobs, do: send(Flusher.name(Lookback), :copy)
      :sys.get_state(Flusher.name(Lookback))
    end)

    assert [%{offset: 0}] = Lookback.headers()
    assert hours(dir, h0 - 1_800, h0 + 5_400) == [{h0 - 1_800, 60}, {h0 + 1_800, 60}]
  end
end
