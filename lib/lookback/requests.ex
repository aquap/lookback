defmodule Lookback.Requests do
  @moduledoc false
  # Queries and database time per request. At router_dispatch.start an
  # :atomics ref goes into the request process's dictionary; each repo query
  # adds 1 and its total_time to it. A query in a task (Ecto runs preloads of
  # several associations in parallel tasks) finds the ref in the dictionary of
  # the first pid in its $callers. At router_dispatch.stop or .exception the
  # totals are emitted as [:lookback, :request, :stop], which the
  # "phoenix.request.*" distributions record by route.

  @key {__MODULE__, :totals}
  @router [:phoenix, :router_dispatch]

  @doc "Attaches the handlers for `query_events`; returns their ids."
  def attach(name, query_events) do
    ids =
      for {suffix, events, fun} <- [
            {:router, Enum.map([:start, :stop, :exception], &(@router ++ [&1])),
             &__MODULE__.handle_router/4},
            {:queries, query_events, &__MODULE__.handle_query/4}
          ] do
        id = {name, __MODULE__, suffix}
        :telemetry.detach(id)
        :ok = :telemetry.attach_many(id, events, fun, nil)
        id
      end

    ids
  end

  def handle_router([_, _, :start], _measurements, _metadata, _config) do
    Process.put(@key, :atomics.new(2, signed: false))
  end

  def handle_router(_event, _measurements, metadata, _config) do
    case Process.delete(@key) do
      nil ->
        :ok

      ref ->
        measurements = %{queries: :atomics.get(ref, 1), db_time: :atomics.get(ref, 2)}
        :telemetry.execute([:lookback, :request, :stop], measurements, metadata)
    end
  end

  # A raising handler is detached by telemetry; a float total_time from
  # another adapter would raise in :atomics.add.
  def handle_query(_event, measurements, _metadata, _config) do
    case totals() do
      nil ->
        :ok

      ref ->
        :atomics.add(ref, 1, 1)
        :atomics.add(ref, 2, max(measurements[:total_time] || 0, 0))
    end
  catch
    _, _ -> :ok
  end

  defp totals do
    with nil <- Process.get(@key),
         [caller | _] <- Process.get(:"$callers"),
         {{:dictionary, @key}, ref} when is_reference(ref) <-
           Process.info(caller, {:dictionary, @key}) do
      ref
    else
      ref when is_reference(ref) -> ref
      _ -> nil
    end
  end
end
