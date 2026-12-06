defmodule Lookback.NodeTest do
  # The page reads history from the node chosen in LiveDashboard's node
  # selector: each node keeps its own.
  use ExUnit.Case

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Telemetry.Metrics

  @endpoint TestApp.Endpoint
  @moduletag :tmp_dir

  test "the page shows the selected node's history", %{tmp_dir: dir} do
    unless Node.alive?() do
      System.cmd("epmd", ["-daemon"])
      {:ok, _} = :net_kernel.start(:"lookback_test@127.0.0.1", %{name_domain: :longnames})
    end

    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])

    {:ok, peer, node} =
      :peer.start_link(%{name: :lookback_peer, host: ~c"127.0.0.1", longnames: true, args: paths})

    call = fn m, f, a -> :erpc.call(node, m, f, a, 10_000) end
    {:ok, _} = call.(:application, :ensure_all_started, [:telemetry])
    metric = distribution("peer.op.duration", tags: [:route])

    opts = [
      otp_app: :lookback,
      store: :memory,
      path: dir,
      ticker: false,
      host_metrics: false,
      metrics: [metric]
    ]

    {:ok, _} = call.(:supervisor, :start_child, [:kernel_safe_sup, Lookback.child_spec(opts)])

    t = div(System.os_time(:second), 60) * 60 - 600
    row = %{count: 10, sum: 50.0, min: 1.0, max: 9.0, p50: 5.0, p90: 8.0, p99: 9.0, p999: 9.0}
    :ok = call.(Lookback.Flusher, :put, [Lookback, [{metric, %{route: "/on-peer"}, 60, t, row}]])

    {:ok, view, _html} = live(build_conn(), "/dashboard/#{node}/lookback?nav=peer&range=1h")
    assert_push_event view, "lookback:data", %{id: "peer-op-duration"} = payload
    assert [%{label: "/on-peer", count: 10}] = payload.series

    :peer.stop(peer)
  end
end
