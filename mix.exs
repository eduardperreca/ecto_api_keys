defmodule EctoApiKeys.MixProject do
  use Mix.Project

  @version "0.5.0"
  @source_url "https://github.com/eduardperreca/ecto_api_keys"

  def project do
    [
      app: :ecto_api_keys,
      version: @version,
      elixir: "~> 1.15",
      deps: deps(),
      description:
        "API key management for Ecto and Plug: prefixed keys, hashed storage, scopes, expiry, rotation and revocation.",
      dialyzer: [
        plt_local_path: "_build/plts",
        plt_core_path: "_build/plts",
        plt_add_apps: [:mix]
      ],
      package: [licenses: ["MIT"], links: %{"GitHub" => @source_url}],
      docs: [
        main: "EctoApiKeys",
        extras: [
          "README.md",
          "guides/getting_started.md",
          "guides/authentication.md",
          "guides/key_lifecycle.md",
          "guides/testing.md",
          "guides/rate_limiting.md",
          "guides/open_api_spex.md",
          "guides/github_secret_scanning.md",
          "CHANGELOG.md"
        ],
        groups_for_extras: [Guides: ~r"guides/"],
        groups_for_modules: [Plugs: [EctoApiKeys.Plug, EctoApiKeys.SecretScanningPlug]],
        groups_for_docs: [
          "Managing keys": &(&1[:group] == :manage),
          "Checking keys": &(&1[:group] == :check)
        ],
        source_url: @source_url,
        source_ref: "v#{@version}"
      ]
    ]
  end

  def application,
    do: [extra_applications: [:logger, :crypto, :public_key, :ssl, :inets]]

  defp deps do
    [
      {:ecto_sql, "~> 3.13"},
      {:postgrex, ">= 0.17.0"},
      {:plug, "~> 1.14"},
      {:telemetry, "~> 1.0"},
      {:jason, "~> 1.4"},
      {:igniter, "~> 0.9", optional: true},
      {:ex_doc, ">= 0.0.0", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end
end
