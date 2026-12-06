defmodule Lookback.RowTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Lookback.Row

  defp value(:count), do: integer(0..1_000_000)
  defp value(_), do: one_of([constant(nil), float(min: -1.0e6, max: 1.0e6)])

  defp row(kind) do
    kind |> Row.fields() |> Map.new(&{&1, value(&1)}) |> fixed_map()
  end

  defp kind_row do
    gen all(
          kind <- member_of(Row.kinds()),
          row <- row(kind),
          t <- integer(),
          cov <- integer(0..65_535)
        ) do
      {kind, row, t, cov}
    end
  end

  test "row sizes are multiples of 8, unchanged by the 16-bit coverage field" do
    assert Map.new(Row.kinds(), &{&1, Row.size(&1)}) ==
             %{counter: 24, sum: 24, last_value: 40, summary: 48, distribution: 64}
  end

  property "decode inverts encode, within f32 precision for quantiles" do
    check all({kind, row, t, cov} <- kind_row()) do
      bin = Row.encode(kind, t, row, cov)
      assert byte_size(bin) == Row.size(kind)
      decoded = Row.decode(kind, bin, t)
      assert decoded.coverage == cov

      for {field, v} <- row do
        case {v, decoded[field]} do
          {nil, got} ->
            assert got == nil or (field == :count and got == 0)

          {v, got} when field in [:p50, :p90, :p99, :p999] ->
            assert_in_delta got, v, abs(v) * 1.0e-6 + 1.0e-6

          {v, got} ->
            assert got == v
        end
      end
    end
  end

  property "a row for another bucket, or with any flipped byte, decodes as nil" do
    check all(
            {kind, row, t, cov} <- kind_row(),
            i <- integer(0..(Row.size(kind) - 1)),
            bit <- integer(0..7)
          ) do
      bin = Row.encode(kind, t, row, cov)
      assert Row.decode(kind, bin, t + 1) == nil

      <<pre::binary-size(i), byte, post::binary>> = bin
      flipped = <<pre::binary, Bitwise.bxor(byte, Bitwise.bsl(1, bit)), post::binary>>
      assert Row.decode(kind, flipped, t) == nil
    end
  end

  test "zeroed bytes decode as nil" do
    assert Row.decode(:summary, <<0::48*8>>, 0) == nil
  end
end
