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
    # is on this page; optionally only the series of one status class.
    built_or_read = fn name ->
      case built[name] do
        nil ->
          case Map.get(headers, Enum.map(name, &Atom.to_string/1), []) do
            [] -> %{series: []}
            hs -> Chart.payload(socket.assigns.config, hs, from, to, now)
          end

        payload ->
          payload
      end
    end

    counts = fn
      {name, class} -> by_route(built_or_read.(name), class)
      name -> by_route(built_or_read.(name), nil)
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
              copying:
                Enum.any?(series.(metric), &Lookback.copying?(&1.id, socket.assigns.lookback)),
              empty: empty(payload, series.(metric))
            })
          )
      end
    end)
  end

  defp push_charts(socket, _from, _to, _now), do: socket

  defp status?(metric),
    do: Lookback.Series.kind(metric) == :counter and metric.tags == [:status_class]

  defp by_route(payload, class) do
    Enum.reduce(payload.series, %{}, fn
      %{tags: %{"route" => route} = tags, count: c}, acc
      when is_integer(c) and (class == nil or :erlang.map_get("status_class", tags) == class) ->
        Map.update(acc, route, c, &(&1 + c))

      _, acc ->
        acc
    end)
  end

  # Window shares. A status class's share of every request; a route counter's
  # share of that route's requests, which are its completed requests (the
  # latency distribution's count) plus its exceptions, since a request that
  # raises emits no router_dispatch.stop. The exceptions and sent 5xx charts
  # both show a route's 5xx share: raised 5xx exceptions plus sent 5xx
  # responses over its requests.
  defp share(payload, metric, counts) do
    cond do
      status?(metric) ->
        total = Enum.sum(for s <- payload.series, s.label != "all", do: s.count || 0)

        payload
        |> Map.put(:total, total)
        |> put_shares(fn s -> s.label != "all" && {s.count, total} end)

      Lookback.Series.kind(metric) == :counter and :route in metric.tags and
          Enum.take(metric.event_name, 2) == [:phoenix, :router_dispatch] ->
        requests = counts.([:phoenix, :router_dispatch, :stop, :duration])
        exceptions = counts.([:phoenix, :router_dispatch, :exception, :count])
        route = & &1.tags["route"]
        den = &(Map.get(requests, &1, 0) + Map.get(exceptions, &1, 0))

        case metric.name do
          [:phoenix, :router_dispatch, name, :count] when name in [:exception, :sent_5xx] ->
            raised = counts.({[:phoenix, :router_dispatch, :exception, :count], "5xx"})
            sent = counts.([:phoenix, :router_dispatch, :sent_5xx, :count])

            payload
            |> Map.put(:share_label, "5xx share")
            |> put_shares(fn s ->
              r = route.(s)

              r && s.tags["status_class"] in [nil, "5xx"] &&
                {Map.get(raised, r, 0) + Map.get(sent, r, 0), den.(r)}
            end)

          _ ->
            put_shares(payload, fn s -> route.(s) && {s.count, den.(route.(s))} end)
        end

      true ->
        payload
    end
  end

  defp put_shares(payload, fraction) do
    update_in(payload.series, fn series ->
      for s <- series do
        share =
          case fraction.(s) do
            {n, d} when is_integer(n) and is_integer(d) and d > 0 -> n / d
            _ -> nil
          end

        Map.put(s, :share, share)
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
    ranked = payload |> Chart.rank(rank_column(payload)) |> Enum.map(& &1.label)

    chosen = Map.get(socket.assigns.selected, id, Enum.take(ranked, @shown))
    order = ranked |> Enum.with_index() |> Map.new()

    keep =
      &(&1
        |> Enum.filter(fn s -> s.label in chosen end)
        |> Enum.sort_by(fn s -> order[s.label] end))

    payload =
      payload
      |> Map.update!(:series, keep)
      |> Map.put(:rank, Chart.rank_name(payload, socket.assigns.compare))
      |> then(fn p -> if p[:compare], do: update_in(p.compare.series, keep), else: p end)

    {payload, ranked}
  end

  # Series rank by the kind's default measure, so rows keep their place when
  # one of them switches measure.
  @doc false
  def rank_column(payload) do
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
    case shift(socket.assigns.compare, from, to) do
      nil ->
        Chart.payload(socket.assigns.config, series, from, to, now, opts)

      shift ->
        socket.assigns.config
        |> Chart.compared(series, from, to, now, shift, opts)
        |> put_in([:compare, :label], socket.assigns.compare)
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
      %{
        at: at,
        kind: kind,
        label: Lookback.Events.label(kind, data),
        detail: Lookback.Events.detail(kind, data)
      }
    end
  end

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
