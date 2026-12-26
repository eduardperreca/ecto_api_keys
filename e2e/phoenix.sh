#!/usr/bin/env bash
# Generates a Phoenix app with phx.gen.auth, adds this library from the
# working tree, runs both generators and then the app's own test suite.
#
#   e2e/phoenix.sh                 # Postgres on localhost:5432
#   DB_PORT=5442 e2e/phoenix.sh
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=${WORK_DIR:-$(mktemp -d)}
port=${DB_PORT:-5432}
echo "Working in $work"
cd "$work"

mix archive.install hex phx_new --force
mix phx.new demo --no-dashboard --no-gettext --no-install
cd demo

perl -pi -e "s/hostname: \"localhost\",/hostname: \"localhost\", port: $port,/" config/dev.exs config/test.exs
perl -pi -e "s|\{:ecto_sql,|{:ecto_api_keys, path: \"$root\"},\n      {:ecto_sql,|" mix.exs
mix deps.get
mix phx.gen.auth Accounts User users --live
mix deps.get

mix ecto_api_keys.install --owner-table users
mix ecto_api_keys.gen.live
perl -pi -e 's|^(\s*)live "/users/settings", UserLive.Settings, :edit\n|$&$1live "/api_keys", ApiKeyLive.Index, :index\n|' lib/demo_web/router.ex
grep -q 'ApiKeyLive.Index' lib/demo_web/router.ex

mix format --check-formatted lib/demo_web/live/api_key_live/index.ex \
  test/demo_web/live/api_key_live_test.exs priv/repo/migrations/*_create_api_keys.exs
MIX_ENV=test mix compile --warnings-as-errors
# Start from an empty database, also when the script ran before.
MIX_ENV=test mix ecto.drop --force-drop
mix test
