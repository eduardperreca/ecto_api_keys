# Changelog

## 0.4.1 - 2026-12-27

- Guides for the common tasks, and a main page with the public API.

## 0.4.0 - 2026-12-27

No migration needed unless you turn on `track_usage`. Keys created by earlier versions keep working.

### Added

- `EctoApiKeys.SecretScanningPlug` receives the keys GitHub's secret scanning partner program finds in public, checks GitHub's ECDSA signature against its published keys, revokes each reported key (or calls `:on_leak`), emits `[:ecto_api_keys, :secret_scanning, :leak]` and answers with GitHub's feedback format. Fetching GitHub's keys needs OTP 25 or later. See the new secret scanning guide.
- Opt-in daily usage counts per key with `config :ecto_api_keys, track_usage: true`. Successful verifications are counted in memory and written to a new `api_key_usage` table once a minute by `EctoApiKeys.Usage`, which you add to your supervision tree. `EctoApiKeys.usage/3` returns the counts of the last days. `mix ecto_api_keys.install` creates the table; `mix ecto_api_keys.gen.upgrade` adds it to older installs.

### Changed

- `mix ecto_api_keys.gen.upgrade` looks at your existing migrations and generates one migration with only what they lack, or nothing. It uses `add_if_not_exists` and `create_if_not_exists`, so a change it fails to recognize does no harm.
- Depends on Jason, and starts `:ssl` and `:inets` to fetch GitHub's signing keys.

## 0.3.0 - 2026-12-27

No migration needed unless you turn on `track_client`. Keys created by earlier versions keep working.

### Added

- `mix ecto_api_keys.gen.live` generates a LiveView, plus its test, where users list, create, rotate and revoke their keys. A new key is shown once, with a copy button. It expects a Phoenix 1.8 app with `phx.gen.auth`.
- `mix igniter.install ecto_api_keys`: with Igniter, the install task also adds an `:api_key_auth` pipeline to the router. Igniter is an optional dependency; without it the task works as before.
- `prefix:` option on the plug, to accept only keys with the given prefixes, for example to refuse test keys in production. Rejected keys get 401 `api_key_prefix_not_allowed`.
- Opt-in `last_used_ip` and `last_used_user_agent` with `config :ecto_api_keys, track_client: true`, written by `verify/3` at most once a minute like `last_used_at`. The plug passes the client IP and user agent.
- `mix ecto_api_keys.gen.upgrade` adds those columns to tables created by 0.1 or 0.2. New installs have them already.
- A guide for per-key rate limiting with Hammer.
- CONTRIBUTING.md, SECURITY.md with private vulnerability reporting, and issue templates.
- CI generates a new Phoenix app, runs both generators and runs that app's test suite.

## 0.2.0 - 2026-12-26

No migration needed. Keys created by 0.1.0 keep working.

### Fixed

- A key with invalid UTF-8 or a NUL byte made Postgres raise, so the plug returned 500 instead of 401. Keys are now checked against their expected shape before any query.
- `rotate/3` trusted the struct it was given: a stale copy of a revoked key issued a working new key, and rotating a stale copy twice pushed an already expired old key's expiry back out. The row is now locked and read again inside the transaction.
- `revoke/2` with a stale struct overwrote the original `revoked_at`.
- `header: "X-Api-Key"` in the plug never matched, because Plug keeps header names in lowercase.
- With two `Authorization` headers the plug used the first one. Repeated key headers now get a 401.
- `create/3` with `scopes: nil` raised a not-null violation instead of returning a changeset error.
- Prefixes long enough to push a key past 255 bytes produced keys that could never verify. Prefixes are now limited to 64 characters.
- `mix ecto_api_keys.install` run twice generated a second, conflicting migration. It now refuses.
- `scopes: [:read]` in the plug never matched the string scopes on keys, so every request got a 403. Atoms are now accepted.
- `mix ecto_api_keys.install` run outside an app (for example an umbrella root) generated a broken module name. It now fails with a message.

### Added

- New keys end in a CRC32 checksum, so mistyped or truncated keys are rejected without a database query.
- `EctoApiKeys.well_formed?/1` checks a key's shape and checksum offline.
- Telemetry events `[:ecto_api_keys, :verify, :start | :stop | :exception]`.
- The install task prints the `owner_type` config to add when generating a `binary_id` migration.

### Changed

- `revoke/2` returns `{:error, :not_found}` for a deleted row instead of raising, and `rotate/3` can return `{:error, :not_found}` too.

## 0.1.0 - 2026-12-26

First release.

- `EctoApiKeys.create/3`: prefixed keys (`myapp_live_<lookup_id>_<secret>`), only a SHA-256 hash of the secret is stored
- `EctoApiKeys.verify/2` with `:invalid`, `:expired` and `:revoked` errors and throttled `last_used_at` updates
- `EctoApiKeys.revoke/2`, `EctoApiKeys.rotate/3` with a grace period, `EctoApiKeys.list/2`, `EctoApiKeys.has_scope?/2`
- `EctoApiKeys.Plug`: Bearer or custom header, 401 and 403 JSON responses, required scopes
- `mix ecto_api_keys.install` migration generator
