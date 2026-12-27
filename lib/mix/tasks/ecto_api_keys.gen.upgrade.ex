defmodule Mix.Tasks.EctoApiKeys.Gen.Upgrade do
  @shortdoc "Generates a migration that brings an older api_keys install up to date"
  @moduledoc """
  Generates a migration with what was added to the install migration after
  you ran `mix ecto_api_keys.install`.

      mix ecto_api_keys.gen.upgrade

  It looks at your existing migrations and adds what none of them has:

    * `last_used_ip` and `last_used_user_agent`, for
      `config :ecto_api_keys, track_client: true` (installs before 0.3)
    * the `api_key_usage` table, for `track_usage: true` (installs before 0.4)

  If nothing is missing, no migration is generated. The migration uses
  `add_if_not_exists` and `create_if_not_exists`, so it also runs when a
  change was already made in a way this task didn't recognize.

  Options:

    * `--migrations-path` - default `priv/repo/migrations`
  """
  use Mix.Task

  alias EctoApiKeys.Migration

  @impl true
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: [migrations_path: :string])
    dir = opts[:migrations_path] || "priv/repo/migrations"

    existing = dir |> Path.join("*.exs") |> Path.wildcard() |> Enum.map_join(&File.read!/1)

    missing =
      for {name, marker, change} <- Migration.upgrades(),
          not Regex.match?(marker, existing),
          do: {name, change}

    if missing == [] do
      Mix.shell().info("Nothing to upgrade: the migrations in #{dir} are up to date.")
    else
      names = Enum.map(missing, &elem(&1, 0))
      Mix.shell().info("Not found in #{dir}, adding: " <> Enum.join(names, ", "))
      # One migration, since two written in the same second would share a version.
      name = Enum.join(names, "_and_")
      Migration.write(dir, name, Enum.map_join(missing, "\n", &elem(&1, 1)))
    end
  end
end
