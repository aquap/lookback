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

    days =
      days(
        config,
        width,
        step,
        max(from, now - span(Enum.map(first.tiers, &{&1.step, &1.length}))),
        min(to, now + 86_400)
      )

    window_from = from

    {from, width} =
      if days,
        do: {hd(days), 86_400 * ceil(width / 86_400)},
        else: {grid(from, first.offset, step, width), width}

    kind = first.kind
    # Rows are written once their minute closes: later time isn't missing yet.
    cap = Lookback.Header.start(first, step, Keyword.get(opts, :closed_until, now))
    last = min(Lookback.Header.start(first, step, to + step - 1), cap)
    # Time before the oldest kept rows counts too, though day buckets start there.
    expected = div(max(0, last - min(from, window_from)), 60)
    range = &Lookback.store(config, :range, [&1, step, from, to])
    rows = for h <- headers, do: {h.tags, range.(h)}

    # A series has no rows before its first event, though Lookback was recording.
    recorded =
      case opts[:recorded] do
        %{tiers: tiers} = h ->
          if Enum.any?(tiers, &(&1.step == step)), do: minutes(range.(h), step, cap), else: 0

        nil ->
          0
      end

    rows =
      if opts[:total] && length(rows) > 1,
        do: [{%{}, total(Enum.map(rows, &elem(&1, 1)))} | rows],
        else: rows

    series =
      for {tags, rows} <- rows do
        groups =
          rows
          |> group(days, from, width)
          |> Enum.map(fn group -> for {_t, row} <- group, row, do: row end)

        %{
          label: label(tags),
          tags: tags,
          cols: Map.new(columns(kind), &{&1, column(groups, kind, &1, width == step)}),
          coverage: coverage(groups, step),
          minutes: max(minutes(rows, step, cap), recorded),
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
      series: series,
      expected: expected
    }
    |> then(&if(days, do: Map.put(&1, :starts, Enum.drop(days, -1)), else: &1))
  end

  # Display buckets of whole days start at local midnight in the configured
  # zone, so a bucket is 23 or 25 hours across a daylight saving change.
  # Only the stored span is split into days: a zoom can send any number.
  defp days(config, width, step, from, to)
       when width >= 43_200 and rem(86_400, step) == 0 and from < to do
    tz = Map.get(config, :timezone, "Etc/UTC")
    Lookback.Days.bounds(tz, from, to, min(ceil(width / 86_400), ceil((to - from) / 86_400)))
  end

  defp days(_config, _width, _step, _from, _to), do: nil

  # Display buckets of several rows start on the rows' grid.
  defp grid(from, offset, step, width) do
    o = Integer.mod(offset, step)
    Integer.floor_div(from - o, width) * width + o
  end

  defp group(rows, nil, from, width),
    do: Enum.chunk_by(rows, fn {t, _} -> div(t - from, width) end)

  defp group([], _days, _from, _width), do: []

  defp group(rows, [_ | ends], _from, _width) do
    {groups, last, _} =
      Enum.reduce(rows, {[], [], ends}, fn {t, _} = row, {groups, acc, ends} ->
        case ends do
          [e | rest] when t >= e -> skip(row, [Enum.reverse(acc) | groups], rest)
          _ -> {groups, [row | acc], ends}
        end
      end)

    Enum.reverse([Enum.reverse(last) | groups])
  end

  defp skip({t, _} = row, groups, [e | rest]) when t >= e, do: skip(row, [[] | groups], rest)
  defp skip(row, groups, ends), do: {groups, [row], ends}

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

  # Minutes recorded in rows that end by `cap`.
  defp minutes(rows, step, cap),
    do: Enum.sum(for {t, row} <- rows, row, t + step <= cap, do: min(row.coverage, div(step, 60)))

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

  @doc """
  Puts each series' window share. `basis` comes from `Lookback.Metrics.share/1`;
  `counts` takes a metric name, or `{name, status_class}`, and returns its
  window counts by route.
  """
  def share(payload, nil, _counts), do: payload

  def share(payload, :total, _counts) do
    total = Enum.sum(for s <- payload.series, s.label != "all", do: s.count || 0)

    payload
    |> Map.put(:total, total)
    |> put_shares(fn s -> s.label != "all" && {s.count, total} end)
  end

  def share(payload, %{label: label, class: class, of: of, over: over}, counts) do
    sum = fn names, s, route ->
      Enum.sum(
        for n <- names, do: if(n == :self, do: s.count || 0, else: Map.get(counts.(n), route, 0))
      )
    end

    payload
    |> Map.put(:share_label, label)
    |> put_shares(fn s ->
      route = s.tags["route"]

      route && (class == nil or s.tags["status_class"] in [nil, class]) &&
        {sum.(of, s, route), sum.(over, s, route)}
    end)
  end

  defp put_shares(payload, fraction) do
    update_in(payload.series, fn series ->
      for s <- series do
        share =
          case fraction.(s) do
            {n, d} when is_integer(n) and is_integer(d) and d > 0 -> n / d
            _ -> nil
          end

        Map.put(s, :share, share)
      end
    end)
  end

  # By default "all" plus the highest ranked, up to 10 lines.
  @shown 10

  # Default measure per kind on charts with several series; series rank by it.
  @default_measure %{distribution: "p99", summary: "mean", last_value: "last"}

  @doc """
  Keeps the `chosen` labels, or "all" and the top ranked when `nil`, in rank
  order. Returns `{payload, ranked labels}`.
  """
  def choose(payload, chosen, compare) do
    ranked = payload |> rank(rank_column(payload)) |> Enum.map(& &1.label)
    chosen = chosen || Enum.take(ranked, @shown)
    order = ranked |> Enum.with_index() |> Map.new()

    keep =
      &(&1
        |> Enum.filter(fn s -> s.label in chosen end)
        |> Enum.sort_by(fn s -> order[s.label] end))

    payload =
      payload
      |> Map.update!(:series, keep)
      |> Map.put(:rank, rank_name(payload, compare))
      |> then(fn p -> if p[:compare], do: update_in(p.compare.series, keep), else: p end)

    {payload, ranked}
  end

  @doc """
  The kind's default measure column. Series rank by it, so rows keep their
  place when one of them switches measure.
  """
  def rank_column(payload) do
    Enum.find(
      payload.columns,
      hd(payload.columns),
      &(Atom.to_string(&1) == @default_measure[payload.kind])
    )
  end

  @doc """
  With several series each row keeps one measure: from `chosen` (label, or
  `"*"` for all, to measure name), else the kind's default. A measure a series
  has no value for in the window is unavailable for it; a series with values
  in other measures but none in its chosen one is sparse.
  """
  def measure(%{series: [_, _ | _], columns: [_, _ | _] = columns} = payload, chosen) do
    default = @default_measure[payload.kind]
    has? = fn s, c -> Enum.any?(s.cols[c], &(&1 != nil)) end

    keep = fn series ->
      for s <- series do
        name = Map.get(chosen, s.label, Map.get(chosen, "*", default))
        col = Enum.find(columns, hd(columns), &(Atom.to_string(&1) == name))
        available = for c <- columns, has?.(s, c), do: Atom.to_string(c)

        stats =
          Map.new(columns, fn c ->
            case Enum.reject(s.cols[c], &is_nil/1) do
              [] -> {Atom.to_string(c), nil}
              vs -> {Atom.to_string(c), [List.last(vs), Enum.max(vs)]}
            end
          end)

        %{s | cols: Map.take(s.cols, [col])}
        |> Map.merge(%{
          measure: col,
          available: available,
          stats: stats,
          sparse: available != [] and not has?.(s, col)
        })
      end
    end

    payload
    |> Map.merge(%{measures: Enum.map(columns, &Atom.to_string/1), default: default})
    |> Map.update!(:series, keep)
    |> then(fn p -> if p[:compare], do: update_in(p.compare.series, keep), else: p end)
  end

  def measure(payload, _chosen), do: payload

  @doc """
  The longest window a compare can use: the compared window, `shift` seconds
  earlier (or the window's own length for `:window`), must stay inside the
  longest tier, `[{step, rows}]`.
  """
  def max_compare_window(tiers, :window), do: div(span(tiers), 2)
  def max_compare_window(tiers, shift), do: span(tiers) - shift

  defp span(tiers), do: tiers |> Enum.map(fn {step, rows} -> step * rows end) |> Enum.max()
end
