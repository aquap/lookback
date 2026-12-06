# Checking performance headroom

We're checking how close the app gets to its limits at its busiest hour, and which limit it reaches first.

## Where to look

Set the range to **7d**, so that every weekday peak is in view. The charts are last values sampled every 10 seconds. A single-series chart draws last, min and max together: read the max line, or the peak column in the table, for each period's highest sample. Where a chart has several series, such as disk free with several mounts, choose the max measure in the table.

On the **lookback** tab (host charts need `:os_mon` in `extra_applications`):

- `lookback.host.cpu.utilisation`: CPU in percent.
- `lookback.host.memory.used` against `lookback.host.memory.total`.
- `lookback.host.disk.free`, one series per mount.
On the repo's tab (named after the app, such as **my_app**):

- `my_app.repo.pool.busy` and `my_app.repo.pool.queue`: database connections in use, and callers waiting for one.

On the **vm** tab:

- `vm.total_run_queue_lengths.total`: processes waiting for a scheduler. A run queue that stays above the number of CPU cores at peak usually means the BEAM has more work than it can schedule.

## Reading the pool charts

Charts: `my_app.repo.pool.busy` (top) and `my_app.repo.pool.queue` (bottom) on the **my_app** tab, range **7d**.

![Busy connections and waiting callers over 7 days, with the pool size in the release tooltip](images/06-pool-busy-and-queue.png)

1. Busy connections reach nearly 10 at a weekday peak.
2. Callers queue for a connection: the pool was full.
3. The release tooltip gives the pool size in force, here 10.

The pool size is in the release marker's tooltip, for example "MyApp.Repo pool 10", taken from the repo's config at boot. Busy connections close to that number at peak means the pool is nearly full. A queue above zero means it was full: callers were waiting, and `my_app.repo.query.queue_time` will have risen at the same moment.

Whichever resource gets closest to its limit at the weekly peak is the one to plan for first. On many small Phoenix apps that turns out to be the pool rather than the CPU, which is cheap to fix by raising `pool_size`, provided the database can take the extra connections.

## What Lookback can't tell you

- Spikes shorter than the 10-second sample. A pool that fills for two seconds may show no queue, though `queue_time` per query still records the wait.
- Busy connections read high while connections reconnect during a database outage; the outage itself shows in errors and query times.
- When a limit will be reached. Lookback does not forecast; [Reviewing a year of growth](07-a-year-of-growth.md) shows the trend to judge by eye.

## From code

```elixir
week_ago = DateTime.add(DateTime.utc_now(), -7, :day)
Lookback.query("my_app.repo.pool.busy", from: week_ago)
Lookback.query("lookback.host.cpu.utilisation", from: week_ago)
```

Each series' `measures.max.peak` is the highest sample in the window.
