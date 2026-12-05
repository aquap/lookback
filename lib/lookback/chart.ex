defmodule Lookback.Chart do
  @moduledoc false
  # Builds the payload one chart needs for a time window: rows of the finest
  # tier that covers the window, merged into at most @buckets display buckets.
  # Each display bucket is sent as a low and a high value, so spikes and troughs
  # both survive; when a bucket holds one row it is sent as one point.

  alias Lookback.Store

  @buckets 500

  @columns %{
    counter: [:rate],
    sum: [:sum],
    last_value: [:last, :min, :max],
    summary: [:mean, :min, :max],
    distribution: [:p50, :p90, :p99, :p999]
  }

  def columns(kind), do: @columns[kind]

  @doc "Step of the finest tier whose span reaches back to `from`, or the coarsest."
  def tier(tiers, from, now) do
    Enum.find(tiers, List.last(tiers), &(now - &1.step * &1.length <= from)).step
  end

  @doc """
  Payload for the series `headers` (all of one metric) over `[from, to)`.
  `labels` maps a header id to its legend label.
  """
  def payload(dir, headers, from, to, now) do
    [first | _] = headers
    step = tier(first.tiers, from, now)
    width = step * max(1, ceil((to - from) / step / @buckets))
    from = div(from, width) * width
    kind = first.kind

    series =
      for h <- headers do
        rows = Store.File.range(dir, h, step, from, to)

        %{
          label: label(h.tags),
          cols: Map.new(columns(kind), &{&1, column(rows, kind, &1, from, width, step)})
        }
      end

    %{
      tier: step,
      start: from,
      step: if(width == step, do: step, else: div(width, 2)),
      kind: kind,
      columns: columns(kind),
      series: series
    }
  end

  defp label(tags) when tags == %{}, do: "all"
  defp label(tags), do: tags |> Enum.sort() |> Enum.map_join(" ", fn {_k, v} -> v end)

  defp column(rows, kind, col, _from, step, step),
    do: Enum.map(rows, fn {_t, row} -> round3(value(kind, col, row)) end)

  defp column(rows, kind, col, from, width, _step) do
    rows
    |> Enum.chunk_by(fn {t, _} -> div(t - from, width) end)
    |> Enum.flat_map(fn group ->
      case for {_t, row} <- group, v = value(kind, col, row), v != nil, do: v do
        [] -> [nil, nil]
        values -> [round3(Enum.min(values)), round3(Enum.max(values))]
      end
    end)
  end

  defp value(_kind, _col, nil), do: nil
  defp value(:counter, :rate, %{count: c, coverage: cov}) when cov > 0, do: c / (cov * 60)
  defp value(:summary, :mean, %{count: c, sum: s}) when c > 0, do: s / c
  defp value(_kind, col, _row) when col in [:rate, :mean], do: nil
  defp value(_kind, col, row), do: Map.get(row, col)

  defp round3(nil), do: nil
  defp round3(v) when v == 0, do: 0.0

  defp round3(v) do
    digits = 2 - floor(:math.log10(abs(v)))

    if digits >= 0,
      do: Float.round(v / 1, min(digits, 15)),
      else: round(v / 10 ** -digits) * 10.0 ** -digits
  end
end
