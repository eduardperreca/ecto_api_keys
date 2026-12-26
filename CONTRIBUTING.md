# Contributing

Bug reports, fixes and small features are welcome. For anything larger, open an
issue first so we can agree on the approach before you spend time on it.

## Running the tests

The tests run against a real Postgres. Start one, for example with Docker:

```sh
docker run -d --name ecto_api_keys_pg -e POSTGRES_PASSWORD=postgres -p 5442:5432 postgres:17
mix deps.get
mix test
```

The default database URL is `ecto://postgres:postgres@localhost:5442/ecto_api_keys_test`.
Set `DATABASE_URL` to use another one.

Changes to the generators (`mix ecto_api_keys.install`, `mix ecto_api_keys.gen.live`)
should also pass the Phoenix end-to-end check, which generates a new Phoenix app,
runs the generators and runs that app's tests:

```sh
DB_PORT=5442 e2e/phoenix.sh
```

## Before opening a pull request

```sh
mix format
mix compile --warnings-as-errors
mix credo --strict
mix dialyzer
mix test
```

CI runs all of these. Add a test for every bug fix that fails without the fix,
and describe user-visible changes in CHANGELOG.md under a `## Unreleased` heading.

## Security issues

Don't open a public issue for a vulnerability. See [SECURITY.md](SECURITY.md).
