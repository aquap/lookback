defmodule Lookback.PoolTest do
  use ExUnit.Case, async: true

  alias Lookback.Pool

  defmodule SizedRepo do
    def config, do: [pool_size: 4]
  end

  defmodule UnsetRepo do
    def config, do: []
  end

  test "pool sizes come from each recorded repo's config, 10 when unset" do
    metrics = Lookback.Metrics.pool([SizedRepo, UnsetRepo])

    assert [{SizedRepo, 4, [:lookback, :pool_test, :sized_repo, :pool]}, {UnsetRepo, 10, _}] =
             Pool.repos(metrics)

    assert "lookback.pool_test.sized_repo.pool.busy" in Enum.map(
             metrics,
             &Enum.join(&1.name, ".")
           )
  end

  test "busy is the pool size minus ready connections; queue is waiting callers" do
    pools = [%{source: {:pool, self()}, ready_conn_count: 1, checkout_queue_length: 2}]
    assert Pool.sample(4, pools) == %{busy: 3, queue: 2}
  end

  test "a repo that is not running records nothing and does not raise" do
    ref = make_ref()

    :telemetry.attach(
      {__MODULE__, ref},
      [:sized_repo, :pool],
      fn _, m, _, _ -> send(self(), m) end,
      nil
    )

    assert Pool.measure([{SizedRepo, 4, [:sized_repo, :pool]}]) == :ok
    refute_received %{busy: _}
    :telemetry.detach({__MODULE__, ref})
  end
end
