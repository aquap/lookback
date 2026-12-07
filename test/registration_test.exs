defmodule Lookback.RegistrationTest do
  use ExUnit.Case

  alias Lookback.Flusher

  @moduletag :tmp_dir

  @signups Telemetry.Metrics.counter("test.signup.count", tags: [:plan])

  setup %{tmp_dir: dir} do
    start_supervised!(
      {Lookback, otp_app: :lookback, path: dir, ticker: false, metrics: [@signups]}
    )

    :sys.get_state(Flusher.name(Lookback))
    :ok
  end

  defp signup(plan), do: :telemetry.execute([:test, :signup], %{}, %{plan: plan})

  defp counts(t0) do
    Flusher.tick(Lookback, at: t0 + 60)
    {:ok, result} = Lookback.query("test.signup.count", from: t0, to: t0 + 60)
    Map.new(result.series, &{&1.label, &1.total})
  end

  test "the first event of a new series is recorded" do
    t0 = div(System.os_time(:second), 60) * 60 - 120
    Flusher.tick(Lookback, at: t0)
    signup("free")
    assert counts(t0) == %{"free" => 1}
  end

  test "events that arrive while the series is being registered are recorded" do
    t0 = div(System.os_time(:second), 60) * 60 - 120
    Flusher.tick(Lookback, at: t0)
    flusher = Flusher.name(Lookback)

    :sys.suspend(flusher)
    for _ <- 1..3, do: signup("free")
    Task.await(Task.async(fn -> for _ <- 1..2, do: signup("free") end))
    :sys.resume(flusher)

    assert counts(t0) == %{"free" => 5}
  end
end
