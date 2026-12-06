defmodule Lookback.Days do
  @moduledoc false
  # Local midnights in a time zone, as Unix seconds. A day across a daylight
  # saving change is 23 or 25 hours long.

  require Logger

  @doc "The zone if the host's time zone database knows it, else UTC with a warning."
  def zone(nil), do: "Etc/UTC"

  def zone(tz) do
    case DateTime.now(tz) do
      {:ok, _} ->
        tz

      {:error, reason} ->
        Logger.warning(
          "Lookback cannot use time zone #{inspect(tz)} (#{inspect(reason)}); days start at 00:00 UTC. " <>
            "Zones other than UTC need a time zone database such as tzdata."
        )

        "Etc/UTC"
    end
  end

  @doc "The zone's standard UTC offset in seconds, without daylight saving."
  def offset("Etc/UTC"), do: 0

  def offset(tz) do
    {:ok, now} = DateTime.now(tz)
    now.utc_offset
  end

  @doc """
  Bucket starts every `days` days from the local midnight at or before `from`,
  through the first one at or after `to`.
  """
  def bounds(tz, from, to, days) do
    date = from |> DateTime.from_unix!() |> DateTime.shift_zone!(tz) |> DateTime.to_date()

    date
    |> Stream.iterate(&Date.add(&1, days))
    |> Stream.map(&midnight(&1, tz))
    |> Enum.reduce_while([], fn t, acc ->
      if t >= to, do: {:halt, [t | acc]}, else: {:cont, [t | acc]}
    end)
    |> Enum.reverse()
  end

  # A zone that skips midnight starts the day at the first time after the gap.
  defp midnight(date, tz) do
    case DateTime.new(date, ~T[00:00:00], tz) do
      {:ok, dt} -> DateTime.to_unix(dt)
      {:ambiguous, dt, _} -> DateTime.to_unix(dt)
      {:gap, _, dt} -> DateTime.to_unix(dt)
    end
  end
end
