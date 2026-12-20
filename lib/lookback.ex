defmodule Lookback do
  @moduledoc """
  Keeps LiveDashboard metrics history on local disk for 13 months.

  Install in three steps:

  1. Add `{:lookback, "~> 0.9.5"}` to `mix.exs`.
  2. Add `Lookback` to the children of `MyAppWeb.Telemetry`.
  3. In the router's `live_dashboard` call, keep `metrics:` as it is and add
     `metrics_history: {Lookback, :metrics_history, []}` and
     `additional_pages: [lookback: Lookback.Page]`.

  ## Reading history from code

  `query/2` returns one metric's window as plain data, with the same
  numbers the page shows. It suits an iex session, a remote shell and AI
  agents (Tidewave's `get_docs Lookback` shows this text).

  Did the last release change latency, and on which route?

      Lookback.query("phoenix.router_dispatch.stop.duration",
        from: DateTime.add(DateTime.utc_now(), -7, :day), compare: :week)

  Series come ranked by change against the same window a week earlier,
  which keeps weekday and time of day aligned; `change` is relative, or
  `:new` when the earlier value was zero. Markers are in `markers`, each
  of kind `:deploy` (a release), `:deps`, `:otp`, `:restart`, `:migration`
  or `:mark`.

  How many requests failed, and how many in all?

      Lookback.query("phoenix.endpoint.stop.count", from: ~U[2026-12-03 14:00:00Z],
        to: ~U[2026-12-03 16:00:00Z])

  Each status class has a `total`; the `"all"` series sums them.

  What does Lookback record? Ask for a name that does not exist:
  `{:error, {:unknown_metric, names}}` lists every recorded metric.

  In production, through the release's remote shell:

      bin/my_app rpc 'Lookback.query("phoenix.router_dispatch.stop.duration") |> IO.inspect()'

  A copy of the directory, such as one fetched from a server, is read with
  `dir:`, which writes nothing to it. Starting Lookback on a copy would add
  its own markers and rows and could delete old files.

      Lookback.query("phoenix.router_dispatch.stop.duration", dir: "/tmp/prod-lookback/my_app")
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

  # The series of minutes recorded, kept out of the metrics' headers.
  @recorded Lookback.Series.name(Lookback.Series.recorded())

  # Every option and its default; nil where the default is worked out at start.
  @options [
    name: __MODULE__,
    otp_app: nil,
    metrics: nil,
    path: nil,
    instance: nil,
    store: nil,
    tiers: [{60, 2_880}, {600, 4_320}, {3_600, 9_600}],
    timezone: nil,
    host_metrics: true,
    release: nil,
    max_series: 300,
    max_series_per_metric: 50,
    migrations: true,
    ticker: true,
    converters: %{},
    run_queue: &__MODULE__.run_queue/0
  ]

  @impl true
  def init(opts) do
    opts = validate(opts)

    case opts[:otp_app] || elem_or_nil(:application.get_application()) do
      nil ->
        # A configuration error must not stop the host from booting.
        Logger.warning(
          "Lookback is not running: it could not infer :otp_app; pass it as an option"
        )

        :ignore

      otp_app ->
        os_mon? = List.keymember?(Application.started_applications(), :os_mon, 0)
        host? = opts[:host_metrics]
        metrics = opts[:metrics] || Lookback.Metrics.default(otp_app)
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

  # A configuration error must not stop the host from booting: unknown keys
  # are logged and ignored.
  defp validate(opts) do
    case Keyword.validate(opts, @options) do
      {:ok, opts} ->
        opts

      {:error, unknown} ->
        Logger.warning("Lookback ignores unknown options #{inspect(unknown)}")
        opts |> Keyword.drop(unknown) |> validate()
    end
  end

  @doc false
  def run_queue, do: :erlang.statistics(:total_run_queue_lengths)

  defp elem_or_nil({:ok, app}), do: app
  defp elem_or_nil(:undefined), do: nil

  @doc """
  History for LiveDashboard's Metrics page: the last 60 minutes of `metric`
  from the 1-minute tier. Never raises; returns `[]` when Lookback is not
  running, the metric is not recorded, or anything fails.

  `metric` may be the host's own definition rather than Lookback's: it is
  matched by name, and a metric with fewer tags than the recorded one (an
  untagged query time against Lookback's per-table series) reads the
  recorded series combined. A counter or distribution gets `[]`: the page
  counts each point of a counter as one event and draws a distribution as a
  histogram, so per-minute rows would misread for both.

      live_dashboard "/dashboard", metrics_history: {Lookback, :metrics_history, []}
  """
  def metrics_history(metric, name \\ __MODULE__) do
    case config(name) do
      nil -> []
      config -> history(metric, name, config)
    end
  end

  defp history(metric, name, config) do
    now = System.os_time(:second)
    from = div(now, 60) * 60 - 3_600
    name_strings = Lookback.Series.name(metric)
    keys = Enum.map(metric.tags, &to_string/1) |> Enum.sort()
    headers = Enum.filter(headers(name), &(&1.name == name_strings))
    exact = Enum.filter(headers, &(&1.tags |> Map.keys() |> Enum.sort() == keys))

    # A metric with fewer tags than the recorded one, such as the generated
    # untagged query_time against Lookback's per-table one, gets the recorded
    # series combined: counts summed, means weighted by count.
    {headers, combine?} = if exact == [], do: {wider(headers, keys), true}, else: {exact, false}

    rows =
      for h <- headers,
          column = history_column(Lookback.Series.kind(metric), h.kind),
          column in [:count, :mean] or not combine?,
          {t, row} <- store(config, :range, [h, 60, from, now]),
          row,
          do: {history_label(metric.tags, h.tags), t, column, row}

    if combine? do
      rows
      |> Enum.group_by(fn {label, t, column, _} -> {label, t, column} end, &elem(&1, 3))
      |> Enum.sort_by(fn {{_, t, _}, _} -> t end)
      |> Enum.flat_map(fn {{label, t, column}, rows} ->
        row = %{
          count: Enum.sum_by(rows, &(&1[:count] || 0)),
          sum: Enum.sum_by(rows, &(&1[:sum] || 0))
        }

        point(label, t, history_value(column, row))
      end)
    else
      Enum.flat_map(rows, fn {label, t, column, row} ->
        point(label, t, history_value(column, row))
      end)
    end
  end

  defp wider(headers, keys),
    do: Enum.filter(headers, fn h -> Enum.all?(keys, &Map.has_key?(h.tags, &1)) end)

  defp point(_label, _t, nil), do: []
  defp point(label, t, v), do: [%{label: label, measurement: v, time: t * 1_000_000}]

  @doc """
  One metric's history over a window, ranked and summarised as on the page.

  `metric` is the dotted name LiveDashboard shows, such as
  `"phoenix.router_dispatch.stop.duration"`.

  Options:

    * `:from`, `:to` - `DateTime` or Unix seconds; the last hour by default
    * `:compare` - `:previous`, `:week` or `:year`; none by default. The
      compared window must lie inside the longest stored tier, so `:year`
      needs a window of 36 days or less with the default tiers
    * `:tags` - a map that filters series, such as `%{"route" => "/posts/:id"}`
    * `:limit` - series returned after ranking, 10 by default; `"all"` is
      always included when the metric has it
    * `:points` - time buckets per series, 60 by default
    * `:dir` - read a Lookback directory (one app's, holding `series/` and
      `events.log`) instead of the running instance; nothing is written
    * `:name` - the running instance, `Lookback` by default

  Returns `{:ok, result}`:

      {:ok,
       %{metric: "phoenix.router_dispatch.stop.duration", kind: :distribution,
         unit: "millisecond", tier: 600, compare: :week, rank: "by change in p99 vs week",
         from: ~U[2026-11-29 12:00:00Z], to: ~U[2026-12-06 12:00:00Z],
         series: [
           %{label: "/posts/:id", tags: %{"route" => "/posts/:id"},
             count: 1_204_311, sum: 248_000_000.0, coverage: 1.0,
             measures: %{p99: %{mean: 307.0, peak: 512.0, latest: 298.0}, ...},
             compare: %{count: 1_190_204, sum: ..., measures: %{p99: %{mean: 102.0, ...}, ...}},
             change: 2.01,
             points: [{~U[2026-11-29 12:00:00Z], %{count: 16_210, p99: 101.0, ...}}, ...]},
           ...],
         markers: [%{at: ~U[2026-12-03 14:02:11Z], kind: :deploy,
                     label: "release 0.1.0 3f9e2c1", data: %{...}}, ...]}}

  Each stored bucket is in one of three states. While Lookback was not
  recording (the app was down) it is a gap: no values and no counts. While
  it was recording, a bucket with no events is zero: a count of 0, and `nil`
  for measures such as p99 that need samples. Otherwise it holds its values.

  Per series, `count` and `sum` are exact totals of the stored buckets that
  start inside the window; counters give `total` instead. `coverage` is the
  share of the window's closed time that Lookback recorded, from 0 to 1:
  time while the app was down, or older than the oldest kept rows, counts
  against it; the minute still open does not.
  Per measure, `mean` is the mean of the values the
  page draws (the basis of its "vs" column), `peak` the largest and
  `latest` the last. `change` is the relative change of the kind's default
  measure (p99 for distributions, the total for counters) against the
  compared window: `:new` when the compared value is zero, `nil` without
  data in both. Points use the page's bucket grid. A point holds, per
  measure, the largest value in its bucket, since a mean of quantiles hides
  spikes, and the summed count; it is `nil` where Lookback was not recording. A
  quantile from too few samples (p99 below 100, p99.9 below 1,000) is `nil`.
  Markers cover both windows.

  Errors are returned, not raised: `{:error, :not_running}`,
  `{:error, {:unknown_metric, names}}`, where `names` lists every recorded
  metric, and `{:error, {:compare_window_too_long, compare, max_seconds}}`.
  """
  def query(metric, opts \\ []) when is_binary(metric) do
    Lookback.Query.run(metric, opts)
  end

  # LiveDashboard adds 1 per point to a counter and draws a distribution as a
  # histogram of single values, so per-minute rows suit neither: both get none.
  # A sum adds the values, so a recorded counter's per-minute counts fit it.
  defp history_column(:summary, kind) when kind in [:summary, :distribution], do: :mean
  defp history_column(:last_value, :last_value), do: :last
  defp history_column(:last_value, kind) when kind in [:summary, :distribution], do: :mean
  defp history_column(:summary, :last_value), do: :last
  defp history_column(:sum, :sum), do: :sum
  defp history_column(:sum, :counter), do: :count
  defp history_column(_wanted, _stored), do: nil

  defp history_value(:mean, %{count: c, sum: s}) when c > 0, do: s / c
  defp history_value(:mean, _row), do: nil
  defp history_value(column, row), do: row[column]

  defp history_label([], _tags), do: nil
  defp history_label(keys, tags), do: Enum.map_join(keys, " ", &tags[to_string(&1)])

  @doc "Active warnings as `%{code, message, since, last_seen, details}`."
  def warnings(name \\ __MODULE__) do
    Lookback.Warnings.list(table(name))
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
  end

  @doc false
  def table(name, suffix \\ :meta) do
    :"#{name |> inspect() |> Macro.underscore() |> String.replace("/", "_")}_#{suffix}"
  end

  @doc """
  Records a manual marker, drawn as an amber line on every chart with its own
  toolbar button. Returns `:ok`. Use it for changes Lookback cannot detect,
  such as a load test or a feature flag change:

      Lookback.mark("checkout flag on", %{flag: :new_checkout})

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
  end

  @doc false
  def config(name \\ __MODULE__), do: lookup(name, :config)

  @doc false
  # Ids of series that still have older history being copied into their file.
  def copying(name \\ __MODULE__) do
    MapSet.new(:ets.select(table(name), [{{{:copying, :"$1"}, :_}, [], [:"$1"]}]))
  end

  @doc false
  def headers(name \\ __MODULE__) do
    for h <- :ets.select(table(name), [{{{:series, :_}, :"$1"}, [], [:"$1"]}]),
        h.name != @recorded,
        do: h
  end

  @doc false
  # The header of the series of minutes Lookback recorded, if it has one.
  def recorded(name \\ __MODULE__),
    do: lookup(name, {:series, Lookback.Series.id(Lookback.Series.recorded(), %{})})

  defp lookup(name, key) do
    case :ets.lookup(table(name), key) do
      [{^key, value}] -> value
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end
end
