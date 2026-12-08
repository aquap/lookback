# Investigating performance reports

Someone's saying the app feels slow, or that one page does. We're looking for which route it is, when it started, and whether a release lines up with it.

## Where to look

Open the Lookback page in LiveDashboard and pick the **phoenix** tab. The chart titled `phoenix.router_dispatch.stop.duration` holds request latency per route. Set the range to **24h** (or **7d** if the complaint is vague about when it started) and set compare to **week**.

With compare on, the table under the chart is ranked by change against the same window a week earlier, and its caption says so. A week is the right comparison for most apps, because Monday morning is compared with last Monday morning rather than with Sunday night. The route that got slower is usually in the first row, with its "vs week" figure beside it.

The chart draws each route's p99 by default. The radio buttons in each table row switch that route to another measure (p50, p90, max and so on), and clicking a measure's column heading switches every route at once. A p99 that rose while the p50 stayed flat points at a minority of slow requests; a p50 that rose with it means the route is slower for nearly everyone.

## What it looks like

Chart: `phoenix.router_dispatch.stop.duration` (latency per route) on the **phoenix** tab, range **7d**, compare **week**.

![Route latency over 7 days compared with the week before; /feed triples after a release and ranks first](images/01-route-latency-vs-week.png)

1. The release where `/feed` steps up. Hover for the release identifier and time.
2. `/feed` after the release: its p99 has roughly tripled and stays up through every daily cycle.
3. The faint line is `/feed` a week earlier, still at the old level.
4. `/feed` ranks first with "p99 +87%": the average of its p99 line over these 7 days against the 7 days before. The figure is less than a tripling because the window also holds the days before the release.
5. "all" reads "p99 +0.3%": the overall p99 hides the regression completely.

The slower route's line sits well above its faded week-ago line, while the "all" line barely moves. That second part catches people out. In a test with a route carrying a fifth of the traffic, its p99 tripled and the "all" p99 moved by about 1%, because the overall figure is dominated by routes that were always slow. Looking only at the endpoint chart, or at "all", is how a regression on a busy route goes unnoticed for a week.

A release marker at the point where the line rises is the likely suspect, though not always the culprit. Hover over it for the release identifier and the time; clicking it centres the chart on the release. A release that only updated dependencies or OTP also gets a marker, with the same app version in its label as the release before it.

Without compare, the table ranks routes by total time spent in them over the window. A route that serves 50,000 requests at 40 ms ranks above one that serves five requests at 2 seconds, which is generally the right order for deciding where time goes.

## What Lookback can't tell you

It can't tell you which users were affected, since it has no notion of users. It also can't tell you why the route is slower. For that, go to [Code or database regression?](02-code-or-database.md).

## From code

```elixir
Lookback.query("phoenix.router_dispatch.stop.duration",
  from: DateTime.add(DateTime.utc_now(), -1, :day), compare: :week)
```

The first series after "all" is the one with the largest change. Its `change` field is relative (1.0 means it doubled, 2.0 that it tripled), and `markers` lists the releases in the window.
