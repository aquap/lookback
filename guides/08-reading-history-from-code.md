# Reading history from tools

We want the page's answers without the page: in iex, through a remote shell, or from an AI agent. `Lookback.query/2` returns them as plain data, with the same tier, ranking and comparison, so the numbers match.

## The call

```elixir
Lookback.query("phoenix.router_dispatch.stop.duration",
  from: DateTime.add(DateTime.utc_now(), -7, :day),
  compare: :week,
  limit: 10,
  points: 60)
```

The metric is named as on the page's chart titles. Options:

| Option | Default | Meaning |
|---|---|---|
| `:from`, `:to` | the last hour | DateTime or Unix seconds |
| `:compare` | none | `:previous`, `:week` or `:year` |
| `:tags` | all series | filter, such as `%{"route" => "/posts/:id"}` |
| `:limit` | 10 | series returned after ranking; "all" is always included |
| `:points` | 60 | time buckets per series |
| `:dir` | the running instance | read a copied directory instead |

The result holds each series' `count` and `sum` (or `total` for counters), and per measure its `mean`, `peak` and `latest`. With compare on it also has the compared figures and `change`, which is relative, `:new` when the earlier value was zero, and `nil` when the earlier window has no data. `points` holds, per bucket, the highest row value of each measure, so short spikes are not averaged away, and `nil` where Lookback was not recording, which is different from a count of 0 when it was recording but nothing happened; and `markers` lists releases, restarts, migrations and manual marks with their times.

Asking for a metric that does not exist returns `{:error, {:unknown_metric, names}}`, where `names` lists everything recorded. That is probably the quickest way to find out what is there. Asking for a comparison the stored history can't cover, such as `compare: :year` on a window longer than 36 days, returns `{:error, {:compare_window_too_long, compare, max_seconds}}` rather than a result without compare figures.

## In production

A release has a remote shell, so no extra endpoint is needed:

```sh
bin/my_app rpc 'Lookback.query("phoenix.router_dispatch.stop.duration", compare: :week) |> IO.inspect()'
```

## From a copy

To look at production history on another machine, copy the Lookback directory (for example `/var/lib/lookback/my_app`) and read it with `dir:`:

```elixir
Lookback.query("phoenix.router_dispatch.stop.duration", dir: "/tmp/prod-lookback/my_app")
```

`dir:` only reads. Do not start Lookback with its `:path` pointing at the copy: it would add its own markers and rows, and could delete old files whose modification times the copy carried over.

## For AI agents

Tidewave's `get_docs Lookback` returns the `Lookback` module documentation, which carries short recipes for the common questions: what changed after a release, how many requests failed, and what is recorded. These guides ship inside the package, under `deps/lookback/guides`, for agents that read files.

Two habits make an agent's conclusions match the page's. Compare with `:week` rather than with the hours just before a release, since a release on Sunday evening followed by Monday's traffic otherwise looks like a regression. And treat `change: :new` as the signal it is, since a ratio against zero is not one.
