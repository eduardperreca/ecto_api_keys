# Rate limiting per key

EctoApiKeys doesn't limit request rates, but once `EctoApiKeys.Plug` has run,
`conn.assigns.api_key` tells you which key made the request, which is all a rate
limiter needs. This guide uses [Hammer](https://hex.pm/packages/hammer) 7 with its
ETS backend.

Add the dependency:

```elixir
{:hammer, "~> 7.0"}
```

Define a rate limiter and start it in your supervision tree:

```elixir
defmodule MyApp.RateLimit do
  use Hammer, backend: :ets
end
```

```elixir
# lib/my_app/application.ex
children = [
  MyApp.Repo,
  {MyApp.RateLimit, clean_period: :timer.minutes(1)},
  # ...
]
```

Write a plug that counts requests per key and answers 429 over the limit:

```elixir
defmodule MyAppWeb.Plugs.ApiKeyRateLimit do
  @moduledoc "Limits requests per API key. Goes after EctoApiKeys.Plug."
  @behaviour Plug
  import Plug.Conn

  @scale :timer.minutes(1)

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{assigns: %{api_key: api_key}} = conn, _opts) do
    case MyApp.RateLimit.hit("api_key:#{api_key.id}", @scale, limit(api_key)) do
      {:allow, _count} ->
        conn

      {:deny, retry_after_ms} ->
        conn
        |> put_resp_header("retry-after", Integer.to_string(div(retry_after_ms, 1000) + 1))
        |> put_resp_content_type("application/json")
        |> send_resp(429, ~s({"error":"rate_limited"}))
        |> halt()
    end
  end

  # Requests per minute. Vary it per key, here with a scope.
  defp limit(api_key) do
    if EctoApiKeys.has_scope?(api_key, "plan:pro"), do: 1_000, else: 100
  end
end
```

Put it right after `EctoApiKeys.Plug` in the pipeline:

```elixir
pipeline :api_key_auth do
  plug EctoApiKeys.Plug, repo: MyApp.Repo
  plug MyAppWeb.Plugs.ApiKeyRateLimit
end
```

A request over the limit gets:

```
HTTP/1.1 429 Too Many Requests
content-type: application/json; charset=utf-8
retry-after: 42

{"error":"rate_limited"}
```

Some things to decide for your app:

- **Key the limit on the owner instead** (`"owner:#{api_key.owner_id}"`) if an
  account should not get more capacity by creating more keys.
- **Requests without a valid key** never reach this plug, because
  `EctoApiKeys.Plug` halts them first. Limit those by IP with a separate plug
  before it if you need to.
- **The ETS backend counts per node.** With several nodes behind a load balancer
  each node allows the full limit. Hammer has Redis and distributed ETS backends
  for a shared count.
