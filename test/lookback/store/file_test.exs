defmodule Lookback.Store.FileTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Lookback.Series
  alias Lookback.Store.File, as: Store

  import Telemetry.Metrics

  @moduletag :tmp_dir

  defp header(tiers \\ [{60, 10}, {600, 6}]) do
    metric = summary("app.repo.query.total_time", unit: {:native, :millisecond}, tags: [:source])
    Series.header(metric, %{source: "users"}, tiers, 1_700_000_000)
  end

  test "a created file has its full size and a readable header", %{tmp_dir: dir} do
    h = header()
    assert :ok = Store.create(dir, h)
    assert File.stat!(Store.path(dir, h.id)).size == 4_096 + 10 * 48 + 6 * 48
    assert [{:ok, read}] = Store.headers(dir)
    assert read == h
    assert read.name == ["app", "repo", "query", "total_time"]
    assert read.tags == %{"source" => "users"}
  end

  test "a corrupted header is reported, not raised", %{tmp_dir: dir} do
    h = header()
    :ok = Store.create(dir, h)
    {:ok, fd} = :file.open(Store.path(dir, h.id), [:read, :write, :raw])
    :ok = :file.pwrite(fd, 20, <<255>>)
    :file.close(fd)
    assert [{:error, _, :corrupt}] = Store.headers(dir)
  end

  test "an empty file reads as all gaps", %{tmp_dir: dir} do
    h = header()
    :ok = Store.create(dir, h)

    assert Store.range(dir, h, 60, 600, 900) == [
             {600, nil},
             {660, nil},
             {720, nil},
             {780, nil},
             {840, nil}
           ]
  end

  property "rows read back from the ring; rows from an earlier lap read as gaps", %{tmp_dir: dir} do
    h = header([{60, 7}])
    :ok = Store.create(dir, h)

    check all(start <- integer(0..10_000), n <- integer(1..7), laps <- integer(1..3)) do
      t0 = start * 60

      rows =
        for i <- 0..(n - 1), do: {t0 + i * 60, %{count: i, sum: i * 1.0, min: 0.0, max: i * 2.0}}

      old = t0 - laps * 7 * 60
      :ok = Store.put(dir, for({t, r} <- rows, do: {h, 60, t, r}))

      assert Store.range(dir, h, 60, t0, t0 + n * 60) ==
               for({t, r} <- rows, do: {t, Map.put(r, :coverage, 1)})

      assert Enum.all?(Store.range(dir, h, 60, old, old + n * 60), fn {_, row} -> row == nil end)
    end
  end
end
