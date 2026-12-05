defmodule Lookback.Flusher do
  @moduledoc false
  # Owns Lookback's ETS tables and writes closed buckets to disk.

  use GenServer

  alias Lookback.{Series, Store}

  @tiers [{60, 2_880}, {600, 4_320}, {3_600, 9_600}]

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: name(opts[:name]))

  def name(lookback), do: Module.concat(lookback, Flusher)

  @doc "Writes closed rows, given as `{metric, tags, step, t, row}`, creating series as needed."
  def put(lookback, rows), do: GenServer.call(name(lookback), {:put, rows})

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    config = config(opts)
    table = :ets.new(Lookback.table(config.name), [:named_table, :public, read_concurrency: true])
    :ets.insert(table, {:config, config})
    {:ok, %{config: config, table: table}, {:continue, :open}}
  end

  defp config(opts) do
    otp_app = Keyword.fetch!(opts, :otp_app)
    root = Keyword.get_lazy(opts, :path, fn -> :filename.basedir(:user_data, "lookback") end)
    app_dir = Enum.join([otp_app | List.wrap(opts[:instance])], "-")

    %{
      name: Keyword.fetch!(opts, :name),
      otp_app: otp_app,
      dir: Path.join(root, app_dir),
      metrics: Keyword.get_lazy(opts, :metrics, &Lookback.Metrics.default/0),
      tiers: Keyword.get(opts, :tiers, @tiers)
    }
  end

  @impl true
  def handle_continue(:open, state) do
    for {:ok, header} <- Store.File.headers(state.config.dir) do
      :ets.insert(state.table, {{:series, header.id}, header})
    end

    {:noreply, state}
  end

  @impl true
  def handle_call({:put, rows}, _from, state) do
    now = System.os_time(:second)

    rows =
      for {metric, tags, step, t, row} <- rows do
        {ensure_series(state, metric, tags, now), step, t, row}
      end

    {:reply, Store.File.put(state.config.dir, rows), state}
  end

  defp ensure_series(state, metric, tags, now) do
    id = Series.id(metric, tags)

    case :ets.lookup(state.table, {:series, id}) do
      [{_, header}] ->
        header

      [] ->
        header = Series.header(metric, tags, state.config.tiers, now)
        :ok = Store.File.create(state.config.dir, header)
        :ets.insert(state.table, {{:series, id}, header})
        header
    end
  end
end
