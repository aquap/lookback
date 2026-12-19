defmodule Lookback.MigrationsTest do
  use ExUnit.Case

  alias Lookback.Flusher

  @moduletag :tmp_dir

  defmodule Repo do
    use Agent
    def start_link(rows), do: Agent.start_link(fn -> rows end, name: __MODULE__)
    def put(rows), do: Agent.update(__MODULE__, fn _ -> rows end)
    def query(_sql, _params), do: {:ok, %{rows: Agent.get(__MODULE__, & &1)}}
  end

  setup %{tmp_dir: dir} do
    Application.put_env(:lookback, :ecto_repos, [Repo])
    on_exit(fn -> Application.delete_env(:lookback, :ecto_repos) end)

    start_supervised!(
      {Lookback, otp_app: :lookback, host_metrics: false, path: dir, ticker: false, metrics: []}
    )

    :ok
  end

  defp migrations do
    for {at, :migration, data} <- Lookback.events(0, :infinity), do: {at, data.version}
  end

  defp tick(t) do
    Flusher.tick(Lookback, at: t)
    :sys.get_state(Flusher.name(Lookback))
  end

  test "migrations are read once the repo runs, then hourly" do
    tick(1_700_000_040)
    assert migrations() == []

    start_supervised!({Repo, [[20_240_101_000_000, ~N[2024-01-01 00:00:00]]]})
    tick(1_700_000_100)
    wait_for(fn -> migrations() == [{1_704_067_200, "20240101000000"}] end)

    Repo.put([
      [20_240_101_000_000, ~N[2024-01-01 00:00:00]],
      [20_250_101_000_000, ~N[2025-01-01 00:00:00]]
    ])

    tick(1_700_000_160)
    assert length(migrations()) == 1

    tick(1_700_003_700)
    wait_for(fn -> length(migrations()) == 2 end)
  end

  test "times stored as text, as SQLite returns them, are read; unreadable ones are skipped" do
    start_supervised!(
      {Repo,
       [
         [20_240_101_000_000, "2024-01-01T00:00:00"],
         [20_250_101_000_000, "2025-01-01 00:00:00"],
         [20_260_101_000_000, "not a time"]
       ]}
    )

    tick(1_700_000_100)

    wait_for(fn ->
      migrations() == [{1_704_067_200, "20240101000000"}, {1_735_689_600, "20250101000000"}]
    end)

    assert Process.alive?(GenServer.whereis(Flusher.name(Lookback)))
  end

  defp wait_for(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not met")
      true -> Process.sleep(5) && wait_for(fun, tries - 1)
    end
  end
end
