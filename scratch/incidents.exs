# Seeds one incident scenario as synthetic history and serves the dashboard.
# Usage: MIX_ENV=test mix run scratch/incidents.exs <scenario> <port>
import Telemetry.Metrics

[scenario, port] = System.argv()
scenario = String.to_atom(scenario)
port = String.to_integer(port)

Application.put_env(:lookback, TestApp.Endpoint,
  url: [host: "localhost"],
  secret_key_base: String.duplicate("a", 64),
  live_view: [signing_salt: "lookback-test"],
  render_errors: [formats: [html: TestApp.ErrorHTML]],
  server: false
)

Application.put_env(:phoenix, :json_library, Jason)
Logger.configure(level: :warning)
{:ok, _} = TestApp.Endpoint.start_link()

defmodule MyApp.Repo do
  def config, do: [telemetry_prefix: [:my_app, :repo], pool_size: 10]
end

repos = [MyApp.Repo]

metrics =
  Lookback.Metrics.phoenix() ++ Lookback.Metrics.requests(repos) ++
    Lookback.Metrics.repo(MyApp.Repo) ++ Lookback.Metrics.pool(repos) ++
    Lookback.Metrics.vm() ++ Lookback.Host.metrics()
by_name = Map.new(metrics, &{Enum.join(&1.name, "."), &1})

dir = Path.join("/home/user/incidents", Atom.to_string(scenario))
File.rm_rf!(dir)
ldir = Path.join(dir, "lookback")
File.mkdir_p!(ldir)

d = 86_400
h = 3_600
now = System.os_time(:second)
# Day boundaries in UTC; the app's users are in UTC for simplicity.
today = div(now, d) * d

# Releases: roughly every 3-4 days at 14:00, plus the scenario's own.
incident_at =
  case scenario do
    :p99 -> today - 2 * d + 14 * h
    :n_plus_one -> today - 3 * d + 11 * h
    :errors -> today - 1 * d + 15 * h
    :leak -> today - 40 * d + 14 * h
    :migration -> today - 5 * d + 10 * h
    :traffic -> nil
  end

routine = for k <- 1..120, t = today - k * 3 * d - rem(k, 2) * d + 14 * h, t < now - 6 * h, do: t
releases = Enum.sort(Enum.reject([incident_at | routine], &is_nil/1))
# Scenario 3: a fix release six hours after the bad one.
releases = if scenario == :errors, do: Enum.sort([incident_at + 6 * h | releases]), else: releases
first = now - 400 * d

events =
  [{first, :boot, %{fingerprint: "f0", release: nil}}] ++
    Enum.flat_map(Enum.with_index(releases), fn {t, i} ->
      fp = :crypto.hash(:sha256, "#{i}") |> Base.encode16(case: :lower)
      [{t, :boot, %{fingerprint: fp, release: nil}}, {t, :deploy, %{fingerprint: fp, vsn: "0.1.0", release: nil}}]
    end) ++
    for(k <- 1..10, do: {today - k * 37 * d + 3 * h, :restart, %{}}) ++
    for k <- [9, 31, 75, 160, 300] do
      t = Enum.min_by(releases, &abs(&1 - (now - k * d)))
      {t + 20, :migration, %{repo: MyApp.Repo, version: Calendar.strftime(DateTime.from_unix!(t), "%Y%m%d%H%M%S")}}
    end ++
    if(scenario == :migration,
      do: [{incident_at + 20, :migration, %{repo: MyApp.Repo, version: "20261130100000"}}],
      else: []
    )

{:ok, _, _} = Lookback.Events.open(ldir)
:ok = Lookback.Events.append(ldir, Enum.sort_by(events, &elem(&1, 0)))

{:ok, _} =
  Supervisor.start_link(
    [{Lookback, otp_app: :lookback, path: dir, ticker: false, store: :file, metrics: metrics,
      host_metrics: false, migrations: false}],
    strategy: :one_for_one
  )

# --- The model -----------------------------------------------------------
# Routes: {route, share of traffic, p50 ms, p99 ms, queries per request}
routes = [
  {"/", 0.30, 15, 60, 2},
  {"/posts", 0.20, 25, 120, 3},
  {"/posts/:id", 0.25, 20, 90, 3},
  {"/api/feed", 0.15, 30, 150, 5},
  {"/login", 0.05, 40, 200, 2},
  {"/admin/reports", 0.05, 200, 900, 20},
  {"/users/:id", 0.03, 30, 150, 3},
  {"/settings", 0.02, 35, 180, 3},
  {"/search", 0.04, 60, 400, 4},
  {"/api/comments", 0.03, 25, 120, 2},
  {"/api/notifications", 0.04, 12, 50, 1},
  {"/auth/callback", 0.01, 80, 500, 3},
  {"/uploads", 0.01, 120, 1500, 2},
  {"/sitemap.xml", 0.005, 300, 1200, 30},
  {"/webhooks/stripe", 0.005, 40, 300, 4},
  {"/about", 0.01, 8, 30, 0},
  {"/tags/:tag", 0.02, 30, 140, 3},
  {"/rss", 0.01, 50, 250, 3},
  {"/health", 0.03, 2, 6, 1}
]

# Queries per request by table, per route.
tables = %{
  "/" => [posts: 1, sessions: 1], "/posts" => [posts: 1, users: 1, tags: 1],
  "/posts/:id" => [posts: 1, comments: 1, users: 1], "/api/feed" => [posts: 2, users: 2, notifications: 1],
  "/login" => [users: 1, sessions: 1], "/admin/reports" => [reports: 15, users: 5],
  "/search" => [posts: 3, tags: 1], "/tags/:tag" => [tags: 1, posts: 2],
  "/api/comments" => [comments: 2], "/api/notifications" => [notifications: 1],
  "/sitemap.xml" => [posts: 30], "/rss" => [posts: 3], "/health" => [raw: 1], "/about" => []
}

noise = fn t, salt -> 1 + 0.12 * :math.sin(t / 997 + salt) * :math.cos(t / 4_271 + 2 * salt) end
after? = fn t -> incident_at != nil and t >= incident_at end

# Requests per second: daily cycle peaking mid-afternoon, quieter weekends,
# 40% growth over the year. Scenario 6 adds a doubling ramp over the last 10 days.
rate = fn t ->
  hour = rem(t, d) / h
  daily = 0.25 + 0.75 * :math.pow(max(0.0, :math.sin((hour - 6) / 24 * 2 * :math.pi())), 2)
  weekday = Date.day_of_week(DateTime.from_unix!(t))
  week = if weekday in [6, 7], do: 0.6, else: 1.0
  growth = 1 + 0.4 * (t - first) / (400 * d)

  ramp =
    if scenario == :traffic and t > now - 10 * d,
      do: 1 + min(1.0, (t - (now - 10 * d)) / (7 * d)),
      else: 1.0

  6.0 * daily * week * growth * ramp * noise.(t, 1)
end

peak = 6.0 * 1.4

# Latency factor from load: rises steeply as utilisation passes ~70%.
load = fn t -> min(rate.(t) / (peak * 2.2), 0.85) end
congestion = fn t -> 1 + 0.15 * load.(t) / (1 - load.(t)) end

route_model = fn {route, share, p50, p99, q}, t ->
  {p50, p99, q, err} =
    case {scenario, route, after?.(t)} do
      {:p99, "/posts/:id", true} -> {p50 * 1.4, p99 * 3.0, q, 0}
      {:n_plus_one, "/posts", true} -> {p50 + 20, p99 + 90, q + 25, 0}
      {:n_plus_one, "/api/feed", true} -> {p50 + 25, p99 + 110, q + 25, 0}
      {:errors, "/api/feed", true} -> if t < incident_at + 6 * h, do: {p50, p99, q, 0.08}, else: {p50, p99, q, 0}
      {:migration, r, true} when r in ["/posts", "/posts/:id"] -> {p50 * 2.2, p99 * 3.5, q, 0}
      _ -> {p50, p99, q, 0}
    end

  c = congestion.(t)
  r = rate.(t) * share
  mix = Map.get(tables, route, users: q)
  mix = if q > Enum.sum(Keyword.values(mix)) and route in ["/posts", "/api/feed"], do: [{:comments, 25} | mix], else: mix
  %{rate: r, p50: p50 * c * noise.(t, 3), p99: p99 * c * c * noise.(t, 5), q: Enum.sum(Keyword.values(mix)), mix: mix, err: err}
end

# Each route's latency is log-normal, fitted to its p50 and p99. The "all"
# and endpoint series use the true mixture, so a change on one route moves
# them only as much as it would in a real app.
lognorm = fn p50, p99 -> {:math.log(p50), :math.log(p99 / p50) / 2.3263} end

mix_q = fn parts, q ->
  cdf = fn lx -> Enum.sum_by(parts, fn {w, {mu, s}} -> w * 0.5 * (1 + :math.erf((lx - mu) / (s * :math.sqrt(2)))) end) end
  Enum.reduce(1..60, {-5.0, 12.0}, fn _, {lo, hi} ->
    mid = (lo + hi) / 2
    if cdf.(mid) < q, do: {mid, hi}, else: {lo, mid}
  end)
  |> then(fn {lo, hi} -> :math.exp((lo + hi) / 2) end)
end

dist_row = fn parts, r, step ->
  count = max(0, round(r * step))
  total_w = Enum.sum_by(parts, &elem(&1, 0))

  if count == 0 or total_w == 0 do
    %{count: 0, sum: 0.0, min: nil, max: nil, p50: nil, p90: nil, p99: nil, p999: nil}
  else
    parts = Enum.map(parts, fn {w, d} -> {w / total_w, d} end)
    mean = Enum.sum_by(parts, fn {w, {mu, s}} -> w * :math.exp(mu + s * s / 2) end)
    p999 = mix_q.(parts, 0.999)
    %{count: count, sum: mean * count, min: mix_q.(parts, 0.0005), max: p999 * 1.6,
      p50: mix_q.(parts, 0.5), p90: mix_q.(parts, 0.9), p99: mix_q.(parts, 0.99), p999: p999}
  end
end

summary_row = fn n, mean, max -> %{count: n, sum: mean * n, min: mean * 0.1, max: max} end

# Memory in KB: steady ~260 MB; in scenario 4 a leak of ~14 MB/day accrues
# from the bad release and resets at each restart.
last_boot = fn t -> Enum.filter(releases, &(&1 <= t)) |> List.last() || first end

memory = fn t ->
  base = 260_000 + 25_000 * load.(t) + 8_000 * noise.(t, 7)
  leak = if scenario == :leak and after?.(t), do: 14_000 * (t - max(last_boot.(t), incident_at)) / d, else: 0
  base + leak
end

rows_at = fn t, step ->
  rs = Enum.map(routes, &{elem(&1, 0), route_model.(&1, t)})
  total = Enum.sum_by(rs, fn {_, m} -> m.rate end)
  ok_total = Enum.sum_by(rs, fn {_, m} -> m.rate * (1 - m.err) end)
  errors = Enum.map(rs, fn {route, m} -> {route, m.rate * m.err} end)

  # The route distributions only see requests that did not raise.
  parts = for {route, m} <- rs, do: {route, m.rate * (1 - m.err), lognorm.(m.p50, m.p99)}

  route_rows =
    for {route, w, ln} <- parts,
        do: {"phoenix.router_dispatch.stop.duration", %{route: route}, dist_row.([{w, ln}], w, step)}

  mixture = Enum.map(parts, fn {_, w, ln} -> {w, ln} end)
  all = {"phoenix.router_dispatch.stop.duration", %{}, dist_row.(mixture, ok_total, step)}
  endpoint = {"phoenix.endpoint.stop.duration", %{}, dist_row.(mixture, total, step)}

  # endpoint.stop sees every response, raised 500s included.
  status =
    for {cls, share} <- [{"2xx", 0.968}, {"3xx", 0.02}, {"4xx", 0.0118}, {"5xx", 0.0002}] do
      extra = if cls == "5xx", do: Enum.sum_by(errors, &elem(&1, 1)), else: 0
      {"phoenix.endpoint.stop.count", %{status_class: cls}, %{count: round((ok_total * share + extra) * step)}}
    end

  exceptions =
    for {route, e} <- errors, e > 0 or route == "/admin/reports" do
      base = if route == "/admin/reports", do: 0.0005, else: 0.0
      {"phoenix.router_dispatch.exception.count", %{route: route, status_class: "5xx"}, %{count: round((e + base) * step)}}
    end

  slow_table? = scenario == :migration and after?.(t)
  per_query = fn src -> if slow_table? and src == :posts, do: 18.0, else: (if src == :reports, do: 6.0, else: 1.2) end
  queue_mean = 0.05 + 0.4 * load.(t) * load.(t)

  by_src =
    for {_, m} <- rs, {src, n} <- m.mix, reduce: %{} do
      acc -> Map.update(acc, src, m.rate * n, &(&1 + m.rate * n))
    end

  n_all = round(Enum.sum(Map.values(by_src)) * step)
  mean_all = if n_all > 0, do: Enum.sum_by(by_src, fn {src, qps} -> qps * step * per_query.(src) end) / n_all, else: 1.0

  src_rows =
    for {src, qps} <- by_src, n = round(qps * step), n > 0,
        do: {"my_app.repo.query.query_time", %{source: to_string(src)}, summary_row.(n, per_query.(src), per_query.(src) * 25)}

  repo_rows = src_rows ++ [
    {"my_app.repo.query.queue_time", %{}, summary_row.(n_all, queue_mean, 30.0)},
    {"my_app.repo.query.decode_time", %{}, summary_row.(n_all, 0.08, 4.0)},
    {"my_app.repo.query.total_time", %{}, summary_row.(n_all, mean_all + queue_mean + 0.08, 120.0)}
  ]

  # Per request: queries and DB time, by route and all.
  req = fn {route, m} ->
    db = Enum.sum_by(m.mix, fn {src, n} -> n * per_query.(src) end) + m.q * queue_mean
    w = m.rate * (1 - m.err)
    q = max(m.q, 0.5)
    {route, w, lognorm.(q, q * 1.3), lognorm.(max(db, 0.1), max(db, 0.1) * 3)}
  end

  reqs = Enum.map(rs, req)

  req_rows =
    Enum.flat_map(reqs, fn {route, w, lq, ld} ->
      [{"phoenix.request.queries", %{route: route}, dist_row.([{w, lq}], w, step)},
       {"phoenix.request.db_time", %{route: route}, dist_row.([{w, ld}], w, step)}]
    end) ++
      [{"phoenix.request.queries", %{}, dist_row.(Enum.map(reqs, fn {_, w, lq, _} -> {w, lq} end), ok_total, step)},
       {"phoenix.request.db_time", %{}, dist_row.(Enum.map(reqs, fn {_, w, _, ld} -> {w, ld} end), ok_total, step)}]

  pool_rows = [
    {"lookback.repo.pool.busy", %{repo: "MyApp.Repo"}, %{last: 1 + 8 * load.(t), min: 0.0, max: min(10.0, 2 + 9 * load.(t))}},
    {"lookback.repo.pool.queue", %{repo: "MyApp.Repo"}, %{last: 0.0, min: 0.0, max: if(load.(t) > 0.8, do: 3.0, else: 0.0)}}
  ]

  lv = fn v -> %{last: v, min: v * 0.97, max: v * 1.03} end
  mem = memory.(t)

  vm_rows = [
    {"vm.memory.total", %{}, lv.(mem)},
    {"vm.total_run_queue_lengths.total", %{}, lv.(3 * load.(t) * load.(t))},
    {"vm.total_run_queue_lengths.cpu", %{}, lv.(3 * load.(t) * load.(t))},
    {"vm.total_run_queue_lengths.io", %{}, lv.(0.0)},
    {"lookback.host.cpu.utilisation", %{}, lv.(4 + 85 * load.(t))},
    {"lookback.host.memory.used", %{}, lv.(1.1e9 + mem * 1024)},
    {"lookback.host.memory.total", %{}, lv.(4.0e9)},
    {"lookback.host.disk.free", %{mount: "/"}, lv.(30.0e9 - (t - first) * 200)}
  ]

  [all, endpoint | route_rows] ++ status ++ exceptions ++ repo_rows ++ req_rows ++ pool_rows ++ vm_rows
end

tiers = [{3_600, now - 400 * d}, {600, now - 30 * d}, {60, now - 48 * h}]
last_closed = div(now, 60) * 60 - 60

for {step, from} <- tiers do
  from = div(from, step) * step

  from..(last_closed - step)//step
  |> Enum.flat_map(fn t ->
    for {name, tags, row} <- rows_at.(t + div(step, 2), step), do: {by_name[name], tags, step, t, row}
  end)
  |> Enum.chunk_every(2_000)
  |> Enum.each(&(:ok = Lookback.Flusher.put(Lookback, &1)))
end

{:ok, _} = Bandit.start_link(plug: TestApp.Endpoint, port: port, ip: :loopback)
IO.puts("ready #{scenario} on #{port} incident_at=#{incident_at}")
Process.sleep(:infinity)
