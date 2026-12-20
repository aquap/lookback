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
  @longest 396 * 86_400

  # Shift of the compared window: the window's own length, or a fixed span.
  # Last year is 364 days, so weekdays line up.
  @compares [{"none", nil}, {"previous", :window}, {"week", 7 * 86_400}, {"year", 364 * 86_400}]

  @uplot Path.expand("../../priv/uplot", __DIR__)
  @hook Path.expand("page.js", __DIR__)
  @window Path.expand("window.js", __DIR__)
  @external_resource @hook
  @external_resource @window
  @external_resource Path.join(@uplot, "uPlot.iife.min.js")
  @external_resource Path.join(@uplot, "uPlot.min.css")
  @uplot_js File.read!(Path.join(@uplot, "uPlot.iife.min.js"))
  @uplot_css File.read!(Path.join(@uplot, "uPlot.min.css"))
  @chart_js """
  if (!window.uPlot) { #{@uplot_js}; window.uPlot = uPlot; }
  #{File.read!(@hook)}
  """
  @window_js File.read!(@window)

  # A hook whose body, kept in the attribute named, returns the hook.
  defmacrop hook_script(name, attribute) do
    body = Module.get_attribute(__CALLER__.module, attribute)

    template = """
    <script :type={Phoenix.LiveView.ColocatedHook} name="#{name}" runtime nonce={@csp_nonces.script}>
    (() => {
    #{body}
    })()
    </script>
    """

    quote do: sigil_H(unquote({:<<>>, [], [template]}), [])
  end

  # Marker kinds, each a toolbar toggle, all on by default.
  @marker_kinds [
    {"deploy", "releases"},
    {"deps", "deps updates"},
    {"otp", "OTP updates"},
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
    socket = assign(socket, lookback: lookback)
    config = config(socket)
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

  # The window shown: a preset range, a custom window that follows the latest
  # data (`last` seconds up to now), or a fixed one. All three live in the
  # address, so switching tabs keeps them.
  @impl true
  def handle_params(params, _uri, socket) do
    view = view(params)

    group =
      List.keyfind(socket.assigns.groups, params["nav"], 0) || List.first(socket.assigns.groups)

    socket =
      assign(socket,
        view: view,
        group: group,
        markers: Enum.map(@marker_kinds, &elem(&1, 0)) -- String.split(params["hide"] || "", ","),
        compare: compare(socket.assigns.config, params["compare"], seconds(view)),
        warnings:
          if(socket.assigns.config,
            do: call(socket, Lookback, :warnings, [socket.assigns.lookback]),
            else: []
          )
      )

    if connected?(socket), do: send(self(), :load)
    {:noreply, socket}
  end

  @impl true
  def handle_info(:load, %{assigns: %{config: nil}} = socket), do: {:noreply, socket}

  def handle_info(:load, socket) do
    now = System.os_time(:second)
    closed = call(socket, Lookback, :closed, [socket.assigns.lookback])
    socket = assign(socket, closed: closed)
    {from, to} = window(socket.assigns.view, now)
    {:noreply, push_charts(socket, from, to, now)}
  end

  # Building and pushing charts leaves garbage many times the page's live
  # data. The page then sits idle between refreshes, so without a full
  # collection its old heap keeps that garbage for as long as it stays open.
  # Sent before the push, this runs once the payloads have gone.
  def handle_info(:collect, socket) do
    :erlang.garbage_collect()
    {:noreply, socket}
  end

  # A view ending now is redrawn when the Flusher has closed another minute; a
  # fixed window stays as it is.
  @impl true
  def handle_refresh(%{assigns: %{config: nil}} = socket), do: {:noreply, socket}

  def handle_refresh(%{assigns: %{view: {:fixed, _, _}}} = socket), do: {:noreply, socket}

  def handle_refresh(socket) do
    if connected?(socket) and
         call(socket, Lookback, :closed, [socket.assigns.lookback]) != socket.assigns[:closed],
       do: send(self(), :load)

    {:noreply, socket}
  end

  @impl true
  # The browser keeps the views a double-click steps back to. A selection reaching the right
  # edge of a view that ends now keeps following the latest data, at its width.
  # A click on a marker centres the window on it and turns compare off.
  def handle_event("lookback:zoom", %{"from" => from, "to" => to} = params, socket)
      when from < to do
    view =
      if params["edge"] && !params["centre"] && !match?({:fixed, _, _}, socket.assigns.view),
        do: {:last, max(System.os_time(:second) - from, 60)},
        else: {:fixed, from, to}

    compare = if params["centre"], do: "none", else: socket.assigns.compare
    {:noreply, push_patch(socket, to: path(socket, view, compare))}
  end

  # Double-click: back to the previous view, or from a custom window opened
  # from an address to the default range.
  def handle_event("lookback:back", _params, %{assigns: %{view: {:range, _}}} = socket),
    do: {:noreply, socket}

  def handle_event("lookback:back", _params, socket),
    do:
      {:noreply,
       push_patch(socket, to: path(socket, {:range, @default_range}, socket.assigns.compare))}

  # Series ticked and measures picked on a chart, kept by the browser, come
  # back when the page mounts.
  def handle_event("lookback:restore", %{"chart" => id} = params, socket) do
    socket =
      socket
      |> update(:selected, &Map.put(&1, id, params["labels"]))
      |> update(:measures, &Map.put(&1, id, params["measures"] || %{}))

    {:noreply, if(Map.has_key?(socket.assigns, :view), do: redraw(socket, id), else: socket)}
  end

  def handle_event("lookback:series", %{"chart" => id} = params, socket) do
    socket = update(socket, :selected, &Map.put(&1, id, Map.get(params, "labels", [])))
    {:noreply, redraw(socket, id)}
  end

  # A measure for one series, or without a label for every series on the chart.
  def handle_event("lookback:measure", %{"chart" => id, "measure" => m} = params, socket) do
    picks =
      case params do
        %{"label" => label} -> Map.put(Map.get(socket.assigns.measures, id, %{}), label, m)
        _ -> %{"*" => m}
      end

    socket = update(socket, :measures, &Map.put(&1, id, picks))

    {:noreply, redraw(socket, id)}
  end

  # Marker kinds turned off are kept in the address, so a reload keeps them.
  def handle_event("lookback:markers", %{"kind" => kind}, socket) do
    markers = socket.assigns.markers

    socket =
      assign(socket, markers: if(kind in markers, do: markers -- [kind], else: [kind | markers]))

    {:noreply, push_patch(socket, to: path(socket, socket.assigns.view, socket.assigns.compare))}
  end

  # A view ending now is redrawn ending now: its finest tier may span exactly
  # the range (10-minute rows for 30 days), so the window drawn a moment ago no
  # longer fits that tier. A fixed window stays as it is.
  defp redraw(socket, only) do
    now = System.os_time(:second)
    {from, to} = window(socket.assigns.view, now)
    push_charts(socket, from, to, now, only)
  end

  defp view(params) do
    case {int(params["from"]), int(params["to"]), int(params["last"])} do
      {from, to, _} when is_integer(from) and is_integer(to) and from < to ->
        {:fixed, from, to}

      {_, _, last} when is_integer(last) and last >= 60 ->
        {:last, min(last, @longest)}

      _ ->
        {:range,
         if(List.keymember?(@ranges, params["range"], 0),
           do: params["range"],
           else: @default_range
         )}
    end
  end

  defp int(nil), do: nil

  defp int(text) do
    case Integer.parse(text) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp window({:range, range}, now), do: {now - Map.new(@ranges)[range], now}
  defp window({:last, seconds}, now), do: {now - seconds, now}
  defp window({:fixed, from, to}, _now), do: {from, to}

  defp seconds(view) do
    {from, to} = window(view, 0)
    to - from
  end

  defp view_params({:range, range}), do: [range: range]
  defp view_params({:last, seconds}), do: [last: seconds]
  defp view_params({:fixed, from, to}), do: [from: from, to: to]

  # The page's address for a view; params of the view it replaces are dropped.
  defp path(%{socket: socket, page: page, group: {nav, _}} = assigns, view, compare) do
    hidden = Enum.map(@marker_kinds, &elem(&1, 0)) -- assigns.markers
    hide = if hidden == [], do: [], else: [hide: Enum.join(hidden, ",")]
    params = [nav: nav] ++ view_params(view) ++ [compare: compare] ++ hide
    live_dashboard_path(socket, %{page | params: %{}}, params)
  end

  defp path(%Phoenix.LiveView.Socket{} = socket, view, compare),
    do: path(Map.put(socket.assigns, :socket, socket), view, compare)

  # A pick on one chart redraws only that chart; reading every chart made each
  # click slow, and a slow reply undid the clicks made after it.
  defp push_charts(socket, from, to, now, only \\ nil)

  defp push_charts(%{assigns: %{group: {_, metrics}}} = socket, from, to, now, only) do
    send(self(), :collect)
    metrics = if only, do: Enum.filter(metrics, &(chart_id(&1) == only)), else: metrics

    headers =
      Enum.group_by(call(socket, Lookback, :headers, [socket.assigns.lookback]), & &1.name)

    copying = call(socket, Lookback, :copying, [socket.assigns.lookback])
    markers = markers(socket, from, to, socket.assigns.markers)

    series = fn metric ->
      kind = Lookback.Series.kind(metric)
      for h <- Map.get(headers, Lookback.Series.name(metric), []), h.kind == kind, do: h
    end

    closed = call(socket, Lookback, :closed, [socket.assigns.lookback])

    reading = [
      recorded: call(socket, Lookback, :recorded, [socket.assigns.lookback]),
      closed_until: closed && closed + 60
    ]

    built =
      for metric <- metrics, (s = series.(metric)) != [], into: %{} do
        opts = [total: Lookback.Metrics.share(metric) == :total, round: false] ++ reading
        {metric.name, payload(socket, s, from, to, now, opts)}
      end

    # Window counts per route of another metric, taken from its chart when it
    # is on this page; optionally only the series of one status class.
    built_or_read = fn name ->
      case built[name] do
        nil ->
          case Map.get(headers, Enum.map(name, &Atom.to_string/1), []) do
            [] ->
              %{series: []}

            hs ->
              call(socket, Chart, :payload, [socket.assigns.config, hs, from, to, now, reading])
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

        all ->
          {payload, ranked} =
            all
            |> Chart.share(Lookback.Metrics.share(metric), counts)
            |> Chart.choose(socket.assigns.selected[id], socket.assigns.compare)

          # The table offers every series while fewer than two are ticked.
          payload =
            payload
            |> Chart.scale(metric.unit)
            |> Chart.measure(Map.get(socket.assigns.measures, id, %{}), length(ranked))
            |> time_total()

          push_event(
            socket,
            "lookback:data",
            Map.merge(payload, %{
              id: id,
              ranked: ranked,
              markers: markers,
              copying: Enum.any?(series.(metric), &MapSet.member?(copying, &1.id)),
              zone: zone(socket.assigns.config),
              # Empty only when no series has values, not just the ticked ones.
              empty: empty(all, series.(metric))
            })
          )
      end
    end)
  end

  defp push_charts(socket, _from, _to, _now, _only), do: socket

  # The total of a time distribution is time spent.
  defp time_total(%{rank: "by total", unit: unit} = payload) when unit in ["µs", "ms", "s"],
    do: %{payload | rank: "by total time"}

  defp time_total(payload), do: payload

  defp by_route(payload, class) do
    Enum.reduce(payload.series, %{}, fn
      %{tags: %{"route" => route} = tags, count: c}, acc
      when is_integer(c) and (class == nil or :erlang.map_get("status_class", tags) == class) ->
        Map.update(acc, route, c, &(&1 + c))

      _, acc ->
        acc
    end)
  end

  defp payload(socket, series, from, to, now, opts) do
    case shift(socket, socket.assigns.compare, from, to) do
      nil ->
        call(socket, Chart, :payload, [socket.assigns.config, series, from, to, now, opts])

      shift ->
        socket
        |> call(Chart, :compared, [socket.assigns.config, series, from, to, now, shift, opts])
        |> put_in([:compare, :label], socket.assigns.compare)
    end
  end

  defp shift(_socket, "none", _from, _to), do: nil

  defp shift(socket, compare, from, to) do
    if compare_fits?(socket.assigns.config, compare, to - from),
      do: shift(Map.new(@compares)[compare], from, to)
  end

  defp shift(:window, from, to), do: to - from
  defp shift(seconds, _from, _to), do: seconds

  # A compare from the URL, or none when unknown or too long for the window.
  defp compare(config, compare, window) do
    if List.keymember?(@compares, compare, 0) and config != nil and
         compare_fits?(config, compare, window),
       do: compare,
       else: "none"
  end

  # The compared window must lie inside the longest tier.
  defp compare_fits?(_config, "none", _window), do: true

  defp compare_fits?(config, compare, window),
    do: window <= Chart.max_compare_window(config.tiers, Map.new(@compares)[compare])

  # Button title for a compare the selected window is too long for.
  defp compare_title(config, compare, view) do
    unless compare_fits?(config, compare, seconds(view)) do
      days = div(Chart.max_compare_window(config.tiers, Map.new(@compares)[compare]), 86_400)
      "needs a window of #{days} days or less"
    end
  end

  # A window with no values: no events while recording, or when recording of
  # this metric started. A series whose chosen measure is hidden for too few
  # samples still has values in its other measures.
  defp empty(payload, headers) do
    values? =
      Enum.any?(payload.series, fn s ->
        Map.get(s, :available, []) != [] or
          Enum.any?(s.cols, fn {_, col} -> Enum.any?(col, &(&1 != nil)) end)
      end)

    cond do
      values? -> nil
      Enum.any?(payload.coverage) -> %{quiet: true}
      true -> since(headers |> Enum.map(& &1.created_at) |> Enum.min(), payload.start)
    end
  end

  defp since(created, start) when created <= start, do: %{off: true}
  defp since(created, _start), do: %{since: created}

  defp markers(socket, from, to, shown) do
    for {at, kind, data} <- call(socket, Lookback, :events, [from, to, socket.assigns.lookback]),
        Atom.to_string(kind) in shown do
      %{
        at: at,
        kind: kind,
        label: Lookback.Events.label(kind, data),
        detail: Lookback.Events.detail(kind, data)
      }
    end
  end

  # Reads go to the node chosen in LiveDashboard's node selector, where that
  # node's Lookback keeps its own history.
  defp call(%{assigns: %{page: %{node: node}}}, module, fun, args) when node != node(),
    do: :erpc.call(node, module, fun, args, 30_000)

  defp call(_socket, module, fun, args), do: apply(module, fun, args)

  # nil when Lookback is not running there, or the node cannot be reached.
  defp config(socket) do
    call(socket, Lookback, :config, [socket.assigns.lookback])
  catch
    :error, {:erpc, _} -> nil
    :error, {:exception, _, _} -> nil
  end

  # Sorted by name, as LiveDashboard's Metrics page lists its tabs.
  defp groups(metrics) do
    metrics
    |> Enum.group_by(&group_name/1)
    |> Enum.sort_by(&elem(&1, 0))
  end

  # The labels LiveDashboard's Metrics page gives its tabs.
  defp nav_label("vm"), do: "VM"
  defp nav_label(name), do: Phoenix.Naming.camelize(name)

  defp group_name(metric) do
    Keyword.get_lazy(metric.reporter_options, :nav, fn ->
      metric.name |> hd() |> Atom.to_string()
    end)
  end

  defp chart_id(metric), do: Enum.join(metric.name, "-")

  # The metric's name with its tags in brackets, as LiveDashboard's Metrics page titles a chart.
  defp title(%{tags: []} = metric), do: Enum.join(metric.name, ".")
  defp title(metric), do: "#{Enum.join(metric.name, ".")} (#{Enum.join(metric.tags, ", ")})"

  # The zone a configured `timezone:` names, for the charts' times; nil for the
  # default, UTC, where the browser's own zone reads better.
  defp zone(config) do
    case Map.get(config, :timezone, "Etc/UTC") do
      "Etc/UTC" -> nil
      zone -> zone
    end
  end

  # A warning's start in the configured time zone, as the charts show times.
  # A node on an older version reports `:metric` and no `:last_seen`.
  defp metrics_text(details) do
    case details[:metrics] || List.wrap(details[:metric]) do
      [] -> ""
      names -> ": " <> Enum.join(names, ", ")
    end
  end

  defp seen_text(%{since: since} = w, config) do
    case Map.get(w, :last_seen, since) do
      last when last - since < 60 -> "since #{since_text(since, config)}"
      last -> "since #{since_text(since, config)}, last seen #{since_text(last, config)}"
    end
  end

  defp since_text(since, config) do
    utc = DateTime.from_unix!(since)

    dt =
      case DateTime.shift_zone(utc, (config && Map.get(config, :timezone)) || "Etc/UTC") do
        {:ok, dt} -> dt
        _ -> utc
      end

    Calendar.strftime(dt, "%-d %b %Y, %H:%M ") <> dt.zone_abbr
  end

  @impl true
  def render(assigns) do
    ~H"""
    <style nonce={@csp_nonces.style}>
      {@uplot_css}
      .lookback-markers { flex: 1 1 0; min-width: 16rem; }
      .lookback-window-row { height: 2.25rem; padding-top: 0.25rem; }
      .lookback-chart:not(:has(.lookback-drawn)) { min-height: 350px; }
      .lookback-card:not(:has(.lookback-drawn)) { visibility: hidden; }
    </style>
    {hook_script(".LookbackChart", :chart_js)}
    {hook_script(".LookbackWindow", :window_js)}
    <p :if={@config == nil}>Lookback is not running on {@page.node}.</p>
    <div :if={@warnings != []}>
      <h5 class="card-title">Lookback warnings</h5>
      <div class="card mb-4">
        <div class="card-body small">
          <p :for={w <- @warnings} class="mb-1">
            <code>{w.code}</code> {w.message}{metrics_text(w.details)} ({seen_text(w, @config)})
          </p>
        </div>
      </div>
    </div>
    <.live_nav_bar
      :if={@groups != []}
      id="lookback-nav"
      page={@page}
      extra_params={["range", "last", "from", "to", "compare", "hide"]}
    >
      <:item :for={{name, _metrics} <- @groups} name={name} label={nav_label(name)}></:item>
    </.live_nav_bar>
    <%!-- Marker buttons that do not fit wrap under the first of them. --%>
    <div :if={@group} class="lookback-toolbar d-flex flex-wrap align-items-baseline mb-2">
      <div>
        <div class="text-nowrap">
          <.link
            :for={{range, _} <- ranges()}
            patch={path(assigns, {:range, range}, @compare)}
            class={
              if @view == {:range, range}, do: "btn btn-primary btn-sm", else: "btn btn-link btn-sm"
            }
          >{range}</.link>
        </div>
        <%!-- A custom window, from a drag or a marker click, gets a button under the ranges.
             The row keeps its height without one, so charts do not move under the pointer. --%>
        <div class="lookback-window-row">
          <span
            :if={!match?({:range, _}, @view)}
            id="lookback-window"
            phx-hook=".LookbackWindow"
            class="btn btn-primary btn-sm"
            title="Double-click a chart to go back"
            data-zone={zone(@config)}
            {window_data(@view)}
          ></span>
        </div>
      </div>
      <div class="text-nowrap ml-3">
        <span class="small">compare</span>
        <%= for {compare, _} <- compares() do %>
          <span
            :if={title = compare_title(@config, compare, @view)}
            class="btn btn-link btn-sm disabled"
            title={title}
          >{compare}</span>
          <.link
            :if={!compare_title(@config, compare, @view)}
            patch={path(assigns, @view, compare)}
            class={if compare == @compare, do: "btn btn-primary btn-sm", else: "btn btn-link btn-sm"}
          >{compare}</.link>
        <% end %>
      </div>
      <div class="lookback-markers d-flex align-items-baseline ml-3">
        <span class="small mr-1">markers</span>
        <div class="d-flex flex-wrap">
          <button
            :for={{kind, label} <- marker_kinds()}
            type="button"
            phx-click="lookback:markers"
            phx-value-kind={kind}
            class={
              if kind in @markers,
                do: "btn btn-primary btn-sm mr-1 mb-1",
                else: "btn btn-link btn-sm mr-1 mb-1"
            }
          >{label}</button>
        </div>
      </div>
    </div>
    <%!-- A card is hidden until its chart is drawn, so cards appear together, in place. --%>
    <div :for={metric <- (@group && elem(@group, 1)) || []} class="lookback-card mb-4">
      <.card inner_title={title(metric)}>
        <div
          id={chart_id(metric)}
          class="lookback-chart"
          phx-hook=".LookbackChart"
          phx-update="ignore"
        >
        </div>
      </.card>
    </div>
    """
  end

  defp window_data({:last, seconds}), do: ["data-last": seconds]
  defp window_data({:fixed, from, to}), do: ["data-from": from, "data-to": to]

  defp ranges, do: @ranges
  defp marker_kinds, do: @marker_kinds
  defp compares, do: @compares
end
