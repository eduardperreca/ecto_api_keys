defmodule EctoApiKeys.Plug do
  @moduledoc """
  Authenticates a request by API key and assigns the row to `conn.assigns.api_key`.

      plug EctoApiKeys.Plug, repo: MyApp.Repo
      plug EctoApiKeys.Plug, repo: MyApp.Repo, scopes: ["invoices:write"]
      plug EctoApiKeys.Plug, repo: MyApp.Repo, header: "x-api-key"
      plug EctoApiKeys.Plug, repo: MyApp.Repo, prefix: "myapp_live"

  By default the key is read from `Authorization: Bearer <key>`. With `:header`
  the whole value of that header is used instead.

  `:prefix` (a string or a list) only accepts keys with one of those prefixes,
  for example to refuse `myapp_test` keys in production.

  On failure the connection is halted with a JSON body:

    * 401 `{"error":"missing_api_key"}`, `invalid_api_key`, `expired_api_key`,
      `revoked_api_key` or `api_key_prefix_not_allowed`
    * 403 `{"error":"insufficient_scope"}` when the key lacks any of `:scopes`
  """
  @behaviour Plug
  import Plug.Conn

  @impl true
  def init(opts) do
    %{
      repo: Keyword.fetch!(opts, :repo),
      header: opts |> Keyword.get(:header) |> downcase(),
      scopes: opts |> Keyword.get(:scopes, []) |> Enum.map(&to_string/1),
      prefixes: opts |> Keyword.get(:prefix) |> List.wrap()
    }
  end

  @impl true
  def call(conn, opts) do
    with {:ok, full_key} <- read_key(conn, opts.header),
         {:ok, api_key} <- EctoApiKeys.verify(opts.repo, full_key, client(conn)),
         :ok <- check_prefix(api_key, opts.prefixes) do
      if Enum.all?(opts.scopes, &EctoApiKeys.has_scope?(api_key, &1)) do
        assign(conn, :api_key, api_key)
      else
        halt_json(conn, 403, "insufficient_scope")
      end
    else
      {:error, reason} ->
        conn
        |> put_resp_header("www-authenticate", "Bearer")
        |> halt_json(401, error_code(reason))
    end
  end

  # Only read with `config :ecto_api_keys, track_client: true`. Behind a proxy,
  # set conn.remote_ip from the forwarded header first (for example with remote_ip).
  if Application.compile_env(:ecto_api_keys, :track_client, false) do
    defp client(conn) do
      [
        ip: conn.remote_ip |> :inet.ntoa() |> to_string(),
        user_agent: conn |> get_req_header("user-agent") |> List.first()
      ]
    end
  else
    defp client(_conn), do: []
  end

  defp check_prefix(_api_key, []), do: :ok

  defp check_prefix(api_key, prefixes),
    do: if(api_key.prefix in prefixes, do: :ok, else: {:error, :prefix_not_allowed})

  defp error_code(:prefix_not_allowed), do: "api_key_prefix_not_allowed"
  defp error_code(reason), do: "#{reason}_api_key"

  # More than one header is rejected: a proxy and this plug could otherwise
  # disagree on which key the request carries.
  defp read_key(conn, nil) do
    case get_req_header(conn, "authorization") do
      [] ->
        {:error, :missing}

      [value] ->
        bearer(value)

      _ ->
        {:error, :invalid}
    end
  end

  defp read_key(conn, header) do
    case get_req_header(conn, header) do
      [] -> {:error, :missing}
      [key] -> {:ok, String.trim(key)}
      _ -> {:error, :invalid}
    end
  end

  defp bearer(<<scheme::binary-size(6), " ", key::binary>>) do
    if String.downcase(scheme) == "bearer", do: {:ok, String.trim(key)}, else: {:error, :missing}
  end

  defp bearer(_value), do: {:error, :missing}

  # Plug stores request header names in lowercase.
  defp downcase(nil), do: nil
  defp downcase(header), do: String.downcase(header)

  defp halt_json(conn, status, error) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, ~s({"error":"#{error}"}))
    |> halt()
  end
end
