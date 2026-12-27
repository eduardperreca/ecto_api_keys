defmodule EctoApiKeys.Migration do
  @moduledoc false
  # Migration code shared by the mix tasks, with and without Igniter.

  @usage_table """
  create table(:api_key_usage, primary_key: false) do
    add :api_key_id, references(:api_keys, on_delete: :delete_all), primary_key: true
    add :day, :date, primary_key: true
    add :count, :bigint, null: false
  end
  """

  @doc "Body of change/0 for new api_keys and api_key_usage tables."
  def create_change(opts) do
    type = opts[:owner_type] || "bigint"

    owner =
      if table = opts[:owner_table],
        do: "references(:#{table}, type: :#{type}, on_delete: :delete_all)",
        else: ":#{type}"

    """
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

    """ <> @usage_table
  end

  @doc """
  What `mix ecto_api_keys.gen.upgrade` can add to an older install, as
  `{name, marker, change}`. A change is needed when no existing migration
  matches its marker regex. The changes use the `_if_not_exists` forms, so a
  wrong guess is harmless.
  """
  def upgrades do
    [
      # :last_used_ip added in a table(:api_keys, ...) block, that is before
      # the line that ends the block.
      {"add_last_used_client_to_api_keys",
       ~r/table\(:?"?api_keys"?\b[^)]*\)\s+do((?!\n\s*end\b).)*\badd(_if_not_exists)? :?"?last_used_ip\b/s,
       """
       alter table(:api_keys) do
         add_if_not_exists :last_used_ip, :string
         add_if_not_exists :last_used_user_agent, :string
       end
       """},
      {"create_api_key_usage", ~r/table\(:?"?api_key_usage"?\b/,
       String.replace(@usage_table, "create table", "create_if_not_exists table")}
    ]
  end

  @doc "Wraps a change/0 body in `def change do ... end`."
  def change_fun(change), do: "def change do\n#{indent(change)}end\n"

  @doc """
  Writes a migration to `dir` and returns its path. Raises if a migration with
  this name already exists.
  """
  def write(dir, name, change) do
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

    #{indent(change_fun(change))}end
    """)

    path
  end

  @doc "Prints the config needed for UUID owners."
  def binary_id_notice do
    """
    Also add to config/config.exs, so the schema casts owner ids as UUIDs:

        config :ecto_api_keys, owner_type: :binary_id
    """
  end

  defp indent(text), do: Regex.replace(~r/^(?=.)/m, text, "  ")
end
