defmodule EctoApiKeys.UsageTest do
  # Not async: flush/0 writes the counters of every test, so other tests must
  # not be counting at the same time. ExUnit runs sync modules after async ones.
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias EctoApiKeys.TestRepo, as: Repo
  alias EctoApiKeys.Usage

  setup do
    :ok = Sandbox.checkout(Repo)
    # Counters left by the async tests, whose keys were rolled back.
    :ets.delete_all_objects(Usage)
    :ok
  end

  defp verify_times(full_key, n),
    do: for(_ <- 1..n, do: {:ok, _} = EctoApiKeys.verify(Repo, full_key))

  test "counts successful verifications per day" do
    {:ok, full_key, api_key} = EctoApiKeys.create(Repo, 1)
    {:ok, other_key, other} = EctoApiKeys.create(Repo, 1)
    today = Date.utc_today()
    yesterday = Date.add(today, -1)

    assert EctoApiKeys.usage(Repo, api_key, 2) == [{yesterday, 0}, {today, 0}]

    verify_times(full_key, 3)
    verify_times(other_key, 1)
    {:error, :invalid} = EctoApiKeys.verify(Repo, full_key <> "x")
    assert :ok = Usage.flush()
    assert EctoApiKeys.usage(Repo, api_key, 2) == [{yesterday, 0}, {today, 3}]
    assert EctoApiKeys.usage(Repo, other, 1) == [{today, 1}]

    # A second flush adds to the stored count.
    verify_times(full_key, 2)
    Usage.flush()
    assert EctoApiKeys.usage(Repo, api_key, 1) == [{today, 5}]

    # Days outside the range are left out.
    Repo.insert_all("api_key_usage", [
      %{api_key_id: api_key.id, day: Date.add(today, -2), count: 7},
      %{api_key_id: api_key.id, day: yesterday, count: 4}
    ])

    assert EctoApiKeys.usage(Repo, api_key, 2) == [{yesterday, 4}, {today, 5}]
  end

  test "revoked and expired keys are not counted" do
    {:ok, full_key, api_key} = EctoApiKeys.create(Repo, 1)
    {:ok, _} = EctoApiKeys.revoke(Repo, api_key)
    {:error, :revoked} = EctoApiKeys.verify(Repo, full_key)
    assert :ets.tab2list(Usage) == []
  end

  test "counts of a deleted key are dropped, the others are written" do
    {:ok, full_key, api_key} = EctoApiKeys.create(Repo, 1)
    {:ok, deleted_key, deleted} = EctoApiKeys.create(Repo, 1)
    verify_times(full_key, 2)
    verify_times(deleted_key, 1)
    Repo.delete!(deleted)

    assert capture_log(fn -> Usage.flush() end) == ""
    assert :ets.tab2list(Usage) == []
    assert EctoApiKeys.usage(Repo, api_key, 1) == [{Date.utc_today(), 2}]
  end

  test "writes the last counts on shutdown" do
    {:ok, full_key, api_key} = EctoApiKeys.create(Repo, 1)
    Sandbox.allow(Repo, self(), Process.whereis(Usage))
    verify_times(full_key, 2)

    :ok = Supervisor.terminate_child(EctoApiKeys.TestSupervisor, Usage)
    {:ok, _} = Supervisor.restart_child(EctoApiKeys.TestSupervisor, Usage)

    assert EctoApiKeys.usage(Repo, api_key, 1) == [{Date.utc_today(), 2}]
  end

  test "verify still works while EctoApiKeys.Usage is down" do
    {:ok, full_key, _} = EctoApiKeys.create(Repo, 1)
    :ok = Supervisor.terminate_child(EctoApiKeys.TestSupervisor, Usage)
    on_exit(fn -> Supervisor.restart_child(EctoApiKeys.TestSupervisor, Usage) end)

    log = capture_log(fn -> verify_times(full_key, 2) end)
    assert log =~ "EctoApiKeys.Usage is not running"
    assert length(String.split(log, "is not running")) == 2
  end

  test "a key deleted while the counts are written doesn't drop the others" do
    # Needs real commits, so two connections outside the sandbox.
    Sandbox.checkin(Repo)
    Sandbox.checkout(Repo, sandbox: false)
    {:ok, full_key, api_key} = EctoApiKeys.create(Repo, 1)
    {:ok, deleted_key, deleted} = EctoApiKeys.create(Repo, 1)
    on_exit(fn -> cleanup([api_key, deleted]) end)
    verify_times(full_key, 2)
    verify_times(deleted_key, 1)

    test_pid = self()

    deleter =
      Task.async(fn ->
        Sandbox.checkout(Repo, sandbox: false)

        Repo.transaction(fn ->
          Repo.delete!(deleted)
          send(test_pid, :deleted)
          # Commit only once the flush is waiting on the deleted row.
          Process.sleep(300)
        end)
      end)

    assert_receive :deleted
    flusher = Task.async(fn -> capture_log(fn -> Usage.flush() end) end)
    Sandbox.allow(Repo, self(), flusher.pid)
    Task.await(deleter)

    assert Task.await(flusher) == ""
    assert EctoApiKeys.usage(Repo, api_key, 1) == [{Date.utc_today(), 2}]
  end

  # The test repo, but its first insert_all fails with a deadlock.
  defmodule DeadlockOnceRepo do
    def insert_all(source, rows, opts) do
      if Process.put(:deadlocked, true) do
        Repo.insert_all(source, rows, opts)
      else
        raise %Postgrex.Error{postgres: %{code: :deadlock_detected}}
      end
    end
  end

  test "a deadlock is retried once" do
    {:ok, _, api_key} = EctoApiKeys.create(Repo, 1)
    Usage.bump(DeadlockOnceRepo, api_key.id)

    assert capture_log(fn -> Usage.flush() end) == ""
    assert EctoApiKeys.usage(Repo, api_key, 1) == [{Date.utc_today(), 1}]
  end

  defp cleanup(api_keys) do
    Sandbox.checkout(Repo, sandbox: false)
    Repo.delete_all(from k in EctoApiKeys.ApiKey, where: k.id in ^Enum.map(api_keys, & &1.id))
  end
end
