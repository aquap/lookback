defmodule Lookback.Pool do
  @moduledoc false
  # Connection pool usage per Ecto repo, sampled by the poller every 10 s:
  # busy connections (pool size minus ready) and callers waiting in the queue.

  # Ecto and DBConnection are optional dependencies of Lookback.
  @compile {:no_warn_undefined, [Ecto.Adapter, DBConnection]}

  @doc """
  `[{repo, pool_size, event}]` for the repos in `metrics`: the size from each
  repo's config, and the event under the repo's own telemetry prefix
  (`[:my_app, :repo, :pool]`), so the charts sit beside its query times.
  """
  def repos(metrics) do
    for m <- metrics,
        repo <- m.reporter_options[:pool_repos] || [],
        uniq: true,
        do: {repo, pool_size(repo), m.event_name}
  end

  # Ecto's default when unset is 10; a value passed to start_link is not seen.
  defp pool_size(repo) do
    repo.config()[:pool_size] || 10
  catch
    _, _ -> 10
  end

  @doc """
  Samples each repo. A repo that is not started, or whose pool has died,
  records nothing for that sample: :telemetry_poller removes a measurement
  that raises.
  """
  def measure(repos) do
    for {repo, size, event} <- repos do
      try do
        pools = DBConnection.get_connection_metrics(Ecto.Adapter.lookup_meta(repo).pid)
        :telemetry.execute(event, sample(size, pools), %{repo: inspect(repo)})
      catch
        _, _ -> :ok
      end
    end

    :ok
  end

  @doc "Busy and queued from `DBConnection.get_connection_metrics/1`'s per-pool maps."
  def sample(size, pools) do
    ready = Enum.sum_by(pools, & &1.ready_conn_count)
    %{busy: max(size - ready, 0), queue: Enum.sum_by(pools, & &1.checkout_queue_length)}
  end
end
