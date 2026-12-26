defmodule Mix.Tasks.EctoApiKeys.Gen.Upgrade do
  @shortdoc "Generates a migration that brings an older api_keys table up to date"
  @moduledoc """
  Generates a migration that adds the columns introduced after you ran
  `mix ecto_api_keys.install`.

      mix ecto_api_keys.gen.upgrade

  Needed only for tables created by 0.1 or 0.2, and only if you turn on
  `config :ecto_api_keys, track_client: true`. It adds `last_used_ip` and
  `last_used_user_agent`.

  Options:

    * `--migrations-path` - default `priv/repo/migrations`
  """
  use Mix.Task

  alias Mix.Tasks.EctoApiKeys.Install

  @impl true
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: [migrations_path: :string])
    dir = opts[:migrations_path] || "priv/repo/migrations"

    Install.write_migration(dir, "add_last_used_client_to_api_keys", """
    alter table(:api_keys) do
      add :last_used_ip, :string
      add :last_used_user_agent, :string
    end
    """)
  end
end
