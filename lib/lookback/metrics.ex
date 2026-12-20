defmodule Lookback.Metrics do
  @moduledoc """
  Default metric definitions.

  `metrics/0` lets the router option `metrics: Lookback.Metrics` show
  Lookback's list on LiveDashboard's Metrics page in place of the host's own.
  """

  import Telemetry.Metrics

  @doc "Phoenix request, error and LiveView socket metrics."
  def phoenix do
    [
      distribution("phoenix.router_dispatch.stop.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      # endpoint.stop also sees raises, unmatched paths and CSRF rejections,
      # which never reach router_dispatch.stop.
      counter("phoenix.endpoint.stop.count",
        tags: [:status_class],
        tag_values: &status_class/1
      ),
      counter("phoenix.router_dispatch.exception.count",
        tags: [:route, :status_class],
        tag_values: &exception_class/1
      ),
      # 500s sent without raising, per route. Series exist only for routes
      # that send them.
      counter("phoenix.router_dispatch.sent_5xx.count",
        event_name: [:phoenix, :router_dispatch, :stop],
        tags: [:route],
        keep: &server_error?/1
      ),
      distribution("phoenix.endpoint.stop.duration", unit: {:native, :millisecond}),
      counter("phoenix.socket_connected.count",
        keep: &(&1[:user_socket] == Phoenix.LiveView.Socket)
      )
    ]
  end

  @doc """
  Query timings for one Ecto repo, using its `:telemetry_prefix`. Total,
  query and queue time are distributions, so their percentiles are kept.
  Query time is tagged by `:source`, the table in the query's FROM clause, or
  `"raw"` for SQL sent through `Repo.query`. Queue time resolves down to
  1 microsecond, since a SQLite connection is often checked out in under 10.
  Decode time is a summary: it is mostly under 10 microseconds, below the
  default range of a distribution.
  """
  def repo(repo) do
    prefix = repo |> prefix() |> Enum.join(".")
    unit = {:native, :millisecond}

    [
      distribution("#{prefix}.query.total_time", unit: unit),
      distribution("#{prefix}.query.query_time",
        unit: unit,
        tags: [:source],
        tag_values: &source/1
      ),
      distribution("#{prefix}.query.queue_time",
        unit: unit,
        reporter_options: [lookback: [range: {0.001, 60_000}]]
      ),
      summary("#{prefix}.query.decode_time", unit: unit)
    ]
  end

  @doc """
  Queries and database time per request, by route, counted across the
  repos' query events, including queries run in tasks the request starts.
  """
  def requests(repos) do
    events = Enum.map(repos, &(prefix(&1) ++ [:query]))

    for {name, opts} <- [
          {"phoenix.request.queries", []},
          {"phoenix.request.db_time", [unit: {:native, :millisecond}]}
        ] do
      distribution(
        name,
        [
          event_name: [:lookback, :request, :stop],
          tags: [:route],
          reporter_options: [query_events: events]
        ] ++ opts
      )
    end
  end

  @doc """
  Connection pool usage per repo, sampled every 10 seconds: connections
  checked out (pool size minus ready) and callers waiting for one. The row's
  max keeps the highest sample of each minute.
  """
  def pool(repos) do
    for repo <- repos, prefix = prefix(repo), m <- [:busy, :queue] do
      last_value(Enum.join(prefix ++ [:pool, m], "."),
        event_name: prefix ++ [:pool],
        measurement: m,
        tags: [:repo],
        reporter_options: [pool_repos: [repo]]
      )
    end
  end

  defp prefix(repo) do
    repo.config()
    |> Keyword.get_lazy(:telemetry_prefix, fn ->
      repo |> Module.split() |> Enum.map(&Macro.underscore/1)
    end)
    |> Enum.map(&to_atom/1)
  end

  defp to_atom(a) when is_atom(a), do: a
  defp to_atom(s), do: String.to_atom(s)

  @doc false
  def source(metadata), do: Map.put(metadata, :source, metadata[:source] || "raw")

  @doc "VM memory and run queues, from `:telemetry_poller`'s default measurements."
  def vm do
    [
      last_value("vm.memory.total", unit: {:byte, :kilobyte}),
      last_value("vm.total_run_queue_lengths.total"),
      last_value("vm.total_run_queue_lengths.cpu"),
      last_value("vm.total_run_queue_lengths.io")
    ]
  end

  @doc """
  `phoenix/0`, `requests/1`, `repo/1` for each repo and `pool/1` for all repos in the app's `:ecto_repos`, and `vm/0`.
  The app is the running Lookback's `:otp_app`, or else the caller's application.
  """
  def default, do: default(otp_app())

  @doc false
  def default(otp_app) do
    repos = if otp_app, do: Application.get_env(otp_app, :ecto_repos, []), else: []
    requests = if repos == [], do: [], else: requests(repos)
    pool = if repos == [], do: [], else: pool(repos)
    phoenix() ++ requests ++ Enum.flat_map(repos, &repo/1) ++ pool ++ vm()
  end

  @doc """
  The list the running Lookback records, in kinds LiveDashboard's Metrics page
  can draw: a distribution as a summary, and a counter as a sum of 1 per event.
  """
  def metrics do
    case Lookback.config() do
      %{metrics: metrics} -> metrics
      nil -> default(nil)
    end
    |> Enum.map(&for_dashboard/1)
  end

  # LiveDashboard draws a distribution as a histogram with no time axis, and
  # drops a counter's events when they carry no :count measurement.
  defp for_dashboard(%Telemetry.Metrics.Distribution{} = metric),
    do: struct(Telemetry.Metrics.Summary, Map.from_struct(metric))

  defp for_dashboard(%Telemetry.Metrics.Counter{} = metric),
    do: struct(Telemetry.Metrics.Sum, %{Map.from_struct(metric) | measurement: &one/1})

  defp for_dashboard(metric), do: metric

  defp one(_measurements), do: 1

  # Before Lookback starts (for example in the host's Telemetry init), the
  # calling process's application is the host app.
  defp otp_app do
    case Lookback.config() do
      %{otp_app: app} ->
        app

      nil ->
        case :application.get_application() do
          {:ok, app} -> app
          :undefined -> nil
        end
    end
  end

  @doc "`tag_values` for the status-class counter: `\"2xx\"` and so on, or `\"unknown\"`."
  def status_class(%{conn: %{status: status}} = metadata) when is_integer(status),
    do: Map.put(metadata, :status_class, "#{div(status, 100)}xx")

  def status_class(metadata), do: Map.put(metadata, :status_class, "unknown")

  @router [:phoenix, :router_dispatch]

  @doc """
  What a counter's window share divides by. `:total` for status classes:
  each class over all requests. For a route counter of router_dispatch,
  `%{label, class, of, over}`: per route, the summed counts of `of` over the
  summed counts of `over`, shown on rows of status class `class` (any when
  `nil`). `:self` is the row's own count; `{name, class}` counts only series
  of that status class. A route's requests are its completed requests (the
  latency distribution's count) plus its exceptions, since a request that
  raises emits no router_dispatch.stop. `nil` for other metrics.
  """
  def share(metric) do
    counter? = Lookback.Series.kind(metric) == :counter
    over = [@router ++ [:stop, :duration], @router ++ [:exception, :count]]

    cond do
      counter? and metric.tags == [:status_class] ->
        :total

      counter? and :route in metric.tags and Enum.take(metric.event_name, 2) == @router ->
        case metric.name do
          # Raised 5xx exceptions plus sent 5xx responses: one 5xx share per route.
          [_, _, name, :count] when name in [:exception, :sent_5xx] ->
            of = [{@router ++ [:exception, :count], "5xx"}, @router ++ [:sent_5xx, :count]]
            %{label: "5xx share", class: "5xx", of: of, over: over}

          _ ->
            %{label: "share", class: nil, of: [:self], over: over}
        end

      true ->
        nil
    end
  end

  @doc """
  `tag_values` for the exceptions counter: the status class the exception
  maps to, so a missing record (404) is told apart from a real 500. A
  controller raise arrives wrapped in `Plug.Conn.WrapperError`, which is
  unwrapped first; a throw or exit is a 500.
  """
  def exception_class(%{kind: :error, reason: reason} = metadata) do
    status = reason |> unwrap() |> Plug.Exception.status()
    Map.put(metadata, :status_class, "#{div(status, 100)}xx")
  end

  def exception_class(metadata), do: Map.put(metadata, :status_class, "5xx")

  @doc false
  def server_error?(%{conn: %{status: status}}) when is_integer(status), do: status >= 500
  def server_error?(_metadata), do: false

  defp unwrap(%Plug.Conn.WrapperError{reason: reason}), do: unwrap(reason)
  defp unwrap(reason), do: reason
end
