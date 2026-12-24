defmodule ManifoldWeb.MixProject do
  use Mix.Project

  def project do
    [
      app: :manifold_web,
      version: "0.6.12",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger],
      mod: {ManifoldWeb.Application, []}
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:manifold_account_lifecycle, in_umbrella: true},
      {:manifold_accounts, in_umbrella: true},
      {:manifold_connectors, in_umbrella: true},
      {:manifold_contacts, in_umbrella: true},
      {:manifold_calendars, in_umbrella: true},
      {:manifold_ingest, in_umbrella: true},
      {:manifold_mail, in_umbrella: true},
      {:manifold_outbound, in_umbrella: true},
      {:manifold_security, in_umbrella: true},
      {:manifold_cloud, in_umbrella: true},
      {:manifold_smtp, in_umbrella: true, only: :test, runtime: false},
      {:phoenix, "~> 1.8"},
      {:phoenix_ecto, "~> 4.7"},
      {:phoenix_html, "~> 4.4"},
      {:phoenix_live_reload, "~> 1.6", only: :dev},
      {:phoenix_live_view, "~> 1.2"},
      {:lazy_html, "~> 0.1"},
      {:phoenix_pubsub, "~> 2.2"},
      {:telemetry, "~> 1.3"},
      {:duskmoon_phoenix, "~> 2.8"},
      # MDEx 0.16 requires the application to select a Markdown parser.
      {:mdex_native, "~> 0.5"},
      {:jason, "~> 1.4"},
      {:gaoxy_http, "~> 0.16"},
      {:duskmoon_bundler_runtime, "~> 10.1"},
      # TODO(upstream): duskmoon-dev/phoenix-duskmoon-ui#108
      {:duskmoon_bundler, "~> 10.1", runtime: Mix.env() == :dev}
    ]
  end

  defp aliases do
    [
      "assets.setup": ["npm.install"],
      "assets.build": ["duskmoon_bundler.build --tailwind"],
      "assets.deploy": [
        "duskmoon_bundler.build manifold_web --tailwind",
        "phx.digest"
      ]
    ]
  end
end
