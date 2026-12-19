defmodule Lookback.HostTest do
  use ExUnit.Case

  import ExUnit.CaptureLog

  alias Lookback.{Flusher, Host}
  alias Lookback.Store.File, as: Store

  @moduletag :tmp_dir

  test "host metrics need os_mon, and say so", %{tmp_dir: dir} do
    Application.stop(:os_mon)

    capture_log(fn ->
      start_supervised!(
        {Lookback, otp_app: :lookback, store: :file, path: dir, ticker: false, metrics: []}
      )
    end)

    :sys.get_state(Flusher.name(Lookback))
    assert [%{code: :no_os_mon}] = Lookback.warnings()
  end

  test "with os_mon, CPU, memory and disk are recorded", %{tmp_dir: dir} do
    capture_log(fn -> {:ok, _} = Application.ensure_all_started(:os_mon) end)
    on_exit(fn -> Application.stop(:os_mon) end)

    start_supervised!(
      {Lookback, otp_app: :lookback, store: :file, path: dir, ticker: false, metrics: []}
    )

    assert Process.whereis(Lookback.Poller)

    t0 = div(System.os_time(:second), 60) * 60 - 120
    Host.measure()
    Flusher.tick(Lookback, at: t0)
    Host.measure()
    Flusher.tick(Lookback, at: t0 + 60)

    names = Lookback.headers() |> Enum.map(&Enum.join(&1.name, ".")) |> Enum.uniq() |> Enum.sort()

    assert names ==
             ~w(host.cpu.utilisation host.disk.free host.memory)

    memory =
      for h <- Lookback.headers(), h.name == ~w(host memory), into: %{}, do: {h.tags["type"], h}

    assert Map.keys(memory) == ~w(total used)

    [total, used] =
      for type <- ~w(total used) do
        assert [{_, %{last: bytes}}] =
                 Store.range(Path.join(dir, "lookback"), memory[type], 60, t0, t0 + 60)

        bytes
      end

    assert total > 100_000_000
    assert used > 0 and used < total
  end
end
