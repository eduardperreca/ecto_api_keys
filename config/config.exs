import Config

# Only for this library's own test suite. A dependency's config is not loaded
# by the apps that use it.
if config_env() == :test do
  config :ecto_api_keys, track_client: true, track_usage: true
end
