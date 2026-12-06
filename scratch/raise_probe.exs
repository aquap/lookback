defmodule Probe.Ctrl do
  use Phoenix.Controller, formats: [:html]
  def boom(_conn, _), do: raise "boom"
  def five(conn, _), do: conn |> Plug.Conn.send_resp(500, "err")
  def notfound(_conn, _), do: raise Phoenix.Router.NoRouteError, conn: %Plug.Conn{}, router: nil
end
defmodule Probe.Router do
  use Phoenix.Router
  get "/boom", Probe.Ctrl, :boom
  get "/five", Probe.Ctrl, :five
end
defmodule Probe.Endpoint do
  use Phoenix.Endpoint, otp_app: :lookback
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]
  plug Probe.Router
end
Application.put_env(:lookback, Probe.Endpoint, secret_key_base: String.duplicate("a", 64), render_errors: [formats: [html: TestApp.ErrorHTML]], server: false)
{:ok, _} = Probe.Endpoint.start_link()
me = self()
evs = [[:phoenix, :router_dispatch, :stop], [:phoenix, :router_dispatch, :exception], [:phoenix, :endpoint, :stop]]
:telemetry.attach_many("p", evs, fn e, _m, md, _ -> send(me, {e, md[:route], md[:conn] && md.conn.status}) end, nil)
for path <- ["/boom", "/five"] do
  conn = Phoenix.ConnTest.build_conn(:get, path)
  r = try do Probe.Endpoint.call(conn, []) |> Map.get(:status) rescue e -> {:raised, e.__struct__} end
  IO.inspect(r, label: path)
  Process.sleep(50)
  receive_all = fn f -> receive do m -> IO.inspect(m); f.(f) after 0 -> :ok end end
  receive_all.(receive_all)
end
