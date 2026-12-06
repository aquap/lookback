defmodule Lookback.Header do
  @moduledoc false
  # The 4,096-byte header written once when a series file is created.
  # Names, tags and units are strings so that reading a file never needs an atom
  # that the running code no longer defines.

  alias Lookback.Row

  @size 4_096
  @version 1
  @kinds [counter: 1, sum: 2, last_value: 3, summary: 4, distribution: 5]

  defstruct [
    :id,
    :name,
    :tags,
    :kind,
    :unit,
    :histogram,
    :tiers,
    :fields,
    :created_at,
    :definition_hash,
    # The time zone's standard UTC offset in seconds: bucket starts are aligned
    # to it, so hours start on the hour in a zone such as UTC+05:30.
    offset: 0
  ]

  @types [u64: 1, f64: 2, f32: 3]

  def size, do: @size
  def version, do: @version

  @doc """
  Builds a header; `tiers` is a list of `{step, length}`. The row layout
  (`:fields`) defaults to the current one for the kind.
  """
  def new(fields) do
    header = struct!(__MODULE__, fields)
    header = %{header | fields: header.fields || Row.layout(header.kind)}
    %{header | tiers: layout(header.fields, header.tiers)}
  end

  defp layout(fields, tiers) do
    row_size = Row.size(fields)

    {tiers, _} =
      Enum.map_reduce(tiers, @size, fn {step, length}, offset ->
        {%{step: step, length: length, row_size: row_size, offset: offset},
         offset + length * row_size}
      end)

    tiers
  end

  @doc """
  Start of the bucket of `step` seconds that holds `t`: on the step grid shifted
  by the zone's offset, so a UTC+05:30 hour starts at :30 UTC.
  """
  def start(%__MODULE__{offset: offset}, step, t), do: start(offset, step, t)

  def start(offset, step, t) do
    o = Integer.mod(offset, step)
    Integer.floor_div(t - o, step) * step + o
  end

  def file_size(%__MODULE__{tiers: tiers}) do
    last = List.last(tiers)
    last.offset + last.length * last.row_size
  end

  def encode(%__MODULE__{} = h) do
    identity = :erlang.term_to_binary({h.name, h.tags})
    unit = h.unit
    {min, gamma, buckets} = h.histogram || {0.0, 0.0, 0}

    tiers =
      for t <- h.tiers,
          into: <<>>,
          do:
            <<t.step::little-32, t.length::little-32, t.row_size::little-16, t.offset::little-64>>

    fields =
      for {name, type} <- h.fields,
          into: <<>>,
          do: <<byte_size(name)::8, name::binary, @types[type]::8>>

    body =
      <<"LKBK", @version::little-16, @kinds[h.kind]::8, byte_size(identity)::little-16,
        identity::binary, byte_size(unit)::little-16, unit::binary, min::float-little-64,
        gamma::float-little-64, buckets::little-16, length(h.tiers)::8, tiers::binary,
        length(h.fields)::8, fields::binary, h.created_at::little-signed-64,
        h.definition_hash::binary-size(32), h.offset::little-signed-32>>

    body = <<body::binary, :erlang.crc32(body)::little-32>>
    <<body::binary, 0::size((@size - byte_size(body)) * 8)>>
  end

  @doc "The format version of a header, or nil when it is not one."
  def peek_version(<<"LKBK", version::little-16, _::binary>>), do: version
  def peek_version(_bin), do: nil

  @doc "Decodes a header; returns `{:ok, header}` or `{:error, reason}`."
  def decode(id, <<"LKBK", @version::little-16, kind::8, rest::binary>> = bin) do
    with {:ok, kind} <- kind(kind),
         <<n::little-16, identity::binary-size(n), rest::binary>> <- rest,
         <<n::little-16, unit::binary-size(n), rest::binary>> <- rest,
         <<min::float-little-64, gamma::float-little-64, buckets::little-16, n::8, rest::binary>> <-
           rest,
         <<tiers::binary-size(^n * 18), n::8, rest::binary>> <- rest,
         {:ok, fields, rest} <- fields(n, rest, []),
         <<created_at::little-signed-64, hash::binary-size(32), offset::little-signed-32,
           crc::little-32, tail::binary>> <- rest,
         <<body::binary-size(@size - byte_size(^tail) - 4), _::binary>> <- bin,
         true <- :erlang.crc32(body) == crc,
         {name, tags} <- :erlang.binary_to_term(identity, [:safe]) do
      {:ok,
       %__MODULE__{
         id: id,
         name: name,
         tags: tags,
         kind: kind,
         unit: unit,
         histogram: if(buckets > 0, do: {min, gamma, buckets}),
         tiers:
           for(<<s::little-32, l::little-32, r::little-16, o::little-64 <- tiers>>,
             do: %{step: s, length: l, row_size: r, offset: o}
           ),
         fields: fields,
         created_at: created_at,
         definition_hash: hash,
         offset: offset
       }}
    else
      _ -> {:error, :corrupt}
    end
  rescue
    ArgumentError -> {:error, :corrupt}
  end

  def decode(_id, <<"LKBK", _::binary>>), do: {:error, :unknown_version}
  def decode(_id, _bin), do: {:error, :corrupt}

  defp fields(0, rest, acc), do: {:ok, Enum.reverse(acc), rest}

  defp fields(n, <<len::8, name::binary-size(len), type::8, rest::binary>>, acc) do
    case List.keyfind(@types, type, 1) do
      {type, _} -> fields(n - 1, rest, [{name, type} | acc])
      nil -> :error
    end
  end

  defp fields(_n, _bin, _acc), do: :error

  for {kind, n} <- @kinds do
    defp kind(unquote(n)), do: {:ok, unquote(kind)}
  end

  defp kind(_), do: :error
end
