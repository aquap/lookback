defmodule Lookback.Recorder do
  @moduledoc false
  # The telemetry handler: adds each event to its series' counters for the
  # current minute. It never calls the Flusher synchronously and never raises.
  #
  # Per series, a :counters array holds two halves (one per minute parity) of
  #   count | sum | histogram (distributions only)
  # and an :atomics array holds min and max per half. Values are scaled to
  # integers: by 1 for series whose first value was an integer, by 10^6 otherwise.

  alias Lookback.Series

  @float_scale 1_000_000
  @min_sentinel 0x7FFFFFFFFFFFFFFF
  @max_sentinel -0x8000000000000000

  defstruct [
    :index,
    :metric,
    :kind,
    :key,
    :tags,
    :keep,
    :tag_values,
    :ratio,
    :histogram,
    :all?,
    :route?,
    :cap,
    :half
  ]

  @doc "Precomputes what the handler needs for each metric."
  def spec(index, metric) do
    kind = Series.kind(metric)
    {key, ratio} = raw_measurement(metric)

    %__MODULE__{
      index: index,
      metric: metric,
      kind: kind,
      key: key,
      tags: metric.tags,
      keep: metric.keep,
      tag_values: metric.tag_values,
      ratio: ratio,
      histogram: histogram(metric, ratio),
      all?: kind == :distribution and metric.tags != [],
      route?: :route in metric.tags,
      cap: metric.reporter_options |> Keyword.get(:lookback, []) |> Keyword.get(:max_series)
    }
    |> then(&%{&1 | half: half_size(&1)})
  end

  # Telemetry.Metrics hides unit conversion in a closure. When the measurement
  # is the default key, read it raw and apply the ratio when rows are built.
  defp raw_measurement(metric) do
    key = List.last(metric.name)

    case metric.measurement do
      ^key -> {key, 1}
      fun when is_function(fun, 1) -> probe(fun, key)
      _ -> {nil, 1}
    end
  end

  # A function that is linear through zero in the default key is a unit conversion.
  defp probe(fun, key) do
    with ratio when is_number(ratio) and ratio > 0 <- fun.(%{key => 1}),
         true <- fun.(%{key => 2}) == 2 * ratio and fun.(%{key => 0}) == 0 do
      {key, ratio}
    else
      _ -> {nil, 1}
    end
  rescue
    _ -> {nil, 1}
  end

  # Histogram bounds in raw units: {log(min), log(gamma), buckets}.
  defp histogram(metric, ratio) do
    case Series.histogram(metric) do
      {min, gamma, buckets} -> {:math.log(min / ratio), :math.log(gamma), buckets}
      nil -> nil
    end
  end

  def half_size(%{histogram: {_, _, buckets}}), do: 2 + buckets
  def half_size(_spec), do: 2

  def scale(v) when is_float(v), do: @float_scale
  def scale(_v), do: 1

  def sentinels, do: {@min_sentinel, @max_sentinel}

  @doc "Allocates the counters and atomics for one series."
  def new_arrays(spec) do
    counters = :counters.new(2 * half_size(spec), [:write_concurrency])
    atomics = :atomics.new(4, signed: true)
    for half <- [0, 2], do: reset_min_max(atomics, half)
    {counters, atomics}
  end

  def reset_min_max(atomics, half) do
    :atomics.put(atomics, half + 1, @min_sentinel)
    :atomics.put(atomics, half + 2, @max_sentinel)
  end

  @doc "The telemetry handler. `config` is built by the Flusher."
  def handle_event(_event, measurements, metadata, config) do
    parity = :atomics.get(config.parity, 1)

    # Metrics of one event that share tag keys and tag_values share one key and
    # one lookup, which returns the arrays of every metric in the group.
    Enum.each(config.groups, fn {gid, tags, tag_values, specs} ->
      tuple = tag_tuple(tags, tag_values, metadata)

      case :ets.lookup(config.series, {gid, tuple}) do
        [{_, entries}] -> record(specs, entries, measurements, metadata, parity, config.last)
        [] -> miss(gid, tuple, specs, measurements, metadata, parity, config)
      end
    end)
  catch
    kind, reason -> send(config.flusher, {:handler_error, kind, reason})
  end

  # A group whose metrics are all at their cap folds new keys into "other"
  # without a call to the Flusher.
  defp miss(gid, tuple, specs, measurements, metadata, parity, config) do
    case :ets.lookup(config.series, {:full, gid}) do
      [{_, entries}] ->
        record(specs, entries, measurements, metadata, parity, config.last)

      [] ->
        scales = Enum.map(specs, &(&1 |> value(measurements, metadata) |> scale()))

        GenServer.cast(
          config.flusher,
          {:register, gid, tuple, scales, router(hd(specs), metadata)}
        )
    end
  end

  @doc "Groups an event's specs by `{tags, tag_values}`: `[{tags, tag_values, specs}]`."
  def groups(specs) do
    specs
    |> Enum.group_by(&{&1.tags, &1.tag_values})
    |> Enum.map(fn {{tags, tag_values}, specs} -> {tags, tag_values, specs} end)
  end

  defp record(specs, entries, measurements, metadata, parity, last),
    do: record(specs, 0, entries, measurements, metadata, parity, last)

  defp record([], _i, _entries, _measurements, _metadata, _parity, _last), do: :ok

  defp record([spec | specs], i, entries, measurements, metadata, parity, last) do
    with true <- keep?(spec.keep, metadata, measurements),
         v when v != nil <- value(spec, measurements, metadata) do
      {refs, all} = elem(entries, i)
      add(spec, refs, v, parity, last)
      if all, do: add(spec, all, v, parity, last)
    end

    record(specs, i + 1, entries, measurements, metadata, parity, last)
  end

  defp keep?(nil, _metadata, _measurements), do: true
  defp keep?(keep, metadata, _measurements) when is_function(keep, 1), do: keep.(metadata)
  defp keep?(keep, metadata, measurements), do: keep.(metadata, measurements)

  defp value(%{kind: :counter}, _measurements, _metadata), do: 1

  defp value(%{key: nil, metric: %{measurement: fun}}, m, _md) when is_function(fun, 1),
    do: fun.(m)

  defp value(%{key: nil, metric: %{measurement: fun}}, m, md) when is_function(fun, 2),
    do: fun.(m, md)

  defp value(%{key: key}, measurements, _metadata), do: Map.get(measurements, key)

  defp tag_tuple([], _tag_values, _metadata), do: {}

  defp tag_tuple(tags, tag_values, metadata) do
    values = tag_values.(metadata)
    tags |> Enum.map(&Map.get(values, &1)) |> List.to_tuple()
  end

  # nil: the series could not be created; it is retried next minute.
  defp add(_spec, nil, _v, _parity, _last), do: :ok

  defp add(spec, {counters, atomics, scale, id}, v, parity, last) do
    count(spec, counters, atomics, scale, parity, v)
    if spec.kind == :last_value, do: :ets.insert(last, {id, v})
  end

  defp router(%{route?: true}, %{conn: %{private: %{phoenix_router: router}}}), do: router
  defp router(_spec, _metadata), do: nil

  defp count(spec, counters, atomics, scale, parity, v) do
    base = parity * spec.half
    :counters.add(counters, base + 1, 1)

    if spec.kind != :counter do
      s = scaled(v, scale)
      :counters.add(counters, base + 2, s)

      if spec.kind in [:summary, :distribution] do
        min_max(atomics, parity * 2, s)
        if spec.histogram, do: :counters.add(counters, base + 3 + bucket(spec.histogram, v), 1)
      end
    end
  end

  defp scaled(v, 1) when is_integer(v), do: v
  defp scaled(v, scale), do: round(v * scale)

  defp min_max(atomics, half, s) do
    swap_min(atomics, half + 1, s, :atomics.get(atomics, half + 1))
    swap_max(atomics, half + 2, s, :atomics.get(atomics, half + 2))
  end

  defp swap_min(atomics, i, s, current) when s < current do
    case :atomics.compare_exchange(atomics, i, current, s) do
      :ok -> :ok
      changed -> swap_min(atomics, i, s, changed)
    end
  end

  defp swap_min(_atomics, _i, _s, _current), do: :ok

  defp swap_max(atomics, i, s, current) when s > current do
    case :atomics.compare_exchange(atomics, i, current, s) do
      :ok -> :ok
      changed -> swap_max(atomics, i, s, changed)
    end
  end

  defp swap_max(_atomics, _i, _s, _current), do: :ok

  @doc "Histogram bucket for a raw value."
  def bucket({log_min, log_gamma, buckets}, v) when v > 0 do
    i = ceil((:math.log(v) - log_min) / log_gamma)
    i |> max(0) |> min(buckets - 1)
  end

  def bucket(_histogram, _v), do: 0
end
