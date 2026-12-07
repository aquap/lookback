defmodule Lookback.UnitsTest do
  use ExUnit.Case, async: true

  alias Lookback.Chart

  defp payload(kind, cols, old \\ nil) do
    p = %{kind: kind, series: [%{label: "all", cols: cols}]}
    if old, do: Map.put(p, :compare, %{series: [%{label: "all", cols: old}]}), else: p
  end

  test "a rare counter reads per minute, scaled before rounding" do
    p = Chart.scale(payload(:counter, %{rate: [0.0, 1 / 60, nil]}), :unit)
    assert p.unit == "per minute"
    assert p.series |> hd() |> get_in([:cols, :rate]) == [0.0, 1.0, nil]
  end

  test "counter units by peak" do
    unit = &elem(Chart.unit(:counter, :unit, &1), 1)
    assert unit.(0) == "per second"
    assert unit.(2.5) == "per second"
    assert unit.(1 / 3600) == "per hour"
    assert unit.(1 / 86_400) == "per day"
    assert unit.(1.0e-7) == "per day"
    assert elem(Chart.unit(:counter, :request, 1.0), 1) == "request per second"
  end

  test "the compared window shares the unit" do
    p = Chart.scale(payload(:counter, %{rate: [0.0]}, %{rate: [1 / 60]}), :unit)
    assert p.unit == "per minute"
    assert hd(p.compare.series).cols.rate == [1.0]
  end

  test "bytes go to the largest unit of 1024 the peak reaches" do
    gib = 1024 ** 3
    p = Chart.scale(payload(:last_value, %{last: [gib, 4 * gib]}), :byte)
    assert p.unit == "GB"
    assert hd(p.series).cols.last == [1.0, 4.0]

    assert elem(Chart.unit(:last_value, :byte, 512), 1) == "B"
    assert elem(Chart.unit(:last_value, :byte, 0), 1) == "B"
    # Telemetry.Metrics kilobytes are 1000 bytes.
    assert Chart.unit(:last_value, :kilobyte, 2_000) == {1_000 / 1024 ** 2, "MB"}
  end

  test "times go to the largest of µs, ms and s the peak reaches" do
    p = Chart.scale(payload(:distribution, %{p99: [12.3456, 1500]}), :millisecond)
    assert p.unit == "s"
    assert hd(p.series).cols.p99 == [0.0123, 1.5]
    # The total time scales with the values, so the table's total column reads in seconds too.
    p =
      Chart.scale(
        put_in(payload(:distribution, %{p99: [1500]}).series, [
          %{cols: %{p99: [1500]}, sum: 9000.0}
        ]),
        :millisecond
      )

    assert hd(p.series).sum == 9.0

    unit = &elem(Chart.unit(:summary, &1, &2), 1)
    assert unit.(:millisecond, 12.3) == "ms"
    assert unit.(:millisecond, 0.5) == "µs"
    assert unit.(:microsecond, 2_000) == "ms"
    assert unit.(:nanosecond, 500) == "nanosecond"
    assert unit.(:millisecond, 0) == "millisecond"
  end

  test "other units are kept and only rounded" do
    p = Chart.scale(payload(:last_value, %{last: [12.3456]}), :percent)
    assert p.unit == "percent"
    assert hd(p.series).cols.last == [12.3]
    assert Chart.scale(payload(:sum, %{sum: [1]}), :unit).unit == ""
  end
end
