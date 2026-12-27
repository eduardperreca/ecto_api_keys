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

  In tests that use the Ecto sandbox this process can't reach the database:
  call `flush/0` from the test to write the counts.
  """
  use GenServer
  import Ecto.Query
  require Logger

  @table __MODULE__
  # Postgres takes at most 65535 parameters per query, 3 per row.
  @chunk 10_000

  @doc false
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc false
  def bump(repo, api_key_id) do
    key = {repo, api_key_id, Date.utc_today()}
    :ets.update_counter(@table, key, 1, {key, 0})
  rescue
    ArgumentError ->
      reraise "track_usage is on but EctoApiKeys.Usage is not running. " <>
                "Add it to your supervision tree after your repo.",
              __STACKTRACE__
  end

  @doc """
  Writes the counts collected so far. Runs in the calling process.

  Counts that fail to write, for example because their key was deleted in the
  meantime, are logged and dropped.
  """
  @spec flush() :: :ok
  def flush do
    @table
    |> :ets.select([{{:"$1", :_}, [], [:"$1"]}])
    # take/2 removes and returns a counter in one step, so a request counted
    # meanwhile lands in a new counter and is written next time.
    |> Enum.flat_map(&:ets.take(@table, &1))
    |> Enum.group_by(
      fn {{repo, _id, _day}, _count} -> repo end,
      fn {{_repo, id, day}, count} -> %{api_key_id: id, day: day, count: count} end
    )
    |> Enum.each(fn {repo, rows} ->
      rows |> Enum.chunk_every(@chunk) |> Enum.each(&write(repo, &1))
    end)
  end

  # ponytail: a failed write drops its counts instead of retrying.
  defp write(repo, rows) do
    repo.insert_all("api_key_usage", rows,
      on_conflict: from(u in "api_key_usage", update: [inc: [count: fragment("EXCLUDED.count")]]),
      conflict_target: [:api_key_id, :day]
    )
  rescue
    error ->
      Logger.error(
        "EctoApiKeys.Usage dropped #{length(rows)} counts: " <> Exception.message(error)
      )
  end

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
