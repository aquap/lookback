defmodule Lookback.ClockTest do
  # The OS clock can step while the boundary timer waits in monotonic time.
  # Ticks replay the boundaries the timer would see after each step.
  use ExUnit.Case

  import Telemetry.Metrics

  alias Lookback.Flusher

  @m 1_800_000_000 - rem(1_800_000_000, 86_400)

  setup do
    start_supervised!(
      {Lookback,
       otp_app: :lookback,
       host_metrics: false,
       migrations: false,
       ticker: false,
       metrics: [counter("t.op.count")]}
    )

    :ok
  end

  defp op(n) do
    for _ <- 1..n, do: :telemetry.execute([:t, :op], %{})
    :sys.get_state(Flusher.name(Lookback))
  end

  defp rows(step, from, to) do
    h = Enum.find(Lookback.headers(), &(&1.name == ~w(t op count)))

    for {t, row} <- Lookback.store(Lookback.config(), :range, [h, step, from, to]),
        row,
        do: {t, row.count}
  end

  test "a forward jump books the minute before it to that minute" do
    Flusher.tick(Lookback, at: @m)
    op(2)
    # The clock jumps 7 minutes: the next boundary the timer sees is m + 480.
    Flusher.tick(Lookback, at: @m + 480)

    assert rows(60, @m, @m + 479) == [{@m, 2}]
    assert [%{code: :clock_step, details: details}] = Lookback.warnings()
    assert details == %{from: @m, to: @m + 480}

    # Recording carries on in the new minute.
    op(3)
    Flusher.tick(Lookback, at: @m + 540)
    assert rows(60, @m + 480, @m + 539) == [{@m + 480, 3}]
    Flusher.tick(Lookback, at: @m + 600)
    assert rows(600, @m, @m + 599) == [{@m, 5}]
  end

  test "a backward step overwrites no closed row" do
    op(1)
    Flusher.tick(Lookback, at: @m)
    op(2)
    # The clock steps back 2 minutes: boundaries at or before m are skipped.
    Flusher.tick(Lookback, at: @m - 120)
    Flusher.tick(Lookback, at: @m - 60)
    Flusher.tick(Lookback, at: @m)
    op(3)
    Flusher.tick(Lookback, at: @m + 60)

    assert rows(60, @m - 180, @m + 59) == [{@m - 60, 1}, {@m, 5}]
    assert [%{code: :clock_step}] = Lookback.warnings()
  end
end
