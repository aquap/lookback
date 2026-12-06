defmodule Lookback.MemoryStoreTest do
  use ExUnit.Case

  import Telemetry.Metrics

  @moduletag :tmp_dir

  test "under mix test nothing is written to disk and history still reads back", %{tmp_dir: dir} do
    metric = summary("test.op.duration")

    start_supervised!(
      {Lookback,
       otp_app: :lookback, host_metrics: false, path: dir, ticker: false, metrics: [metric]}
    )

    # Two minutes back: a row stamped with the current second would fall
    # outside a window that ends now.
    minute = div(System.os_time(:second), 60) * 60 - 120
    Lookback.Flusher.tick(Lookback, at: minute)
    :telemetry.execute([:test, :op], %{duration: 1})
    :sys.get_state(Lookback.Flusher.name(Lookback))
    :telemetry.execute([:test, :op], %{duration: 3})
    Lookback.Flusher.tick(Lookback, at: minute + 60)

    assert [%{measurement: 3.0}] = Lookback.metrics_history(metric)
    assert File.ls!(dir) == []
  end
end
