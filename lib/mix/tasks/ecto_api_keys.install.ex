moduledoc = """
Generates a migration that creates the `api_keys` table.

    mix ecto_api_keys.install
    mix ecto_api_keys.install --owner-table users
    mix ecto_api_keys.install --owner-table accounts --owner-type binary_id

Options:

  * `--owner-table` - adds a foreign key from `owner_id` to this table,
    deleting keys when the owner is deleted
  * `--owner-type` - column type of `owner_id`, default `bigint`. Use
    `binary_id` for UUID owners, and set `config :ecto_api_keys, owner_type: :binary_id`.
  * `--migrations-path` - default `priv/repo/migrations`. Ignored with Igniter.

If your project uses [Igniter](https://hex.pm/packages/igniter), this task is
what `mix igniter.install ecto_api_keys` runs. It then also adds an
`:api_key_auth` pipeline with `EctoApiKeys.Plug` to your Phoenix router, and
shows every change for you to confirm before writing it.
"""

if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.EctoApiKeys.Install do
    @shortdoc "Generates the api_keys migration and adds a router pipeline"
    @moduledoc moduledoc
    use Igniter.Mix.Task

    alias EctoApiKeys.Migration
    alias Igniter.Libs.Ecto, as: IgniterEcto
    alias Igniter.Libs.Phoenix, as: IgniterPhoenix

    @impl Igniter.Mix.Task
    def info(_argv, _composing_task) do
      %Igniter.Mix.Task.Info{
        group: :ecto_api_keys,
        example: "mix ecto_api_keys.install --owner-table users",
        schema: [owner_table: :string, owner_type: :string, migrations_path: :string]
      }
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      opts = igniter.args.options

      case IgniterEcto.select_repo(igniter) do
        {igniter, nil} ->
          Igniter.add_issue(igniter, "No Ecto repo found. Add one, then run this again.")

        {igniter, repo} ->
          igniter
          |> IgniterEcto.gen_migration(repo, "create_api_keys",
            body: Migration.change_fun(Migration.create_change(opts)),
            on_exists: :skip
          )
          |> IgniterPhoenix.add_pipeline(
            :api_key_auth,
            "plug EctoApiKeys.Plug, repo: #{inspect(repo)}",
            warn_on_present?: false
          )
          |> Igniter.add_notice("""
          ecto_api_keys: protect routes with the new pipeline, for example

              scope "/api", MyAppWeb do
                pipe_through [:api, :api_key_auth]
              end
          """)
          |> binary_id_notice(opts[:owner_type])
      end
    end

    defp binary_id_notice(igniter, "binary_id"),
      do: Igniter.add_notice(igniter, Migration.binary_id_notice())

    defp binary_id_notice(igniter, _type), do: igniter
  end
else
  defmodule Mix.Tasks.EctoApiKeys.Install do
    @shortdoc "Generates the migration for the api_keys table"
    @moduledoc moduledoc
    use Mix.Task

    alias EctoApiKeys.Migration

    @switches [owner_table: :string, owner_type: :string, migrations_path: :string]

    @impl Mix.Task
    def run(args) do
      {opts, _} = OptionParser.parse!(args, strict: @switches)
      dir = opts[:migrations_path] || "priv/repo/migrations"
      path = Migration.write(dir, "create_api_keys", Migration.create_change(opts))

      if opts[:owner_type] == "binary_id",
        do: Mix.shell().info("\n" <> Migration.binary_id_notice())

      path
    end
  end
end
