defmodule Lookback.Recorder do
  @moduledoc false
  # The telemetry handler: adds each event to its series' counters for the
  # current minute. It never calls the Flusher synchronously and never raises.
  #
  # Per series, a :counters array holds two halves (one per minute parity) of
  #   count | sum | histogram (distributions only)
  # and an :atomics array holds min and max per half. Values are scaled to
  # integers: by 1 for measurements that are always integers (native durations,
  # bytes), by 10^6 otherwise, so a fraction is kept even after integer values.
  #
  # The counters are plain atomics, not :write_concurrency: a 318-slot array is
  # 2.8 KB instead of 13 KB on 4 schedulers. An add costs ~7 ns more and slows to
  # ~290 ns only while several processes hit the same series at once.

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
    :half,
    :scale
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
    |> then(&%{&1 | half: half_size(&1), scale: scale(metric, ratio)})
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

  # A function that is linear through zero in the default key is a unit
  # conversion: record the raw integer and scale when rows are built. Calling
  # the closure per event would cost about 40 ns more per value than Map.get
  # (measured) and return a float, so about 160 ns per repo query with four
  # converted summaries (calculated).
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

  # Time measured in :native units (telemetry spans) and bytes are integers;
  # stored unscaled, a byte count up to 9 EB fits. Anything else may be
  # fractional: 10^6 keeps six decimal places and fits up to 9.2 x 10^12.
  @time [:second, :millisecond, :microsecond, :nanosecond]
  @bytes [:byte, :kilobyte, :megabyte]

  defp scale(%{unit: unit}, ratio) when unit in @time do
    if ratio == 1 / System.convert_time_unit(1, unit, :native), do: 1, else: @float_scale
  end

  defp scale(%{unit: unit}, _ratio) when unit in @bytes, do: 1
  defp scale(_metric, _ratio), do: @float_scale

  def sentinels, do: {@min_sentinel, @max_sentinel}

  @doc "Allocates the counters and atomics for one series."
  def new_arrays(spec) do
    counters = :counters.new(2 * half_size(spec), [:atomics])
    atomics = :atomics.new(4, signed: true)
    for half <- [0, 2], do: reset_min_max(atomics, half)
    {counters, atomics}
  end

  def reset_min_max(atomics, half) do
    :atomics.put(atomics, half + 1, @min_sentinel)
    :atomics.put(atomics, half + 2, @max_sentinel)
  end

  @doc """
  The telemetry handler. Telemetry copies a handler's config out of its ETS
  table on every event, so the config is only the `persistent_term` key of the
  map the Flusher built.
  """
  def handle_event(_event, measurements, metadata, key) do
    config = :persistent_term.get(key)
    parity = :atomics.get(config.parity, 1)
    groups(config.groups, measurements, metadata, parity, config)
  catch
    kind, reason -> send(:persistent_term.get(key).flusher, {:handler_error, kind, reason})
  end

  defp groups([], _m, _md, _p, _config), do: :ok

  defp groups([{gid, tags, tag_values, specs, ops, keep} | rest], m, md, p, config) do
    if keep == nil or keep?(keep, md, m) do
      tuple = tag_tuple(tags, tag_values, md)

      case series(config, {gid, tuple}) do
        nil -> miss(gid, tuple, specs, ops, m, md, p, config)
        entries -> rec(ops, 0, entries, m, md, p, config.last)
      end
    end

    groups(rest, m, md, p, config)
  end

  # Per metric: {kind, keep, measurement key or function (:one for counters),
  # half size, histogram}. Built once at attach, so the handler matches tuples
  # instead of reading structs.
  def ops(specs) do
    Enum.map(specs, fn s ->
      get = if s.kind == :counter, do: :one, else: s.key || s.metric.measurement
      {s.kind, s.keep, get, s.half, s.histogram}
    end)
  end

  defp rec([], _i, _entries, _m, _md, _p, _last), do: :ok

  defp rec([{kind, keep, get, half, hist} | ops], i, entries, m, md, p, last) do
    if keep == nil or keep?(keep, md, m) do
      case get(get, m, md) do
        nil ->
          :ok

        v ->
          {refs, all} = elem(entries, i)
          put(kind, refs, v, p * half, p * 2, hist, last)
          if all, do: put(kind, all, v, p * half, p * 2, hist, last)
      end
    end

    rec(ops, i + 1, entries, m, md, p, last)
  end

  defp get(:one, _m, _md), do: 1
  defp get(key, m, _md) when is_atom(key), do: Map.get(m, key)
  defp get(fun, m, _md) when is_function(fun, 1), do: fun.(m)
  defp get(fun, m, md), do: fun.(m, md)

  defp put(_kind, nil, _v, _base, _mm, _hist, _last), do: :ok
  defp put(:counter, {c, _, _, _}, _v, base, _, _, _), do: :counters.add(c, base + 1, 1)

  defp put(:last_value, {c, a, scale, id}, v, base, mm, _, last) do
    s = scaled(v, scale)
    :counters.add(c, base + 1, 1)
    :counters.add(c, base + 2, s)
    min_max(a, mm, s)
    :ets.insert(last, {id, v})
  end

  defp put(:sum, {c, _, scale, _}, v, base, _, _, _) do
    :counters.add(c, base + 1, 1)
    :counters.add(c, base + 2, scaled(v, scale))
  end

  defp put(:summary, {c, a, scale, _}, v, base, mm, _, _) do
    s = scaled(v, scale)
    :counters.add(c, base + 1, 1)
    :counters.add(c, base + 2, s)
    min_max(a, mm, s)
  end

  defp put(:distribution, {c, a, scale, _}, v, base, mm, hist, _) do
    s = scaled(v, scale)
    :counters.add(c, base + 1, 1)
    :counters.add(c, base + 2, s)
    min_max(a, mm, s)
    :counters.add(c, base + 3 + bucket(hist, v), 1)
  end

  # A key that is not registered. Its cleaned form may be: a long, invalid or
  # unrouted value shares the key of what it is recorded as. A group whose
  # metrics are all at their cap folds new keys into "other". Neither calls
  # the Flusher. Otherwise the Flusher registers the key and records the
  # event's values, so no event is lost while a series is being created.
  defp miss(gid, tuple, [spec | _] = specs, ops, m, md, p, config) do
    router = router(spec, md)
    known = normalise(spec, tuple, router)

    case (known != tuple && series(config, {gid, known})) || series(config, {:full, gid}) do
      nil ->
        values =
          Enum.map(ops, fn {_, keep, get, _, _} ->
            if keep == nil or keep?(keep, md, m), do: get(get, m, md)
          end)

        scales = Enum.map(specs, & &1.scale)
        GenServer.cast(config.flusher, {:register, gid, tuple, scales, router, values})

      entries ->
        rec(ops, 0, entries, m, md, p, config.last)
    end
  end

  @doc """
  Records values taken from one event (one per op, nil when the metric skips
  the event) into a key's series. The Flusher calls it for events that
  arrived before their key was registered.
  """
  def record(ops, entries, values, p, last) do
    ops
    |> Enum.zip(values)
    |> Enum.with_index()
    |> Enum.each(fn
      {{_op, nil}, _i} ->
        :ok

      {{{kind, _, _, half, hist}, v}, i} ->
        {refs, all} = elem(entries, i)
        put(kind, refs, v, p * half, p * 2, hist, last)
        if all, do: put(kind, all, v, p * half, p * 2, hist, last)
    end)
  end

  defp series(config, key), do: :persistent_term.get({__MODULE__, config.series, key}, nil)

  @max_tag 200

  @doc """
  The tag tuple a series is registered under. Values arrive from telemetry
  metadata, which can carry request data, so each becomes something safe to
  store and to show: binaries are cut to #{@max_tag} bytes of valid UTF-8, terms that
  are not atoms, floats, 64-bit integers or binaries become "invalid", and a
  route outside the router's routes becomes "unmatched". Distinct raw values that clean to the
  same tuple share one key.
  """
  def normalise(spec, tuple, router) do
    tuple |> Tuple.to_list() |> Enum.map(&clean/1) |> List.to_tuple() |> known_route(spec, router)
  end

  defp clean(v) when is_atom(v) or is_float(v), do: v
  defp clean(v) when is_integer(v) and abs(v) < 0x10000000000000000, do: v

  defp clean(v) when is_binary(v) do
    if byte_size(v) <= @max_tag and String.valid?(v),
      do: v,
      else: v |> binary_slice(0, @max_tag) |> String.replace_invalid("?")
  end

  defp clean(_term), do: "invalid"

  defp known_route(tuple, %{route?: true, tags: tags}, router) when router != nil do
    i = Enum.find_index(tags, &(&1 == :route))

    if MapSet.member?(routes(router), elem(tuple, i)),
      do: tuple,
      else: put_elem(tuple, i, "unmatched")
  end

  defp known_route(tuple, _spec, _router), do: tuple

  defp routes(router) do
    case :persistent_term.get({__MODULE__, :routes, router}, nil) do
      nil ->
        routes = router |> Phoenix.Router.routes() |> MapSet.new(& &1.path)
        :persistent_term.put({__MODULE__, :routes, router}, routes)
        routes

      routes ->
        routes
    end
  end

  @doc """
  Groups an event's specs by `{tags, tag_values, keep}`: `[{tags, tag_values,
  specs}]`. A metric with a `:keep` function gets a group of its own, so an
  event it rejects registers no series for it.
  """
  def groups(specs) do
    specs
    |> Enum.group_by(&{&1.tags, &1.tag_values, &1.keep})
    |> Enum.map(fn {{tags, tag_values, _keep}, specs} -> {tags, tag_values, specs} end)
  end

  defp keep?(keep, metadata, _measurements) when is_function(keep, 1), do: keep.(metadata)
  defp keep?(keep, metadata, measurements), do: keep.(metadata, measurements)

  defp tag_tuple([], _tag_values, _metadata), do: {}
  defp tag_tuple([tag], :identity, metadata), do: {Map.get(metadata, tag)}
  defp tag_tuple(tags, :identity, metadata), do: tag_tuple(tags, & &1, metadata)

  defp tag_tuple(tags, tag_values, metadata) do
    values = tag_values.(metadata)
    tags |> Enum.map(&Map.get(values, &1)) |> List.to_tuple()
  end

  defp router(%{route?: true}, %{conn: %{private: %{phoenix_router: router}}}), do: router
  defp router(_spec, _metadata), do: nil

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
