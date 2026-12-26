defmodule Mix.Tasks.EctoApiKeys.Install do
  @shortdoc "Generates the migration for the api_keys table"
  @moduledoc """
  Generates a migration that creates the `api_keys` table.

      mix ecto_api_keys.install
      mix ecto_api_keys.install --owner-table users
      mix ecto_api_keys.install --owner-table accounts --owner-type binary_id

  Options:

    * `--owner-table` - adds a foreign key from `owner_id` to this table,
      deleting keys when the owner is deleted
    * `--owner-type` - column type of `owner_id`, default `bigint`. Use
      `binary_id` for UUID owners, and set `config :ecto_api_keys, owner_type: :binary_id`.
    * `--migrations-path` - default `priv/repo/migrations`
  """
  use Mix.Task

  @switches [owner_table: :string, owner_type: :string, migrations_path: :string]

  @impl true
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: @switches)
    dir = opts[:migrations_path] || "priv/repo/migrations"
    type = opts[:owner_type] || "bigint"

    owner =
      if table = opts[:owner_table],
        do: "references(:#{table}, type: :#{type}, on_delete: :delete_all)",
        else: ":#{type}"

    path =
      write_migration(dir, "create_api_keys", """
      create table(:api_keys) do
        add :owner_id, #{owner}, null: false
        add :name, :string
        add :prefix, :string, null: false
        add :lookup_id, :string, null: false
        add :secret_hash, :binary, null: false
        add :scopes, {:array, :string}, null: false, default: []
        add :expires_at, :utc_datetime_usec
        add :last_used_at, :utc_datetime_usec
        add :revoked_at, :utc_datetime_usec
        add :last_used_ip, :string
        add :last_used_user_agent, :string

        timestamps(type: :utc_datetime_usec)
      end

      create unique_index(:api_keys, [:lookup_id])
      create index(:api_keys, [:owner_id])
      """)

    if type == "binary_id" do
      Mix.shell().info("""

      Also add to config/config.exs, so the schema casts owner ids as UUIDs:

          config :ecto_api_keys, owner_type: :binary_id
      """)
    end

    path
  end

  # Shared with mix ecto_api_keys.gen.upgrade. Writes a migration with `change`
  # as the body of change/0, and refuses if one with this name already exists.
  @doc false
  def write_migration(dir, name, change) do
    if existing = Enum.at(Path.wildcard(Path.join(dir, "*_#{name}.exs")), 0) do
      Mix.raise("#{existing} already exists")
    end

    app = Mix.Project.config()[:app] || Mix.raise("Run this inside the app that owns the repo")
    app = app |> to_string() |> Macro.camelize()
    timestamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M%S")
    path = Path.join(dir, "#{timestamp}_#{name}.exs")

    Mix.Generator.create_file(path, """
    defmodule #{app}.Repo.Migrations.#{Macro.camelize(name)} do
      use Ecto.Migration

      def change do
    #{Regex.replace(~r/^(?=.)/m, change, "    ")}  end
    end
    """)

    path
  end
end
