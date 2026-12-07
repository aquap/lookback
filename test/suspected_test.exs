defmodule Lookback.SuspectedTest do
  # Checks of the four suspected losses from the data-loss review. Three are
  # not losses. The late-boundary check runs the real ticker for about three
  # minutes: mix test --only slow test/suspected_test.exs
  use ExUnit.Case

  import Telemetry.Metrics

  alias Lookback.Flusher

  @moduletag :tmp_dir

  defmodule Query do
    def init(opts), do: opts

    def call(conn, _opts) do
      :telemetry.execute([:t, :repo, :query], %{total_time: 5})
      Plug.Conn.send_resp(conn, 200, "ok")
    end
  end

  defmodule Inner do
    use Phoenix.Router
    get "/x", Query, :index
  end

  defmodule Outer do
    use Phoenix.Router
    forward "/inner", Inner
  end

  defp start(dir, metrics, opts \\ []) do
    start_supervised!(
      {Lookback,
       Keyword.merge(
         [otp_app: :lookback, store: :file, host_metrics: false, migrations: false, path: dir] ++
           [ticker: false, metrics: metrics],
         opts
       )}
    )
  end

  defp sync, do: :sys.get_state(Flusher.name(Lookback))

  defp row(name, step, t) do
    h = Enum.find(Lookback.headers(), &(&1.name == name))
    [{^t, row}] = Lookback.store(Lookback.config(), :range, [h, step, t, t + step - 1])
    row
  end

  test "a forward to a second router counts a query once" do
    me = self()
    Lookback.Requests.attach(:probe, [[:t, :repo, :query]])

    :telemetry.attach_many(
      :probe_router,
      [[:phoenix, :router_dispatch, :start], [:lookback, :request, :stop]],
      fn e, m, md, _ -> send(me, {e, md.route, m}) end,
      nil
    )

    Outer.call(Plug.Test.conn(:get, "/inner/x"), Outer.init([]))
    :telemetry.detach(:probe_router)

    for {:probe, _, _} = id <- [
          {:probe, Lookback.Requests, :router},
          {:probe, Lookback.Requests, :queries}
        ],
        do: :telemetry.detach(id)

    # The query is counted once, under the inner route.
    assert_received {[:lookback, :request, :stop], "/x", %{queries: 1, db_time: 5}}
    refute_received {[:lookback, :request, :stop], "/inner", _}
  end

  test "Host.measure does not raise after os_mon stops" do
    {:ok, _} = Application.ensure_all_started(:os_mon)
    assert Lookback.Host.measure() == :ok
    :ok = Application.stop(:os_mon)

    # telemetry_poller drops a measurement for good after one raise.
    assert ExUnit.CaptureLog.capture_log(fn -> assert Lookback.Host.measure() == :ok end) =~
             "not started"
  end

  test "an early event queued before a boundary is recorded in its own minute", %{tmp_dir: dir} do
    start(dir, [counter("t.op.count")])
    h0 = 1_800_000_000 - rem(1_800_000_000, 3_600)
    Flusher.tick(Lookback, at: h0)
    pid = GenServer.whereis(Flusher.name(Lookback))

    :sys.suspend(pid)
    :telemetry.execute([:t, :op], %{})
    tick = Task.async(fn -> Flusher.tick(Lookback, at: h0 + 60) end)
    Process.sleep(50)
    :sys.resume(pid)
    Task.await(tick)
    Flusher.tick(Lookback, at: h0 + 120)

    assert {row(~w(t op count), 60, h0).count, row(~w(t op count), 60, h0 + 60).count} == {1, 0}
  end

  @tag :slow
  @tag timeout: 400_000
  test "a boundary handled about a minute late", %{tmp_dir: dir} do
    start(dir, [counter("t.op.count")], ticker: true)
    op = fn n -> for _ <- 1..n, do: :telemetry.execute([:t, :op], %{}) end
    op.(1)
    sync()

    # Second 50 of minute m: 10 events, then the Flusher stalls until second 59 of m + 1.
    ms = System.os_time(:millisecond)
    Process.sleep(rem(50_000 - rem(ms, 60_000) + 60_000, 60_000))
    m = div(System.os_time(:second), 60) * 60
    op.(10)
    pid = GenServer.whereis(Flusher.name(Lookback))
    :sys.suspend(pid)
    Process.sleep((m + 60 + 59) * 1_000 - System.os_time(:millisecond))
    op.(7)
    :sys.resume(pid)

    # Wait for two more boundaries and their closes.
    Process.sleep((m + 180 + 4) * 1_000 - System.os_time(:millisecond))
    # Before the fix (v1 6912829) m was never written and all events landed
    # under m + 120. Now the late seconds' 7 events count in m, with a warning.
    assert row(~w(t op count), 60, m).count in [17.0, 18.0]
    assert row(~w(t op count), 60, m + 60).count == 0
    assert row(~w(t op count), 60, m + 120).count == 0
    assert [%{code: :flusher_late, details: %{seconds: s}}] = Lookback.warnings()
    assert s in 55..60
  end
end
