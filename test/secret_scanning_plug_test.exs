defmodule EctoApiKeys.SecretScanningPlugTest do
  use ExUnit.Case, async: true
  import Plug.Test
  import Plug.Conn

  alias Ecto.Adapters.SQL.Sandbox
  alias EctoApiKeys.SecretScanningPlug
  alias EctoApiKeys.TestRepo, as: Repo

  # Key pairs standing in for GitHub's. Generated at compile time, so the
  # public key source below can be a plain function capture.
  @p256 :public_key.generate_key({:namedCurve, :secp256r1})
  @p384 :public_key.generate_key({:namedCurve, :secp384r1})

  # The key, payload and signature from GitHub's partner program docs.
  @docs_key_id "bcb53661c06b4728e59d897fb6165d5c9cda0fd9cdf9d09ead458168deb7518c"
  @docs_pem """
  -----BEGIN PUBLIC KEY-----
  MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEYAGMWO8XgCamYKMJS6jc/qgvSlAd
  AjPuDPRcXU22YxgBrz+zoN19MzuRyW87qEt9/AmtoNP5GrobzUvQSyJFVw==
  -----END PUBLIC KEY-----
  """
  @docs_payload ~s([{"source":"commit","token":"some_token","type":"some_type","url":"https://example.com/base-repo-url/"}])
  @docs_signature "MEQCIQDaMKqrGnE27S0kgMrEK0eYBmyG0LeZismAEz/BgZyt7AIfXt9fErtRS4XaeSt/AO1RtBY66YcAdjxji410VQV4xg=="

  # Plug.Test's adapter, but handing out the body 10 bytes per read like a slow client.
  defmodule SlowAdapter do
    alias Plug.Adapters.Test.Conn, as: TestConn

    defdelegate send_resp(state, status, headers, body), to: TestConn

    def read_req_body(state, opts),
      do: TestConn.read_req_body(state, Keyword.put(opts, :length, 10))
  end

  def public_key("test-key"), do: {:ok, pem(@p256)}
  def public_key("p384-key"), do: {:ok, pem(@p384)}
  def public_key(@docs_key_id), do: {:ok, @docs_pem}
  def public_key(_key_id), do: :error

  def on_leak(api_key, match), do: send(self(), {:leaked, api_key.id, match})

  setup do
    :ok = Sandbox.checkout(Repo)
  end

  defp call(conn, opts \\ []) do
    opts = [repo: Repo, path: "/github", public_key: &__MODULE__.public_key/1] ++ opts
    SecretScanningPlug.call(conn, SecretScanningPlug.init(opts))
  end

  defp pem(private_key) do
    public_key = {{:ECPoint, elem(private_key, 4)}, elem(private_key, 3)}
    :public_key.pem_encode([:public_key.pem_entry_encode(:SubjectPublicKeyInfo, public_key)])
  end

  defp signed(body, key_id \\ "test-key", private_key \\ @p256) do
    signature = :public_key.sign(body, :sha256, private_key)

    conn(:post, "/github", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("github-public-key-identifier", key_id)
    |> put_req_header("github-public-key-signature", Base.encode64(signature))
  end

  defp report(tokens) do
    tokens
    |> Enum.map(
      &%{token: &1, type: "myapp_api_key", url: "https://github.com/a/b", source: "commit"}
    )
    |> Jason.encode!()
  end

  defp revoked?(api_key), do: Repo.get!(EctoApiKeys.ApiKey, api_key.id).revoked_at != nil

  test "revokes reported keys and labels every token" do
    {:ok, leaked_key, api_key} = EctoApiKeys.create(Repo, 1, prefix: "myapp_live")
    {:ok, _, other} = EctoApiKeys.create(Repo, 1, prefix: "myapp_live")
    {:ok, unknown_key, unknown} = EctoApiKeys.create(Repo, 1, prefix: "myapp_live")
    Repo.delete!(unknown)
    # Shaped like a 0.1 key, without a checksum, so it gets as far as the hash check.
    wrong_secret = "myapp_live_#{other.lookup_id}_" <> String.duplicate("a", 52)

    ref =
      :telemetry_test.attach_event_handlers(self(), [[:ecto_api_keys, :secret_scanning, :leak]])

    conn = call(signed(report([leaked_key, "not a key", unknown_key, wrong_secret])))

    assert conn.halted
    assert {200, headers, body} = sent_resp(conn)
    assert {"content-type", "application/json; charset=utf-8"} in headers

    assert Jason.decode!(body) == [
             %{
               "token_raw" => leaked_key,
               "token_type" => "myapp_api_key",
               "label" => "true_positive"
             },
             %{
               "token_raw" => "not a key",
               "token_type" => "myapp_api_key",
               "label" => "false_positive"
             },
             %{
               "token_raw" => unknown_key,
               "token_type" => "myapp_api_key",
               "label" => "false_positive"
             },
             %{
               "token_raw" => wrong_secret,
               "token_type" => "myapp_api_key",
               "label" => "false_positive"
             }
           ]

    assert revoked?(api_key)
    refute revoked?(other)

    assert_received {[:ecto_api_keys, :secret_scanning, :leak], ^ref, %{}, meta}
    assert %{type: "myapp_api_key", url: "https://github.com/a/b", source: "commit"} = meta
    assert meta.api_key.id == api_key.id
    assert meta.api_key.revoked_at
    refute_received {[:ecto_api_keys, :secret_scanning, :leak], ^ref, _, _}
  end

  test "an already revoked key is still a true positive" do
    {:ok, leaked_key, api_key} = EctoApiKeys.create(Repo, 1)
    {:ok, %{revoked_at: revoked_at}} = EctoApiKeys.revoke(Repo, api_key)

    assert {200, _, body} = sent_resp(call(signed(report([leaked_key]))))
    assert [%{"label" => "true_positive"}] = Jason.decode!(body)
    assert Repo.get!(EctoApiKeys.ApiKey, api_key.id).revoked_at == revoked_at
  end

  test "on_leak is called instead of revoking" do
    {:ok, leaked_key, api_key} = EctoApiKeys.create(Repo, 1)
    conn = call(signed(report([leaked_key])), on_leak: &__MODULE__.on_leak/2)

    assert {200, _, _} = sent_resp(conn)
    assert_received {:leaked, id, %{"token" => ^leaked_key, "source" => "commit"}}
    assert id == api_key.id
    refute revoked?(api_key)
  end

  test "accepts the signed example from GitHub's docs" do
    conn =
      conn(:post, "/github", @docs_payload)
      |> put_req_header("github-public-key-identifier", @docs_key_id)
      |> put_req_header("github-public-key-signature", @docs_signature)
      |> call()

    assert {200, _, body} = sent_resp(conn)

    assert Jason.decode!(body) == [
             %{
               "token_raw" => "some_token",
               "token_type" => "some_type",
               "label" => "false_positive"
             }
           ]
  end

  describe "rejects" do
    setup do
      {:ok, leaked_key, api_key} = EctoApiKeys.create(Repo, 1)
      %{body: report([leaked_key]), api_key: api_key}
    end

    test "a signature over another body", %{body: body, api_key: api_key} do
      [signature] = get_req_header(signed("[]"), "github-public-key-signature")
      conn = put_req_header(signed(body), "github-public-key-signature", signature)
      assert {401, _, ~s({"error":"invalid_signature"})} = sent_resp(call(conn))
      refute revoked?(api_key)
    end

    test "an unknown key identifier", %{body: body, api_key: api_key} do
      assert {401, _, ~s({"error":"invalid_signature"})} = sent_resp(call(signed(body, "other")))
      refute revoked?(api_key)
    end

    test "a key that isn't ECDSA P-256", %{body: body, api_key: api_key} do
      assert {401, _, ~s({"error":"invalid_signature"})} =
               sent_resp(call(signed(body, "p384-key", @p384)))

      refute revoked?(api_key)
    end

    test "missing, repeated or garbled headers", %{body: body, api_key: api_key} do
      for {header, values} <- [
            {"github-public-key-signature", []},
            {"github-public-key-identifier", []},
            {"github-public-key-signature", ["not base64!", "x"]},
            {"github-public-key-signature", ["not base64!"]},
            {"github-public-key-signature", [Base.encode64("not der")]},
            {"github-public-key-identifier", ["test-key", "test-key"]}
          ] do
        conn = signed(body)

        headers =
          Enum.reject(conn.req_headers, &(elem(&1, 0) == header)) ++
            Enum.map(values, &{header, &1})

        assert {401, _, ~s({"error":"invalid_signature"})} =
                 sent_resp(call(%{conn | req_headers: headers}))
      end

      refute revoked?(api_key)
    end

    test "a body over max_body", %{body: body, api_key: api_key} do
      conn = call(signed(body), max_body: byte_size(body) - 1)
      assert {413, _, ~s({"error":"payload_too_large"})} = sent_resp(conn)
      refute revoked?(api_key)
    end

    test "a signed body that isn't a list of matches" do
      for body <- [
            "not json",
            ~s({"token":"x","type":"y"}),
            ~s([{"token":"x","type":"y"}, 1]),
            ~s([{"token":"x"}]),
            ~s([{"token":1,"type":"y"}]),
            ""
          ] do
        assert {400, _, ~s({"error":"invalid_payload"})} = sent_resp(call(signed(body)))
      end
    end
  end

  test "reads a body that arrives in pieces" do
    {:ok, leaked_key, api_key} = EctoApiKeys.create(Repo, 1)
    body = report([leaked_key])
    conn = signed(body)
    conn = %{conn | adapter: {SlowAdapter, elem(conn.adapter, 1)}}

    assert %{status: 200, resp_body: ~s([{"label":"true_positive") <> _} = call(conn)
    assert revoked?(api_key)

    conn = signed(body)
    conn = %{conn | adapter: {SlowAdapter, elem(conn.adapter, 1)}}
    assert %{status: 413} = call(conn, max_body: byte_size(body) - 1)
  end

  test "an empty list gets an empty list" do
    assert {200, _, "[]"} = sent_resp(call(signed("[]")))
  end

  test "other paths and methods pass through" do
    for conn <- [conn(:post, "/other", "[]"), conn(:get, "/github")] do
      conn = call(conn)
      refute conn.halted
      assert conn.state == :unset
    end
  end

  test "raises when the body was already parsed" do
    conn = %{signed("[]") | body_params: %{}}
    assert_raise ArgumentError, ~r/before Plug.Parsers/, fn -> call(conn) end
  end

  describe "github_public_key cache" do
    # A fetch function that reports each call and returns the given results in turn.
    defp fetcher(results) do
      pid = self()
      {:ok, agent} = Agent.start_link(fn -> results end)

      fn ->
        send(pid, :fetched)
        Agent.get_and_update(agent, fn [result | rest] -> {result, rest} end)
      end
    end

    defp fetches do
      receive do
        :fetched -> 1 + fetches()
      after
        0 -> 0
      end
    end

    test "refetches after an hour, or after 10 minutes for an unknown id" do
      fetch = fetcher(List.duplicate({:ok, %{"a" => "pem a"}}, 3))

      assert {:ok, "pem a"} = SecretScanningPlug.cached_key("a", fetch, 0)
      assert {:ok, "pem a"} = SecretScanningPlug.cached_key("a", fetch, 3599)
      assert :error = SecretScanningPlug.cached_key("b", fetch, 599)
      assert fetches() == 1

      assert :error = SecretScanningPlug.cached_key("b", fetch, 600)
      assert :error = SecretScanningPlug.cached_key("b", fetch, 1199)
      assert fetches() == 1

      assert {:ok, "pem a"} = SecretScanningPlug.cached_key("a", fetch, 4200)
      assert fetches() == 1
    end

    test "a failed fetch is retried after a minute" do
      fetch = fetcher([:error, {:ok, %{"a" => "pem a"}}])

      assert :error = SecretScanningPlug.cached_key("a", fetch, 0)
      assert :error = SecretScanningPlug.cached_key("a", fetch, 59)
      assert fetches() == 1
      assert {:ok, "pem a"} = SecretScanningPlug.cached_key("a", fetch, 60)
      assert fetches() == 1
    end

    test "concurrent callers fetch once" do
      pid = self()

      fetch = fn ->
        send(pid, :fetched)
        Process.sleep(100)
        {:ok, %{"a" => "pem a"}}
      end

      results =
        1..20
        |> Enum.map(fn _ ->
          Task.async(fn -> SecretScanningPlug.cached_key("a", fetch, 0) end)
        end)
        |> Task.await_many()

      # The cache was empty, so every caller waited for the one fetch.
      assert Enum.uniq(results) == [{:ok, "pem a"}]
      assert fetches() == 1

      # With keys cached, callers don't wait for a refresh.
      slow_refresh = Task.async(fn -> SecretScanningPlug.cached_key("a", fetch, 3600) end)
      Process.sleep(20)
      assert {:ok, "pem a"} = SecretScanningPlug.cached_key("a", fetch, 3600)
      assert {:ok, "pem a"} = Task.await(slow_refresh)
      assert fetches() == 1
    end
  end
end
