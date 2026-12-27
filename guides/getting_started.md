# Getting started

This guide adds API keys to a Phoenix app: a table to store them, a key for an account,
and a route that only answers to valid keys.

## Install

```elixir
# mix.exs
{:ecto_api_keys, "~> 0.4"}
```

```sh
mix deps.get
mix ecto_api_keys.install --owner-table accounts
mix ecto.migrate
```

`--owner-table` is the table whose rows own the keys: accounts, users, teams. Deleting an
owner deletes its keys.

If those rows have UUIDs, add `--owner-type binary_id`, and tell the library too:

```elixir
# config/config.exs
config :ecto_api_keys, owner_type: :binary_id
```

## Choose a prefix

Every key starts with a prefix, which tells people and scanners what it is. Use the name
of your product, and one prefix for each environment:

```elixir
# config/runtime.exs
config :ecto_api_keys, prefix: "myapp_live"
```

Avoid `sk_live`: other companies use it, and GitHub could report your keys to them.

## Create a key

```elixir
{:ok, full_key, api_key} =
  EctoApiKeys.create(MyApp.Repo, account.id,
    name: "Production server",
    scopes: ["invoices:read"]
  )
```

`full_key` is what the customer uses. **This is the only time you have it**: the database
stores a hash. Show it once, and say so.

`api_key` is the row, safe to list in a settings page.

## Protect a route

```elixir
# lib/my_app_web/router.ex
pipeline :api_auth do
  plug EctoApiKeys.Plug, repo: MyApp.Repo, scopes: ["invoices:read"]
end

scope "/api", MyAppWeb do
  pipe_through [:api, :api_auth]
  get "/invoices", InvoiceController, :index
end
```

In the controller, the key says whose data to return:

```elixir
def index(conn, _params) do
  account_id = conn.assigns.api_key.owner_id
  render(conn, :index, invoices: Billing.list_invoices(account_id))
end
```

## Try it

```sh
curl http://localhost:4000/api/invoices -H "Authorization: Bearer $KEY"
```

Without a key the answer is 401 `{"error":"missing_api_key"}`.

## Next

- [Scopes and authentication](authentication.md)
- [Rotating and revoking keys](key_lifecycle.md)
- [Testing](testing.md)

For a page where users manage their own keys, run `mix ecto_api_keys.gen.live`.
