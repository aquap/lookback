defmodule TestApp.Endpoint do
  use Phoenix.Endpoint, otp_app: :lookback

  @session [store: :cookie, key: "_test_app", signing_salt: "lookback"]

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session]]

  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]

  plug Tidewave

  plug Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    json_decoder: Phoenix.json_library()

  plug Plug.Session, @session
  plug TestApp.Router
end
