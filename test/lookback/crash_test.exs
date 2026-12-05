defmodule Lookback.CrashTest do
  # A SIGKILL loses at most the open minute: the BEAM runs in a peer node that
  # is killed, then a fresh Lookback reads the same directory.
  use ExUnit.Case

  import Telemetry.Metrics

  @moduletag :tmp_dir
  @metric summary("test.op.duration")

  test "closed minutes survive kill -9 and recording resumes", %{tmp_dir: dir} do
    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
    {:ok, peer, _node} = :peer.start_link(%{connection: :standard_io, args: paths})
    call = fn m, f, a -> :peer.call(peer, m, f, a, 10_000) end

    {:ok, _} = call.(:application, :ensure_all_started, [:telemetry])

    opts = [
      otp_app: :lookback,
      store: :file,
      path: dir,
      ticker: false,
      host_metrics: false,
      metrics: [@metric]
    ]

    # Started under kernel's supervisor, so it outlives the call's process.
    {:ok, _} = call.(:supervisor, :start_child, [:kernel_safe_sup, Lookback.child_spec(opts)])

    minute = div(System.os_time(:second), 60) * 60 - 600
    call.(Lookback.Flusher, :tick, [Lookback, [at: minute]])
    call.(:telemetry, :execute, [[:test, :op], %{duration: 1}, %{}])
    call.(:sys, :get_state, [Lookback.Flusher.name(Lookback)])

    for i <- 1..3 do
      call.(:telemetry, :execute, [[:test, :op], %{duration: i}, %{}])
      call.(Lookback.Flusher, :tick, [Lookback, [at: minute + i * 60]])
    end

    # Recorded in the open minute, then lost with the node.
    call.(:telemetry, :execute, [[:test, :op], %{duration: 99}, %{}])
    os_pid = call.(:os, :getpid, [])
    Process.unlink(peer)
    {_, 0} = System.cmd("kill", ["-9", to_string(os_pid)])

    start_supervised!({Lookback, opts})
    flusher = Lookback.Flusher.name(Lookback)
    :sys.get_state(flusher)
    [header] = Lookback.headers()
    rows = Lookback.Store.File.range(Lookback.config().dir, header, 60, minute, minute + 240)

    # The open minute (duration 99) is the one lost.
    assert [{_, %{sum: 1.0}}, {_, %{sum: 2.0}}, {_, %{sum: 3.0}}, {_, nil}] = rows

    Lookback.Flusher.tick(Lookback, at: minute + 300)
    :telemetry.execute([:test, :op], %{duration: 1}, %{})
    :sys.get_state(flusher)
    :telemetry.execute([:test, :op], %{duration: 5}, %{})
    Lookback.Flusher.tick(Lookback, at: minute + 360)

    assert [{_, %{sum: 5.0}}] =
             Lookback.Store.File.range(
               Lookback.config().dir,
               header,
               60,
               minute + 300,
               minute + 360
             )
  end
end
