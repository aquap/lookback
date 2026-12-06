defmodule Lookback.Row do
  @moduledoc false
  # One bucket on disk:
  #   t :: i64 | fields | coverage :: u16 | padding | crc32 :: u32
  # Little-endian, sized to a multiple of 8. The CRC covers everything before it.
  # A missing value is written as NaN and decoded as nil.
  #
  # The fields and their order are the file's layout, recorded in its header,
  # so a file keeps the layout it was created with. `layout/1` is the layout
  # for new files.

  @layouts %{
    counter: [count: :f64],
    sum: [sum: :f64],
    last_value: [last: :f64, min: :f64, max: :f64],
    summary: [count: :u64, sum: :f64, min: :f64, max: :f64],
    distribution: [
      count: :u64,
      sum: :f64,
      min: :f64,
      max: :f64,
      p50: :f32,
      p90: :f32,
      p99: :f32,
      p999: :f32
    ]
  }

  @kinds Map.keys(@layouts)

  def kinds, do: @kinds
  def fields(kind), do: Keyword.keys(@layouts[kind])

  @doc "Layout for new files of `kind`: `[{name, type}]`, names as strings."
  def layout(kind), do: for({f, type} <- @layouts[kind], do: {Atom.to_string(f), type})

  @doc "Row size in bytes for a layout (or a kind's layout for new files)."
  def size(kind) when is_atom(kind), do: size(layout(kind))

  def size(layout) when is_list(layout),
    do: pad_to_8(8 + Enum.sum_by(layout, fn {_, type} -> bytes(type) end) + 2 + 4)

  defp bytes(:f32), do: 4
  defp bytes(_u64_or_f64), do: 8

  defp pad_to_8(n), do: n + rem(8 - rem(n, 8), 8)

  @doc "Encodes the row for bucket `t`; `row` maps field names to numbers or nil."
  def encode(layout, t, row, coverage) when is_list(layout) and coverage in 0..65_535 do
    payload =
      for {name, type} <- layout,
          into: <<>>,
          do: encode_value(type, Map.get(row, String.to_existing_atom(name)))

    pad = size(layout) - 8 - byte_size(payload) - 2 - 4
    body = <<t::little-signed-64, payload::binary, coverage::little-16, 0::size(pad * 8)>>
    <<body::binary, :erlang.crc32(body)::little-32>>
  end

  def encode(kind, t, row, coverage), do: encode(layout(kind), t, row, coverage)

  @doc """
  Decodes a row, returning nil unless its CRC matches and it belongs to bucket
  `t`. A field the running code does not know is dropped; `kind`'s fields
  that the layout lacks decode as nil.
  """
  def decode(kind, layout, bin, t) do
    body_size = byte_size(bin) - 4

    case bin do
      <<body::binary-size(^body_size), crc::little-32>> ->
        if :erlang.crc32(body) == crc, do: decode_body(kind, layout, body, t)

      _ ->
        nil
    end
  end

  def decode(kind, bin, t), do: decode(kind, layout(kind), bin, t)

  defp decode_body(kind, layout, <<t::little-signed-64, rest::binary>>, t) do
    empty = Map.new(fields(kind), &{&1, nil})

    {row, <<coverage::little-16, _pad::binary>>} =
      Enum.reduce(layout, {empty, rest}, fn {name, type}, {row, bin} ->
        {value, bin} = decode_value(type, bin)
        {put_known(row, name, value), bin}
      end)

    Map.put(row, :coverage, coverage)
  end

  defp decode_body(_kind, _layout, _body, _t), do: nil

  defp put_known(row, name, value) do
    Map.put(row, String.to_existing_atom(name), value)
  rescue
    ArgumentError -> row
  end

  defp encode_value(:u64, v), do: <<v || 0::little-64>>
  defp encode_value(:f64, nil), do: <<0x7FF8000000000000::little-64>>
  defp encode_value(:f32, nil), do: <<0x7FC00000::little-32>>
  defp encode_value(:f64, v), do: <<v / 1::float-little-64>>
  defp encode_value(:f32, v), do: <<v / 1::float-little-32>>

  defp decode_value(:u64, <<v::little-64, rest::binary>>), do: {v, rest}

  defp decode_value(type, bin) do
    bits = if type == :f32, do: 32, else: 64
    <<raw::binary-size(div(^bits, 8)), rest::binary>> = bin

    case raw do
      <<v::float-little-size(^bits)>> -> {v, rest}
      _nan_or_inf -> {nil, rest}
    end
  end
end
