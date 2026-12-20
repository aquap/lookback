defmodule Lookback.Warnings do
  @moduledoc false
  # Active warnings, kept in the instance's meta table. Each code is logged and
  # emitted as [:lookback, :warning] once until it clears.

  require Logger

  @messages %{
    ephemeral_path: "the storage path is not persistent; set :path to a persistent volume",
    storage_unwritable:
      "the storage directory is not writable or the disk is full; recording resumes when it is",
    series_cap:
      "a metric reached its series cap; remove the unbounded tag or raise its :max_series",
    global_cap: "all metrics together reached :max_series; raise it or reduce tags",
    unknown_route:
      "a route tag is not one of the router's routes; tag by route, not by request path",
    handler_error: "the telemetry handler raised and the event was skipped",
    clock_step:
      "the wall clock stepped; after a step back, events are added to the open minute until the clock passes the last closed one; after a step forward, the skipped minutes have no rows",
    flusher_late:
      "Lookback handled a minute boundary late, so events from the late seconds were counted in the minute before; the Flusher was blocked or the VM overloaded",
    no_os_mon: "host metrics need :os_mon in extra_applications",
    definition_changed:
      "a metric's definition changed; its old history is kept under the old definition",
    value_clamped: "distribution values fell outside :range; widen :range for that metric",
    series_skipped:
      "series files could not be read at boot, because they are corrupt or were written by a newer version of Lookback (those are set aside as <id>.v<version>.lkb until an upgrade); their history is not shown, and they are deleted once older than the longest tier, like any series",
    events_skipped:
      "events.log has markers that could not be read at boot, usually because their data holds an atom that does not exist yet; those markers are not shown"
  }

  @doc """
  Raises `code`; returns true when it was not already active. Raising an
  active warning updates when it was last seen and adds new entries to the
  list values of its details, such as the metrics that tripped it; other
  details keep their first value.
  """
  def raise(table, code, details \\ %{}) when is_map_key(@messages, code) do
    now = System.os_time(:second)

    case :ets.lookup(table, {:warning, code}) do
      [] ->
        :ets.insert(table, {{:warning, code}, now, now, details})
        message = @messages[code]
        Logger.warning("Lookback #{code}: #{message} #{inspect(details)}")

        :telemetry.execute([:lookback, :warning], %{}, %{
          code: code,
          message: message,
          details: details
        })

        true

      [{key, since, _last, old}] ->
        :ets.insert(table, {key, since, now, Map.merge(old, details, &merge/3)})
        false
    end
  end

  defp merge(_key, old, new) when is_list(old) and is_list(new), do: Enum.uniq(old ++ new)
  defp merge(_key, old, _new), do: old

  def clear(table, code), do: :ets.delete(table, {:warning, code})

  def list(table) do
    for {{:warning, code}, since, last, details} <-
          :ets.match_object(table, {{:warning, :_}, :_, :_, :_}) do
      %{code: code, message: @messages[code], since: since, last_seen: last, details: details}
    end
  end
end
