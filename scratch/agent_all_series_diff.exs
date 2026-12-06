now = System.os_time(:second)
cfg = Lookback.config()
[days] = arguments
releases = for {at, k, _} <- Lookback.events(now - days * 86400, now), k in [:deploy, :migration], at < now - 3600, do: {at, k}
val = fn h, r ->
  case h.kind do
    :distribution -> r.p99 && {r.p99, r.count}
    :summary -> r.count > 0 && {r.sum / r.count, r.count}
    :counter -> {r.count / 600, 1}
    :last_value -> r.last && {r.last, 1}
  end
end
avg = fn h, from, to ->
  vs = for {_, r} <- Lookback.store(cfg, :range, [h, 600, from, to]), r, v = val.(h, r), v, do: v
  w = Enum.sum_by(vs, &elem(&1, 1))
  if w > 0, do: {Enum.sum_by(vs, fn {v, c} -> v * c end) / w, w}
end
for {at, kind} <- releases do
  changed =
    for h <- Lookback.headers(), b = avg.(h, at - 86400, at), a = avg.(h, at, at + 86400), b && a,
        {bv, bn} = b, {av, _} = a, bv > 0, bn >= 100, ratio = av / bv, ratio > 1.4 or ratio < 0.7,
        do: {Enum.join(h.name, "."), h.tags, Float.round(bv / 1, 3), Float.round(av / 1, 3)}
  {DateTime.from_unix!(at), kind, changed}
end
|> Enum.reject(&(elem(&1, 2) == []))
