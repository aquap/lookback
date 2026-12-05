defmodule TestApp.Telemetry do
  use Supervisor

  def start_link(lookback_opts) do
    Supervisor.start_link(__MODULE__, lookback_opts, name: __MODULE__)
  end

  @impl true
  def init(lookback_opts) do
    # Install step 2. A real host lists plain `Lookback`; tests pass a
    # temporary path and turn the ticker off.
    children = [{Lookback, lookback_opts}]
    Supervisor.init(children, strategy: :one_for_one)
  end
end
