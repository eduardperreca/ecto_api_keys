# Rotating and revoking keys

## Expiry

```elixir
EctoApiKeys.create(MyApp.Repo, account.id,
  name: "Contractor",
  expires_at: DateTime.add(DateTime.utc_now(), 30, :day)
)
```

From that moment the key answers 401 `expired_api_key`. Keys without `:expires_at` don't
expire.

## Rotation

Replacing a key in a running system needs a period in which both work:

```elixir
{:ok, full_key, new_key} = EctoApiKeys.rotate(MyApp.Repo, api_key, grace: 86_400)
```

The new key has the same owner, name, scopes and prefix. The old one keeps working for
`:grace` seconds, here a day, and then expires. Without `:grace` it stops at once.

A revoked key can't be rotated: you get `{:error, :revoked}`.

## Revocation

When a key has leaked, don't rotate it. Revoke it:

```elixir
{:ok, api_key} = EctoApiKeys.revoke(MyApp.Repo, api_key)
```

It takes effect at the next request. The row stays, with its `revoked_at`, so you can
still see what the key was and when it was last used.

GitHub can tell you about keys published by mistake, and `EctoApiKeys.SecretScanningPlug`
revokes them on arrival: see
[GitHub secret scanning](github_secret_scanning.md).

## Find keys nobody uses

`last_used_at` is updated at most once a minute, so it costs little and is precise enough
for this:

```elixir
import Ecto.Query

limit = DateTime.add(DateTime.utc_now(), -90, :day)

from k in EctoApiKeys.ApiKey,
  where: is_nil(k.revoked_at),
  where: coalesce(k.last_used_at, k.inserted_at) < ^limit
```

## Usage per day

To show customers how much they use a key, count its requests:

```elixir
# config/config.exs
config :ecto_api_keys, track_usage: true

# lib/my_app/application.ex
children = [MyApp.Repo, EctoApiKeys.Usage, MyAppWeb.Endpoint]
```

```elixir
EctoApiKeys.usage(MyApp.Repo, api_key, 30)
#=> [{~D[2026-11-28], 0}, ..., {~D[2026-12-27], 312}]
```

Counts are kept in memory and written once a minute, so a request adds no write. If a
node crashes, its last minute is lost: don't use them for billing.

Tables created before version 0.4 need `mix ecto_api_keys.gen.upgrade` first.

## Where a key was last used

With `config :ecto_api_keys, track_client: true`, keys also have `last_used_ip` and
`last_used_user_agent`. Behind a proxy, set `conn.remote_ip` from the forwarded header
before the plug, or you will store the address of the proxy.

An IP address can be personal data. Check what your privacy policy says before you turn
this on.
