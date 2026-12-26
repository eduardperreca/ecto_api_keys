defmodule EctoApiKeysTest do
  use ExUnit.Case, async: true
  import Plug.Test
  import Plug.Conn

  alias EctoApiKeys.TestRepo, as: Repo

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
  end

  test "create and verify round trip" do
    {:ok, full_key, api_key} =
      EctoApiKeys.create(Repo, 42, name: "ci", scopes: ["read"], prefix: "sk_live")

    assert full_key =~ ~r/\Ask_live_[a-z2-7]{13}_[a-z2-7]{52}\z/
    refute api_key.secret_hash =~ String.split(full_key, "_") |> List.last()

    assert {:ok, verified} = EctoApiKeys.verify(Repo, full_key)
    assert verified.id == api_key.id
    assert verified.last_used_at
    assert EctoApiKeys.has_scope?(verified, "read")
    refute EctoApiKeys.has_scope?(verified, "write")
    assert [%{id: id}] = EctoApiKeys.list(Repo, 42)
    assert id == api_key.id
  end

  test "wrong secret, wrong prefix and garbage are invalid" do
    {:ok, full_key, _} = EctoApiKeys.create(Repo, 1)
    [prefix, lookup_id, secret] = String.split(full_key, "_")
    other_secret = String.duplicate("a", byte_size(secret))

    assert {:error, :invalid} = EctoApiKeys.verify(Repo, "#{prefix}_#{lookup_id}_#{other_secret}")
    assert {:error, :invalid} = EctoApiKeys.verify(Repo, "pk_#{lookup_id}_#{secret}")
    assert {:error, :invalid} = EctoApiKeys.verify(Repo, "nope")
    assert {:error, :invalid} = EctoApiKeys.verify(Repo, nil)
  end

  test "bytes Postgres rejects in text are invalid, not a crash" do
    assert {:error, :invalid} = EctoApiKeys.verify(Repo, "sk_\xff_abc")
    assert {:error, :invalid} = EctoApiKeys.verify(Repo, "sk_a\0b_abc")
  end

  test "expired key" do
    past = DateTime.add(DateTime.utc_now(), -1)
    {:ok, full_key, _} = EctoApiKeys.create(Repo, 1, expires_at: past)
    assert {:error, :expired} = EctoApiKeys.verify(Repo, full_key)
  end

  test "revoked key" do
    {:ok, full_key, api_key} = EctoApiKeys.create(Repo, 1)
    {:ok, revoked} = EctoApiKeys.revoke(Repo, api_key)
    assert {:error, :revoked} = EctoApiKeys.verify(Repo, full_key)
    assert {:error, :revoked} = EctoApiKeys.rotate(Repo, revoked)
  end

  test "rotation keeps the old key working during the grace period" do
    {:ok, old_key, api_key} = EctoApiKeys.create(Repo, 7, name: "deploy", scopes: ["read"])

    {:ok, new_key, new_api_key} = EctoApiKeys.rotate(Repo, api_key, grace: 3600)
    assert new_key != old_key
    assert %{name: "deploy", scopes: ["read"], owner_id: 7} = new_api_key
    assert {:ok, _} = EctoApiKeys.verify(Repo, old_key)
    assert {:ok, _} = EctoApiKeys.verify(Repo, new_key)

    {:ok, newest_key, _} = EctoApiKeys.rotate(Repo, new_api_key, grace: 0)
    assert {:error, :expired} = EctoApiKeys.verify(Repo, new_key)
    assert {:ok, _} = EctoApiKeys.verify(Repo, newest_key)
  end

  test "rotating a stale struct of a revoked key fails" do
    {:ok, _, api_key} = EctoApiKeys.create(Repo, 1)
    {:ok, _} = EctoApiKeys.revoke(Repo, api_key)
    assert {:error, :revoked} = EctoApiKeys.rotate(Repo, api_key)
  end

  test "rotating a stale struct does not extend the old key" do
    {:ok, old_key, api_key} = EctoApiKeys.create(Repo, 1)
    {:ok, _, _} = EctoApiKeys.rotate(Repo, api_key, grace: 0)
    _ = EctoApiKeys.rotate(Repo, api_key, grace: 3600)
    assert {:error, :expired} = EctoApiKeys.verify(Repo, old_key)
  end

  test "revoking a stale struct keeps the first revoked_at" do
    {:ok, _, api_key} = EctoApiKeys.create(Repo, 1)
    {:ok, first} = EctoApiKeys.revoke(Repo, api_key)
    {:ok, second} = EctoApiKeys.revoke(Repo, api_key)
    assert first.revoked_at == second.revoked_at
  end

  test "nil scopes is a changeset error" do
    assert {:error, %Ecto.Changeset{}} = EctoApiKeys.create(Repo, 1, scopes: nil)
  end

  test "install task refuses to generate a second migration" do
    dir = Path.join(System.tmp_dir!(), "ecto_api_keys_twice")
    File.rm_rf!(dir)
    Mix.Tasks.EctoApiKeys.Install.run(["--migrations-path", dir])

    assert_raise Mix.Error, fn ->
      Mix.Tasks.EctoApiKeys.Install.run(["--migrations-path", dir])
    end
  end

  describe "plug" do
    defp call(conn, opts),
      do: EctoApiKeys.Plug.call(conn, EctoApiKeys.Plug.init([repo: Repo] ++ opts))

    defp bearer(key), do: conn(:get, "/") |> put_req_header("authorization", "Bearer " <> key)

    test "401 without a key or with a bad key" do
      conn = call(conn(:get, "/"), [])
      assert {401, _, ~s({"error":"missing_api_key"})} = sent_resp(conn)
      assert conn.halted

      conn = call(bearer("sk_abc_def"), [])
      assert {401, _, ~s({"error":"invalid_api_key"})} = sent_resp(conn)
      assert get_resp_header(conn, "www-authenticate") == ["Bearer"]
    end

    test "403 when a scope is missing" do
      {:ok, full_key, _} = EctoApiKeys.create(Repo, 1, scopes: ["read"])
      conn = call(bearer(full_key), scopes: ["read", "write"])
      assert {403, _, ~s({"error":"insufficient_scope"})} = sent_resp(conn)
      assert conn.halted
    end

    test "passes and assigns the key" do
      {:ok, full_key, api_key} = EctoApiKeys.create(Repo, 1, scopes: ["read"])
      conn = call(bearer(full_key), scopes: ["read"])
      refute conn.halted
      assert conn.assigns.api_key.id == api_key.id

      conn = conn(:get, "/") |> put_req_header("x-api-key", full_key) |> call(header: "x-api-key")
      assert conn.assigns.api_key.id == api_key.id
    end

    test "custom header name is case-insensitive" do
      {:ok, full_key, _} = EctoApiKeys.create(Repo, 1)
      opts = EctoApiKeys.Plug.init(repo: Repo, header: "X-Api-Key")

      conn =
        conn(:get, "/") |> put_req_header("x-api-key", full_key) |> EctoApiKeys.Plug.call(opts)

      refute conn.halted
    end

    test "lowercase bearer works and two Authorization headers are rejected" do
      {:ok, full_key, _} = EctoApiKeys.create(Repo, 1)
      opts = EctoApiKeys.Plug.init(repo: Repo)

      conn = conn(:get, "/") |> put_req_header("authorization", "bearer " <> full_key)
      refute EctoApiKeys.Plug.call(conn, opts).halted

      conn = %{
        conn
        | req_headers: [{"authorization", "Bearer " <> full_key}, {"authorization", "Bearer x"}]
      }

      assert {401, _, ~s({"error":"invalid_api_key"})} =
               sent_resp(EctoApiKeys.Plug.call(conn, opts))
    end
  end
end
