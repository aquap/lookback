defmodule TestApp.Router do
  use Phoenix.Router
  import Phoenix.LiveDashboard.Router

  pipeline :browser do
    plug :fetch_session
    plug :protect_from_forgery
    plug :strict_csp
  end

  # A nonce-only policy, so the browser test fails on any inline script,
  # inline style or eval the page needs.
  defp strict_csp(conn, _opts) do
    nonce = Base.encode64(:crypto.strong_rand_bytes(16))

    conn
    |> assign(:csp_nonce, nonce)
    |> put_resp_header(
      "content-security-policy",
      "default-src 'self'; script-src 'nonce-#{nonce}'; style-src 'nonce-#{nonce}'; " <>
        "img-src 'self' data:; font-src 'self' data:"
    )
  end

  scope "/" do
    get "/fail/:kind", TestApp.FailController, :show
  end

  scope "/" do
    pipe_through :browser

    # Install step 3
    live_dashboard "/dashboard",
      metrics: Lookback.Metrics,
      csp_nonce_assign_key: :csp_nonce,
      metrics_history: {Lookback, :metrics_history, []},
      additional_pages: [lookback: Lookback.Page]
  end
end

defmodule TestApp.NotFound do
  defexception plug_status: 404, message: "no such record"
end

defmodule TestApp.FailController do
  use Phoenix.Controller, formats: []

  def show(_conn, %{"kind" => "raise"}), do: raise("boom")
  def show(_conn, %{"kind" => "missing"}), do: raise(TestApp.NotFound)
  def show(_conn, %{"kind" => "throw"}), do: throw(:boom)
  def show(conn, %{"kind" => "sent"}), do: Plug.Conn.send_resp(conn, 500, "failed")

  # Two queries in the request process and three in parallel tasks, as Ecto
  # runs a preload of several associations.
  def show(conn, %{"kind" => "queries"}) do
    TestApp.Repo.query("posts")
    TestApp.Repo.query(nil)
    Task.async_stream(~w(comments tags authors), &TestApp.Repo.query/1) |> Stream.run()
    Plug.Conn.send_resp(conn, 200, "ok")
  end

  def show(conn, _params), do: Plug.Conn.send_resp(conn, 200, "ok")
end

defmodule TestApp.Repo do
  # Stands in for an Ecto repo: its config and its query telemetry event.
  def config, do: [telemetry_prefix: [:test_app, :repo]]

  def query(source) do
    ms = System.convert_time_unit(2, :millisecond, :native)

    :telemetry.execute(
      [:test_app, :repo, :query],
      %{total_time: ms, query_time: ms, queue_time: 0, decode_time: 0},
      %{source: source}
    )
  end
end
