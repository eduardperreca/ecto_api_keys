defmodule EctoApiKeys.Usage do
  @moduledoc """
  Counts successful verifications per key and day, and writes the counts to
  the `api_key_usage` table once a minute.

  Only used with `config :ecto_api_keys, track_usage: true`. Add it to your
  supervision tree after your repo, so the last counts are written on shutdown
  while the repo is still running:

      children = [
        MyApp.Repo,
        EctoApiKeys.Usage,
        MyAppWeb.Endpoint
      ]

  Counts are kept in an ETS table, so a request adds no database write. Each
  node writes its own counts, adding them to what is stored. Read them with
  `EctoApiKeys.usage/3`.

  Options:

    * `:interval` - milliseconds between writes, default 60_000

  In tests that use the Ecto sandbox this process can't reach the database,
  so start it with a long `:interval` there (`interval: :timer.hours(1)`) and
  call `flush/0` from the test to write the counts. `flush/0` writes every
  counter on the node, so tests that check usage must be `async: false`.
  """
  use GenServer
  import Ecto.Query
  alias EctoApiKeys.ApiKey
  require Logger

  @table __MODULE__

  @doc false
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # Counting must never fail a request: without the table (not started yet, or
  # restarting) the count is skipped, with one warning per node.
  @doc false
  def bump(repo, api_key_id) do
    key = {repo, api_key_id, Date.utc_today()}
    :ets.update_counter(@table, key, 1, {key, 0})
  rescue
    ArgumentError ->
      unless :persistent_term.get({__MODULE__, :warned}, false) do
        :persistent_term.put({__MODULE__, :warned}, true)

        Logger.warning(
          "track_usage is on but EctoApiKeys.Usage is not running, so requests are not " <>
            "counted. Add it to your supervision tree after your repo."
        )
      end

      :ok
  end

  @doc """
  Writes the counts collected so far. Runs in the calling process.

  Counts of keys deleted in the meantime are dropped. Counts that fail to
  write are logged and dropped.
  """
  @spec flush() :: :ok
  def flush do
    @table
    |> :ets.select([{{:"$1", :_}, [], [:"$1"]}])
    # take/2 removes and returns a counter in one step, so a request counted
    # meanwhile lands in a new counter and is written next time.
    |> Enum.flat_map(&:ets.take(@table, &1))
    |> Enum.group_by(fn {{repo, _id, _day}, _count} -> repo end)
    |> Enum.each(fn {repo, counters} -> write(repo, counters) end)
  end

  # ponytail: a failed write is retried once if Postgres asks for it, then its
  # counts are dropped.
  defp write(repo, counters, retries \\ 1) do
    ids = for {{_repo, id, _day}, _count} <- counters, do: id
    days = for {{_repo, _id, day}, _count} <- counters, do: day
    counts = for {_key, count} <- counters, do: count

    # Joining api_keys skips counts of keys deleted since they were counted,
    # which would otherwise fail the whole insert on the foreign key. The lock
    # also skips a key whose delete commits while this statement runs, and
    # makes a later delete wait for the insert.
    rows =
      from k in ApiKey,
        join:
          u in fragment(
            "SELECT * FROM unnest(?::bigint[], ?::date[], ?::bigint[]) AS u(id, day, count)",
            ^ids,
            ^days,
            ^counts
          ),
        on: u.id == k.id,
        # Nodes flushing the same keys lock the usage rows in the same order,
        # so they wait for each other instead of deadlocking.
        order_by: [k.id, u.day],
        select: %{api_key_id: k.id, day: u.day, count: u.count},
        lock: fragment("FOR KEY SHARE OF ?", k)

    repo.insert_all("api_key_usage", rows,
      on_conflict: from(u in "api_key_usage", update: [inc: [count: fragment("EXCLUDED.count")]]),
      conflict_target: [:api_key_id, :day]
    )
  rescue
    error ->
      if retries > 0 and retry?(error) do
        write(repo, counters, retries - 1)
      else
        Logger.error(
          "EctoApiKeys.Usage dropped #{length(counters)} counts: " <> Exception.message(error)
        )
      end
  end

  defp retry?(%Postgrex.Error{postgres: %{code: code}}),
    do: code in [:deadlock_detected, :serialization_failure]

  defp retry?(_error), do: false

  @impl true
  def init(opts) do
    # So terminate/2 runs, and writes the last counts, on shutdown.
    Process.flag(:trap_exit, true)
    :ets.new(@table, [:named_table, :public, write_concurrency: true])
    {:ok, _} = :timer.send_interval(Keyword.get(opts, :interval, 60_000), :flush)
    {:ok, nil}
  end

  @impl true
  def handle_info(:flush, state) do
    flush()
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, _state), do: flush()
end
