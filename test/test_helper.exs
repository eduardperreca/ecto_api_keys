Application.put_env(:ecto_api_keys, EctoApiKeys.TestRepo,
  url:
    System.get_env("DATABASE_URL", "ecto://postgres:postgres@localhost:5442/ecto_api_keys_test"),
  pool: Ecto.Adapters.SQL.Sandbox,
  log: false
)

defmodule EctoApiKeys.TestRepo do
  use Ecto.Repo, otp_app: :ecto_api_keys, adapter: Ecto.Adapters.Postgres
end

# Build the schema from the migration the install task generates.
config = EctoApiKeys.TestRepo.config()
_ = Ecto.Adapters.Postgres.storage_down(config)
:ok = Ecto.Adapters.Postgres.storage_up(config)

migrations = Path.join(System.tmp_dir!(), "ecto_api_keys_migrations")
File.rm_rf!(migrations)
Mix.shell(Mix.Shell.Quiet)

EctoApiKeys.Migration.write(
  migrations,
  "create_api_keys",
  EctoApiKeys.Migration.create_change([])
)

{:ok, _} = EctoApiKeys.TestRepo.start_link()
Ecto.Migrator.run(EctoApiKeys.TestRepo, migrations, :up, all: true, log: false)
Ecto.Adapters.SQL.Sandbox.mode(EctoApiKeys.TestRepo, :manual)

# track_usage is on in test. Tests write the counts with flush/0 themselves.
{:ok, _} =
  Supervisor.start_link([{EctoApiKeys.Usage, interval: :timer.hours(1)}],
    strategy: :one_for_one,
    name: EctoApiKeys.TestSupervisor
  )

ExUnit.start()
