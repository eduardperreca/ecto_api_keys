# Testing

Keys are ordinary rows, so tests create real ones. There is nothing to mock.

## A helper

```elixir
# test/support/conn_case.ex
def with_api_key(conn, owner_id, opts \\ []) do
  {:ok, full_key, _api_key} = EctoApiKeys.create(MyApp.Repo, owner_id, opts)
  Plug.Conn.put_req_header(conn, "authorization", "Bearer " <> full_key)
end
```

## What to test

```elixir
test "lists the invoices of the account", %{conn: conn} do
  account = account_fixture()

  conn =
    conn
    |> with_api_key(account.id, scopes: ["invoices:read"])
    |> get(~p"/api/invoices")

  assert json_response(conn, 200)
end

test "refuses a request without a key", %{conn: conn} do
  conn = get(conn, ~p"/api/invoices")
  assert json_response(conn, 401) == %{"error" => "missing_api_key"}
end

test "refuses a key without the scope", %{conn: conn} do
  account = account_fixture()
  conn = conn |> with_api_key(account.id) |> get(~p"/api/invoices")
  assert json_response(conn, 403) == %{"error" => "insufficient_scope"}
end
```

The most valuable test is that one account can't read the data of another:

```elixir
test "doesn't show the invoices of others", %{conn: conn} do
  invoice = invoice_fixture(account_fixture())
  other = account_fixture()

  conn = with_api_key(conn, other.id, scopes: ["invoices:read"])

  assert conn |> get(~p"/api/invoices/#{invoice.id}") |> json_response(404)
end
```

## Expired and revoked keys

```elixir
past = DateTime.add(DateTime.utc_now(), -1, :second)
conn = conn |> with_api_key(account.id, expires_at: past) |> get(~p"/api/invoices")
assert json_response(conn, 401) == %{"error" => "expired_api_key"}
```

## Usage counts

`EctoApiKeys.Usage` runs in its own process, which can't use the connection of a test with
the Ecto sandbox. Give it a long interval in the test environment:

```elixir
{EctoApiKeys.Usage, interval: :timer.hours(1)}
```

In the test, call `EctoApiKeys.Usage.flush/0` to write the counts, then read them with
`EctoApiKeys.usage/3`. Such tests must be `async: false`, because `flush/0` writes the
counts of the whole node.
