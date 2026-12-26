defmodule EctoApiKeys.Plug do
  @moduledoc """
  Authenticates a request by API key and assigns the row to `conn.assigns.api_key`.

      plug EctoApiKeys.Plug, repo: MyApp.Repo
      plug EctoApiKeys.Plug, repo: MyApp.Repo, scopes: ["invoices:write"]
      plug EctoApiKeys.Plug, repo: MyApp.Repo, header: "x-api-key"

  By default the key is read from `Authorization: Bearer <key>`. With `:header`
  the whole value of that header is used instead.

  On failure the connection is halted with a JSON body:

    * 401 `{"error":"missing_api_key"}`, `invalid_api_key`, `expired_api_key`
      or `revoked_api_key`
    * 403 `{"error":"insufficient_scope"}` when the key lacks any of `:scopes`
  """
  @behaviour Plug
  import Plug.Conn

  @impl true
  def init(opts) do
    %{
      repo: Keyword.fetch!(opts, :repo),
      header: Keyword.get(opts, :header),
      scopes: Keyword.get(opts, :scopes, [])
    }
  end

  @impl true
  def call(conn, opts) do
    with {:ok, full_key} <- read_key(conn, opts.header),
         {:ok, api_key} <- EctoApiKeys.verify(opts.repo, full_key) do
      if Enum.all?(opts.scopes, &EctoApiKeys.has_scope?(api_key, &1)) do
        assign(conn, :api_key, api_key)
      else
        halt_json(conn, 403, "insufficient_scope")
      end
    else
      {:error, reason} ->
        conn
        |> put_resp_header("www-authenticate", "Bearer")
        |> halt_json(401, "#{reason}_api_key")
    end
  end

  defp read_key(conn, nil) do
    with [value | _] <- get_req_header(conn, "authorization"),
         [scheme, key] <- String.split(value, " ", parts: 2),
         "bearer" <- String.downcase(scheme) do
      {:ok, String.trim(key)}
    else
      _ -> {:error, :missing}
    end
  end

  defp read_key(conn, header) do
    case get_req_header(conn, header) do
      [key | _] when key != "" -> {:ok, String.trim(key)}
      _ -> {:error, :missing}
    end
  end

  defp halt_json(conn, status, error) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, ~s({"error":"#{error}"}))
    |> halt()
  end
end
