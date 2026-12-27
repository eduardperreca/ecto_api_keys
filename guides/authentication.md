# Scopes and authentication

## Scopes

A scope is a string that you choose. `resource:action` is a common form:

```elixir
EctoApiKeys.create(MyApp.Repo, account.id, scopes: ["invoices:read", "invoices:write"])
```

The library compares them exactly. `invoices:write` doesn't include `invoices:read`, and
there are no wildcards.

### For a whole pipeline

```elixir
plug EctoApiKeys.Plug, repo: MyApp.Repo, scopes: ["invoices:read"]
```

A key needs every scope in the list. Otherwise the answer is 403
`{"error":"insufficient_scope"}`.

### For each action

Leave `:scopes` out of the pipeline, and check in the controller:

```elixir
plug :require_scope, "invoices:write" when action in [:create, :update, :delete]

defp require_scope(conn, scope) do
  if EctoApiKeys.has_scope?(conn.assigns.api_key, scope) do
    conn
  else
    conn |> put_status(403) |> json(%{error: "insufficient_scope"}) |> halt()
  end
end
```

A key says who is asking. Whether an invoice belongs to that account is still for your
queries to check, with `api_key.owner_id`.

## Where the key is read from

`Authorization: Bearer <key>` by default. To use a header of your own:

```elixir
plug EctoApiKeys.Plug, repo: MyApp.Repo, header: "x-api-key"
```

A request with the header twice is refused. Otherwise a proxy and your app could each
read a different key.

## Live and test keys

Give them different prefixes, and accept only one in production:

```elixir
plug EctoApiKeys.Plug, repo: MyApp.Repo, prefix: "myapp_live"
```

A `myapp_test` key then gets 401 `{"error":"api_key_prefix_not_allowed"}`.

## Answers

| Status | Error | When |
| --- | --- | --- |
| 401 | `missing_api_key` | No key in the request |
| 401 | `invalid_api_key` | Unknown, mistyped, or wrong secret |
| 401 | `expired_api_key` | Past its `expires_at` |
| 401 | `revoked_api_key` | Revoked |
| 401 | `api_key_prefix_not_allowed` | A prefix this route doesn't accept |
| 403 | `insufficient_scope` | A valid key without the scope |

"Expired" and "revoked" are only said to someone who has the right secret.

## Without the plug

For a socket or a webhook, call `EctoApiKeys.verify/3`:

```elixir
def connect(%{"api_key" => key}, socket, _connect_info) do
  case EctoApiKeys.verify(MyApp.Repo, key) do
    {:ok, api_key} -> {:ok, assign(socket, :account_id, api_key.owner_id)}
    {:error, _reason} -> :error
  end
end
```

Parameters of a socket are part of the URL, so filter `api_key` from your logs:

```elixir
config :phoenix, :filter_parameters, ["password", "api_key"]
```

## Watch for attempts

Each check emits `[:ecto_api_keys, :verify, :stop]`, with the `:result` in its metadata.
Count `:invalid` to see someone guessing, and `:revoked` to see a key still in use after
you revoked it.
