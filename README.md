# EctoApiKeys

[![CI](https://github.com/eduardperreca/ecto_api_keys/actions/workflows/ci.yml/badge.svg)](https://github.com/eduardperreca/ecto_api_keys/actions/workflows/ci.yml)
[![Hex.pm](https://img.shields.io/hexpm/v/ecto_api_keys.svg)](https://hex.pm/packages/ecto_api_keys)
[![Docs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/ecto_api_keys)

Every product with an API ends up writing the same code to issue, hash, rotate and revoke API keys, and plenty of them still store the keys in plain text. EctoApiKeys does that part for Ecto and Plug apps: Stripe-style prefixed keys, a SHA-256 hash in your database instead of the key, scopes, expiry, rotation with a grace period, and a Plug that authenticates requests.

## Quick start

Add the dependency:

```elixir
def deps do
  [{:ecto_api_keys, "~> 0.2"}]
end
```

Generate the migration and run it:

```sh
mix deps.get
mix ecto_api_keys.install --owner-table accounts
mix ecto.migrate
```

Create a key for an owner (an account, user, team, whatever owns the key):

```elixir
{:ok, full_key, api_key} =
  EctoApiKeys.create(MyApp.Repo, account.id,
    name: "Production server",
    scopes: ["invoices:read"],
    prefix: "myapp_live"
  )
```

`full_key` is the only time the secret exists outside the request that carries it. Show it to the user once:

```
myapp_live_x5l3xwuzjvd34_jwrbww4ckztghdgqyuzkg7dh3nhsnt4ifwvdqbcn4mcesdza2ula4lpbroq
```

The row stored in the database has the lookup id and a hash, not the key:

```elixir
#EctoApiKeys.ApiKey<
  id: 1,
  owner_id: 42,
  name: "Production server",
  prefix: "myapp_live",
  lookup_id: "x5l3xwuzjvd34",
  scopes: ["invoices:read"],
  expires_at: nil,
  last_used_at: nil,
  revoked_at: nil,
  ...
>
```

Protect a router pipeline:

```elixir
pipeline :api_auth do
  plug EctoApiKeys.Plug, repo: MyApp.Repo, scopes: ["invoices:read"]
end

scope "/api", MyAppWeb do
  pipe_through [:api, :api_auth]
  get "/invoices", InvoiceController, :index
end
```

The controller gets the key row in `conn.assigns.api_key`. Requests without a valid key are halted:

```
HTTP/1.1 401 Unauthorized
content-type: application/json; charset=utf-8
www-authenticate: Bearer

{"error":"invalid_api_key"}
```

```
HTTP/1.1 403 Forbidden
content-type: application/json; charset=utf-8

{"error":"insufficient_scope"}
```

The 401 error is one of `missing_api_key`, `invalid_api_key`, `expired_api_key` or `revoked_api_key`.

## Usage

```elixir
EctoApiKeys.verify(repo, full_key)       # {:ok, api_key} | {:error, :invalid | :expired | :revoked}
EctoApiKeys.list(repo, owner_id)         # all keys of an owner, newest first
EctoApiKeys.revoke(repo, api_key)        # {:ok, api_key} | {:error, :not_found}
EctoApiKeys.rotate(repo, api_key, grace: 86_400)  # {:ok, new_full_key, new_api_key}
EctoApiKeys.has_scope?(api_key, "invoices:write")
EctoApiKeys.well_formed?(full_key)       # shape and checksum only, no database
```

`rotate/3` issues a new key with the same owner, name, scopes and prefix, and sets the old key to expire after `grace` seconds, so clients can switch over without downtime. Both writes run in one transaction on a locked, freshly read row, so a stale struct can't bring a revoked or expired key back. `revoke/2` also works from the database row, not the struct you pass.

`verify/2` updates `last_used_at` at most once a minute per key, so busy keys don't turn every request into a write.

Plug options:

- `repo` (required)
- `scopes`: every scope listed must be on the key, otherwise 403
- `header`: read the key from this header (for example `"x-api-key"`) instead of `Authorization: Bearer`

The `Bearer` scheme is matched case-insensitively. A request with more than one key header gets a 401, so the plug and a proxy in front of it can't read different keys.

For per-action scopes, put the plug in the pipeline without `scopes` and check `EctoApiKeys.has_scope?(conn.assigns.api_key, "...")` in the controller.

Configuration, all optional:

```elixir
config :ecto_api_keys,
  prefix: "myapp_live",   # default "sk"
  owner_type: :binary_id  # default :id; must match the owner_id column
```

`owner_type` is read at compile time. If your owners use UUIDs, also pass `--owner-type binary_id` to the install task. With `--owner-table`, deleting an owner deletes its keys. Without it the migration creates a plain `owner_id` column with no foreign key, and keys keep working after their owner is gone until you revoke or delete them.

Telemetry: `verify/2` emits `[:ecto_api_keys, :verify, :start | :stop | :exception]`. The `:stop` event has the duration and metadata `%{result: :ok | :invalid | :expired | :revoked, api_key: api_key | nil}`, which is enough to count failed attempts or alert on use of a revoked key.

## Key format

```
myapp_live_x5l3xwuzjvd34_jwrbww4ckztghdgqyuzkg7dh3nhsnt4ifwvdqbcn4mcesdza2ula4lpbroq
\________/ \___________/ \__________________________________________________/\_____/
  prefix     lookup id     secret                                              checksum
             8 random      32 random bytes (:crypto.strong_rand_bytes)         CRC32 of
             bytes                                                             the rest
```

All three parts are lowercase base32, so they never contain `_` and the key splits unambiguously even when the prefix has underscores. The prefix tells a reader what the key is, and lets you use separate prefixes for test and live keys (`myapp_test`, `myapp_live`). A key with the right secret but the wrong prefix is rejected. The checksum catches typos and truncated copies before any database query, and lets a script using `well_formed?/1` tell a real key from random text that happens to match the pattern. Keys created by 0.1.0 have no checksum and still verify.

Pick a prefix that belongs to your product, not `sk_live`. `sk_live_` is already a known secret pattern of other providers: while writing this README, GitHub push protection blocked a sample key of this library as a "Highnote SK Live Key". Keys that match a partner's pattern can be reported to that partner instead of you.

A prefix of your own makes leaked keys easy to find. Add it as a custom pattern in GitHub secret scanning, gitleaks or trufflehog:

```
myapp_live_[a-z2-7]{13}_[a-z2-7]{59}
```

Use `[a-z2-7]{52}` at the end instead if you still have keys from 0.1.0.

## Security notes

- **Only a hash is stored.** The secret is hashed with SHA-256 and the hash is all the database holds. A database dump or a read-only SQL injection does not give anyone working keys.
- **Why SHA-256 and not bcrypt or argon2.** Slow hashes exist because passwords are guessable. A 256-bit random secret is not: even at a trillion guesses per second, searching the space takes far longer than the age of the universe. A slow hash would add tens of milliseconds to every API request and buy nothing.
- **Constant-time comparison.** Hashes are compared with `Plug.Crypto.secure_compare/2`. Rows are looked up by the lookup id, which is not secret, so timing only reveals whether a lookup id exists.
- **Shown once.** The full key is returned by `create/3` and `rotate/3` and is never stored or logged. `secret_hash` is redacted from `inspect` output.
- **No status leaks.** `:expired` and `:revoked` are only returned when the secret is correct. A guess with a wrong secret always gets `:invalid`.

## Limits

- No per-key rate limiting. Use [Hammer](https://hex.pm/packages/hammer) keyed on `conn.assigns.api_key.id`.
- No UI for listing or revoking keys. The functions above are what a settings page needs.
- Postgres only (scopes are an array column).
- One database. Nothing here deals with replicating keys or revocations across regions.
- `last_used_at` is accurate to about a minute.
- A request that passes `verify/2` just before a concurrent `revoke/2` commits still goes through. Revocation takes effect on the next request.

## License

MIT
