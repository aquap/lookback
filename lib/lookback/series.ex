defmodule Lookback.Series do
  @moduledoc false
  # Identity of a series: a metric definition plus one set of tag values.

  alias Lookback.Header
  alias Telemetry.Metrics

  def kind(%Metrics.Counter{}), do: :counter
  def kind(%Metrics.Sum{}), do: :sum
  def kind(%Metrics.LastValue{}), do: :last_value
  def kind(%Metrics.Summary{}), do: :summary
  def kind(%Metrics.Distribution{}), do: :distribution

  def name(metric), do: Enum.map(metric.name, &Atom.to_string/1)

  @doc """
  A counter that never gets events. Lookback writes its row every minute like
  any other series, so its rows are the minutes Lookback was recording.
  """
  def recorded, do: Metrics.counter("lookback.recorded.count")

  @doc "Histogram parameters `{min, gamma, buckets}` for distributions, else nil."
  def histogram(%Metrics.Distribution{} = metric) do
    opts = Keyword.get(metric.reporter_options, :lookback, [])
    error = Keyword.get(opts, :relative_error, 0.05)
    {min, max} = Keyword.get(opts, :range, {0.01, 60_000})
    gamma = (1 + error) / (1 - error)
    {min / 1, gamma, ceil(:math.log(max / min) / :math.log(gamma)) + 1}
  end

  def histogram(_metric), do: nil

  # The file format version is not part of it, so a format migration keeps
  # each series' id and file.
  def definition_hash(metric) do
    term =
      {name(metric), kind(metric), Enum.sort(metric.tags), to_string(metric.unit),
       histogram(metric)}

    :crypto.hash(:sha256, :erlang.term_to_binary(term))
  end

  def tags(tags), do: Map.new(tags, fn {k, v} -> {to_string(k), to_string(v)} end)

  def id(metric, tags) do
    term = {name(metric), Enum.sort(tags(tags)), definition_hash(metric)}

    :crypto.hash(:sha256, :erlang.term_to_binary(term))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 32)
  end

  def header(metric, tags, tiers, now, offset \\ 0) do
    Header.new(
      id: id(metric, tags),
      name: name(metric),
      tags: tags(tags),
      kind: kind(metric),
      unit: to_string(metric.unit),
      histogram: histogram(metric),
      tiers: tiers,
      created_at: now,
      definition_hash: definition_hash(metric),
      offset: offset
    )
  end
end
