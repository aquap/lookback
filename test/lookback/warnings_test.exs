defmodule Lookback.WarningsTest do
  use ExUnit.Case

  @endpoint TestApp.Endpoint

  import ExUnit.CaptureLog
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Telemetry.Metrics

  alias Lookback.Flusher

  @moduletag :tmp_dir
  @metrics [
    summary("test.op.duration"),
    distribution("test.dist.value", reporter_options: [lookback: [range: {1, 100}]]),
    distribution("test.dist.other", reporter_options: [lookback: [range: {1, 100}]])
  ]

  defp start(opts) do
    start_supervised!(
      {Lookback,
       [otp_app: :lookback, store: :file, host_metrics: false, ticker: false, metrics: @metrics] ++
         opts}
    )

    :sys.get_state(Flusher.name(Lookback))
  end

  defp codes, do: Enum.map(Lookback.warnings(), & &1.code)

  test "a path under the system temporary directory is ephemeral" do
    dir = Path.join(System.tmp_dir!(), "lookback-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    log = capture_log(fn -> start(path: dir) end)
    assert codes() == [:ephemeral_path]
    assert log =~ "ephemeral_path"

    {:ok, _view, html} = live(build_conn(), "/dashboard/lookback")
    assert html =~ "not persistent"
  end

  test "a persistent path raises nothing", %{tmp_dir: dir} do
    start(path: dir)
    assert codes() == []
  end

  test "an unwritable directory degrades Lookback instead of crashing it", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "lookback"), "a file where the directory should be")

    capture_log(fn ->
      start(path: dir)
      :telemetry.execute([:test, :op], %{duration: 1})
      Flusher.tick(Lookback, at: 1_700_000_040)
    end)

    assert :storage_unwritable in codes()
    assert Process.alive?(Process.whereis(Flusher.name(Lookback)))
  end

  test "values outside a distribution's range are reported", %{tmp_dir: dir} do
    start(path: dir)

    capture_log(fn ->
      :telemetry.execute([:test, :dist], %{value: 5})
      Flusher.tick(Lookback, at: 1_700_000_040)
      :telemetry.execute([:test, :dist], %{value: 5_000})
      Flusher.tick(Lookback, at: 1_700_000_100)
    end)

    assert [%{code: :value_clamped, details: %{metrics: ["test.dist.value"]}}] =
             Lookback.warnings()
  end

  test "every metric with values outside its range is named, on the page too", %{tmp_dir: dir} do
    start(path: dir)

    log =
      capture_log(fn ->
        :telemetry.execute([:test, :dist], %{value: 0.5})
        Flusher.tick(Lookback, at: 1_700_000_040)
        :telemetry.execute([:test, :dist], %{value: 0.5, other: 500})
        Flusher.tick(Lookback, at: 1_700_000_100)
      end)

    # Logged once, when it was first raised.
    assert length(String.split(log, "value_clamped")) == 2

    assert [%{details: %{metrics: ["test.dist.value", "test.dist.other"]}}] = Lookback.warnings()

    {:ok, _view, html} = live(build_conn(), "/dashboard/lookback")
    assert html =~ "widen :range for that metric: test.dist.value, test.dist.other ("
  end

  test "values in range are not reported, down to the floor and up to the ceiling", %{
    tmp_dir: dir
  } do
    start(path: dir)
    :telemetry.execute([:test, :dist], %{value: 1, other: 100})
    Flusher.tick(Lookback, at: 1_700_000_040)
    assert Lookback.warnings() == []
  end

  test "raising an active warning keeps since and updates last seen" do
    table = :ets.new(:warnings, [:public])
    long_ago = System.os_time(:second) - 3_600
    :ets.insert(table, {{:warning, :value_clamped}, long_ago, long_ago, %{metrics: ["a"]}})

    refute Lookback.Warnings.raise(table, :value_clamped, %{metrics: ["b"]})

    assert [%{since: ^long_ago, last_seen: last, details: %{metrics: ["a", "b"]}}] =
             Lookback.Warnings.list(table)

    assert last > long_ago
  end

  test "the page shows when a warning raised an hour ago was last seen", %{tmp_dir: dir} do
    start(path: dir)
    table = Lookback.table(Lookback)
    long_ago = System.os_time(:second) - 3_600
    :ets.insert(table, {{:warning, :value_clamped}, long_ago, long_ago, %{metrics: ["a"]}})

    {:ok, _view, html} = live(build_conn(), "/dashboard/lookback")
    refute html =~ "last seen"

    Lookback.Warnings.raise(table, :value_clamped, %{metrics: ["a"]})
    {:ok, _view, html} = live(build_conn(), "/dashboard/lookback")
    assert html =~ ~r/for that metric: a \(since [^,]+, [^,]+, last seen /
  end

  test "a backward clock step is reported once", %{tmp_dir: dir} do
    start(path: dir)

    capture_log(fn ->
      Flusher.tick(Lookback, at: 1_700_000_100)
      Flusher.tick(Lookback, at: 1_700_000_040)
      Flusher.tick(Lookback, at: 1_700_000_000)
    end)

    assert codes() == [:clock_step]
  end

  test "a raising tag_values function is caught and reported", %{tmp_dir: dir} do
    metric = counter("test.bad.count", tags: [:x], tag_values: fn _ -> raise "boom" end)

    start_supervised!(
      {Lookback,
       otp_app: :lookback,
       store: :file,
       host_metrics: false,
       ticker: false,
       metrics: [metric],
       path: dir}
    )

    capture_log(fn ->
      :telemetry.execute([:test, :bad], %{})
      :sys.get_state(Flusher.name(Lookback))
    end)

    assert codes() == [:handler_error]
    assert [_] = :telemetry.list_handlers([:test, :bad])
  end
end
