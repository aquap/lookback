defmodule Lookback.Test.Zones do
  @moduledoc false
  # Time zones for tests, since Elixir ships only UTC. Test/Amsterdam is UTC+1,
  # plus an hour from the last Sunday of March to the last Sunday of October,
  # 01:00 UTC; Test/Kolkata is UTC+05:30 all year.
  @behaviour Calendar.TimeZoneDatabase

  @zones ["Test/Amsterdam", "Test/Kolkata"]

  @impl true
  def time_zone_period_from_utc_iso_days({days, {parts, ppd}}, zone) when zone in @zones,
    do: {:ok, period(zone, days * 86_400 + div(parts * 86_400, ppd) - 62_167_219_200)}

  def time_zone_period_from_utc_iso_days(_, _), do: {:error, :time_zone_not_found}

  @impl true
  def time_zone_periods_from_wall_datetime(naive, zone) when zone in @zones do
    wall = DateTime.to_unix(DateTime.from_naive!(naive, "Etc/UTC"))
    {:ok, period(zone, wall - period(zone, wall).utc_offset)}
  end

  def time_zone_periods_from_wall_datetime(_, _), do: {:error, :time_zone_not_found}

  defp period("Test/Kolkata", _t), do: %{utc_offset: 19_800, std_offset: 0, zone_abbr: "IST"}

  defp period("Test/Amsterdam", t) do
    %{year: y} = DateTime.from_unix!(t)
    summer? = t >= switch(y, 3) and t < switch(y, 10)
    %{utc_offset: 3_600, std_offset: if(summer?, do: 3_600, else: 0), zone_abbr: "CET"}
  end

  defp switch(year, month) do
    last = Date.end_of_month(Date.new!(year, month, 1))
    sunday = Date.add(last, -rem(Date.day_of_week(last), 7))
    DateTime.to_unix(DateTime.new!(sunday, ~T[01:00:00]))
  end
end
