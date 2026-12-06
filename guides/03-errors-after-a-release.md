# Error rate comparison

A release has gone out and something might be failing. We need to check whether requests are failing, and if so, how many, and on which routes.

## Where to look

On the **phoenix** tab, the status chart (`phoenix.endpoint.stop.count`) is split in two: requests by status class, with an "all" line for the total, and errors. The errors chart's caption gives the share directly, for example "4xx and 5xx: 2% of 11,109,569 requests".

Two charts below it break errors down by route:

- `phoenix.router_dispatch.exception.count`: exceptions per route and status class. An `Ecto.NoResultsError` counts as a 404, not a 500, because Plug maps it that way.
- `phoenix.router_dispatch.sent_5xx.count`: 500s that a controller sent on purpose (`send_resp(conn, 500, ...)`) without raising.

Both show a **5xx share** column per route: raised and sent 5xx errors together, as a share of that route's requests.

To count an incident, drag across the chart to zoom into it. Every total and share on the page then covers just the zoomed window.

## What it looks like

Chart: the errors half of `phoenix.endpoint.stop.count` (requests by status class) on the **phoenix** tab, range **7d**.

![Errors chart with the share of 4xx and 5xx in its caption, and a 5xx rise between two release markers](images/03-errors-and-share.png)

1. The caption gives the share of requests that failed in the window.
2. The 5xx rise.
3. The release that introduced it.
4. The fix release, after which 5xx falls back to its usual level.

Chart: `phoenix.router_dispatch.exception.count` (exceptions per route and status class) on the **phoenix** tab, range **7d**, compare **week**.

![Exceptions by route, with the 5xx share column and "new" in the vs week column](images/03-exceptions-by-route.png)

1. The route's 5xx share: raised and sent 5xx errors as a share of its requests.
2. "total new" in the "vs week" column: the route had no 5xx errors a week earlier.

Typically the 5xx line rises at a release marker and falls at the next one, the fix. In the exceptions table, the route at fault shows a 5xx share that was zero the week before; with compare on, its "vs week" column reads "total new" rather than a percentage, since a rise from zero has no sensible ratio.

The status chart counts what the client received, including 404s for paths with no route and 403s from a failed CSRF check, which never reach a controller. Static files and the LiveView websocket do not pass through it.

## What Lookback can't tell you

- The exception message and stack trace. The time window from the chart will usually find them in your logs or error tracker.
- Which users were affected.
- A request that ends in `throw` or `exit`, which is rare in Phoenix, is counted in the exceptions chart but not in the status chart.
- 4xx responses sent without raising (a 422 from a failed form, say) are counted in the status chart but not per route.
- Errors in a LiveView after the page has loaded, such as a crash in `handle_event`, produce no HTTP status.

## From code

```elixir
Lookback.query("phoenix.endpoint.stop.count",
  from: ~U[2026-12-03 14:00:00Z], to: ~U[2026-12-03 16:00:00Z])

Lookback.query("phoenix.router_dispatch.exception.count",
  from: DateTime.add(DateTime.utc_now(), -1, :day), compare: :week)
```

Each status class has a `total`, and the "all" series sums them. A route whose exceptions were zero a week ago has `change: :new`.
