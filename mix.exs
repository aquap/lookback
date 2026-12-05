defmodule Lookback.MixProject do
  use Mix.Project

  def project do
    [
      app: :lookback,
      version: "0.1.0",
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    # :os_mon is a host choice; tests load it to cover host metrics.
    [extra_applications: [:logger, :crypto] ++ if(Mix.env() == :test, do: [:os_mon], else: [])]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:phoenix_live_dashboard, "~> 0.9.1"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      {:ecto_sql, "~> 3.10", optional: true},
      {:jason, "~> 1.4", only: :test},
      {:bandit, "~> 1.5", only: :test},
      {:lazy_html, "~> 0.1", only: :test},
      {:stream_data, "~> 1.1", only: :test},
      {:benchee, "~> 1.3", only: :test},
      {:tidewave, "~> 0.9", only: :test}
    ]
  end
end
