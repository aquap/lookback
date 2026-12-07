defmodule Lookback.PerfTest do
  # Lookback's own cost, against the PRD targets. Run with `mix test --only perf`.
  # Each budget is min(target, 1.5 x baseline), where the baseline was measured
  # on the reference runner, so a regression fails before it reaches the target.
  use ExUnit.Case

  import Telemetry.Metrics

  alias Lookback.Flusher

  @moduletag :perf
  @moduletag :tmp_dir
  @moduletag timeout: 300_000

  # Baselines in the unit of each test, measured on the reference runner.
  @baselines %{register_1000_ms: 1_250}

  defp budget(key, target) do
    case @baselines[key] do
      nil -> target
      measured -> min(target, 1.5 * measured)
    end
  end

  defp report(key, value, budget) do
    IO.puts(
      "perf #{inspect(key)}: #{Float.round(value / 1, 3)} (budget #{Float.round(budget / 1, 3)})"
    )

    assert value <= budget
  end

  defp median(list), do: list |> Enum.sort() |> Enum.at(div(length(list), 2))

  # Median per-event µs over batches of 100 events, each process timing its own
  # batches, so GC pauses and descheduling fall outside the median as they do in Benchee.
  defp per_event_us(procs, fun, batches \\ 2_000) do
    1..procs
    |> Enum.map(fn _ -> Task.async(fn -> for _ <- 1..batches, do: batch_us(fun) end) end)
    |> Task.await_many(60_000)
    |> List.flatten()
    |> median()
  end

  defp batch_us(fun) do
    t0 = System.monotonic_time()
    Enum.each(1..100, fn _ -> fun.() end)
    System.convert_time_unit(System.monotonic_time() - t0, :native, :nanosecond) / 100_000
  end

  defp start(dir, metrics) do
    start_supervised!({
      Lookback,
      # The benches size the series count themselves.
      otp_app: :lookback,
      store: :file,
      host_metrics: false,
      path: dir,
      ticker: false,
      metrics: metrics,
      max_series: 2_000,
      max_series_per_metric: 2_000
    })
  end

  defp five do
    [
      summary("perf.repo.query.total_time", tags: [:source], unit: {:native, :millisecond}),
      summary("perf.repo.query.query_time", tags: [:source], unit: {:native, :millisecond}),
      summary("perf.repo.query.queue_time", tags: [:source], unit: {:native, :millisecond}),
      distribution("perf.repo.query.decode_time", tags: [:source], unit: {:native, :millisecond}),
      counter("perf.repo.query.count", tags: [:source])
    ]
  end

  for {label, count} <- [{"1 metric", 1}, {"5 metrics", 5}], procs <- [1, 4] do
    test "handler, #{label}, #{procs} process(es)", %{tmp_dir: dir} do
      start(dir, Enum.take(five(), unquote(count)))
      m = %{total_time: 1_200_000, query_time: 900_000, queue_time: 100_000, decode_time: 50_000}
      emit = fn -> :telemetry.execute([:perf, :repo, :query], m, %{source: "users"}) end
      emit.()
      Flusher.tick(Lookback, at: 1_700_000_040)
      # Per event, including :telemetry.execute itself.
      us = per_event_us(unquote(procs), emit)
      key = {:handler, unquote(count), unquote(procs)}
      report(key, us, budget(key, if(unquote(procs) == 1, do: 2.0, else: 3.0)))
    end
  end

  defp series(dir, n) do
    metric =
      distribution("perf.op.duration", tags: [:k])

    start(dir, [metric])
    m = %{duration: 10}
    for k <- 1..n, do: :telemetry.execute([:perf, :op], m, %{k: k})
    :sys.get_state(Flusher.name(Lookback))
    for k <- 1..n, _ <- 1..3, do: :telemetry.execute([:perf, :op], m, %{k: k})
  end

  for n <- [200, 1_000] do
    test "flush tick at #{n} series", %{tmp_dir: dir} do
      series(dir, unquote(n))
      Flusher.tick(Lookback, at: 1_700_000_040)

      ms =
        for i <- 1..7 do
          {us, :ok} = :timer.tc(fn -> Flusher.tick(Lookback, at: 1_700_000_040 + i * 60) end)
          us / 1_000
        end
        |> median()

      report({:tick_ms, unquote(n)}, ms, budget({:tick_ms, unquote(n)}, 200))
    end
  end

  # A burst of new tag values: each route needs a header and a file for each
  # of two metrics.
  test "registration of 1,000 new routes", %{tmp_dir: dir} do
    start(dir, [
      distribution("perf.route.duration", tags: [:route]),
      counter("perf.route.count", tags: [:route])
    ])

    t0 = System.monotonic_time(:millisecond)
    for r <- 1..1_000, do: :telemetry.execute([:perf, :route], %{duration: 1}, %{route: "/r#{r}"})
    :sys.get_state(Flusher.name(Lookback), 60_000)
    ms = System.monotonic_time(:millisecond) - t0

    assert length(Lookback.headers()) == 2_001
    report(:register_1000_ms, ms, budget(:register_1000_ms, 2_000))
  end

  # Counts pwrite calls made by the Flusher. /proc/self/io syscw also counts
  # the BEAM's own wakeup writes, about 2.7 per flush per file.
  test "write calls per second at 200 series", %{tmp_dir: dir} do
    series(dir, 200)
    Flusher.tick(Lookback, at: 1_700_000_040)
    pid = Process.whereis(Flusher.name(Lookback))
    :erlang.trace(pid, true, [:call])
    :erlang.trace_pattern({:prim_file, :pwrite, :_}, true, [:call_count])
    for i <- 1..10, do: Flusher.tick(Lookback, at: 1_700_000_040 + i * 60)
    {:call_count, calls} = :erlang.trace_info({:prim_file, :pwrite, 2}, :call_count)
    :erlang.trace_pattern({:prim_file, :pwrite, :_}, false, [:call_count])
    report(:writes_per_s, calls / (10 * 60), budget(:writes_per_s, 10))
  end

  # Lookback's own memory, not the whole VM's, which varies by about 2 MB
  # between runs and counts memory the collector has freed but not yet returned.
  test "memory at 1,000 series", %{tmp_dir: dir} do
    series(dir, 1_000)
    Flusher.tick(Lookback, at: 1_700_000_040)
    pid = Process.whereis(Flusher.name(Lookback))
    :erlang.garbage_collect(pid)
    report(:memory_mb, owned_bytes(Lookback) / 1_048_576, budget(:memory_mb, 12))
  end

  # Lookback's processes, the ETS tables they own, and its persistent_term
  # entries with the counters and atomics arrays they point to.
  defp owned_bytes(sup) do
    pids = [Process.whereis(sup) | for({_, p, _, _} <- Supervisor.which_children(sup), do: p)]
    procs = Enum.sum(for p <- pids, do: elem(Process.info(p, :memory), 1))
    tables = for t <- :ets.all(), :ets.info(t, :owner) in pids, do: :ets.info(t, :memory)
    terms = for {{Lookback.Recorder, _} = k, v} <- :persistent_term.get(), do: {k, v}
    terms = terms ++ for {{Lookback.Recorder, _, _} = k, v} <- :persistent_term.get(), do: {k, v}
    words = Enum.sum(tables) + Enum.sum(for t <- terms, do: :erts_debug.flat_size(t))
    arrays = terms |> arrays(%{}) |> Map.values() |> Enum.sum()
    procs + words * :erlang.system_info(:wordsize) + arrays
  end

  defp arrays({:atomics, ref} = c, acc) when is_reference(ref),
    do: Map.put(acc, ref, :counters.info(c).memory)

  defp arrays(ref, acc) when is_reference(ref) do
    Map.put(acc, ref, :atomics.info(ref).memory)
  rescue
    ArgumentError -> acc
  end

  defp arrays(t, acc) when is_tuple(t), do: arrays(Tuple.to_list(t), acc)
  defp arrays(l, acc) when is_list(l), do: Enum.reduce(l, acc, &arrays/2)
  defp arrays(m, acc) when is_map(m), do: arrays(Map.to_list(m), acc)
  defp arrays(_, acc), do: acc

  test "page load, 13-month view, 3 charts", %{tmp_dir: dir} do
    metrics = for n <- 1..3, do: distribution("perf.chart#{n}.duration")
    start(dir, metrics)
    now = System.os_time(:second)

    row = fn t ->
      %{
        count: 10,
        sum: 100.0,
        min: 1.0,
        max: 9.0,
        p50: 5.0,
        p90: 7.0,
        p99: 8.0 + rem(t, 7),
        p999: 9.0
      }
    end

    for m <- metrics,
        do: Lookback.Test.History.write(Lookback, m, %{}, 3_600, (now - 400 * 86_400)..now, row)

    headers = Lookback.headers()

    ms =
      for _ <- 1..7 do
        {us, _} =
          :timer.tc(fn ->
            for h <- headers,
                do:
                  h
                  |> List.wrap()
                  |> then(
                    &Lookback.Chart.payload(Lookback.config(), &1, now - 396 * 86_400, now, now)
                  )
                  |> Jason.encode!()
          end)

        us / 1_000
      end
      |> median()

    report(:page_ms, ms, budget(:page_ms, 300))
  end
end
