defmodule Lookback.DataLossTest do
  # Each test states what should be recorded; a failure is a confirmed loss.
  use ExUnit.Case

  import Telemetry.Metrics

  alias Lookback.{Events, Flusher}

  @moduletag :tmp_dir

  @h0 1_800_000_000 - rem(1_800_000_000, 86_400)

  defp start(dir, metrics, opts \\ []) do
    start_supervised!(
      {Lookback,
       [
         otp_app: :lookback,
         store: :file,
         host_metrics: false,
         migrations: false,
         path: dir,
         ticker: false,
         metrics: metrics
       ]
       |> Keyword.merge(opts)}
    )
  end

  defp sync, do: :sys.get_state(Flusher.name(Lookback))

  defp row(name, tags, step, t) do
    h = Enum.find(Lookback.headers(), &(&1.name == name and &1.tags == tags))
    [{^t, row}] = Lookback.store(Lookback.config(), :range, [h, step, t, t + step - 1])
    row
  end

  test "the first event of a new series is recorded", %{tmp_dir: dir} do
    start(dir, [counter("t.signup.count")])
    :telemetry.execute([:t, :signup], %{})
    sync()
    Flusher.tick(Lookback, at: @h0 + 60)
    assert row(~w(t signup count), %{}, 60, @h0).count == 1
  end

  test "a burst on a new series is recorded in full", %{tmp_dir: dir} do
    start(dir, [counter("t.burst.count")])

    1..8
    |> Enum.map(fn _ ->
      Task.async(fn -> for _ <- 1..500, do: :telemetry.execute([:t, :burst], %{}) end)
    end)
    |> Task.await_many()

    sync()
    Flusher.tick(Lookback, at: @h0 + 60)
    assert row(~w(t burst count), %{}, 60, @h0).count == 4_000
  end

  test "events folded into other are recorded after the daily reset", %{tmp_dir: dir} do
    start(dir, [counter("t.signup.count", tags: [:plan])], max_series_per_metric: 1)

    emit = fn plan ->
      :telemetry.execute([:t, :signup], %{}, %{plan: plan})
      sync()
    end

    Flusher.tick(Lookback, at: @h0)
    # Registers "a", then "b" overflows into "other".
    emit.("a")
    emit.("b")
    Flusher.tick(Lookback, at: @h0 + 60)
    # Day changes at the next close: folded keys are forgotten.
    Flusher.tick(Lookback, at: @h0 + 86_400)

    emit.("b")
    emit.("c")
    Flusher.tick(Lookback, at: @h0 + 86_460)
    assert row(~w(t signup count), %{"plan" => "other"}, 60, @h0 + 86_400).count == 2
  end

  test "a pool sample's peak within a minute is kept as the row's max", %{tmp_dir: dir} do
    start(dir, [last_value("t.pool.busy")])

    busy = fn n ->
      :telemetry.execute([:t, :pool], %{busy: n})
      sync()
    end

    busy.(0)
    Flusher.tick(Lookback, at: @h0)
    for n <- [1, 10, 9, 2], do: busy.(n)
    Flusher.tick(Lookback, at: @h0 + 60)

    assert row(~w(t pool busy), %{}, 60, @h0).max == 10
  end

  test "fractional values are kept when the first value was an integer", %{tmp_dir: dir} do
    start(dir, [summary("t.ratio.value")])

    put = fn v ->
      :telemetry.execute([:t, :ratio], %{value: v})
      sync()
    end

    put.(1)
    Flusher.tick(Lookback, at: @h0)
    for _ <- 1..3, do: put.(0.4)
    Flusher.tick(Lookback, at: @h0 + 60)

    r = row(~w(t ratio value), %{}, 60, @h0)
    assert {r.sum, r.max} == {1.2, 0.4}
  end

  test "a boundary handled twice in the same minute does not overwrite closed rows",
       %{tmp_dir: dir} do
    start(dir, [counter("t.op.count")])

    op = fn n ->
      for _ <- 1..n, do: :telemetry.execute([:t, :op], %{})
      sync()
    end

    op.(1)
    Flusher.tick(Lookback, at: @h0)
    Flusher.tick(Lookback, at: @h0 + 540)
    op.(5)
    Flusher.tick(Lookback, at: @h0 + 600)
    assert row(~w(t op count), %{}, 60, @h0 + 540).count == 5
    assert row(~w(t op count), %{}, 600, @h0).count == 5

    # The OS clock steps back a few ms around the boundary: the next timer
    # fires while os_time is still in the same minute.
    op.(3)
    Flusher.tick(Lookback, at: @h0 + 600)
    assert row(~w(t op count), %{}, 60, @h0 + 540).count == 5
    assert row(~w(t op count), %{}, 600, @h0).count == 5
  end

  test "markers appended after a torn record are read back", %{tmp_dir: dir} do
    {:ok, [], 0} = Events.open(dir)
    :ok = Events.append(dir, [{1, :mark, %{label: "before"}}])
    # Power loss mid-append: the length and part of the term reach the disk.
    File.write!(Events.path(dir), <<40, 0, 131, 104>>, [:append])

    assert {:ok, [{1, :mark, _}], 0} = Events.open(dir)
    :ok = Events.append(dir, [{2, :mark, %{label: "after"}}])

    assert [{1, :mark, _}, {2, :mark, _}] = Events.read(dir)
  end

  test "an upgrade keeps the pre-restart part of the open coarse buckets", %{tmp_dir: dir} do
    # Copies only take rows up to now, so this test runs on recent minutes.
    h0 = div(System.os_time(:second), 600) * 600 - 1_800
    metrics = [counter("t.op.count")]

    op = fn n ->
      for _ <- 1..n, do: :telemetry.execute([:t, :op], %{})
      sync()
    end

    start(dir, metrics, tiers: [{60, 120}, {600, 144}])
    op.(1)
    Flusher.tick(Lookback, at: h0)

    for i <- 1..5 do
      op.(10)
      Flusher.tick(Lookback, at: h0 + i * 60)
    end

    stop_supervised!(Lookback)

    # A tier change sets the file aside; its copy is queued behind other series.
    start(dir, metrics, tiers: [{60, 120}, {600, 145}])
    op.(1)
    Flusher.tick(Lookback, at: h0 + 360)
    for _ <- sync().copy.jobs, do: send(Flusher.name(Lookback), :copy)
    sync()

    for i <- 7..10 do
      op.(10)
      Flusher.tick(Lookback, at: h0 + i * 60)
    end

    # 50 before the restart, 41 after.
    assert row(~w(t op count), %{}, 60, h0 + 60).count == 10
    assert row(~w(t op count), %{}, 600, h0).count == 91
  end
end
