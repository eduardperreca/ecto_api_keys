defmodule EctoApiKeys.SecretScanningPlug do
  @moduledoc """
  Receives the leaked keys GitHub reports through its secret scanning partner
  program, and revokes them.

      # lib/my_app_web/endpoint.ex, before Plug.Parsers
      plug EctoApiKeys.SecretScanningPlug,
        repo: MyApp.Repo,
        path: "/github/secret-scanning"

  GitHub signs the raw request body, so the plug reads the body itself. Put it
  in the endpoint before `Plug.Parsers`; it raises if the body was already
  parsed. Requests to other paths or with other methods pass through untouched.

  For each reported token that is one of your keys, the plug revokes the key
  (already revoked or expired keys too) and emits
  `[:ecto_api_keys, :secret_scanning, :leak]` with metadata `:api_key`, `:type`,
  `:url` and `:source`, so you can tell the owner. It answers 200 with
  GitHub's feedback format, one entry per reported token:

      [{"token_raw":"...","token_type":"myapp_api_key","label":"true_positive"}]

  The label is `true_positive` for your keys and `false_positive` for anything
  else.

  Failures:

    * 401 `{"error":"invalid_signature"}`: missing or repeated signature
      headers, an unknown key identifier, or a signature that doesn't match
    * 413 `{"error":"payload_too_large"}`: the body is over `:max_body`
    * 400 `{"error":"invalid_payload"}`: a signed body that isn't a JSON array
      of objects with string `token` and `type`

  Options:

    * `:repo` (required)
    * `:path` (required): the request path you registered with GitHub
    * `:on_leak`: a function `(api_key, match) -> any` called instead of
      revoking, for example `&MyApp.ApiKeys.leaked/2`. `match` is the object
      GitHub sent, with `"token"`, `"type"`, `"url"` and `"source"`.
    * `:max_body`: largest accepted body in bytes, default 1_000_000
    * `:public_key`: a function `(key_identifier) -> {:ok, pem} | :error`.
      Defaults to `&EctoApiKeys.SecretScanningPlug.github_public_key/1`. Only
      replace it to fetch GitHub's keys some other way, never with keys that
      don't come from GitHub.

  Functions passed as options must be captures like `&Mod.fun/2`, because the
  endpoint compiles its plug options.
  """
  @behaviour Plug
  import Plug.Conn
  require Logger

  @keys_url "https://api.github.com/meta/public_keys/secret_scanning"
  @p256 {1, 2, 840, 10_045, 3, 1, 7}
  # Fetched keys are used for an hour. A key identifier we don't know refetches
  # at most every 10 minutes, so forged requests use at most 6 of GitHub's 60
  # requests an hour without a token. A failed fetch is retried after a minute.
  @max_age 3600
  @unknown_id_age 600
  @retry_after 60

  @impl true
  def init(opts) do
    %{
      repo: Keyword.fetch!(opts, :repo),
      path: Keyword.fetch!(opts, :path),
      on_leak: Keyword.get(opts, :on_leak),
      max_body: Keyword.get(opts, :max_body, 1_000_000),
      public_key: Keyword.get(opts, :public_key, &__MODULE__.github_public_key/1)
    }
  end

  @impl true
  def call(%Plug.Conn{method: "POST", request_path: path} = conn, %{path: path} = opts) do
    unless match?(%Plug.Conn.Unfetched{}, conn.body_params) do
      raise ArgumentError,
            "EctoApiKeys.SecretScanningPlug needs the raw body: put it before Plug.Parsers"
    end

    with {:ok, body, conn} <- read_raw_body(conn, opts.max_body),
         :ok <- verify_signature(conn, body, opts.public_key),
         {:ok, matches} <- decode(conn, body) do
      feedback = Enum.map(matches, &handle_match(&1, opts))

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(feedback))
      |> halt()
    else
      {:error, conn, status, error} ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(status, ~s({"error":"#{error}"}))
        |> halt()
    end
  end

  def call(conn, _opts), do: conn

  @doc """
  Returns the PEM of GitHub's secret scanning public key with this identifier.

  Keys are fetched from #{@keys_url} over verified TLS and cached for an hour.
  An unknown identifier refetches the list, at most every 10 minutes. Needs
  OTP 25 or later for the system CA certificates; on older OTP versions the
  fetch fails and every request gets a 401.
  """
  @spec github_public_key(String.t()) :: {:ok, String.t()} | :error
  def github_public_key(key_id), do: cached_key(key_id, &fetch_github_keys/0)

  # ponytail: keys are fetched without a token, so apps sharing an outbound IP
  # share GitHub's limit of 60 requests an hour. We use at most 7 of them.
  @doc false
  def cached_key(key_id, fetch, now \\ System.monotonic_time(:second)) do
    state = cache(fetch)
    keys = if stale?(state, key_id, now), do: refresh(fetch, key_id, now), else: elem(state, 0)
    Map.fetch(keys, key_id)
  end

  # The cache is {keys, time of the last fetch, time until which its keys are used}.
  defp stale?({_keys, nil, _expires_at}, _key_id, _now), do: true

  defp stale?({keys, fetched_at, expires_at}, key_id, now) do
    now >= expires_at or (not is_map_key(keys, key_id) and now - fetched_at >= @unknown_id_age)
  end

  # Single flight: while one caller fetches, the others use the keys we have,
  # or wait for the fetch when we have none yet (right after boot).
  defp refresh(fetch, key_id, now) do
    {keys, _, _} = cache(fetch)
    lock = {{__MODULE__, fetch}, self()}
    retries = if keys == %{}, do: :infinity, else: 0

    case :global.trans(lock, fn -> refetch(fetch, key_id, now) end, [node()], retries) do
      :aborted -> keys
      keys -> keys
    end
  end

  # Checks again under the lock, since another caller may have just fetched.
  defp refetch(fetch, key_id, now) do
    {keys, _, _} = state = cache(fetch)

    if stale?(state, key_id, now) do
      {keys, expires_at} =
        case fetch.() do
          {:ok, new_keys} -> {new_keys, now + @max_age}
          :error -> {keys, now + @retry_after}
        end

      :persistent_term.put({__MODULE__, fetch}, {keys, now, expires_at})
      keys
    else
      keys
    end
  end

  defp cache(fetch), do: :persistent_term.get({__MODULE__, fetch}, {%{}, nil, nil})

  defp fetch_github_keys do
    headers = [{~c"user-agent", ~c"ecto_api_keys"}, {~c"accept", ~c"application/json"}]

    ssl = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    with {:ok, {{_, 200, _}, _, body}} <-
           :httpc.request(:get, {@keys_url, headers}, [ssl: ssl, timeout: 10_000],
             body_format: :binary
           ),
         {:ok, %{"public_keys" => keys}} when is_list(keys) <- Jason.decode(body) do
      {:ok, for(%{"key_identifier" => id, "key" => pem} <- keys, into: %{}, do: {id, pem})}
    else
      other -> fetch_failed(inspect(other))
    end
  rescue
    # For example :public_key.cacerts_get/0, which is missing before OTP 25.
    error -> fetch_failed(Exception.message(error))
  end

  defp fetch_failed(reason) do
    Logger.warning("Could not fetch GitHub's secret scanning keys: " <> reason)
    :error
  end

  # Adapters can return :more before :length is reached (slow clients, chunked
  # bodies), so keep reading until the body ends or grows past max_body.
  defp read_raw_body(conn, max_body, acc \\ "") do
    case read_body(conn, length: max_body) do
      {_, body, conn} when byte_size(acc) + byte_size(body) > max_body ->
        {:error, conn, 413, "payload_too_large"}

      {:ok, body, conn} ->
        {:ok, acc <> body, conn}

      {:more, body, conn} ->
        read_raw_body(conn, max_body, acc <> body)

      {:error, _reason} ->
        {:error, conn, 400, "invalid_payload"}
    end
  end

  # GitHub signs the raw body with ECDSA on P-256 and SHA-256, and sends the
  # DER signature base64 encoded.
  defp verify_signature(conn, body, public_key) do
    with [key_id] <- get_req_header(conn, "github-public-key-identifier"),
         [signature] <- get_req_header(conn, "github-public-key-signature"),
         {:ok, signature} <- Base.decode64(signature),
         {:ok, pem} <- public_key.(key_id),
         {:ok, key} <- decode_p256(pem),
         true <- :public_key.verify(body, :sha256, signature, key) do
      :ok
    else
      _ -> {:error, conn, 401, "invalid_signature"}
    end
  end

  defp decode_p256(pem) do
    with [entry] <- :public_key.pem_decode(pem),
         {{:ECPoint, _}, {:namedCurve, @p256}} = key <- :public_key.pem_entry_decode(entry) do
      {:ok, key}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp decode(conn, body) do
    with {:ok, matches} when is_list(matches) <- Jason.decode(body),
         true <- Enum.all?(matches, &valid_match?/1) do
      {:ok, matches}
    else
      _ -> {:error, conn, 400, "invalid_payload"}
    end
  end

  defp valid_match?(%{"token" => token, "type" => type}), do: is_binary(token) and is_binary(type)
  defp valid_match?(_match), do: false

  # token_raw rather than token_hash: GitHub already has the token, and its
  # docs don't say how the hash should be encoded.
  defp handle_match(%{"token" => token, "type" => type} = match, opts) do
    label =
      case EctoApiKeys.find(opts.repo, token) do
        {:ok, api_key} ->
          api_key = leaked(api_key, match, opts)

          :telemetry.execute([:ecto_api_keys, :secret_scanning, :leak], %{}, %{
            api_key: api_key,
            type: type,
            url: match["url"],
            source: match["source"]
          })

          "true_positive"

        :error ->
          "false_positive"
      end

    %{token_raw: token, token_type: type, label: label}
  end

  defp leaked(api_key, _match, %{on_leak: nil, repo: repo}) do
    case EctoApiKeys.revoke(repo, api_key) do
      {:ok, revoked} -> revoked
      {:error, :not_found} -> api_key
    end
  end

  defp leaked(api_key, match, %{on_leak: on_leak}) do
    on_leak.(api_key, match)
    api_key
  end
end
