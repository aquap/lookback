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

  defstruct [:index, :metric, :kind, :key, :tags, :keep, :tag_values, :ratio, :histogram, :all?, :route?, :cap]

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

    for spec <- config.specs, keep?(spec.keep, metadata, measurements) do
      record(spec, measurements, metadata, parity, config)
    end

    :ok
  catch
    kind, reason -> send(config.flusher, {:handler_error, kind, reason})
  end

  defp keep?(nil, _metadata, _measurements), do: true
  defp keep?(keep, metadata, _measurements) when is_function(keep, 1), do: keep.(metadata)
  defp keep?(keep, metadata, measurements), do: keep.(metadata, measurements)

  defp record(spec, measurements, metadata, parity, config) do
    case value(spec, measurements, metadata) do
      nil ->
        :ok

      v ->
        add(spec, {spec.index, tag_tuple(spec, metadata)}, v, parity, config, metadata)
        if spec.all?, do: add(spec, {spec.index, {}}, v, parity, config, metadata)
    end
  end

  defp value(%{kind: :counter}, _measurements, _metadata), do: 1
  defp value(%{key: nil, metric: %{measurement: fun}}, m, _md) when is_function(fun, 1), do: fun.(m)
  defp value(%{key: nil, metric: %{measurement: fun}}, m, md) when is_function(fun, 2), do: fun.(m, md)
  defp value(%{key: key}, measurements, _metadata), do: Map.get(measurements, key)

  defp tag_tuple(%{tags: []}, _metadata), do: {}

  defp tag_tuple(spec, metadata) do
    values = spec.tag_values.(metadata)
    spec.tags |> Enum.map(&Map.get(values, &1)) |> List.to_tuple()
  end

  defp add(spec, key, v, parity, config, metadata) do
    case :ets.lookup(config.series, key) do
      [{_, counters, atomics, scale, id}] ->
        count(spec, counters, atomics, scale, parity, v)
        if spec.kind == :last_value, do: :ets.insert(config.last, {id, v})

      [{_, :disabled}] ->
        :ok

      [] ->
        # A metric at its cap folds new keys into its "other" series.
        case :ets.lookup(config.series, {:full, spec.index}) do
          [{_, counters, atomics, scale, _id}] -> count(spec, counters, atomics, scale, parity, v)
          [] -> GenServer.cast(config.flusher, {:register, key, scale(v), router(spec, metadata)})
        end
    end
  end

  defp router(%{route?: true}, %{conn: %{private: %{phoenix_router: router}}}), do: router
  defp router(_spec, _metadata), do: nil

  defp count(spec, counters, atomics, scale, parity, v) do
    base = parity * half_size(spec)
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
    swap(atomics, half + 1, s, &</2)
    swap(atomics, half + 2, s, &>/2)
  end

  defp swap(atomics, i, s, better?) do
    current = :atomics.get(atomics, i)

    if better?.(s, current) do
      case :atomics.compare_exchange(atomics, i, current, s) do
        :ok -> :ok
        _changed -> swap(atomics, i, s, better?)
      end
    end
  end

  @doc "Histogram bucket for a raw value."
  def bucket({log_min, log_gamma, buckets}, v) when v > 0 do
    i = ceil((:math.log(v) - log_min) / log_gamma)
    i |> max(0) |> min(buckets - 1)
  end

  def bucket(_histogram, _v), do: 0
end
