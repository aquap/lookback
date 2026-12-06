# Reviewing a year of growth

We're looking at how load has grown over the year, and whether the machine's keeping up. Lookback keeps hourly rows for 400 days, enough to compare this month with the same month last year.

## Where to look

Set the range to **13mo**. Useful charts:

- The requests chart on the **phoenix** tab: the "all" line is total traffic.
- `lookback.host.cpu.utilisation`, `lookback.host.memory.used` and `lookback.host.disk.free` on the **lookback** tab.
- `my_app.repo.pool.busy` on the repo's tab, if the app has a database.

To compare a month with the same month last year, set the range to **30d** and compare to **year**, which draws the window 364 days earlier (364 rather than 365, so that weekdays line up). This needs 13 months of history, and it does not work at the 13mo range itself: storage holds 400 days, so a 13-month window shifted back a year finds only its last few weeks.

## What it looks like

Chart: the requests half of `phoenix.endpoint.stop.count` on the **phoenix** tab, range **13mo**.

![Requests over 13 months, growing through the year, with only the first and last release labelled](images/07-requests-13-months.png)

1. The first release in view keeps its label.
2. The band of requests rises through the year; its upper edge is the busy hours.
3. The last release in view keeps its label.
4. A release in between, shown as a line only; hover for its label.

At 13 months each point covers about 20 hours, drawn as a band from its lowest to its highest hour, so daily cycles become a band and the weekly peaks form its upper edge. Plan from that upper edge, since the mean tends to hide the busy hours that cause trouble.

Release markers become dense at this range. When their labels do not all fit in one row, only the first and last release in view keep a label; the rest show as lines with the label on hover. Zooming in brings the labels back.

## What Lookback can't tell you

- A forecast. The trend can usually be judged by eye from the upper edge of the band.
- Anything older than 400 days, which is the longest stored tier.
- Growth on other machines: each node records only itself.

## From code

```elixir
Lookback.query("phoenix.endpoint.stop.count",
  from: DateTime.add(DateTime.utc_now(), -396, :day), points: 56)
```

Fifty-six points over 13 months is roughly one a week.
