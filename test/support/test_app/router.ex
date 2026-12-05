defmodule TestApp.Router do
  use Phoenix.Router
  import Phoenix.LiveDashboard.Router

  pipeline :browser do
    plug :fetch_session
    plug :protect_from_forgery
  end

  scope "/" do
    pipe_through :browser

    # Install step 3
    live_dashboard "/dashboard",
      metrics: Lookback.Metrics,
      metrics_history: {Lookback, :metrics_history, []},
      additional_pages: [lookback: Lookback.Page]
  end
end
