# Changelog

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
