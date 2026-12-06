defmodule Lookback.Chart do
  @moduledoc false
  # Builds the payload one chart needs for a time window: rows of the finest
  # tier that covers the window, merged into at most @buckets display buckets.
  # Each display bucket is sent as a low and a high value, so spikes and troughs
  # both survive; when a bucket holds one row it is sent as one point.

  @buckets 500

  @columns %{
    counter: [:rate],
    sum: [:sum],
    last_value: [:last, :min, :max],
    summary: [:mean, :min, :max],
    distribution: [:min, :p50, :p90, :p99, :p999, :mean, :max]
  }

  def columns(kind), do: @columns[kind]

  @doc "Step of the finest tier whose span reaches back to `from`, or the coarsest."
  def tier(tiers, from, now) do
    Enum.find(tiers, List.last(tiers), &(now - &1.step * &1.length <= from)).step
  end

  @doc """
  Payload for the series `headers` (all of one metric) over `[from, to)`.
  `:tier_from` picks the tier as if the window started there, so a compared
  window and the current one share a tier and bucket grid.
  """
  def payload(config, headers, from, to, now, opts \\ []) do
    [first | _] = headers
    step = tier(first.tiers, Keyword.get(opts, :tier_from, from), now)
    width = step * max(1, ceil((to - from) / step / @buckets))
    from = div(from, width) * width
    kind = first.kind
    rows = for h <- headers, do: {h.tags, Lookback.store(config, :range, [h, step, from, to])}

    rows =
      if opts[:total] && length(rows) > 1,
        do: [{%{}, total(Enum.map(rows, &elem(&1, 1)))} | rows],
        else: rows

    series =
      for {tags, rows} <- rows do
        groups =
          rows
          |> Enum.chunk_by(fn {t, _} -> div(t - from, width) end)
          |> Enum.map(fn group -> for {_t, row} <- group, row, do: row end)

        %{
          label: label(tags),
          tags: tags,
          cols: Map.new(columns(kind), &{&1, column(groups, kind, &1, width == step)}),
          coverage: coverage(groups, step),
          count: count(kind, groups),
          sum: sum(kind, groups)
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

  # One value per display bucket when a bucket is one row, else its low and high.
  defp column(groups, kind, col, single?) do
    Enum.flat_map(groups, fn rows ->
      values = if enough?(col, rows), do: for(r <- rows, v = value(kind, col, r), do: v), else: []

      case {values, single?} do
        {[], true} -> [nil]
        {[], false} -> [nil, nil]
        {[v], true} -> [round3(v)]
        {vs, false} -> [round3(Enum.min(vs)), round3(Enum.max(vs))]
      end
    end)
  end

  # Quantiles from too few samples are noise: a p99 needs 100, a p99.9 1,000.
  @min_samples %{p99: 100, p999: 1_000}

  defp enough?(col, rows) do
    case @min_samples[col] do
      nil -> true
      min -> Enum.sum_by(rows, &trunc(&1[:count] || 0)) >= min
    end
  end

  # Counter rows of several series summed per timestamp, as one series "all".
  defp total(series) do
    series
    |> Enum.concat()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort()
    |> Enum.map(fn {t, rows} ->
      case Enum.reject(rows, &is_nil/1) do
        [] ->
          {t, nil}

        rows ->
          {t,
           %{
             count: Enum.sum_by(rows, & &1.count),
             coverage: Enum.max_by(rows, & &1.coverage).coverage
           }}
      end
    end)
  end

  # Samples in the window, or events for a counter.
  defp count(kind, groups) when kind in [:distribution, :summary, :counter],
    do: Enum.sum_by(groups, fn rows -> Enum.sum_by(rows, &trunc(&1[:count] || 0)) end)

  defp count(_kind, _groups), do: nil

  # Total of the values in the window (mean x count), exact.
  defp sum(kind, groups) when kind in [:distribution, :summary],
    do: Enum.sum_by(groups, fn rows -> Enum.sum_by(rows, &(&1[:sum] || 0)) end)

  defp sum(_kind, _groups), do: nil

  # Covered fraction of each display bucket's rows, nil where it has none.
  defp coverage(groups, step) do
    for rows <- groups do
      if rows != [],
        do: Float.round(Enum.sum_by(rows, & &1.coverage) / (length(rows) * div(step, 60)), 2)
    end
  end

  defp value(_kind, _col, nil), do: nil
  defp value(:counter, :rate, %{count: c, coverage: cov}) when cov > 0, do: c / (cov * 60)

  defp value(kind, :mean, %{count: c, sum: s}) when kind in [:summary, :distribution] and c > 0,
    do: s / c

  defp value(_kind, col, _row) when col in [:rate, :mean], do: nil
  defp value(_kind, col, row), do: Map.get(row, col)

  @doc false
  def round3(nil), do: nil
  def round3(v) when v == 0, do: 0.0

  def round3(v) do
    digits = 2 - floor(:math.log10(abs(v)))

    if digits >= 0,
      do: Float.round(v / 1, min(digits, 15)),
      else: round(v / 10 ** -digits) * 10.0 ** -digits
  end

  @doc """
  The payload for `[from, to)` with a compared window `shift` seconds
  earlier under `:compare`, both on one tier and one grid: the shift is
  rounded to whole display buckets.
  """
  def compared(config, headers, from, to, now, shift, opts \\ []) do
    opts = [tier_from: from - shift] ++ opts
    main = payload(config, headers, from, to, now, opts)
    width = if main.step == main.tier, do: main.step, else: 2 * main.step
    shift = max(1, round(shift / width)) * width
    old = payload(config, headers, main.start - shift, to - shift, now, opts)
    Map.put(main, :compare, %{label: nil, shift: shift, series: old.series})
  end

  @doc """
  Series in rank order, each with its `:change` against the compared window
  (nil without compare). "all" comes first. Without compare, distributions
  and summaries rank by total time, counters by total count and other kinds
  by the mean of `col`; with compare, by the size of the change in `col`
  (new series first), series without a change following by total.
  """
  def rank(payload, col) do
    old = Map.new((payload[:compare] || %{series: []}).series, &{&1.label, &1})
    col = {col, payload.step != payload.tier}

    payload.series
    |> Enum.map(fn s ->
      Map.put(s, :change, if(payload[:compare], do: change(payload.kind, s, old[s.label], col)))
    end)
    |> Enum.sort_by(&{&1.label != "all", rank_change(&1.change), -total(payload.kind, &1, col)})
  end

  def rank_name(payload, compare) do
    cond do
      payload[:compare] -> "by change vs #{compare}"
      payload.kind in [:distribution, :summary] -> "by total time"
      payload.kind == :counter -> "by total"
      true -> "by mean"
    end
  end

  defp total(kind, s, _col) when kind in [:distribution, :summary], do: s.sum || 0
  defp total(:counter, s, _col), do: s.count || 0
  defp total(_kind, s, col), do: mean_or_nil(drawn(s, col)) || 0

  @doc """
  Relative change of `col`'s mean (`{column, paired?}`), or of the total for
  a counter: :new when the compared value is zero, nil without values in both.
  """
  def change(:counter, s, old, _col), do: relative(s.count, old && old.count)

  def change(_kind, s, old, col),
    do: relative(mean_or_nil(drawn(s, col)), old && mean_or_nil(drawn(old, col)))

  @doc "The values a column draws: each bucket's high when buckets are paired."
  def drawn(s, {col, false}), do: s.cols[col]
  def drawn(s, {col, true}), do: s.cols[col] |> Enum.drop(1) |> Enum.take_every(2)

  defp relative(now, then) when is_number(now) and is_number(then) do
    cond do
      then != 0 -> (now - then) / then
      now != 0 -> :new
      true -> nil
    end
  end

  defp relative(_now, _then), do: nil

  # New series first, then the largest change either way, then no change.
  defp rank_change(nil), do: {2, 0}
  defp rank_change(:new), do: {0, 0}
  defp rank_change(change), do: {1, -abs(change)}

  @doc false
  def mean_or_nil(values) do
    case Enum.reject(values || [], &is_nil/1) do
      [] -> nil
      vs -> Enum.sum(vs) / length(vs)
    end
  end
end
