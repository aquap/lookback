# Lookback

Lookback keeps 13 months of Phoenix LiveDashboard metrics on local disk and adds a page to the dashboard for browsing them. It runs inside the application, writes fixed-size files, and needs no database or external service. The intended use is a small app on a single VM: ad hoc debugging and capacity planning without running Prometheus.

## Installation

1. Add the dependency to `mix.exs`:

   ```elixir
   {:lookback, "~> 1.0"}
   ```

2. Add `Lookback` to the children of the Telemetry supervisor that Phoenix generates (`MyAppWeb.Telemetry`), beside the poller:

   ```elixir
   children = [
     {:telemetry_poller, measurements: periodic_measurements(), period: 10_000},
     Lookback
   ]
   ```

3. Point LiveDashboard at Lookback in the router:

   ```elixir
   live_dashboard "/dashboard",
     metrics: Lookback.Metrics,
     metrics_history: {Lookback, :metrics_history, []},
     additional_pages: [lookback: Lookback.Page]
   ```

With no further options Lookback records request latency per route, requests by the status class the client received (raised errors included), exceptions per route and status class, 500s sent without raising per route, endpoint time, LiveView socket connections, query timings for each repo in `:ecto_repos` (query time by table), queries and database time per request by route (queries in tasks the request starts included), connection pool use per repo (busy connections and queued callers, sampled every 10 s; pool size in the release tooltip), BEAM memory and run queues, and host CPU, memory and disk when `:os_mon` is in `extra_applications`. The stock Metrics page shows the same list, and after a restart it starts with the last hour instead of an empty chart.

A Lookback failure never stops the application. If it cannot start, it logs why and the application boots without it.

## The Lookback page

The page has a tab per metric group and one chart per metric. Ranges run from 1 hour to 13 months. Dragging across a chart zooms every chart on the page and reloads finer data where the storage still holds it; double-click returns to the selected range. A range view ending now redraws as each minute closes.

- **Compare** draws the previous period, the same window last week, or the same window 364 days ago as dashed lines.
- **Markers** draw releases (detected at boot from a change in the application's code, its dependencies' versions, the OTP release or the `:release` value; labelled `release <vsn> <id>`, where `<id>` is the start of `:release` or of the code fingerprint), restarts, migrations (read from `schema_migrations`) and manual marks. Each kind has a toolbar button. `Lookback.mark("load test")` adds a manual mark.
- **Series.** A tagged metric shows the "all" series and the busiest series by mean, up to 10 lines. The selector above the chart picks others.
- **Warnings** appear in a panel at the top when something needs attention: storage on a temporary or container filesystem, an unwritable directory, a series cap reached, or a changed metric definition.

Each chart uses the finest stored resolution that covers the window and sends about 500 points. A point that merges several stored rows is drawn as a shaded band from its lowest to its highest value, so overnight troughs and short spikes both stay visible. A p99 is hidden where a point holds fewer than 100 samples, and a p99.9 where it holds fewer than 1,000. Shading marks points built from incomplete data, such as the minutes around a restart.

## Reading history from code

`Lookback.query/2` returns one metric's window as plain data, ranked and summarised as on the page, with markers. It works in iex, through a release's remote shell (`bin/my_app rpc 'Lookback.query("phoenix.router_dispatch.stop.duration", compare: :week) |> IO.inspect()'`) and for AI agents, which find the recipes in the `Lookback` module docs. `dir:` reads a copied directory without writing to it.

## Storage

Each series is one preallocated file holding three rings of rows:

| Resolution | Kept for |
|---|---|
| 1 minute | 48 hours |
| 10 minutes | 30 days |
| 1 hour | 400 days |

Files are allocated at full size when a series first appears, so disk use does not grow over time. A distribution series takes about 1.1 MB and a counter about 0.4 MB. The default limit of 300 series puts the ceiling at roughly 330 MB; a typical app is estimated at around 75 MB.

Rows are written once a minute, one write per series file. Lookback never calls `fsync`. A crash of the BEAM, including `kill -9`, loses at most the minute in progress. An operating system crash may also lose rows the kernel has not yet written back, about 30 seconds with default settings.

The default directory is `~/.local/share/lookback/<otp_app>`. On a server, a dedicated directory such as `/var/lib/lookback` is a better choice; pass it as `:path`. A path inside the release directory, the system temporary directory, or a tmpfs or overlay mount triggers a warning, because the data would not survive a redeploy.

Under `mix test` Lookback keeps rows in memory and writes nothing to disk. A release does not include Mix, so production always uses files.

## Upgrades

A series file records its format version and row layout. After an upgrade that changes either, Lookback sets each older file aside as `<id>.v<version>.lkb` at boot, records into a new file from the first minute, and copies the old rows across in the background (newest first, one series a second, slower while the VM is busy); the page notes when older history is still being copied. Files from a newer version, after a downgrade, wait aside with a warning.

## Options

All options go in the child spec, for example `{Lookback, path: "/var/lib/lookback"}`.

| Option | Default | Meaning |
|---|---|---|
| `:path` | `~/.local/share/lookback` | Root directory; each app (and `:instance`) gets a subdirectory |
| `:metrics` | `Lookback.Metrics.default/0` | `Telemetry.Metrics` definitions to record |
| `:max_series` | 300 | Series limit across all metrics |
| `:max_series_per_metric` | 50 | Tag combinations per metric before the rest fold into "other"; routes, methods and status classes are exempt |
| `:tiers` | see Storage | `[{step_seconds, rows}, ...]`; applies to series created after the change |
| `:host_metrics` | `true` | Record CPU, memory and disk through `:os_mon` |
| `:migrations` | `true` | Mark migrations from each repo's `schema_migrations` |
| `:store` | `:file`, or `:memory` under `mix test` | Where rows are kept |
| `:release` | none | Release identifier such as a commit SHA, e.g. `System.get_env("GIT_SHA")`; names release markers and marks a redeploy of unchanged code |
| `:instance` | none | Distinguishes two instances of one app sharing a `:path` |
| `:name` | `Lookback` | Registered name, for running more than one Lookback |

A series counts towards the caps while it has had an event within the span of the tier before the coarsest (30 days by default). A tag value that stops for longer gives up its slot to new values. Its file keeps the history and is deleted once it has gone unwritten for its longest tier (400 days by default). Tag values are cut to 200 bytes of valid UTF-8, and values that are not strings, atoms or numbers are recorded as `invalid`.

`Lookback.Metrics` provides `phoenix/0`, `repo/1`, `vm/0` and `default/0` for building a custom list. A per-metric limit goes in the metric's reporter options: `reporter_options: [lookback: [max_series: 100]]`.

In development, shorter tiers save disk:

```elixir
{Lookback, tiers: [{60, 2_880}, {600, 1_008}]}
```

## Cost

Measured on a 4 vCPU VM with OTP 27:

- Recording an event with five metrics takes 1.0 to 1.5 µs; a single metric takes about 0.5 µs.
- The minute flush takes about 60 ms for 1,000 idle series and 100 to 130 ms when all of them had events.
- Memory is under 12 MB at 1,000 series.

## Not included

There is no alerting, no tracing, no clustering and no export to other systems. Each node records its own metrics.

## Licence

MIT
