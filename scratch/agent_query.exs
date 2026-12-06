[days, dir] = arguments
from = DateTime.add(DateTime.utc_now(), -days, :day)
opts = if dir, do: [dir: dir], else: []
{:error, {:unknown_metric, names}} = Lookback.query("?", opts)
wanted = ~w(phoenix.router_dispatch.stop.duration phoenix.request.queries phoenix.request.db_time my_app.repo.query.query_time phoenix.endpoint.stop.count phoenix.router_dispatch.exception.count vm.memory.total)
top =
  for m <- wanted, m in names do
    case Lookback.query(m, opts ++ [from: from, compare: :week, limit: 3, points: 1]) do
      {:ok, r} -> {m, r.rank, for(s <- Enum.take(r.series, 3), do: {s.label, s.change, s[:total] || s[:count]})}
      e -> {m, e}
    end
  end
{:ok, r} = Lookback.query("phoenix.endpoint.stop.count", opts ++ [from: from, points: 1])
res = %{names: length(names), top: top, releases: for(mk <- r.markers, mk.kind in [:deploy, :migration], do: {mk.at, mk.label})}
IO.puts(inspect(Enum.drop(res.top, 3), limit: :infinity, pretty: true, width: 160))
