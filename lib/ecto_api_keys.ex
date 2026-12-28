defmodule EctoApiKeys do
  @moduledoc """
  Issue, verify, rotate and revoke API keys stored in an Ecto repo.

  A key looks like `myapp_live_<lookup_id>_<secret><checksum>`. The lookup id
  is stored in plain text and used to find the row. Only a SHA-256 hash of the
  secret is stored, so the full key can be shown once, at creation, and never
  again. The checksum is a CRC32 of the rest of the key, so a mistyped or
  truncated key is rejected without a database query.

      {:ok, full_key, api_key} =
        EctoApiKeys.create(MyApp.Repo, account.id, name: "CI", scopes: ["invoices:read"])

      {:ok, api_key} = EctoApiKeys.verify(MyApp.Repo, full_key)

  New here? Start with [Getting started](getting_started.md).

  ## Public API

    * `create/3` - issue a key
    * `verify/3` - check a key and get its row
    * `has_scope?/2` - check what a key may do
    * `rotate/3` - replace a key, with a period in which both work
    * `revoke/2` - stop a key
    * `list/2` and `get/3` - the keys of an owner, or one of them by id
    * `usage/3` - how much a key is used
    * `well_formed?/1` - check the shape and checksum, without a database
    * `EctoApiKeys.Plug` - authenticate requests
    * `EctoApiKeys.SecretScanningPlug` - revoke keys that GitHub finds in public
    * `EctoApiKeys.Usage` - count requests per key and day

  ## Telemetry

  `verify/2` runs inside `:telemetry.span/3`, emitting
  `[:ecto_api_keys, :verify, :start | :stop | :exception]`. The `:stop`
  metadata has `:result` (`:ok`, `:invalid`, `:expired` or `:revoked`) and
  `:api_key` (the row, or `nil` when the key was not found or the secret was
  wrong).

  ## Configuration

  Functions that use the database take the repo as their first argument. The rest is
  optional:

      config :ecto_api_keys,
        prefix: "myapp_live",   # default "sk"
        owner_type: :binary_id, # default :id, must match the owner_id column
        track_client: true,     # default false, store the last IP and user agent
        track_usage: true       # default false, count requests per key and day

  All but `:prefix` are read at compile time.
  """
  import Ecto.Query
  alias EctoApiKeys.ApiKey

  # Successful verifications write last_used_at at most once per this many seconds.
  @touch_interval 60
  @track_client Application.compile_env(:ecto_api_keys, :track_client, false)
  @track_usage Application.compile_env(:ecto_api_keys, :track_usage, false)
  @max_key_length 255

  @doc group: :manage
  @doc """
  Creates a key for `owner_id` and returns the full key together with the stored row.

  The full key is not stored anywhere. Show it to the user once.

  Options:

    * `:name` - a label such as `"CI deploy key"`
    * `:scopes` - list of strings, defaults to `[]`
    * `:expires_at` - a `DateTime` after which the key stops working
    * `:prefix` - overrides the configured prefix (default `"sk"`). Up to 64
      lowercase letters, digits and underscores, for example `"myapp_test"`.
  """
  @spec create(Ecto.Repo.t(), term(), keyword()) ::
          {:ok, String.t(), ApiKey.t()} | {:error, Ecto.Changeset.t()}
  def create(repo, owner_id, opts \\ []) do
    prefix = Keyword.get(opts, :prefix, Application.get_env(:ecto_api_keys, :prefix, "sk"))
    lookup_id = random(8)
    body = "#{prefix}_#{lookup_id}_#{random(32)}"
    full_key = body <> checksum(body)
    secret = binary_part(full_key, byte_size(full_key) - 59, 59)

    attrs = opts |> Map.new() |> Map.merge(%{owner_id: owner_id, prefix: prefix})

    %ApiKey{lookup_id: lookup_id, secret_hash: hash(secret)}
    |> Ecto.Changeset.cast(attrs, [:owner_id, :name, :prefix, :scopes, :expires_at])
    |> Ecto.Changeset.validate_required([:owner_id, :prefix, :scopes])
    |> Ecto.Changeset.validate_format(:prefix, ~r/\A[a-z][a-z0-9_]*[a-z0-9]\z/)
    # Longer prefixes would push the key past the length verify/2 accepts.
    |> Ecto.Changeset.validate_length(:prefix, max: 64)
    |> Ecto.Changeset.unique_constraint(:lookup_id)
    |> repo.insert()
    |> case do
      {:ok, api_key} -> {:ok, full_key, api_key}
      {:error, changeset} -> {:error, changeset}
    end
  end

  @doc group: :check
  @doc """
  Checks a full key and returns its row.

  `:revoked` and `:expired` are only returned when the secret is correct, so
  someone who only knows a lookup id learns nothing about the key's state.

  On success `last_used_at` is updated, at most once a minute per key.

  Options, used only with `config :ecto_api_keys, track_client: true`:

    * `:ip` - stored in `last_used_ip`
    * `:user_agent` - stored in `last_used_user_agent`, cut to 255 characters

  They are written together with `last_used_at`, so also at most once a minute.

  With `config :ecto_api_keys, track_usage: true` every successful call is
  also counted for `usage/3`.
  """
  @spec verify(Ecto.Repo.t(), String.t(), keyword()) ::
          {:ok, ApiKey.t()} | {:error, :invalid | :expired | :revoked}
  def verify(repo, full_key, opts \\ []) do
    :telemetry.span([:ecto_api_keys, :verify], %{}, fn ->
      {result, api_key} = check(repo, full_key, opts)
      {result, %{result: result_tag(result), api_key: api_key}}
    end)
  end

  defp check(repo, full_key, opts) do
    case find(repo, full_key) do
      {:ok, api_key} ->
        now = DateTime.utc_now()

        cond do
          api_key.revoked_at -> {{:error, :revoked}, api_key}
          expired?(api_key, now) -> {{:error, :expired}, api_key}
          true -> api_key |> touch(repo, now, opts) |> count_use(repo) |> then(&{{:ok, &1}, &1})
        end

      :error ->
        {{:error, :invalid}, nil}
    end
  end

  # The row of a key with the right prefix and secret, whatever its state.
  @doc false
  @spec find(Ecto.Repo.t(), term()) :: {:ok, ApiKey.t()} | :error
  def find(repo, full_key) do
    with {:ok, prefix, lookup_id, secret} <- parse(full_key),
         %ApiKey{prefix: ^prefix} = api_key <- repo.get_by(ApiKey, lookup_id: lookup_id),
         true <- Plug.Crypto.secure_compare(hash(secret), api_key.secret_hash) do
      {:ok, api_key}
    else
      _ -> :error
    end
  end

  @doc group: :check
  @doc """
  Returns true if `full_key` has the shape of a key and a correct checksum.

  Needs no database, so it can be used by scripts that look for leaked keys.
  Keys created by 0.1.0 have no checksum and only their shape is checked.
  """
  @spec well_formed?(term()) :: boolean()
  def well_formed?(full_key), do: match?({:ok, _, _, _}, parse(full_key))

  @doc group: :manage
  @doc """
  Revokes a key. Revoking an already revoked key keeps the original `revoked_at`.

  Works from the row in the database, so a stale struct is fine. Returns
  `{:error, :not_found}` if the row was deleted.
  """
  @spec revoke(Ecto.Repo.t(), ApiKey.t()) :: {:ok, ApiKey.t()} | {:error, :not_found}
  def revoke(repo, %ApiKey{id: id}) do
    now = DateTime.utc_now()
    query = from k in ApiKey, where: k.id == ^id and is_nil(k.revoked_at), select: k

    case repo.update_all(query, set: [revoked_at: now, updated_at: now]) do
      {1, [api_key]} -> {:ok, api_key}
      {0, _} -> if api_key = repo.get(ApiKey, id), do: {:ok, api_key}, else: {:error, :not_found}
    end
  end

  @doc group: :manage
  @doc """
  Issues a new key with the same owner, name, scopes and prefix, and makes the
  old key expire after a grace period, so clients can switch without downtime.

  Options:

    * `:grace` - seconds the old key keeps working, defaults to `0`. An
      earlier existing `expires_at` on the old key is kept.
    * `:expires_at` - expiry of the new key, defaults to none

  Both writes happen in one transaction, with the old row locked and read
  again from the database, so a stale struct can't revive a revoked key or
  push back an expiry set by an earlier rotation.
  """
  @spec rotate(Ecto.Repo.t(), ApiKey.t(), keyword()) ::
          {:ok, String.t(), ApiKey.t()}
          | {:error, :revoked | :not_found | Ecto.Changeset.t()}
  def rotate(repo, %ApiKey{id: id}, opts \\ []) do
    grace_end = DateTime.add(DateTime.utc_now(), Keyword.get(opts, :grace, 0))

    repo.transact(fn ->
      case repo.one(from k in ApiKey, where: k.id == ^id, lock: "FOR UPDATE") do
        nil -> {:error, :not_found}
        %ApiKey{revoked_at: %DateTime{}} -> {:error, :revoked}
        old -> replace(repo, old, grace_end, opts[:expires_at])
      end
    end)
    |> case do
      {:ok, {full_key, new_key}} -> {:ok, full_key, new_key}
      {:error, reason} -> {:error, reason}
    end
  end

  defp replace(repo, old, grace_end, new_expires_at) do
    old_expiry =
      if old.expires_at && DateTime.compare(old.expires_at, grace_end) == :lt,
        do: old.expires_at,
        else: grace_end

    new_opts = [
      name: old.name,
      scopes: old.scopes,
      prefix: old.prefix,
      expires_at: new_expires_at
    ]

    with {:ok, _old} <- old |> Ecto.Changeset.change(expires_at: old_expiry) |> repo.update(),
         {:ok, full_key, new_key} <- create(repo, old.owner_id, new_opts) do
      {:ok, {full_key, new_key}}
    end
  end

  @doc group: :manage
  @doc "Lists all keys of an owner, newest first, including revoked and expired ones."
  @spec list(Ecto.Repo.t(), term()) :: [ApiKey.t()]
  def list(repo, owner_id) do
    repo.all(
      from k in ApiKey,
        where: k.owner_id == ^owner_id,
        order_by: [desc: k.inserted_at, desc: k.id]
    )
  end

  @doc group: :manage
  @doc """
  Returns the key with this `id` if it belongs to `owner_id`.

  Use it when the id comes from a request, for example to revoke a key from a
  settings page. Ids are easy to guess, so loading a key by id alone would let
  a user rotate or revoke the keys of someone else.

      with {:ok, api_key} <- EctoApiKeys.get(MyApp.Repo, account.id, params["id"]) do
        EctoApiKeys.revoke(MyApp.Repo, api_key)
      end

  The key of another owner, an id that doesn't exist and an id that isn't a
  number all return `{:error, :not_found}`. Revoked and expired keys are found.
  """
  @spec get(Ecto.Repo.t(), term(), term()) :: {:ok, ApiKey.t()} | {:error, :not_found}
  def get(repo, owner_id, id) do
    # Postgrex raises on integers that don't fit the bigint column.
    with {:ok, id} when id in 1..0x7FFFFFFFFFFFFFFF <- Ecto.Type.cast(:id, id),
         %ApiKey{} = api_key <- repo.get_by(ApiKey, id: id, owner_id: owner_id) do
      {:ok, api_key}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc group: :manage
  @doc """
  Returns how many times `api_key` passed `verify/3` on each of the last `days`
  days (UTC), today included, oldest first:

      EctoApiKeys.usage(repo, api_key, 3)
      #=> [{~D[2026-12-25], 0}, {~D[2026-12-26], 1520}, {~D[2026-12-27], 312}]

  Needs `config :ecto_api_keys, track_usage: true` and `EctoApiKeys.Usage` in
  your supervision tree. Counts are written once a minute, so the last minute
  is missing.
  """
  @spec usage(Ecto.Repo.t(), ApiKey.t(), pos_integer()) :: [{Date.t(), non_neg_integer()}]
  def usage(repo, %ApiKey{id: id}, days) when is_integer(days) and days > 0 do
    today = Date.utc_today()
    first = Date.add(today, 1 - days)

    counts =
      repo.all(
        from u in "api_key_usage",
          where: u.api_key_id == ^id and u.day >= type(^first, :date),
          select: {u.day, u.count}
      )
      |> Map.new()

    Enum.map(Date.range(first, today), &{&1, Map.get(counts, &1, 0)})
  end

  @doc group: :check
  @doc "Returns true if the key has `scope`."
  @spec has_scope?(ApiKey.t(), String.t()) :: boolean()
  def has_scope?(%ApiKey{scopes: scopes}, scope), do: scope in scopes

  # Lookup id and secret have fixed lengths and no "_", so the prefix may contain "_".
  # Checking the shape first also keeps bytes Postgres can't store in text
  # (invalid UTF-8, NUL) away from the query. The 7 character checksum is
  # missing from keys created by 0.1.0.
  @key_format ~r/\A([a-z][a-z0-9_]*[a-z0-9])_([a-z2-7]{13})_([a-z2-7]{52})([a-z2-7]{7})?\z/

  defp parse(full_key) when is_binary(full_key) and byte_size(full_key) <= @max_key_length do
    case Regex.run(@key_format, full_key, capture: :all_but_first) do
      [prefix, lookup_id, secret] ->
        {:ok, prefix, lookup_id, secret}

      [prefix, lookup_id, secret, sum] ->
        body = binary_part(full_key, 0, byte_size(full_key) - 7)
        if checksum(body) == sum, do: {:ok, prefix, lookup_id, secret <> sum}, else: :error

      nil ->
        :error
    end
  end

  defp parse(_full_key), do: :error

  defp checksum(body),
    do: Base.encode32(<<:erlang.crc32(body)::32>>, case: :lower, padding: false)

  defp result_tag({:ok, _api_key}), do: :ok
  defp result_tag({:error, reason}), do: reason

  defp expired?(%ApiKey{expires_at: nil}, _now), do: false
  defp expired?(%ApiKey{expires_at: at}, now), do: DateTime.compare(at, now) != :gt

  defp touch(api_key, repo, now, opts) do
    if api_key.last_used_at && DateTime.diff(now, api_key.last_used_at) < @touch_interval do
      api_key
    else
      changes = [last_used_at: now] ++ client_changes(opts)
      repo.update_all(from(k in ApiKey, where: k.id == ^api_key.id), set: changes)
      struct!(api_key, changes)
    end
  end

  if @track_client do
    defp client_changes(opts) do
      [
        last_used_ip: opts[:ip],
        last_used_user_agent: opts[:user_agent] && String.slice(opts[:user_agent], 0, 255)
      ]
    end
  else
    defp client_changes(_opts), do: []
  end

  if @track_usage do
    defp count_use(api_key, repo) do
      EctoApiKeys.Usage.bump(repo, api_key.id)
      api_key
    end
  else
    defp count_use(api_key, _repo), do: api_key
  end

  defp random(bytes),
    do: bytes |> :crypto.strong_rand_bytes() |> Base.encode32(case: :lower, padding: false)

  defp hash(secret), do: :crypto.hash(:sha256, secret)
end
