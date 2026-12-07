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
    :telemetry.execute([:test, :op], %{duration: 3})
    Lookback.Flusher.tick(Lookback, at: minute + 60)

    assert [%{measurement: 3.0}] = Lookback.metrics_history(metric)
    assert File.ls!(dir) == []
  end

  for store <- [:memory, :file] do
    test "#{store} store: a range longer than the ring reads its newest slots", %{tmp_dir: dir} do
      metric = counter("test.op.count")

      start_supervised!(
        {Lookback,
         otp_app: :lookback,
         host_metrics: false,
         path: dir,
         ticker: false,
         store: unquote(store),
         metrics: [metric]}
      )

      minute = div(System.os_time(:second), 60) * 60 - 120
      Lookback.Flusher.tick(Lookback, at: minute)
      :telemetry.execute([:test, :op], %{count: 1})
      Lookback.Flusher.tick(Lookback, at: minute + 60)

      [header] = Lookback.headers(Lookback)
      [%{length: length} | _] = header.tiers
      from = minute - (length + 100) * 60
      rows = Lookback.store(Lookback.config(Lookback), :range, [header, 60, from, minute + 60])

      assert length(rows) == length
      assert {^minute, %{count: count}} = List.last(rows)
      assert count == 1
    end
  end
end
