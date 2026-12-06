# Investigating memory usage

Memory use looks higher than it used to. We're interested in knowing if it's just following load, or whether we've got a leak.

## Where to look

On the **vm** tab, `vm.memory.total` is the memory the BEAM has allocated. On the **lookback** tab, `lookback.host.memory.used` and `lookback.host.memory.total` show the whole machine (these need `:os_mon` in `extra_applications`). Start at **90d**, then try **13mo**.

These charts are last values sampled every 10 seconds. Each stored row keeps the minimum and maximum of its samples, and a single-series chart draws last, min and max together, so long ranges still show the peaks and troughs of each hour.

## What it looks like

Chart: `vm.memory.total` on the **vm** tab, range **90d**.

![BEAM memory over 90 days: a sawtooth whose troughs rise after each restart](images/05-memory-sawtooth-90d.png)

1. A restart, where memory drops back.
2. A trough after one restart.
3. A later trough, higher than the one before: memory that does not come back.

A leak in an app that restarts on each release looks like a sawtooth: memory drops at each restart marker, then climbs again, and each trough sits higher than the one before. The troughs are generally the better signal. Peaks also rise when traffic grows, but memory that will not come back down after quiet nights or restarts is probably being held by something.

If memory climbs for weeks with no restarts at all, the sawtooth is missing and the line simply rises; the same reasoning applies to its overnight lows.

## What Lookback cannot tell you

Which process or ETS table holds the memory. Lookback records the total only. On the running node, LiveDashboard's **Processes** and **ETS** pages, sorted by memory, usually find the culprit within a minute or two.

## From code

```elixir
Lookback.query("vm.memory.total",
  from: DateTime.add(DateTime.utc_now(), -90, :day), points: 90)
```

Each of the 90 points holds the day's highest value of each measure. For the troughs, read the min line on the page.
