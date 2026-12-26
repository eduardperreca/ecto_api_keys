# Changelog

## 0.1.0 - 2026-12-26

First release.

- `EctoApiKeys.create/3`: prefixed keys (`myapp_live_<lookup_id>_<secret>`), only a SHA-256 hash of the secret is stored
- `EctoApiKeys.verify/2` with `:invalid`, `:expired` and `:revoked` errors and throttled `last_used_at` updates
- `EctoApiKeys.revoke/2`, `EctoApiKeys.rotate/3` with a grace period, `EctoApiKeys.list/2`, `EctoApiKeys.has_scope?/2`
- `EctoApiKeys.Plug`: Bearer or custom header, 401 and 403 JSON responses, required scopes
- `mix ecto_api_keys.install` migration generator
