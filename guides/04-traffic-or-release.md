# More traffic or broken app?

Latency's rising, and there was a release around the same time. Before rolling it back, we want to know whether the release did it or the app's just busier.

## Where to look

On the **phoenix** tab, set the range to **7d** and compare to **week**. Read three charts together:

- The requests chart (from `phoenix.endpoint.stop.count`): the "all" line is total traffic.
- `phoenix.router_dispatch.stop.duration`: latency per route.
- `phoenix.endpoint.stop.duration`: latency for the whole app.

## What it looks like

Charts: the requests half of `phoenix.endpoint.stop.count` (top) and `phoenix.router_dispatch.stop.duration` (latency per route, bottom, with its table) on the **phoenix** tab, range **7d**, compare **week**.

![Requests and route latency over 7 days compared with the week before; every route rises with traffic after a release a day earlier](images/04-traffic-vs-week.png)

1. The release marker.
2. Total requests ("all") run above their week-ago line.
3. Route latencies rise together at the weekday peak, not just one route.
4. The routes' "vs week" figures are similar, which points at traffic rather than the release.

**Traffic.** Total requests rise against last week, and latency tends to rise with them across most routes at once, following the daily peaks. Ranked by change, the routes will probably show similar "vs week" figures; no single route stands out.

**Release.** Traffic matches last week, and one route, or a few, rises at the release marker and stays up through quiet hours as well as busy ones.

The trap is a release that happens to land just before a busy period. In one test a release went out a day before weekday traffic grew, and every latency spike sat to the right of its marker. Comparing with the previous week resolved it: every route had risen by a similar amount, and so had the request total.

A load test or a feature flag change can look like either. Calling `Lookback.mark("load test")` when it starts puts an amber line on every chart, so whoever reads them later knows what happened.

If it turns out to be traffic, [Checking performance headroom](06-headroom.md) shows how close the app came to its limits.

## What Lookback can't tell you

Where the extra traffic came from. Lookback records no client, referrer or user data.

## From code

```elixir
week_ago = DateTime.add(DateTime.utc_now(), -7, :day)
Lookback.query("phoenix.endpoint.stop.count", from: week_ago, compare: :week)
Lookback.query("phoenix.router_dispatch.stop.duration", from: week_ago, compare: :week)
```

If most routes have a similar `change` and the request total rose too, it is traffic.
