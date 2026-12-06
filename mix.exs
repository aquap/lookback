defmodule Lookback.MixProject do
  use Mix.Project

  @version "0.9.0"
  @source_url "https://github.com/aquap/lookback"

  def project do
    [
      app: :lookback,
      version: @version,
      source_url: @source_url,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: "Thirteen months of LiveDashboard metrics history, stored on local disk.",
      package: package(),
      docs: docs()
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib priv guides mix.exs README.md LICENSE)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: ["README.md" | Enum.sort(Path.wildcard("guides/*.md"))],
      groups_for_extras: [Guides: Enum.sort(Path.wildcard("guides/*.md"))],
      assets: %{"guides/images" => "images"}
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
      {:phoenix_live_dashboard, "~> 0.8.3 or ~> 0.9.0"},
      # Colocated hooks, which the page uses to load its chart, arrived in 1.1.
      {:phoenix_live_view, "~> 1.1"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      {:ecto_sql, "~> 3.10", optional: true},
      {:jason, "~> 1.4", only: :test},
      {:bandit, "~> 1.5", only: :test},
      {:lazy_html, "~> 0.1", only: :test},
      {:stream_data, "~> 1.1", only: :test},
      {:benchee, "~> 1.3", only: :test},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false}
    ]
  end
end
