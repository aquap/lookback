defmodule Lookback do
  @moduledoc """
  Keeps LiveDashboard metrics history on local disk for 13 months.

  Install in three steps:

  1. Add `{:lookback, "~> 1.0"}` to `mix.exs`.
  2. Add `Lookback` to the children of `MyAppWeb.Telemetry`.
  3. In the router's `live_dashboard` call, set `metrics: Lookback.Metrics`,
     `metrics_history: {Lookback, :metrics_history, []}` and
     `additional_pages: [lookback: Lookback.Page]`.
  """

  use Supervisor

  require Logger

  @doc false
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor,
      # Lookback must never take the host down: after its own restarts it stays down.
      restart: :temporary
    }
  end

  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    opts = Keyword.put_new(opts, :name, __MODULE__)

    case Keyword.get_lazy(opts, :otp_app, fn ->
           :application.get_application() |> elem_or_nil()
         end) do
      nil ->
        # A configuration error must not stop the host from booting.
        Logger.warning(
          "Lookback is not running: it could not infer :otp_app; pass it as an option"
        )

        :ignore

      otp_app ->
        os_mon? = List.keymember?(Application.started_applications(), :os_mon, 0)
        host? = Keyword.get(opts, :host_metrics, true)

        metrics = Keyword.get_lazy(opts, :metrics, fn -> Lookback.Metrics.default(otp_app) end)
        pools = Lookback.Pool.repos(metrics)

        opts =
          Keyword.merge(opts,
            otp_app: otp_app,
            metrics: metrics,
            pools: pools,
            host_metrics: host? and os_mon?,
            no_os_mon: host? and not os_mon?
          )

        measurements =
          if(opts[:host_metrics], do: [{Lookback.Host, :measure, []}], else: []) ++
            if pools != [], do: [{Lookback.Pool, :measure, [pools]}], else: []

        poller =
          if measurements != [], do: [Lookback.Host.poller(opts[:name], measurements)], else: []

        Supervisor.init([{Lookback.Flusher, opts} | poller], strategy: :one_for_one)
    end
  end

  defp elem_or_nil({:ok, app}), do: app
  defp elem_or_nil(:undefined), do: nil

  @doc """
  History for LiveDashboard's Metrics page: the last 60 minutes of `metric`
  from the 1-minute tier. Never raises; returns `[]` when Lookback is not
  running, the metric is not recorded, or anything fails.

      live_dashboard "/dashboard", metrics_history: {Lookback, :metrics_history, []}
  """
  def metrics_history(metric, name \\ __MODULE__) do
    now = System.os_time(:second)
    from = div(now, 60) * 60 - 3_600
    config = config(name)
    name_strings = Lookback.Series.name(metric)
    tag_keys = Enum.map(metric.tags, &to_string/1) |> Enum.sort()

    for h <- headers(name),
        h.name == name_strings,
        h.tags |> Map.keys() |> Enum.sort() == tag_keys,
        column = history_column(Lookback.Series.kind(metric), h.kind),
        {t, row} <- store(config, :range, [h, 60, from, now]),
        v = row && history_value(column, row),
        v != nil do
      %{label: history_label(metric.tags, h.tags), measurement: v, time: t * 1_000_000}
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  defp history_column(:counter, kind) when kind in [:counter, :summary, :distribution], do: :count
  defp history_column(:summary, kind) when kind in [:summary, :distribution], do: :mean
  defp history_column(:last_value, :last_value), do: :last
  defp history_column(:last_value, kind) when kind in [:summary, :distribution], do: :mean
  defp history_column(:sum, :sum), do: :sum
  defp history_column(:distribution, :distribution), do: :p50
  defp history_column(_wanted, _stored), do: nil

  defp history_value(:mean, %{count: c, sum: s}) when c > 0, do: s / c
  defp history_value(:mean, _row), do: nil
  defp history_value(column, row), do: row[column]

  defp history_label([], _tags), do: nil
  defp history_label(keys, tags), do: Enum.map_join(keys, " ", &tags[to_string(&1)])

  @doc "Active warnings as `%{code, message, since, details}`."
  def warnings(name \\ __MODULE__) do
    Lookback.Warnings.list(table(name))
  rescue
    ArgumentError -> []
  end

  @doc false
  # Calls the configured store: Store.File takes the directory, Store.Memory its table.
  def store(%{store: {Lookback.Store.File, _}, dir: dir}, fun, args),
    do: apply(Lookback.Store.File, fun, [dir | args])

  def store(%{store: {module, table}}, fun, args), do: apply(module, fun, [table | args])

  @doc false
  # The last minute the Flusher closed, or nil before the first close.
  def closed(name \\ __MODULE__) do
    case :ets.lookup(table(name), :closed) do
      [{_, minute}] -> minute
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc false
  def table(name, suffix \\ :meta) do
    :"#{name |> inspect() |> Macro.underscore() |> String.replace("/", "_")}_#{suffix}"
  end

  @doc """
  Records a manual marker, drawn on every chart. Returns `:ok`.

  `label` is cut to 200 bytes. `data` is a map kept with the marker. Atoms in
  it other than `true`, `false` and `nil` are stored as strings, because an
  atom created at runtime may not exist when the log is read at the next boot.
  The data is dropped, with a log line, if the marker would not fit a 64 KB
  log record.
  """
  def mark(label, data \\ %{}, name \\ __MODULE__) when is_map(data) do
    label = label |> to_string() |> binary_slice(0, 200)
    GenServer.cast(Lookback.Flusher.name(name), {:mark, label, without_atoms(data)})
  end

  defp without_atoms(v) when is_boolean(v) or is_nil(v), do: v
  defp without_atoms(v) when is_atom(v), do: Atom.to_string(v)
  defp without_atoms(%_{} = struct), do: struct

  defp without_atoms(%{} = map),
    do: Map.new(map, fn {k, v} -> {without_atoms(k), without_atoms(v)} end)

  defp without_atoms(list) when is_list(list), do: Enum.map(list, &without_atoms/1)

  defp without_atoms(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> without_atoms() |> List.to_tuple()

  defp without_atoms(v), do: v

  @doc false
  def events(from, to, name \\ __MODULE__) do
    :ets.select(table(name, :events), [
      {{{:"$1", :_}, :"$2", :"$3"}, [{:>=, :"$1", from}, {:"=<", :"$1", to}],
       [{{:"$1", :"$2", :"$3"}}]}
    ])
  rescue
    ArgumentError -> []
  end

  @doc false
  def config(name \\ __MODULE__), do: lookup(name, :config)

  @doc false
  def headers(name \\ __MODULE__) do
    :ets.select(table(name), [{{{:series, :_}, :"$1"}, [], [:"$1"]}])
  rescue
    ArgumentError -> []
  end

  defp lookup(name, key) do
    case :ets.lookup(table(name), key) do
      [{^key, value}] -> value
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end
end
