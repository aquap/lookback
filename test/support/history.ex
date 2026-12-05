defmodule Lookback.Test.History do
  @moduledoc false
  # Writes synthetic closed rows through Lookback's real write path.

  @doc """
  Writes one row per `step`-aligned bucket in `range` for the series
  `metric` + `tags`; `fun` receives the bucket start and returns the row.
  """
  def write(lookback, metric, tags, step, first..last//_, fun) do
    from = div(first, step) * step

    from..last//step
    |> Enum.map(&{metric, tags, step, &1, fun.(&1)})
    |> Enum.chunk_every(1_000)
    |> Enum.each(&(:ok = Lookback.Flusher.put(lookback, &1)))
  end
end
