# Code or database regression?

A page is slower after a release or a migration (see [Investigating performance reports](01-investigating-a-slow-app.md) for finding which route). We're working out whether it's running more queries, running slower queries, or waiting for a database connection. Four charts tell them apart.

## Where to look

On the **phoenix** tab:

- `phoenix.request.queries`: queries per request, by route.
- `phoenix.request.db_time`: database time per request, by route.

On the tab named after your app (for example **my_app**), for each repo:

- `my_app.repo.query.query_time`: query time, by table (the table in the query's FROM clause, or `raw` for SQL sent through `Repo.query`).
- `my_app.repo.query.queue_time`: time spent waiting for a free connection.

Keep compare on **week** and the range around the release.

## Reading the charts

Chart: `phoenix.request.queries` (queries per request, by route) on the **phoenix** tab, range **7d**, compare **week**.

![Queries per request by route over 7 days; /feed rises tenfold after a release](images/02-queries-per-request.png)

1. The release marker.
2. `/feed` after the release. The line is the p99: before the release, 99% of `/feed` requests ran 10 queries or fewer, and afterwards 100 or fewer. In the table, the mean column shows that the typical `/feed` request now runs 40 queries. A tenfold rise in queries for the same page usually means an N+1, where the page loads a list and then runs one more query for each item in it.
3. `/feed`'s row, ranked first by change against the week before; the other routes have not moved.

Chart: `my_app.repo.query.query_time` (query time, by table) on the **my_app** tab, range **7d**.

![Query time by table over 7 days; one table rises at a migration marker](images/02-query-time-by-table.png)

1. The migration marker, labelled with the migration's version.
2. Query time on `comments` rises from the migration onwards.
3. Other tables stay flat, so the problem is confined to one table.

| Cause | Queries per request | DB time per request | Query time by table | Queue time |
|---|---|---|---|---|
| N+1 | up | up | flat or down | flat |
| Slower join or missing index | flat | up | up on one table | flat |
| Pool exhausted | flat | up | flat | up |

An N+1 is the cause most likely to mislead when the repo charts are read alone. It adds many cheap queries, so the mean query time can fall while the route gets slower; in one test the mean dropped by 16% while two routes slowed by 75%. Queries per request is the chart that shows it plainly: a route that ran 4 queries a request and now runs 40 is hard to miss.

A migration that slows one table typically shows as a rise in that table's query time, starting at the migration marker. Migration markers come from the repo's `schema_migrations` table and carry the migration's version number.

Queries that Ecto runs in parallel tasks, such as preloading several associations at once, are counted against the request that started them.

## What Lookback cannot tell you

- The SQL statement itself. LiveDashboard's Ecto Stats page shows statements live on Postgres when `ecto_psql_extras` is installed.
- A slow joined table other than the FROM table: a query on `posts` joining `comments` is counted under `posts`.
- Queries in a LiveView after the page has loaded (clicks, form submits, live navigation). Only the first, plain HTTP request is counted per route.
- Queries from background jobs and other processes outside a request. They appear in the repo charts but in no route's figures.

## From code

```elixir
week_ago = DateTime.add(DateTime.utc_now(), -7, :day)
Lookback.query("phoenix.request.queries", from: week_ago, compare: :week)
Lookback.query("my_app.repo.query.query_time", from: week_ago, compare: :week)
Lookback.query("my_app.repo.query.queue_time", from: week_ago, compare: :week)
```
