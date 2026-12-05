defmodule Lookback.Metrics do
  @moduledoc """
  Default metric definitions.

  `metrics/0` lets LiveDashboard's router option name this module
  (`metrics: Lookback.Metrics`) so its Metrics page and Lookback share one list.
  """

  import Telemetry.Metrics

  @doc "Phoenix request, error and LiveView socket metrics."
  def phoenix do
    [
      distribution("phoenix.router_dispatch.stop.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      counter("phoenix.router_dispatch.stop.count",
        tags: [:status_class],
        tag_values: &status_class/1
      ),
      counter("phoenix.router_dispatch.exception.count", tags: [:route]),
      distribution("phoenix.endpoint.stop.duration", unit: {:native, :millisecond}),
      counter("phoenix.socket_connected.count",
        keep: &(&1[:user_socket] == Phoenix.LiveView.Socket)
      )
    ]
  end

  @doc "Query timings for one Ecto repo, using its `:telemetry_prefix`."
  def repo(repo) do
    prefix =
      repo.config()
      |> Keyword.get_lazy(:telemetry_prefix, fn ->
        repo |> Module.split() |> Enum.map(&Macro.underscore/1)
      end)
      |> Enum.join(".")

    for m <- ~w(total_time query_time queue_time decode_time) do
      summary("#{prefix}.query.#{m}", unit: {:native, :millisecond})
    end
  end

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
  `phoenix/0`, `repo/1` for every repo listed under `:ecto_repos` by a loaded
  application, and `vm/0`.
  """
  def default do
    repos =
      for {app, _, _} <- Application.loaded_applications(),
          repo <- Application.get_env(app, :ecto_repos, []),
          do: repo

    phoenix() ++ Enum.flat_map(repos, &repo/1) ++ vm()
  end

  @doc false
  def metrics, do: default()

  @doc "`tag_values` for the status-class counter: `\"2xx\"` and so on, or `\"unknown\"`."
  def status_class(%{conn: %{status: status}} = metadata) when is_integer(status),
    do: Map.put(metadata, :status_class, "#{div(status, 100)}xx")

  def status_class(metadata), do: Map.put(metadata, :status_class, "unknown")
end
