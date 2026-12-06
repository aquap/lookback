now = System.os_time(:second)
cfg = Lookback.config()
releases = for {at, :deploy, d} <- Lookback.events(now - 7 * 86400, now), at < now - 3600, do: {at, d[:vsn]}
hs = Enum.filter(Lookback.headers(), &(&1.name == ["phoenix", "router_dispatch", "stop", "duration"]))
p99 = fn h, from, to ->
  rows = for {_, r} <- Lookback.store(cfg, :range, [h, 600, from, to]), r, r.p99, do: r
  n = Enum.sum_by(rows, & &1.count)
  if rows == [], do: {nil, 0}, else: {Float.round(Enum.sum_by(rows, &(&1.p99 * &1.count)) / max(n, 1), 1), n}
end
for {at, vsn} <- releases do
  rows = for h <- hs, {b, n} = p99.(h, at - 86400, at), {a, _} = p99.(h, at, at + 86400), b && a, n > 1000, do: {h.tags["route"] || "all", b, a, Float.round(a / b, 2)}
  {DateTime.from_unix!(at), vsn, rows |> Enum.sort_by(&(-elem(&1, 3))) |> Enum.take(3)}
end
