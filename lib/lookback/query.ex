defmodule Lookback.Query do
  @moduledoc false
  # Lookback.query/2: one metric's window as plain data, built by the page's
  # own code (tier choice, bucket grid, compare shift, low-sample hiding and
  # ranking), so the page and a caller see the same numbers.

  alias Lookback.{Chart, Events, Store}

  @shifts %{previous: :window, week: 7 * 86_400, year: 364 * 86_400}
  @markers [:deploy, :restart, :migration, :mark]
  @min_samples %{p99: 100, p999: 1_000}

  def run(metric, opts) do
    now = System.os_time(:second)
    to = time(opts[:to], now)
    from = time(opts[:from], to - 3_600)

    with {:ok, config, headers, events} <- source(opts),
         {recorded, headers} = recorded(headers),
         config = Map.put(config, :recorded, recorded),
         {:ok, headers} <- pick(headers, metric, opts[:tags]),
         :ok <- compare_fits(headers, opts[:compare], to - from) do
      {:ok, result(metric, config, headers, events, from, to, now, opts)}
    end
  end

  # The compared window must lie inside the longest stored tier.
  defp compare_fits(_headers, nil, _window), do: :ok

  defp compare_fits([h | _], compare, window) do
    tiers = Enum.map(h.tiers, &{&1.step, &1.length})
    max = Chart.max_compare_window(tiers, Map.fetch!(@shifts, compare))
    if window <= max, do: :ok, else: {:error, {:compare_window_too_long, compare, max}}
  end

  defp source(opts) do
    case opts[:dir] do
      nil ->
        name = Keyword.get(opts, :name, Lookback)

        case Lookback.config(name) do
          nil ->
            {:error, :not_running}

          config ->
            {:ok, Map.put(config, :closed_until, closed_until(name)),
             List.wrap(Lookback.recorded(name)) ++ Lookback.headers(name),
             &Lookback.events(&1, &2, name)}
        end

      dir ->
        # Read only: no events log is created and nothing is written.
        headers = for {:ok, h} <- Store.File.headers(dir), do: h
        log = Events.read(dir)
        events = fn from, to -> for {at, _, _} = e <- log, at >= from and at <= to, do: e end
        {:ok, %{store: {Store.File, nil}, dir: dir}, headers, events}
    end
  end

  # The end of the last minute the Flusher wrote; nil (now) before the first.
  defp closed_until(name) do
    case Lookback.closed(name) do
      nil -> nil
      minute -> minute + 60
    end
  end

  # The series of the minutes Lookback recorded, kept out of the metrics.
  defp recorded(headers) do
    name = Lookback.Series.name(Lookback.Series.recorded())

    case Enum.split_with(headers, &(&1.name == name)) do
      {[h | _], headers} -> {h, headers}
      {[], headers} -> {nil, headers}
    end
  end

  # The series of `metric` matching `tags`, of the kind most recently created
  # under that name; "all" is always included.
  defp pick(headers, metric, tags) do
    case Enum.filter(headers, &(Enum.join(&1.name, ".") == metric)) do
      [] ->
        names = headers |> Enum.map(&Enum.join(&1.name, ".")) |> Enum.uniq() |> Enum.sort()
        {:error, {:unknown_metric, names}}

      named ->
        kind = Enum.max_by(named, & &1.created_at).kind
        tags = Map.new(tags || %{}, fn {k, v} -> {to_string(k), to_string(v)} end)

        {:ok,
         for(h <- named, h.kind == kind, h.tags == %{} or Enum.all?(tags, &(&1 in h.tags)), do: h)}
    end
  end

  defp result(metric, config, headers, events, from, to, now, opts) do
    compare = opts[:compare]
    # A status-class counter gets an "all" series summing the classes, as on the page.
    total? = hd(headers).kind == :counter and Map.keys(hd(headers).tags) == ["status_class"]

    chart = [total: total?, closed_until: config[:closed_until] || now, recorded: config.recorded]

    payload =
      case Map.get(@shifts, compare) do
        nil -> Chart.payload(config, headers, from, to, now, chart)
        :window -> Chart.compared(config, headers, from, to, now, to - from, chart)
        shift -> Chart.compared(config, headers, from, to, now, shift, chart)
      end

    col = Chart.rank_column(payload)
    paired? = payload.step != payload.tier
    old = Map.new((payload[:compare] || %{series: []}).series, &{&1.label, &1})
    by_label = Map.new(headers, &{label(&1.tags), [&1]})
    by_label = Map.put_new(by_label, "all", headers)

    series =
      payload
      |> Chart.rank(col)
      |> Enum.take(Keyword.get(opts, :limit, 10))
      |> Enum.map(fn s ->
        window(payload, s, paired?)
        |> Map.merge(%{
          label: s.label,
          tags: s.tags,
          change: s.change,
          compare:
            old[s.label] && window(payload, old[s.label], paired?) |> Map.drop([:coverage]),
          points: points(config, by_label[s.label], payload, from, to, opts)
        })
        |> then(&if(compare, do: &1, else: Map.delete(&1, :compare)))
      end)

    shown = fn {_at, kind, _} -> kind in @markers end
    shift = payload[:compare][:shift] || 0

    markers =
      for {at, kind, data} = e <- events.(from - shift, to), shown.(e) do
        %{at: DateTime.from_unix!(at), kind: kind, label: Events.label(kind, data), data: data}
      end

    %{
      metric: metric,
      kind: payload.kind,
      unit: hd(headers).unit,
      from: DateTime.from_unix!(from),
      to: DateTime.from_unix!(to),
      tier: payload.tier,
      compare: compare,
      rank: Chart.rank_name(payload, compare),
      series: series,
      markers: markers
    }
  end

  # Window figures from the page's display buckets: exact totals, and per
  # measure the mean, largest and last of the drawn values.
  defp window(payload, s, paired?) do
    measures =
      Map.new(payload.columns, fn c ->
        vs = s |> Chart.drawn({c, paired?}) |> Enum.reject(&is_nil/1)

        {c,
         if(vs != [],
           do: %{
             mean: Chart.round3(Enum.sum(vs) / length(vs)),
             peak: Enum.max(vs),
             latest: List.last(vs)
           }
         )}
      end)

    # Recorded minutes over the window's closed minutes: time while the app
    # was down counts against it.
    coverage = if payload.expected > 0, do: min(s.minutes / payload.expected, 1.0)
    base = %{measures: measures, coverage: coverage && Float.round(coverage, 2)}

    if payload.kind == :counter,
      do: Map.put(base, :total, s.count),
      else: Map.merge(base, %{count: s.count, sum: s.sum})
  end

  # `:points` buckets per series: per measure the largest row value in the
  # bucket (a mean of quantiles hides spikes), and the summed count.
  defp points(config, headers, payload, from, to, opts) do
    step = payload.tier
    width = step * max(1, ceil((to - from) / step / Keyword.get(opts, :points, 60)))
    start = div(from, width) * width
    fields = Chart.columns(payload.kind)

    headers
    |> Enum.flat_map(&Lookback.store(config, :range, [&1, step, start, to]))
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort()
    |> Enum.flat_map(fn {t, rows} -> for r <- rows, do: {t, r} end)
    |> Enum.chunk_by(fn {t, _} -> div(t - start, width) end)
    |> Enum.map(fn [{t, _} | _] = group ->
      rows = for {_, row} <- group, row, do: row
      count = Enum.sum_by(rows, &trunc(&1[:count] || 0))
      bucket = div(t - start, width) * width + start
      {DateTime.from_unix!(bucket), point(payload.kind, fields, rows, count)}
    end)
  end

  defp point(:counter, _fields, _rows, count), do: %{count: count}

  defp point(kind, fields, rows, count) do
    values =
      for f <- fields, into: %{} do
        enough? = count >= Map.get(@min_samples, f, 0)
        vs = if enough?, do: for(r <- rows, v = value(kind, f, r), do: v), else: []
        {f, if(vs != [], do: Chart.round3(Enum.max(vs)))}
      end

    if kind in [:distribution, :summary], do: Map.put(values, :count, count), else: values
  end

  defp value(kind, :mean, %{count: c, sum: s}) when kind in [:distribution, :summary] and c > 0,
    do: s / c

  defp value(_kind, :mean, _row), do: nil
  defp value(_kind, f, row), do: Map.get(row, f)

  defp label(tags) when tags == %{}, do: "all"
  defp label(tags), do: tags |> Enum.sort() |> Enum.map_join(" ", fn {_k, v} -> v end)

  defp time(nil, default), do: default
  defp time(%DateTime{} = t, _default), do: DateTime.to_unix(t)
  defp time(t, _default) when is_integer(t), do: t
end
