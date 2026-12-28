# OpenAPI with OpenApiSpex

If your API documents itself with [open_api_spex](https://hex.pm/packages/open_api_spex),
declare the key as a security scheme. Swagger UI then shows an "Authorize" button, and
client generators know where to send the key.

This only documents the key. `EctoApiKeys.Plug` still does the checking.

## Declare the scheme

Add it to the components of your spec, here under the name `"api_key"`:

```elixir
defmodule MyAppWeb.ApiSpec do
  @behaviour OpenApiSpex.OpenApi

  alias OpenApiSpex.{Components, Info, OpenApi, Paths, SecurityScheme}

  @impl true
  def spec do
    OpenApiSpex.resolve_schema_modules(%OpenApi{
      info: %Info{title: "My App", version: "1.0"},
      paths: Paths.from_router(MyAppWeb.Router),
      components: %Components{
        securitySchemes: %{
          "api_key" => %SecurityScheme{
            type: "http",
            scheme: "bearer",
            description: "An API key, sent as `Authorization: Bearer <key>`."
          }
        }
      }
    })
  end
end
```

If the plug reads the key from a header of your own, with `header: "x-api-key"`, declare
that header instead:

```elixir
"api_key" => %SecurityScheme{type: "apiKey", in: "header", name: "x-api-key"}
```

## Mark the operations that need a key

For every action of a controller:

```elixir
defmodule MyAppWeb.InvoiceController do
  use MyAppWeb, :controller
  use OpenApiSpex.ControllerSpecs

  security [%{"api_key" => []}]

  operation :index,
    summary: "List invoices",
    description: "Needs the `invoices:read` scope.",
    responses: [
      ok: {"Invoices", "application/json", MyAppWeb.Schemas.InvoiceList},
      unauthorized: {"Missing or invalid key", "application/json", MyAppWeb.Schemas.Error},
      forbidden: {"The key lacks the scope", "application/json", MyAppWeb.Schemas.Error}
    ]

  def index(conn, _params) do
    # ...
  end
end
```

The name must be the one in `securitySchemes`. The list stays empty: OpenAPI 3.0 only
allows scopes there for OAuth2 and OpenID Connect, so write the scope in the description.

For a single action, pass `security: [%{"api_key" => []}]` to its `operation` instead.
If every operation needs a key, set `security: [%{"api_key" => []}]` once in the
`%OpenApi{}` struct, and `security: []` on the operations that are public.

The body of the 401 and 403 answers is `{"error": "..."}`:

```elixir
defmodule MyAppWeb.Schemas.Error do
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "Error",
    type: :object,
    properties: %{error: %OpenApiSpex.Schema{type: :string, example: "invalid_api_key"}},
    required: [:error]
  })
end
```

## Keep scope and description together

To avoid writing the scope twice, check it in the controller and use the same module
attribute for both:

```elixir
@read "invoices:read"

plug :require_scope, @read when action == :index

operation :index,
  summary: "List invoices",
  description: "Needs the `#{@read}` scope.",
  responses: [ok: {"Invoices", "application/json", MyAppWeb.Schemas.InvoiceList}]
```

`require_scope` is the function plug from
[Scopes and authentication](authentication.md#for-each-action).
