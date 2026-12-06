defmodule Lookback.Row do
  @moduledoc false
  # One bucket on disk:
  #   t :: i64 | payload | coverage :: u16 | padding | crc32 :: u32
  # Little-endian, sized to a multiple of 8. The CRC covers everything before it.
  # A missing value is written as NaN and decoded as nil.

  @fields %{
    counter: [count: 64],
    sum: [sum: 64],
    last_value: [last: 64, min: 64, max: 64],
    summary: [count: :u64, sum: 64, min: 64, max: 64],
    distribution: [count: :u64, sum: 64, min: 64, max: 64, p50: 32, p90: 32, p99: 32, p999: 32]
  }

  @kinds Map.keys(@fields)

  def kinds, do: @kinds
  def fields(kind), do: Keyword.keys(@fields[kind])

  def size(kind), do: pad_to_8(8 + payload_size(kind) + 2 + 4)

  defp payload_size(kind),
    do: @fields[kind] |> Keyword.values() |> Enum.map(&bits/1) |> Enum.sum() |> div(8)

  defp bits(:u64), do: 64
  defp bits(n), do: n

  defp pad_to_8(n), do: n + rem(8 - rem(n, 8), 8)

  @doc "Encodes the row for bucket `t`; `row` maps field names to numbers or nil."
  def encode(kind, t, row, coverage) when coverage in 0..65_535 do
    payload =
      for {field, type} <- @fields[kind], into: <<>>, do: encode_value(type, Map.get(row, field))

    pad = size(kind) - 8 - byte_size(payload) - 2 - 4
    body = <<t::little-signed-64, payload::binary, coverage::little-16, 0::size(pad * 8)>>
    <<body::binary, :erlang.crc32(body)::little-32>>
  end

  @doc "Decodes a row, returning nil unless its CRC matches and it belongs to bucket `t`."
  def decode(kind, bin, t) do
    body_size = byte_size(bin) - 4

    case bin do
      <<body::binary-size(body_size), crc::little-32>> ->
        if :erlang.crc32(body) == crc, do: decode_body(kind, body, t)

      _ ->
        nil
    end
  end

  defp decode_body(kind, <<t::little-signed-64, rest::binary>>, t) do
    {row, <<coverage::little-16, _pad::binary>>} =
      Enum.reduce(@fields[kind], {%{}, rest}, fn {field, type}, {row, bin} ->
        {value, bin} = decode_value(type, bin)
        {Map.put(row, field, value), bin}
      end)

    Map.put(row, :coverage, coverage)
  end

  defp decode_body(_kind, _body, _t), do: nil

  defp encode_value(:u64, v), do: <<v || 0::little-64>>
  defp encode_value(64, nil), do: <<0x7FF8000000000000::little-64>>
  defp encode_value(32, nil), do: <<0x7FC00000::little-32>>
  defp encode_value(bits, v), do: <<v / 1::float-little-size(bits)>>

  defp decode_value(:u64, <<v::little-64, rest::binary>>), do: {v, rest}

  defp decode_value(bits, bin) do
    <<raw::binary-size(div(bits, 8)), rest::binary>> = bin

    case raw do
      <<v::float-little-size(bits)>> -> {v, rest}
      _nan_or_inf -> {nil, rest}
    end
  end
end
