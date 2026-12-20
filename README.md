# Lookback

Lookback keeps 13 months of Phoenix LiveDashboard metrics on local disk and adds a page to the dashboard for browsing them. It runs inside the application, writes fixed-size files, and needs no database or external service. It is meant for a small app on a single VM, where the questions are "what changed after that release?" and "how much headroom is left?", and running Prometheus would be more machinery than the app itself.

## Installation

1. Add the dependency to `mix.exs`:

   ```elixir
   {:lookback, "~> 0.9.4"}
   ```

2. Add `Lookback` to the children of the Telemetry supervisor that Phoenix generates (`MyAppWeb.Telemetry`), beside the poller:

   ```elixir
   children = [
     {:telemetry_poller, measurements: periodic_measurements(), period: 10_000},
     Lookback
   ]
   ```

3. Add the Lookback page and its history to the router's `live_dashboard` call, keeping your own `metrics:` list:

   ```elixir
   live_dashboard "/dashboard",
     metrics: MyAppWeb.Telemetry,
     metrics_history: {Lookback, :metrics_history, []},
     additional_pages: [lookback: Lookback.Page]
   ```

A Lookback failure never stops the application. If it can't start, it logs why and the application boots without it.

## What it records

With no options, Lookback records:

- request latency per route, and for the whole endpoint;
- requests by the status class the client received, including raised errors, unmatched paths and failed CSRF checks;
- exceptions per route and status class, and 500s sent without raising, per route;
- for each repo in `:ecto_repos`: total, query, queue and decode times, with query time broken down by table;
- queries and database time per request, by route, including queries run in tasks the request starts;
- connection pool use per repo (busy connections and waiting callers, sampled every 10 seconds);
- BEAM memory and run queues, and host CPU, memory and disk when `:os_mon` is in `extra_applications`;
- LiveView socket connections.

LiveDashboard's Metrics page keeps its own charts. Where Lookback records a metric of the same name (endpoint and route latency, repo times, VM memory and run queues), the chart opens with the last hour filled in after a restart. The others, such as channel and socket durations, start empty as before. To see Lookback's list on that page instead, set `metrics: Lookback.Metrics`. That page draws a distribution as a histogram with no time axis, and a counter only from events that carry a `:count` measurement, so the list it gets shows distributions as summaries (one line per route over time) and counters as running totals of their events.

## The Lookback page

The page has a tab per metric group, sorted by name as on the Metrics page, and a chart per metric, with ranges from 1 hour to 13 months. Dragging across a chart zooms every chart on the page and reloads finer data where the storage still holds it; double-clicking steps back out. The zoomed window gets its own button under the ranges, stays in the address, and carries over to the other tabs. A drag that reaches a chart's right edge keeps following the latest data at that width. A view that ends now redraws as each minute closes.

- **Compare** draws the previous period, the same window a week earlier, or the same window 364 days earlier (so weekdays line up), in the same colour but fainter.
- **Series.** A chart with several series, such as one per route, draws "all" and up to 9 others, with the top 4 in colour. Without compare they are ranked by total (time spent, for times) or, for counters, by count; with compare, by the size of the change in the default measure. The table under the chart lists every series with its latest value, peak, count, the total it ranks by, share where one applies, and change. Each row can switch its own measure (p50, p90, p99, p99.9, min, mean or max), and clicking a measure's heading switches them all.
- **Markers** draw releases, deps updates, OTP updates, restarts, migrations (read from `schema_migrations`) and manual marks, each with its own toolbar button. Each boot is compared with the one before. A new `:release` value or app version is a release, labelled `release <vsn> <id>`, and so is changed code when nothing else changed. Otherwise a new OTP release or erts version is an OTP update, labelled `OTP 28`, and a changed application version is a deps update, labelled with the applications that changed, such as `deps ecto, phoenix +1`. A boot that changes several of these gets one marker, chosen in that order, and its tooltip lists every application that changed. A dependency's macros and a new OTP compiler change the app's compiled code too (a Phoenix update changes the router and endpoint; an OTP update changes every module), so without `:release` a code change shipped together with a dependency update shows as a deps update. Where labels crowd, deps and OTP updates lose theirs first. Hovering shows the details, including each repo's pool size; clicking centres the chart on the marker. A manual mark records something Lookback cannot see, such as a load test or a feature flag change: `Lookback.mark("checkout flag on", %{flag: :new_checkout})` draws an amber line on every chart, with the map's keys and values in its tooltip.
- **Warnings** appear in a panel at the top when something needs attention, for example storage on a temporary filesystem, an unwritable directory, a series limit reached, or a file that could not be read.

Each chart uses the finest stored resolution that covers the window and sends about 500 points. A point that merges several stored rows is drawn as a band from its lowest to its highest value, so overnight troughs and short spikes both stay visible. A p99 is hidden where a point holds fewer than 100 samples, and a p99.9 where it holds fewer than 1,000. Light grey shades time Lookback did not record in full, such as the app being down or the seconds around a restart, and hovering there says "not recording" or how much was recorded. Time that was recorded with no events reads as zero: counters draw 0, and other lines are joined by a thin grey line where a bucket has no samples.

## Guides

The guides walk through common questions with the charts that answer them:

- [Investigating performance reports](guides/01-investigating-a-slow-app.md)
- [Code or database regression?](guides/02-code-or-database.md)
- [Error rate comparison](guides/03-errors-after-a-release.md)
- [More traffic or broken app?](guides/04-traffic-or-release.md)
- [Investigating memory usage](guides/05-memory-leak.md)
- [Checking performance headroom](guides/06-headroom.md)
- [Reviewing a year of growth](guides/07-a-year-of-growth.md)
- [Reading history from tools](guides/08-reading-history-from-code.md)

## Reading history from code

`Lookback.query/2` returns one metric's window as plain data, ranked and summarised as on the page, with markers:

```elixir
Lookback.query("phoenix.router_dispatch.stop.duration", compare: :week)
```

It works in iex, through a release's remote shell (`bin/my_app rpc '...'`) and for AI agents, which find recipes in the `Lookback` module docs. `dir:` reads a copied directory without writing to it.

## Your own metrics

Any `Telemetry.Metrics` definition can be recorded. For a fact about the app itself, such as a signup or a checkout, emit a telemetry event where the fact happens and count it:

```elixir
:telemetry.execute([:my_app, :signup], %{count: 1}, %{kind: :returning})
```

```elixir
def metrics do
  Lookback.Metrics.default() ++
    [counter("my_app.signup.count", tags: [:kind])]
end
```

Keep tag values to a small, known set (`:new` and `:returning`, a plan name), never a user or order id: each tag value becomes a series with its own file, and a metric folds values beyond 50 into "other". In a LiveView, emit from code that runs once per action, such as `handle_event`, or check `connected?(socket)` in `mount`, which otherwise runs twice per page view.

Lookback counts events, not people. "How many signups this week" is a good fit; "how many distinct users came back" is product analytics and belongs in the app's database or an analytics tool.

## Storage

Each series is one preallocated file holding three rings of rows:

| Resolution | Kept for |
|---|---|
| 1 minute | 48 hours |
| 10 minutes | 30 days |
| 1 hour | 400 days |

Files are allocated at full size when a series first appears, so disk use does not grow over time. A distribution series takes about 1.1 MB, a summary 0.8 MB, a last value 0.7 MB and a counter 0.4 MB. With the defaults, an app with 20 routes, one repo and about 10 tables uses roughly 90 MB; the limit of 300 series puts the ceiling at about 330 MB.

Rows are written once a minute, one write per series file. Lookback never calls `fsync` on that path. A crash of the BEAM, including `kill -9`, loses at most the minute in progress; an operating system crash may also lose rows the kernel has not yet written back, about 30 seconds with default settings.

The default directory is `~/.local/share/lookback/<otp_app>`. On a server, a dedicated directory such as `/var/lib/lookback` is a better choice; pass it as `:path`. A path inside the release directory, the system temporary directory, or a tmpfs or overlay mount raises a warning, because the data would not survive a redeploy.

Under `mix test`, Lookback keeps rows in memory and writes nothing to disk. A release does not include Mix, so production always uses files.

### Changing retention

`:tiers` sets each resolution and how many rows it keeps, as `[{step_seconds, rows}, ...]` from finest to coarsest; each step should divide the next. The defaults are `[{60, 2_880}, {600, 4_320}, {3_600, 9_600}]`. A file holds every row of every tier, so retention trades directly against disk: a distribution row takes 64 bytes, a summary 48, a last value 40 and a counter 24.

```elixir
# Two years of hourly history: a distribution file grows from 1.1 MB to 1.6 MB.
{Lookback, path: "/var/lib/lookback", tiers: [{60, 2_880}, {600, 4_320}, {3_600, 17_520}]}

# A week of 1-minute rows for closer debugging: also about 1.5 MB per distribution.
{Lookback, path: "/var/lib/lookback", tiers: [{60, 10_080}, {600, 4_320}, {3_600, 9_600}]}

# Development: two days of minutes and a week of 10-minute rows, about 0.25 MB per distribution.
{Lookback, tiers: [{60, 2_880}, {600, 1_008}]}
```

The longest tier also sets when a file that has gone unwritten is deleted, and the second-coarsest sets how long a quiet series keeps its place under the series limits. After a schedule change, each existing series records into a new file from the first minute, and its old rows are copied across in the background, about one series a second. Rows older than a shortened tier's reach are dropped, as are rows of a step the new schedule no longer has; a new coarser step starts empty.

## Upgrades

Each series file records its format version and row layout. After an upgrade that changes either, Lookback renames the older file to `<id>.v<version>.lkb` at boot, records into a new file from the first minute, and copies the old rows across in the background: newest first, about one series a second, slower if the system is busy. Until a series is copied the page shows its recent data, with a note that older history is being copied. Files written by a newer version, after a downgrade, are set aside with a warning.

### Supported upgrade paths

An upgrade in place keeps history when it moves within a major version (1.2 to 1.5) or up one major version (1.5 to 2.3). Each release keeps the steps that read data from its own major version and the one before, and drops older ones. To go from 1.x to 3.x, upgrade to 2.x first and keep it running until the page no longer shows a note that older history is being copied; only then move to 3.x.

The 0.x releases count as one series, not as a major version: 1.0 is the last release that reads 0.x data. From any 0.x release, upgrade to 1.0 and let its copies finish before going further.

A file that no supported path reaches is set aside as `<id>.v<version>.lkb` with a warning, its history is not shown, and the series records into a new file. The set-aside file is deleted once it is older than the longest tier.

## Options

All options go in the child spec, for example `{Lookback, path: "/var/lib/lookback"}`. An unknown option is logged and ignored.

| Option | Default | Meaning |
|---|---|---|
| `:path` | `~/.local/share/lookback` | Root directory; each app (and `:instance`) gets a subdirectory |
| `:metrics` | `Lookback.Metrics.default/0` | `Telemetry.Metrics` definitions to record |
| `:max_series` | 300 | Series limit across all metrics |
| `:max_series_per_metric` | 50 | Tag combinations per metric before the rest fold into "other"; routes, methods and status classes are exempt |
| `:tiers` | see Changing retention | `[{step_seconds, rows}, ...]`; existing series are copied into a new schedule |
| `:timezone` | UTC | IANA zone such as `"Asia/Kolkata"`; buckets follow its standard offset, so hours start on the local hour, and at 13 months each chart point is one day from local midnight. Changing it copies existing series onto the new grid in the background, moving each row to the new bucket that holds its start (an hourly row moves by under an hour). Needs the host to configure a time zone database (for example tzdata); without one Lookback logs a warning and uses UTC |
| `:host_metrics` | `true` | Record CPU, memory and disk through `:os_mon` |
| `:migrations` | `true` | Mark migrations from each repo's `schema_migrations` |
| `:store` | `:file`, or `:memory` under `mix test` | Where rows are kept |
| `:release` | none | Release identifier such as a commit SHA, for example `System.get_env("GIT_SHA")`; names release markers, marks a redeploy of unchanged code, and tells a code change apart from a dependency update shipped with it |
| `:instance` | none | Distinguishes two instances of one app sharing a `:path` |
| `:name` | `Lookback` | Registered name, for running more than one Lookback |

A series counts towards the limits while it has had an event within the span of the second-coarsest tier (30 days by default); a tag value that stops for longer gives up its slot. Its file keeps the history and is deleted once it has gone unwritten for the longest tier (400 days by default). Tag values are cut to 200 bytes, invalid UTF-8 bytes become `?`, and values that are not strings, atoms, floats or 64-bit integers are recorded as `invalid`.

`Lookback.Metrics` provides `phoenix/0`, `repo/1`, `requests/1`, `pool/1`, `vm/0` and `default/0` for building a custom list. A per-metric limit goes in the metric's reporter options: `reporter_options: [lookback: [max_series: 100]]`. A distribution resolves values from 0.01 to 60,000 in its unit, within 5%; values outside go into the end buckets, so their percentiles read as the nearest end while count, sum, min and max stay exact, and the page shows a `value_clamped` warning naming the metric. A metric with values outside that range sets its own: `reporter_options: [lookback: [range: {0.001, 60_000}]]`. Changing a distribution's range keeps its history.

## Cost

Measured on a 4 vCPU VM with OTP 27:

- A request with the default metrics and no queries adds about 2.5 µs; with three queries, about 5.4 µs.
- The minute flush takes 50 to 80 ms for 1,000 idle series and 100 to 130 ms when all of them had events.
- Memory stays under 12 MB at 1,000 series.

## Not included

There is no alerting, no forecasting, no tracing and no export to other systems. In a cluster, each node records its own metrics to its own disk, and the page shows the node chosen in LiveDashboard's node selector; there is no combined view across nodes. The `[:lookback, :warning]` telemetry event is there for a host that wants to send warnings somewhere.

## Licence

MIT
