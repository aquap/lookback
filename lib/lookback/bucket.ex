defmodule Lookback.Bucket do
  @moduledoc false
  # An aggregate of one or more closed minutes for one series, in the metric's
  # unit, and its conversion to a row.

  alias Lookback.Recorder

  # `q` holds quantiles known only as values (rebuilt from rows on disk); they
  # merge by taking the maximum, the same rule the read path uses.
  defstruct count: 0, sum: 0, min: nil, max: nil, last: nil, hist: nil, q: nil, coverage: 0

  @quantiles [p50: 0.5, p90: 0.9, p99: 0.99, p999: 0.999]

  @doc "Reads and resets one half of a series' arrays. `half` is 0 or 1."
  def take(spec, {counters, atomics, scale, _id}, half, last) do
    size = Recorder.half_size(spec)
    base = half * size

    # An add raises count first, so a half whose count reads 0 holds nothing
    # yet; anything added after this read is kept for the next one.
    [count, sum | hist] =
      case take_slot(counters, base + 1) do
        0 -> [0, 0]
        count -> [count | for(i <- 2..size, do: take_slot(counters, base + i))]
      end

    {min_s, max_s} = Recorder.sentinels()
    min = :atomics.exchange(atomics, half * 2 + 1, min_s)
    max = :atomics.exchange(atomics, half * 2 + 2, max_s)
    unit = &(&1 / scale * spec.ratio)

    %__MODULE__{
      count: count,
      sum: unit.(sum),
      min: if(min != min_s, do: unit.(min)),
      max: if(max != max_s, do: unit.(max)),
      last: if(spec.kind == :last_value, do: last && last * spec.ratio),
      hist: if(spec.histogram && hist != [], do: List.to_tuple(hist)),
      coverage: 1
    }
  end

  # Subtract what was read rather than zeroing, so an add that lands between
  # the read and the reset is kept for the next read of this half.
  defp take_slot(counters, i) do
    v = :counters.get(counters, i)
    :counters.sub(counters, i, v)
    v
  end

  @doc "Merges two aggregates; `nil` is the empty aggregate."
  def merge(nil, b), do: b
  def merge(a, nil), do: a

  def merge(a, b) do
    %__MODULE__{
      count: a.count + b.count,
      sum: a.sum + b.sum,
      min: pick(a.min, b.min, &min/2),
      max: pick(a.max, b.max, &max/2),
      last: b.last || a.last,
      hist: merge_hist(a.hist, b.hist),
      q: merge_q(a.q, b.q),
      coverage: a.coverage + b.coverage
    }
  end

  @doc "An aggregate rebuilt from a row read back from disk."
  def from_row(row, kind) do
    %__MODULE__{
      count: trunc(Map.get(row, :count) || 0),
      sum: Map.get(row, :sum) || 0,
      min: Map.get(row, :min),
      max: Map.get(row, :max),
      last: Map.get(row, :last),
      q: if(kind == :distribution, do: Map.take(row, Keyword.keys(@quantiles))),
      coverage: row.coverage
    }
  end

  defp merge_q(nil, b), do: b
  defp merge_q(a, nil), do: a
  defp merge_q(a, b), do: Map.merge(a, b, fn _k, x, y -> pick(x, y, &max/2) end)

  defp pick(nil, b, _f), do: b
  defp pick(a, nil, _f), do: a
  defp pick(a, b, f), do: f.(a, b)

  defp merge_hist(nil, b), do: b
  defp merge_hist(a, nil), do: a

  defp merge_hist(a, b) do
    :lists.zipwith(&+/2, Tuple.to_list(a), Tuple.to_list(b)) |> List.to_tuple()
  end

  @doc """
  The row for an aggregate of `kind`. `histogram` is `{min, gamma, buckets}` in
  the metric unit; coverage is capped at `minutes`, the bucket's length.
  """
  def row(%__MODULE__{} = b, kind, histogram, minutes) do
    b |> fields(kind, histogram) |> Map.put(:coverage, min(b.coverage, minutes))
  end

  defp fields(b, :counter, _histogram), do: %{count: b.count}
  defp fields(b, :sum, _histogram), do: %{sum: b.sum}
  defp fields(b, :last_value, _histogram), do: %{last: b.last, min: b.min, max: b.max}
  defp fields(b, :summary, _histogram), do: %{count: b.count, sum: b.sum, min: b.min, max: b.max}

  defp fields(b, :distribution, histogram) do
    quantiles =
      b.hist
      |> quantiles(histogram)
      |> Map.merge(b.q || %{}, fn _name, x, y -> pick(x, y, &max/2) end)

    Map.merge(fields(b, :summary, histogram), quantiles)
  end

  @doc """
  The quantiles of a histogram in one pass, each as the midpoint estimate of
  its bucket: `%{p50: v, ...}`, or nil values for an empty histogram.
  """
  def quantiles(nil, _histogram), do: Map.new(@quantiles, fn {name, _} -> {name, nil} end)

  def quantiles(hist, {min, gamma, _buckets}) do
    counts = Tuple.to_list(hist)

    case Enum.sum(counts) do
      0 ->
        quantiles(nil, nil)

      total ->
        ranks = for {name, q} <- @quantiles, do: {name, q * total}
        walk(counts, 0, 0, ranks, %{}, &(2 * gamma ** &1 / (gamma + 1) * min))
    end
  end

  defp walk(_counts, _i, _acc, [], found, _value), do: found

  defp walk([c | counts], i, acc, ranks, found, value) do
    acc = acc + c
    {hit, ranks} = Enum.split_while(ranks, fn {_, rank} -> acc >= rank end)
    found = Enum.reduce(hit, found, fn {name, _}, found -> Map.put(found, name, value.(i)) end)
    walk(counts, i + 1, acc, ranks, found, value)
  end

  @doc """
  For a last_value series, a minute with no samples takes the last value
  carried from before as its min and max; a sampled minute keeps its own.
  """
  def sample_last(%__MODULE__{last: v, min: nil} = b) when v != nil, do: %{b | min: v, max: v}
  def sample_last(b), do: b
end
