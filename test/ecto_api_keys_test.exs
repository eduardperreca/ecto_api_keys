defmodule EctoApiKeysTest do
  use ExUnit.Case, async: true
  import Plug.Test
  import Plug.Conn

  alias Ecto.Adapters.SQL.Sandbox
  alias EctoApiKeys.Migration
  alias EctoApiKeys.TestRepo, as: Repo
  alias Mix.Tasks.EctoApiKeys.Gen.Upgrade

  setup do
    :ok = Sandbox.checkout(Repo)
  end

  test "create and verify round trip" do
    {:ok, full_key, api_key} =
      EctoApiKeys.create(Repo, 42, name: "ci", scopes: ["read"], prefix: "sk_live")

    assert full_key =~ ~r/\Ask_live_[a-z2-7]{13}_[a-z2-7]{59}\z/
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

  test "the checksum rejects mistyped keys without a database query" do
    {:ok, full_key, _} = EctoApiKeys.create(Repo, 1)
    assert EctoApiKeys.well_formed?(full_key)

    last = String.last(full_key)
    typo = String.slice(full_key, 0..-2//1) <> if(last == "a", do: "b", else: "a")
    refute EctoApiKeys.well_formed?(typo)
    # :no_repo has no functions, so this raises if verify touches the repo.
    assert {:error, :invalid} = EctoApiKeys.verify(:no_repo, typo)

    without_checksum = String.slice(full_key, 0..-8//1)
    assert {:error, :invalid} = EctoApiKeys.verify(Repo, without_checksum)
  end

  test "keys created by 0.1, without a checksum, still verify" do
    secret = String.duplicate("a", 52)

    Repo.insert!(%EctoApiKeys.ApiKey{
      owner_id: 1,
      prefix: "sk",
      lookup_id: "bbbbbbbbbbbbb",
      secret_hash: :crypto.hash(:sha256, secret)
    })

    assert {:ok, _} = EctoApiKeys.verify(Repo, "sk_bbbbbbbbbbbbb_" <> secret)
  end

  test "verify emits telemetry" do
    ref = make_ref()
    pid = self()

    :telemetry.attach(
      inspect(ref),
      [:ecto_api_keys, :verify, :stop],
      # Handlers run in the emitting process; ignore events from other async tests.
      fn _event, measurements, meta, _ ->
        if self() == pid, do: send(pid, {ref, measurements, meta})
      end,
      nil
    )

    {:ok, full_key, api_key} = EctoApiKeys.create(Repo, 1)
    {:ok, _} = EctoApiKeys.verify(Repo, full_key)
    assert_receive {^ref, %{duration: _}, %{result: :ok, api_key: %{id: id}}}
    assert id == api_key.id

    {:error, :invalid} = EctoApiKeys.verify(Repo, "nope")
    assert_receive {^ref, _, %{result: :invalid, api_key: nil}}
    :telemetry.detach(inspect(ref))
  end

  test "verify records the client's IP and user agent, throttled like last_used_at" do
    {:ok, full_key, _} = EctoApiKeys.create(Repo, 1)

    {:ok, api_key} = EctoApiKeys.verify(Repo, full_key, ip: "203.0.113.7", user_agent: "curl/8.0")
    assert %{last_used_ip: "203.0.113.7", last_used_user_agent: "curl/8.0"} = api_key

    {:ok, _} = EctoApiKeys.verify(Repo, full_key, ip: "198.51.100.1")
    assert %{last_used_ip: "203.0.113.7"} = Repo.get!(EctoApiKeys.ApiKey, api_key.id)
  end

  test "the plug passes the client's IP and user agent" do
    {:ok, full_key, api_key} = EctoApiKeys.create(Repo, 1)

    conn(:get, "/")
    |> put_req_header("authorization", "Bearer " <> full_key)
    |> put_req_header("user-agent", String.duplicate("x", 300))
    |> EctoApiKeys.Plug.call(EctoApiKeys.Plug.init(repo: Repo))

    stored = Repo.get!(EctoApiKeys.ApiKey, api_key.id)
    assert stored.last_used_ip == "127.0.0.1"
    assert String.length(stored.last_used_user_agent) == 255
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

  test "get finds a key only for its owner" do
    {:ok, _, %{id: id}} = EctoApiKeys.create(Repo, 1)

    assert {:ok, %{id: ^id}} = EctoApiKeys.get(Repo, 1, id)
    assert {:ok, %{id: ^id}} = EctoApiKeys.get(Repo, 1, to_string(id))
    assert {:error, :not_found} = EctoApiKeys.get(Repo, 2, id)

    for bad_id <- [id + 1, "abc", "#{id}abc", "", nil, "-1", "99999999999999999999"] do
      assert {:error, :not_found} = EctoApiKeys.get(Repo, 1, bad_id)
    end
  end

  test "nil scopes is a changeset error" do
    assert {:error, %Ecto.Changeset{}} = EctoApiKeys.create(Repo, 1, scopes: nil)

    assert {:error, %Ecto.Changeset{}} =
             EctoApiKeys.create(Repo, 1, prefix: String.duplicate("a", 65))
  end

  test "migrations are not generated twice" do
    dir = Path.join(System.tmp_dir!(), "ecto_api_keys_twice")
    File.rm_rf!(dir)
    Migration.write(dir, "create_api_keys", Migration.create_change([]))

    assert_raise Mix.Error, fn ->
      Migration.write(dir, "create_api_keys", Migration.create_change([]))
    end
  end

  test "the upgrade migration adds only what existing migrations lack" do
    dir = Path.join(System.tmp_dir!(), "ecto_api_keys_upgrade")
    File.rm_rf!(dir)
    Upgrade.run(["--migrations-path", dir])
    [path] = Path.wildcard(Path.join(dir, "*.exs"))
    assert path =~ "_add_last_used_client_to_api_keys_and_create_api_key_usage.exs"
    assert File.read!(path) =~ "add_if_not_exists :last_used_ip, :string"
    assert File.read!(path) =~ "create_if_not_exists table(:api_key_usage"
    assert [{module, _}] = Code.compile_file(path)
    # The test database has the columns and the table already.
    assert :ok = Ecto.Migrator.up(Repo, 1, module, log: false, migration_lock: false)
    Upgrade.run(["--migrations-path", dir])
    assert [^path] = Path.wildcard(Path.join(dir, "*.exs"))

    # The same names in other tables don't count.
    File.rm_rf!(dir)
    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "1_others.exs"), """
    create table(:api_keys) do
      add :name, :string
    end

    create table(:sessions) do
      add :last_used_ip, :string
    end

    create table(:api_key_usage_daily) do
    end
    """)

    Upgrade.run(["--migrations-path", dir])
    assert [_] = Path.wildcard(Path.join(dir, "*_and_create_api_key_usage.exs"))

    # A 0.3 install already has the client columns.
    File.rm_rf!(dir)
    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "1_create_api_keys.exs"), """
    create table(:api_keys) do
      add :owner_id, :bigint, null: false
      add :last_used_ip, :string
    end
    """)

    Upgrade.run(["--migrations-path", dir])
    assert [_] = Path.wildcard(Path.join(dir, "*_create_api_key_usage.exs"))
    assert [] = Path.wildcard(Path.join(dir, "*_and_*.exs"))

    # Up to date, also for an install migration: nothing is generated.
    Upgrade.run(["--migrations-path", dir])
    assert length(Path.wildcard(Path.join(dir, "*.exs"))) == 2

    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "1_create_api_keys.exs"), Migration.create_change([]))
    Upgrade.run(["--migrations-path", dir])
    assert length(Path.wildcard(Path.join(dir, "*.exs"))) == 1

    # Table options, string names and create_if_not_exists are recognized.
    File.rm_rf!(dir)
    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "1_custom.exs"), """
    create table("api_keys", prefix: "billing") do
      add :last_used_ip, :string
    end

    create_if_not_exists table(:api_key_usage, primary_key: false) do
    end
    """)

    Upgrade.run(["--migrations-path", dir])
    assert length(Path.wildcard(Path.join(dir, "*.exs"))) == 1
  end

  test "the Igniter installer adds the migration and a router pipeline" do
    files = %{
      "lib/test/repo.ex" => """
      defmodule Test.Repo do
        use Ecto.Repo, otp_app: :test, adapter: Ecto.Adapters.Postgres
      end
      """,
      "lib/test_web/router.ex" => """
      defmodule TestWeb.Router do
        use Phoenix.Router

        pipeline :api do
          plug :accepts, ["json"]
        end
      end
      """
    }

    igniter =
      [files: files]
      |> Igniter.Test.test_project()
      |> Igniter.compose_task("ecto_api_keys.install", ["--owner-table", "users"])

    paths = igniter.rewrite |> Rewrite.sources() |> Enum.map(& &1.path)
    migration = Enum.find(paths, &String.ends_with?(&1, "_create_api_keys.exs"))
    assert migration =~ "priv/repo/migrations/"

    assert Igniter.Test.diff(igniter, only: migration) =~
             "references(:users, type: :bigint, on_delete: :delete_all)"

    assert Igniter.Test.diff(igniter, only: "lib/test_web/router.ex") =~
             "EctoApiKeys.Plug, repo: Test.Repo"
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
      refute call(bearer(full_key), scopes: [:read]).halted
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

    test "prefix option rejects keys with other prefixes" do
      {:ok, live_key, _} = EctoApiKeys.create(Repo, 1, prefix: "sk_live")
      {:ok, test_key, _} = EctoApiKeys.create(Repo, 1, prefix: "sk_test")

      refute call(bearer(live_key), prefix: "sk_live").halted
      refute call(bearer(test_key), prefix: ["sk_live", "sk_test"]).halted

      conn = call(bearer(test_key), prefix: "sk_live")
      assert {401, _, ~s({"error":"api_key_prefix_not_allowed"})} = sent_resp(conn)
    end
  end
end
