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

  @impl true
  def init(opts), do: {:ok, %{lookback: Keyword.get(opts, :name, Lookback)}}

  @impl true
  def menu_link(_session, _capabilities), do: {:ok, "Lookback"}

  @impl true
  def mount(_params, %{lookback: lookback}, socket) do
    config = Lookback.config(lookback)
    groups = if config, do: groups(config.metrics), else: []

    {:ok,
     assign(socket, lookback: lookback, config: config, groups: groups, uplot_css: @uplot_css)}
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
        zoom: nil,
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
  def handle_event("lookback:zoom", %{"from" => from, "to" => to}, socket) when from < to do
    socket = assign(socket, zoom: {from, to})
    {:noreply, push_charts(socket, from, to, System.os_time(:second))}
  end

  def handle_event("lookback:reset", _params, socket) do
    send(self(), :load)
    {:noreply, assign(socket, zoom: nil)}
  end

  defp push_charts(%{assigns: %{group: {_, metrics}}} = socket, from, to, now) do
    headers = Enum.group_by(Lookback.headers(socket.assigns.lookback), & &1.name)
    markers = markers(socket.assigns.lookback, from, to)

    Enum.reduce(metrics, socket, fn metric, socket ->
      name = Lookback.Series.name(metric)
      kind = Lookback.Series.kind(metric)

      case for h <- Map.get(headers, name, []), h.kind == kind, do: h do
        [] ->
          push_event(socket, "lookback:data", %{id: chart_id(metric), empty: %{since: nil}})

        series ->
          series = series |> Enum.sort_by(&{&1.tags != %{}, Enum.sort(&1.tags)}) |> Enum.take(10)
          payload = Chart.payload(socket.assigns.config.dir, series, from, to, now)

          push_event(
            socket,
            "lookback:data",
            Map.merge(payload, %{
              id: chart_id(metric),
              unit: unit(metric),
              markers: markers,
              empty: empty(payload, series)
            })
          )
      end
    end)
  end

  defp push_charts(socket, _from, _to, _now), do: socket

  # A window with no values: says when recording of this metric started.
  defp empty(payload, headers) do
    values = for s <- payload.series, {_, col} <- s.cols, v <- col, v != nil, do: v

    if values == [], do: %{since: headers |> Enum.map(& &1.created_at) |> Enum.min()}
  end

  defp markers(lookback, from, to) do
    for {at, kind, data} <- Lookback.events(from, to, lookback),
        kind in [:deploy, :restart, :migration, :mark] do
      %{at: at, kind: kind, label: marker_label(kind, data)}
    end
  end

  defp marker_label(:deploy, data), do: "deploy #{data[:vsn]}"
  defp marker_label(:restart, _data), do: "restart"
  defp marker_label(:migration, data), do: "migration #{data[:version]}"
  defp marker_label(:mark, data), do: data[:label]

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
    <.live_nav_bar :if={@groups != []} id="lookback-nav" page={@page} extra_params={["range"]}>
      <:item :for={{name, metrics} <- @groups} name={name}>
        <div class="lookback-ranges">
          <.link
            :for={{range, _} <- ranges()}
            patch={live_dashboard_path(@socket, @page, nav: name, range: range)}
            class={if range == @range, do: "btn btn-primary btn-sm", else: "btn btn-link btn-sm"}
          >{range}</.link>
        </div>
        <.card :for={metric <- metrics} title={Enum.join(metric.name, ".")}>
          <div
            id={chart_id(metric)}
            phx-hook=".LookbackChart"
            phx-update="ignore"
            data-unit={unit(metric)}
          >
          </div>
        </.card>
      </:item>
    </.live_nav_bar>
    """
  end

  defp ranges, do: @ranges
end
