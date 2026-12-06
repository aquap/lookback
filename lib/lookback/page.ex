defmodule Lookback.Page do
  @moduledoc """
  LiveDashboard page showing Lookback's history.

      live_dashboard "/dashboard", additional_pages: [lookback: Lookback.Page]
  """

  use Phoenix.LiveDashboard.PageBuilder

  alias Lookback.Chart

  @ranges [
    {"1h", 3_600},
    {"6h", 6 * 3_600},
    {"24h", 86_400},
    {"7d", 7 * 86_400},
    {"30d", 30 * 86_400},
    {"90d", 90 * 86_400},
    {"13mo", 396 * 86_400}
  ]
  @default_range "24h"

  # Shift of the compared window: the window's own length, or a fixed span.
  # Last year is 364 days, so weekdays line up.
  @compares [{"none", nil}, {"previous", :window}, {"week", 7 * 86_400}, {"year", 364 * 86_400}]

  @uplot Path.expand("../../priv/uplot", __DIR__)
  @hook Path.expand("page.js", __DIR__)
  @external_resource @hook
  @uplot_js File.read!(Path.join(@uplot, "uPlot.iife.min.js"))
  @uplot_css File.read!(Path.join(@uplot, "uPlot.min.css"))
  @hook_js File.read!(@hook)

  defmacrop hook_script do
    template = """
    <script :type={Phoenix.LiveView.ColocatedHook} name=".LookbackChart" runtime nonce={@csp_nonces.script}>
    (() => {
    if (!window.uPlot) { #{@uplot_js}; window.uPlot = uPlot; }
    #{@hook_js}
    })()
    </script>
    """

    quote do: sigil_H(unquote({:<<>>, [], [template]}), [])
  end

  # Marker kinds, each a toolbar toggle, all on by default.
  @marker_kinds [
    {"deploy", "releases"},
    {"restart", "restarts"},
    {"migration", "migrations"},
    {"mark", "marks"}
  ]

  @impl true
  def init(opts), do: {:ok, %{lookback: Keyword.get(opts, :name, Lookback)}}

  @impl true
  def menu_link(_session, _capabilities), do: {:ok, "Lookback"}

  @impl true
  def mount(_params, %{lookback: lookback}, socket) do
    config = Lookback.config(lookback)
    groups = if config, do: groups(config.metrics), else: []

    {:ok,
     assign(socket,
       lookback: lookback,
       config: config,
       groups: groups,
       uplot_css: @uplot_css,
       selected: %{},
       measures: %{},
       markers: Enum.map(@marker_kinds, &elem(&1, 0))
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    range =
      if List.keymember?(@ranges, params["range"], 0), do: params["range"], else: @default_range

    group =
      List.keyfind(socket.assigns.groups, params["nav"], 0) || List.first(socket.assigns.groups)

    socket =
      assign(socket,
        range: range,
        group: group,
        compare:
          if(List.keymember?(@compares, params["compare"], 0),
            do: params["compare"],
            else: "none"
          ),
        zoom: nil,
        zooms: [],
        warnings: Lookback.warnings(socket.assigns.lookback)
      )

    if connected?(socket), do: send(self(), :load)
    {:noreply, socket}
  end

  @impl true
  def handle_info(:load, socket) do
    now = System.os_time(:second)
    closed = Lookback.closed(socket.assigns.lookback)
    socket = assign(socket, closed: closed)
    {:noreply, push_charts(socket, now - Map.new(@ranges)[socket.assigns.range], now, now)}
  end

  # A range view ending now is redrawn when the Flusher has closed another
  # minute; a zoomed view stays as it is.
  @impl true
  def handle_refresh(%{assigns: %{zoom: nil}} = socket) do
    if connected?(socket) and Lookback.closed(socket.assigns.lookback) != socket.assigns[:closed],
      do: send(self(), :load)

    {:noreply, socket}
  end

  def handle_refresh(socket), do: {:noreply, socket}

  @impl true
  # Each zoom remembers the window it replaced; a click on a marker centres
  # the window on it and turns compare off.
  def handle_event("lookback:zoom", %{"from" => from, "to" => to} = params, socket)
      when from < to do
    socket =
      socket
      |> assign(zoom: {from, to}, zooms: [socket.assigns.zoom | socket.assigns.zooms])
      |> then(&if params["centre"], do: assign(&1, compare: "none"), else: &1)

    {:noreply, push_charts(socket, from, to, System.os_time(:second))}
  end

  # Double-click: back to the previous window, or to the selected range at the top.
  def handle_event("lookback:back", _params, socket) do
    case socket.assigns.zooms do
      [{from, to} | rest] ->
        socket = assign(socket, zoom: {from, to}, zooms: rest)
        {:noreply, push_charts(socket, from, to, System.os_time(:second))}

      _ ->
        send(self(), :load)
        {:noreply, assign(socket, zoom: nil, zooms: [])}
    end
  end

  def handle_event("lookback:series", %{"chart" => id} = params, socket) do
    socket = update(socket, :selected, &Map.put(&1, id, Map.get(params, "labels", [])))
    {from, to} = socket.assigns.window
    {:noreply, push_charts(socket, from, to, System.os_time(:second))}
  end

  # A measure for one series, or without a label for every series on the chart.
  def handle_event("lookback:measure", %{"chart" => id, "measure" => m} = params, socket) do
    picks =
      case params do
        %{"label" => label} -> Map.put(Map.get(socket.assigns.measures, id, %{}), label, m)
        _ -> %{"*" => m}
      end

    socket = update(socket, :measures, &Map.put(&1, id, picks))

    {from, to} = socket.assigns.window
    {:noreply, push_charts(socket, from, to, System.os_time(:second))}
  end

  def handle_event("lookback:markers", %{"kind" => kind}, socket) do
    markers = socket.assigns.markers

    socket =
      assign(socket, markers: if(kind in markers, do: markers -- [kind], else: [kind | markers]))

    {from, to} = socket.assigns.window
    {:noreply, push_charts(socket, from, to, System.os_time(:second))}
  end

  defp push_charts(%{assigns: %{group: {_, metrics}}} = socket, from, to, now) do
    socket = assign(socket, window: {from, to})
    headers = Enum.group_by(Lookback.headers(socket.assigns.lookback), & &1.name)
    markers = markers(socket.assigns.lookback, from, to, socket.assigns.markers)

    series = fn metric ->
      kind = Lookback.Series.kind(metric)
      for h <- Map.get(headers, Lookback.Series.name(metric), []), h.kind == kind, do: h
    end

    built =
      for metric <- metrics, (s = series.(metric)) != [], into: %{} do
        {metric.name, payload(socket, s, from, to, now, total: status?(metric))}
      end

    # Window counts per route of another metric, taken from its chart when it
    # is on this page.
    counts = fn name ->
      case built[name] do
        nil ->
          case Map.get(headers, Enum.map(name, &Atom.to_string/1), []) do
            [] -> %{}
            hs -> by_route(Chart.payload(socket.assigns.config, hs, from, to, now))
          end

        payload ->
          by_route(payload)
      end
    end

    Enum.reduce(metrics, socket, fn metric, socket ->
      id = chart_id(metric)

      case built[metric.name] do
        nil ->
          push_event(socket, "lookback:data", %{id: id, empty: %{since: nil}})

        payload ->
          {payload, ranked} = payload |> share(metric, counts) |> choose(socket, id)
          payload = measure(payload, socket, id)

          push_event(
            socket,
            "lookback:data",
            Map.merge(payload, %{
              id: id,
              ranked: ranked,
              unit: unit(metric),
              markers: markers,
              empty: empty(payload, series.(metric))
            })
          )
      end
    end)
  end

  defp push_charts(socket, _from, _to, _now), do: socket

  defp status?(metric),
    do: Lookback.Series.kind(metric) == :counter and metric.tags == [:status_class]

  defp by_route(payload) do
    Enum.reduce(payload.series, %{}, fn
      %{tags: %{"route" => route}, count: c}, acc when is_integer(c) ->
        Map.update(acc, route, c, &(&1 + c))

      _, acc ->
        acc
    end)
  end

  # Window shares. A status class's share of every request; a route counter's
  # share of that route's requests, which are its completed requests (the
  # latency distribution's count) plus its exceptions, since a request that
  # raises emits no router_dispatch.stop.
  defp share(payload, metric, counts) do
    cond do
      status?(metric) ->
        total = Enum.sum(for s <- payload.series, s.label != "all", do: s.count || 0)
        payload |> Map.put(:total, total) |> put_shares(fn s -> s.label != "all" && total end)

      Lookback.Series.kind(metric) == :counter and :route in metric.tags and
          Enum.take(metric.event_name, 2) == [:phoenix, :router_dispatch] ->
        requests = counts.([:phoenix, :router_dispatch, :stop, :duration])
        exceptions = counts.([:phoenix, :router_dispatch, :exception, :count])
        route = & &1.tags["route"]

        put_shares(payload, fn s ->
          route.(s) && Map.get(requests, route.(s), 0) + Map.get(exceptions, route.(s), 0)
        end)

      true ->
        payload
    end
  end

  defp put_shares(payload, denominator) do
    update_in(payload.series, fn series ->
      for s <- series do
        d = denominator.(s)
        Map.put(s, :share, if(is_integer(d) and d > 0 and is_integer(s.count), do: s.count / d))
      end
    end)
  end

  # Series ranked by total time (distributions, summaries), total count
  # (counters) or mean (other kinds) in the window; with compare on, by the
  # size of their change against the compared window, series without values
  # in both windows following by total. By default "all" plus the highest,
  # up to 10 lines.
  @shown 10

  # Default measure per kind on charts with several series; series rank by it.
  @default_measure %{distribution: "p99", summary: "mean", last_value: "last"}

  defp choose(payload, socket, id) do
    old = Map.new((payload[:compare] || %{series: []}).series, &{&1.label, &1})
    col = rank_column(payload)
    # Paired buckets carry a low and a high value; the line and its "vs"
    # figure use the high.
    col = {col, payload.step != payload.tier}

    ranked =
      payload.series
      |> Enum.sort_by(fn s ->
        change = if payload[:compare], do: change(payload.kind, s, old[s.label], col)
        {s.label != "all", rank_change(change), -total(payload.kind, s, col)}
      end)
      |> Enum.map(& &1.label)

    chosen = Map.get(socket.assigns.selected, id, Enum.take(ranked, @shown))
    order = ranked |> Enum.with_index() |> Map.new()

    keep =
      &(&1
        |> Enum.filter(fn s -> s.label in chosen end)
        |> Enum.sort_by(fn s -> order[s.label] end))

    payload =
      payload
      |> Map.update!(:series, keep)
      |> Map.put(:rank, rank_name(payload, socket.assigns.compare))
      |> then(fn p -> if p[:compare], do: update_in(p.compare.series, keep), else: p end)

    {payload, ranked}
  end

  defp total(kind, s, _col) when kind in [:distribution, :summary], do: s.sum || 0
  defp total(:counter, s, _col), do: s.count || 0
  defp total(_kind, s, col), do: mean_or_nil(drawn(s, col)) || 0

  # Relative change of the default measure's mean, or of the total for a
  # counter: :new when the compared value is zero, nil without values in both.
  @doc false
  def change(:counter, s, old, _col), do: relative(s.count, old && old.count)

  def change(_kind, s, old, col),
    do: relative(mean_or_nil(drawn(s, col)), old && mean_or_nil(drawn(old, col)))

  defp drawn(s, {col, false}), do: s.cols[col]
  defp drawn(s, {col, true}), do: s.cols[col] |> Enum.drop(1) |> Enum.take_every(2)

  defp relative(now, then) when is_number(now) and is_number(then) do
    cond do
      then != 0 -> (now - then) / then
      now != 0 -> :new
      true -> nil
    end
  end

  defp relative(_now, _then), do: nil

  # Sort key: new series first, then the largest change either way, then
  # series without a change.
  defp rank_change(nil), do: {2, 0}
  defp rank_change(:new), do: {0, 0}
  defp rank_change(change), do: {1, -abs(change)}

  defp rank_name(payload, compare) do
    cond do
      payload[:compare] -> "by change vs #{compare}"
      payload.kind in [:distribution, :summary] -> "by total time"
      payload.kind == :counter -> "by total"
      true -> "by mean"
    end
  end

  defp mean_or_nil(values) do
    case Enum.reject(values || [], &is_nil/1) do
      [] -> nil
      vs -> Enum.sum(vs) / length(vs)
    end
  end

  # Series rank by the kind's default measure, so rows keep their place when
  # one of them switches measure.
  defp rank_column(payload) do
    Enum.find(
      payload.columns,
      hd(payload.columns),
      &(Atom.to_string(&1) == @default_measure[payload.kind])
    )
  end

  # With several series each row picks its own measure, the kind's default
  # unless chosen. A measure a series has no value for in the window is
  # unavailable for it; a series with values in other measures but none in its
  # chosen one has too few samples for it.

  defp measure(%{series: [_, _ | _], columns: [_, _ | _] = columns} = payload, socket, id) do
    default = @default_measure[payload.kind]
    chosen = Map.get(socket.assigns.measures, id, %{})
    has? = fn s, c -> Enum.any?(s.cols[c], &(&1 != nil)) end

    keep = fn series ->
      for s <- series do
        name = Map.get(chosen, s.label, Map.get(chosen, "*", default))
        col = Enum.find(columns, hd(columns), &(Atom.to_string(&1) == name))
        available = for c <- columns, has?.(s, c), do: Atom.to_string(c)
        values = &Enum.reject(s.cols[&1], fn v -> v == nil end)

        stats =
          Map.new(columns, fn c ->
            case values.(c) do
              [] -> {Atom.to_string(c), nil}
              vs -> {Atom.to_string(c), [List.last(vs), Enum.max(vs)]}
            end
          end)

        %{s | cols: Map.take(s.cols, [col])}
        |> Map.merge(%{
          measure: col,
          available: available,
          stats: stats,
          sparse: available != [] and not has?.(s, col)
        })
      end
    end

    payload
    |> Map.merge(%{measures: Enum.map(columns, &Atom.to_string/1), default: default})
    |> Map.update!(:series, keep)
    |> then(fn p -> if p[:compare], do: update_in(p.compare.series, keep), else: p end)
  end

  defp measure(payload, _socket, _id), do: payload

  defp payload(socket, series, from, to, now, opts) do
    config = socket.assigns.config

    case shift(socket.assigns.compare, from, to) do
      nil ->
        Chart.payload(config, series, from, to, now, opts)

      shift ->
        main = Chart.payload(config, series, from, to, now, [tier_from: from - shift] ++ opts)
        # Whole display buckets, so both windows share one grid.
        width = if main.step == main.tier, do: main.step, else: 2 * main.step
        shift = max(1, round(shift / width)) * width

        old =
          Chart.payload(
            config,
            series,
            main.start - shift,
            to - shift,
            now,
            [tier_from: from - shift] ++ opts
          )

        Map.put(main, :compare, %{label: socket.assigns.compare, series: old.series})
    end
  end

  defp shift("none", _from, _to), do: nil
  defp shift(compare, from, to), do: shift(Map.new(@compares)[compare], from, to, compare)
  defp shift(:window, from, to, _), do: to - from
  defp shift(seconds, _from, _to, _), do: seconds

  # A window with no values: says when recording of this metric started.
  defp empty(payload, headers) do
    values = for s <- payload.series, {_, col} <- s.cols, v <- col, v != nil, do: v

    if values == [], do: %{since: headers |> Enum.map(& &1.created_at) |> Enum.min()}
  end

  defp markers(lookback, from, to, shown) do
    for {at, kind, data} <- Lookback.events(from, to, lookback),
        Atom.to_string(kind) in shown do
      %{at: at, kind: kind, label: marker_label(kind, data), detail: marker_detail(kind, data)}
    end
  end

  # A release is named by the host's :release value, else by its fingerprint.
  defp marker_label(:deploy, data),
    do: "release #{data[:vsn]} #{String.slice(data[:release] || data[:fingerprint] || "", 0, 7)}"

  defp marker_label(:restart, _data), do: "restart"
  defp marker_label(:migration, data), do: "migration #{data[:version]}"
  defp marker_label(:mark, data), do: data[:label]

  # The full release value (or the fingerprint's start) and the pool sizes.
  defp marker_detail(:deploy, data) do
    id =
      case data do
        %{release: r} when is_binary(r) -> r
        %{fingerprint: f} when is_binary(f) -> "fingerprint #{String.slice(f, 0, 12)}"
        _ -> nil
      end

    pools = for {repo, size} <- Map.get(data, :pool_sizes, %{}), do: "#{repo} pool #{size}"
    Enum.join(Enum.reject([id | pools], &is_nil/1), " · ")
  end

  defp marker_detail(_kind, _data), do: nil

  defp groups(metrics) do
    metrics
    |> Enum.group_by(&group_name/1)
    |> Enum.sort_by(fn {name, _} -> Enum.find_index(metrics, &(group_name(&1) == name)) end)
  end

  defp group_name(metric) do
    Keyword.get_lazy(metric.reporter_options, :nav, fn ->
      metric.name |> hd() |> Atom.to_string()
    end)
  end

  defp chart_id(metric), do: Enum.join(metric.name, "-")
  defp unit(metric), do: to_string(metric.unit)

  @impl true
  def render(assigns) do
    ~H"""
    <style nonce={@csp_nonces.style}>
      {@uplot_css}
    </style>
    {hook_script()}
    <p :if={@config == nil}>Lookback is not running.</p>
    <.card :if={@warnings != []} title="Lookback warnings">
      <p :for={w <- @warnings}>
        <code>{w.code}</code> {w.message} (since {DateTime.from_unix!(w.since)})
      </p>
    </.card>
    <.live_nav_bar
      :if={@groups != []}
      id="lookback-nav"
      page={@page}
      extra_params={["range", "compare"]}
    >
      <:item :for={{name, _metrics} <- @groups} name={name}></:item>
    </.live_nav_bar>
    <div :if={@group} class="lookback-toolbar mb-2">
      <.link
        :for={{range, _} <- ranges()}
        patch={
          live_dashboard_path(@socket, @page, nav: elem(@group, 0), range: range, compare: @compare)
        }
        class={if range == @range, do: "btn btn-primary btn-sm", else: "btn btn-link btn-sm"}
      >{range}</.link>
      <span class="ml-3 small">compare</span>
      <.link
        :for={{compare, _} <- compares()}
        patch={
          live_dashboard_path(@socket, @page, nav: elem(@group, 0), range: @range, compare: compare)
        }
        class={if compare == @compare, do: "btn btn-primary btn-sm", else: "btn btn-link btn-sm"}
      >{compare}</.link>
      <span class="ml-3 small">markers</span>
      <button
        :for={{kind, label} <- marker_kinds()}
        type="button"
        phx-click="lookback:markers"
        phx-value-kind={kind}
        class={
          if kind in @markers, do: "btn btn-primary btn-sm mr-1", else: "btn btn-link btn-sm mr-1"
        }
      >{label}</button>
    </div>
    <.card :for={metric <- (@group && elem(@group, 1)) || []} title={Enum.join(metric.name, ".")}>
      <div
        id={chart_id(metric)}
        phx-hook=".LookbackChart"
        phx-update="ignore"
        data-unit={unit(metric)}
      >
      </div>
    </.card>
    """
  end

  defp ranges, do: @ranges
  defp marker_kinds, do: @marker_kinds
  defp compares, do: @compares
end
