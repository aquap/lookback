defmodule Lookback.Chart do
  @moduledoc false
  # Builds the payload one chart needs for a time window: rows of the finest
  # tier that covers the window, merged into at most @buckets display buckets.
  # Each display bucket is sent as a low and a high value, so spikes and troughs
  # both survive; when a bucket holds one row it is sent as one point.

  alias Lookback.Bucket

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
        else: {held(grid(from, first.offset, step, width), first, step, width, to), width}

    kind = first.kind
    round = if Keyword.get(opts, :round, true), do: &round3/1, else: & &1

    {rows, recording, closed} =
      read(
        config,
        headers,
        step,
        from,
        to,
        Keyword.put(opts, :closed_until, opts[:closed_until] || now)
      )

    rows =
      if opts[:total] && length(rows) > 1,
        do: [{%{}, total(Enum.map(rows, &elem(&1, 1)))} | rows],
        else: rows

    # Totals and coverage count the slots that start inside the window.
    inside = fn rows -> for {t, row} <- rows, t >= window_from and t < to, do: {t, row} end
    window = inside.(elem(hd(rows), 1))
    closed_in = fn t -> max(0, min(t + step, closed) - t) end

    series =
      for {tags, rows} <- rows do
        groups = for g <- group(rows, days, from, width), do: for({_t, row} <- g, row, do: row)
        counted = for {_t, row} <- inside.(rows), row, do: row

        %{
          label: label(tags),
          tags: tags,
          cols: Map.new(columns(kind), &{&1, column(groups, kind, &1, width == step, round)}),
          count: count(kind, counted),
          sum: sum(kind, counted)
        }
      end

    %{
      tier: step,
      start: from,
      # Each display bucket is a low and a high value unless it is one row.
      # `step` alone cannot say so: a bucket two rows wide has step == tier.
      paired: width != step,
      step: if(width == step, do: step, else: div(width, 2)),
      kind: kind,
      columns: columns(kind),
      series: series,
      coverage: coverage(group(elem(hd(rows), 1), days, from, width), recording, closed_in),
      # Time before the oldest kept rows counts as not recorded too.
      expected: Enum.sum_by(window, &closed_in.(elem(&1, 0))) + max(0, from - window_from),
      recorded: Enum.sum_by(window, fn {t, _} -> min(Map.get(recording, t, 0), closed_in.(t)) end)
    }
    |> then(&if(days, do: Map.put(&1, :starts, Enum.drop(days, -1)), else: &1))
  end

  @doc """
  Rows of tier `step` for each of `headers` over `[from, to)`, as
  `{tags, [{t, row | nil}]}`, with the seconds recorded per slot and the end
  of the last closed minute. Every reader classifies a slot by this one rule:
  a row is its value; no row while Lookback was recording is zero (a row
  with count 0 and nil values); no row otherwise is `nil`, not recording.

  Lookback was recording in a slot when its `lookback.recorded.count` series
  (`opts[:recorded]`) has a row there, whose count is the seconds recorded.
  For time before that series existed, any row of `headers` stands in.
  """
  def read(config, headers, step, from, to, opts) do
    closed = opts[:closed_until] || System.os_time(:second)
    read = &rows(config, &1, step, from, to, closed)
    rows = for h <- headers, do: {h.tags, read.(h)}

    own =
      case opts[:recorded] do
        %{tiers: tiers} = h -> if Enum.any?(tiers, &(&1.step == step)), do: read.(h), else: []
        nil -> []
      end

    recording =
      for {_tags, rows} <- rows, {t, row} <- rows, row, reduce: seconds(own) do
        acc -> Map.put_new(acc, t, min(row.coverage * 60, step))
      end

    kind = hd(headers).kind
    {for({tags, rows} <- rows, do: {tags, fill(rows, recording, kind)}), recording, closed}
  end

  defp seconds(rows), do: for({t, %{count: s}} <- rows, s > 0, into: %{}, do: {t, s})

  defp fill(rows, recording, kind) do
    for {t, row} <- rows do
      case {row, recording[t]} do
        {nil, nil} -> {t, nil}
        {nil, s} -> {t, Map.put(Bucket.row(%Bucket{}, kind, nil, 0), :seconds, s)}
        {row, s} -> {t, Map.put(row, :seconds, s)}
      end
    end
  end

  # A tier's newest bucket is written only when it closes: until then it is
  # merged from the 1-minute rows of its closed minutes.
  defp rows(config, header, step, from, to, closed) do
    rows = Lookback.store(config, :range, [header, step, from, to])
    [%{step: fine} | _] = header.tiers
    open = Lookback.Header.start(header, step, closed)

    with true <- step > fine and closed > open and open >= from and open < to,
         row when row != nil <- merged(config, header, fine, open, closed) do
      List.keyreplace(rows, open, 0, {open, row})
    else
      _ -> rows
    end
  end

  defp merged(config, header, fine, from, to) do
    agg =
      for {_t, row} <- Lookback.store(config, :range, [header, fine, from, to]),
          row,
          reduce: nil,
          do: (agg -> Bucket.merge(agg, Bucket.from_row(row, header.kind)))

    agg && Bucket.row(agg, header.kind, nil, div(to - from, 60))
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
  @doc false
  def grid(from, offset, step, width) do
    o = Integer.mod(offset, step)
    Integer.floor_div(from - o, width) * width + o
  end

  # A grid start no earlier than the oldest slot the tier holds for a window
  # ending at `to`, so the store's rows begin at the first display bucket.
  defp held(from, header, step, width, to) do
    %{length: length} = Enum.find(header.tiers, &(&1.step == step))
    oldest = Lookback.Header.start(header, step, to + step - 1) - length * step
    if from < oldest, do: from + width * ceil((oldest - from) / width), else: from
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
  defp column(groups, kind, col, single?, round) do
    Enum.flat_map(groups, fn rows ->
      values = if enough?(col, rows), do: for(r <- rows, v = value(kind, col, r), do: v), else: []

      case {values, single?} do
        {[], true} -> [nil]
        {[], false} -> [nil, nil]
        {[v], true} -> [round.(v)]
        {vs, false} -> [round.(Enum.min(vs)), round.(Enum.max(vs))]
      end
    end)
  end

  # Quantiles from too few samples are noise: a p99 needs 100, a p99.9 1,000.
  @min_samples %{p99: 100, p999: 1_000}

  @doc false
  def enough?(col, rows) do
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
             seconds: Enum.max_by(rows, & &1.seconds).seconds
           }}
      end
    end)
  end

  # Samples in the window, or events for a counter.
  defp count(kind, rows) when kind in [:distribution, :summary, :counter],
    do: Enum.sum_by(rows, &trunc(&1[:count] || 0))

  defp count(_kind, _rows), do: nil

  # Total of the values in the window (mean x count), exact.
  defp sum(kind, rows) when kind in [:distribution, :summary],
    do: Enum.sum_by(rows, &(&1[:sum] || 0))

  defp sum(_kind, _rows), do: nil

  # Share of each display bucket's closed time that was recorded, nil where
  # none was; buckets with no closed time yet are left off the end.
  defp coverage(groups, recording, closed_in) do
    groups
    |> Enum.map(fn slots ->
      {Enum.sum_by(slots, &closed_in.(elem(&1, 0))),
       Enum.sum_by(slots, fn {t, _} -> min(Map.get(recording, t, 0), closed_in.(t)) end)}
    end)
    |> Enum.take_while(fn {span, _} -> span > 0 end)
    |> Enum.map(fn {span, s} -> if s > 0, do: Float.round(s / span, 2) end)
  end

  @doc false
  def value(_kind, _col, nil), do: nil
  def value(:counter, :rate, %{count: c, seconds: s}) when s > 0, do: c / s

  def value(kind, :mean, %{count: c, sum: s}) when kind in [:summary, :distribution] and c > 0,
    do: s / c

  def value(_kind, col, _row) when col in [:rate, :mean], do: nil

  # A quantile is stored as its histogram bucket's midpoint, which can fall
  # outside the row's exact min and max; the true quantile cannot.
  def value(:distribution, col, %{min: lo, max: hi} = row)
      when col in [:p50, :p90, :p99, :p999] and is_number(lo) and is_number(hi) do
    if v = row[col], do: v |> max(lo) |> min(hi)
  end

  def value(_kind, col, row), do: Map.get(row, col)

  @doc false
  def round3(nil), do: nil
  def round3(v) when v == 0, do: 0.0

  def round3(v) do
    digits = 2 - floor(:math.log10(abs(v)))

    if digits >= 0,
      do: Float.round(v / 1, min(digits, 15)),
      else: round(v / 10 ** -digits) * 10.0 ** -digits
  end

  @rates [{1, "second"}, {60, "minute"}, {3600, "hour"}, {86_400, "day"}]
  # Telemetry.Metrics converts bytes in steps of 1000; they are shown in steps of 1024.
  @bytes %{byte: 1, kilobyte: 1_000, megabyte: 1_000_000}
  @byte_units ~w(B KB MB GB TB)
  @seconds %{nanosecond: 1.0e-9, microsecond: 1.0e-6, millisecond: 1.0e-3, second: 1}
  @time_units [{1, "s"}, {1.0e-3, "ms"}, {1.0e-6, "µs"}]

  @doc """
  Puts each value of a payload built with `round: false` in the unit its
  largest value reads best in, rounded, and that unit's name under `:unit`.
  Counter rates go per second, minute, hour or day, the first where the peak
  reaches 1; bytes go to the largest of B to TB the peak reaches, and times to
  the largest of µs, ms and s. One unit
  covers every series and the compared window, since they share an axis.
  """
  def scale(payload, unit) do
    series = payload.series ++ (payload[:compare] || %{series: []}).series
    values = for s <- series, {_c, vs} <- s.cols, v <- vs, v, do: abs(v)
    {factor, name} = unit(payload.kind, unit, Enum.max(values, fn -> 0 end))
    # Totals of a distribution or summary are in the values' unit, so they scale with them.
    scale = fn series ->
      for s <- series do
        s
        |> Map.put(:cols, scale_cols(s.cols, factor))
        |> Map.put(:sum, s[:sum] && round3(s.sum * factor))
      end
    end

    payload
    |> Map.update!(:series, scale)
    |> then(fn p -> if p[:compare], do: update_in(p.compare.series, scale), else: p end)
    |> Map.put(:unit, name)
  end

  defp scale_cols(cols, factor),
    do: Map.new(cols, fn {c, vs} -> {c, Enum.map(vs, &(&1 && round3(&1 * factor)))} end)

  @doc false
  def unit(:counter, unit, peak) do
    {per, name} =
      if peak == 0,
        do: hd(@rates),
        else: Enum.find(@rates, List.last(@rates), fn {s, _} -> peak * s >= 1 end)

    {per, Enum.join(Enum.reject([unit_name(unit), "per #{name}"], &(&1 == "")), " ")}
  end

  def unit(_kind, unit, peak) when is_map_key(@bytes, unit) do
    bytes = @bytes[unit]
    i = Enum.find(4..0//-1, 0, &(peak * bytes >= 1024 ** &1))
    {bytes / 1024 ** i, Enum.at(@byte_units, i)}
  end

  def unit(_kind, unit, peak) when is_map_key(@seconds, unit) do
    base = @seconds[unit]

    case Enum.find(@time_units, &(peak * base >= elem(&1, 0))) do
      {size, name} -> {base / size, name}
      nil -> {1, unit_name(unit)}
    end
  end

  def unit(_kind, unit, _peak), do: {1, unit_name(unit)}

  defp unit_name(:unit), do: ""
  defp unit_name(unit), do: to_string(unit)

  @doc """
  The payload for `[from, to)` with a compared window `shift` seconds
  earlier under `:compare`, both on one tier and one grid: the shift is
  rounded to whole display buckets.
  """
  def compared(config, headers, from, to, now, shift, opts \\ []) do
    opts = [tier_from: from - shift] ++ opts
    main = payload(config, headers, from, to, now, opts)
    width = if main.paired, do: 2 * main.step, else: main.step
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
    col = {col, payload.paired}

    payload.series
    |> Enum.map(fn s ->
      Map.put(s, :change, if(payload[:compare], do: change(payload.kind, s, old[s.label], col)))
    end)
    # Ties go by label, so rows with equal totals keep their order across refreshes.
    |> Enum.sort_by(
      &{&1.label != "all", rank_change(&1.change), -total(payload.kind, &1, col), &1.label}
    )
  end

  def rank_name(payload, compare) do
    cond do
      payload[:compare] && payload.kind == :counter -> "by change in count vs #{compare}"
      payload[:compare] -> "by change in #{measure_name(rank_column(payload))} vs #{compare}"
      payload.kind in [:distribution, :summary] -> "by total"
      payload.kind == :counter -> "by count"
      true -> "by mean"
    end
  end

  defp measure_name(:p999), do: "p99.9"
  defp measure_name(col), do: Atom.to_string(col)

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
  in other measures but none in its chosen one is sparse. A series with no
  value in the default measure, such as history kept from a summary before a
  metric became a distribution, defaults to its mean when it has one. The
  compared window keeps each series' measure. `choices` is the number of
  series the chart could show, when only some are chosen.
  """
  def measure(payload, chosen, choices \\ 0)

  def measure(%{series: series, columns: [_, _ | _] = columns} = payload, chosen, choices)
      when length(series) > 1 or choices > 1 do
    default = @default_measure[payload.kind]
    has? = fn s, c -> Enum.any?(s.cols[c], &(&1 != nil)) end

    column = fn s ->
      name = Map.get(chosen, s.label, Map.get(chosen, "*"))
      col = Enum.find(columns, hd(columns), &(Atom.to_string(&1) == (name || default)))
      fallback? = name == nil and :mean in columns and has?.(s, :mean) and not has?.(s, col)
      if fallback?, do: :mean, else: col
    end

    cols = Map.new(series, &{&1.label, column.(&1)})

    keep = fn series ->
      for s <- series do
        col = Map.get_lazy(cols, s.label, fn -> column.(s) end)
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

  def measure(payload, _chosen, _choices), do: payload

  @doc """
  The longest window a compare can use: the compared window, `shift` seconds
  earlier (or the window's own length for `:window`), must stay inside the
  longest tier, `[{step, rows}]`.
  """
  def max_compare_window(tiers, :window), do: div(span(tiers), 2)
  def max_compare_window(tiers, shift), do: span(tiers) - shift

  defp span(tiers), do: tiers |> Enum.map(fn {step, rows} -> step * rows end) |> Enum.max()
end
