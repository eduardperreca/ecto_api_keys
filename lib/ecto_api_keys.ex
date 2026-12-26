defmodule EctoApiKeys do
  @moduledoc """
  Issue, verify, rotate and revoke API keys stored in an Ecto repo.

  A key looks like `myapp_live_<lookup_id>_<secret>`. The lookup id is stored in
  plain text and used to find the row. Only a SHA-256 hash of the secret is
  stored, so the full key can be shown once, at creation, and never again.

  All functions take the repo as their first argument, so the library has no
  configuration of its own beyond the optional `:prefix` and `:owner_type`:

      config :ecto_api_keys, prefix: "myapp_live", owner_type: :id
  """
  import Ecto.Query
  alias EctoApiKeys.ApiKey

  # Successful verifications write last_used_at at most once per this many seconds.
  @touch_interval 60
  @max_key_length 255

  @doc """
  Creates a key for `owner_id` and returns the full key together with the stored row.

  The full key is not stored anywhere. Show it to the user once.

  Options:

    * `:name` - a label such as `"CI deploy key"`
    * `:scopes` - list of strings, defaults to `[]`
    * `:expires_at` - a `DateTime` after which the key stops working
    * `:prefix` - overrides the configured prefix (default `"sk"`). Lowercase
      letters, digits and underscores, for example `"myapp_test"`.
  """
  @spec create(Ecto.Repo.t(), term(), keyword()) ::
          {:ok, String.t(), ApiKey.t()} | {:error, Ecto.Changeset.t()}
  def create(repo, owner_id, opts \\ []) do
    prefix = Keyword.get(opts, :prefix, Application.get_env(:ecto_api_keys, :prefix, "sk"))
    lookup_id = random(8)
    secret = random(32)

    attrs = opts |> Map.new() |> Map.merge(%{owner_id: owner_id, prefix: prefix})

    %ApiKey{lookup_id: lookup_id, secret_hash: hash(secret)}
    |> Ecto.Changeset.cast(attrs, [:owner_id, :name, :prefix, :scopes, :expires_at])
    |> Ecto.Changeset.validate_required([:owner_id, :prefix])
    |> Ecto.Changeset.validate_format(:prefix, ~r/\A[a-z][a-z0-9_]*[a-z0-9]\z/)
    |> Ecto.Changeset.unique_constraint(:lookup_id)
    |> repo.insert()
    |> case do
      {:ok, api_key} -> {:ok, "#{prefix}_#{lookup_id}_#{secret}", api_key}
      {:error, changeset} -> {:error, changeset}
    end
  end

  @doc """
  Checks a full key and returns its row.

  `:revoked` and `:expired` are only returned when the secret is correct, so
  someone who only knows a lookup id learns nothing about the key's state.

  On success `last_used_at` is updated, at most once a minute per key.
  """
  @spec verify(Ecto.Repo.t(), String.t()) ::
          {:ok, ApiKey.t()} | {:error, :invalid | :expired | :revoked}
  def verify(repo, full_key) when is_binary(full_key) do
    now = DateTime.utc_now()

    with {:ok, prefix, lookup_id, secret} <- parse(full_key),
         %ApiKey{} = api_key <- repo.get_by(ApiKey, lookup_id: lookup_id),
         true <- api_key.prefix == prefix,
         true <- Plug.Crypto.secure_compare(hash(secret), api_key.secret_hash) do
      cond do
        api_key.revoked_at -> {:error, :revoked}
        expired?(api_key, now) -> {:error, :expired}
        true -> {:ok, touch(repo, api_key, now)}
      end
    else
      _ -> {:error, :invalid}
    end
  end

  def verify(_repo, _full_key), do: {:error, :invalid}

  @doc "Revokes a key. Revoking an already revoked key keeps the original `revoked_at`."
  @spec revoke(Ecto.Repo.t(), ApiKey.t()) :: {:ok, ApiKey.t()} | {:error, Ecto.Changeset.t()}
  def revoke(repo, %ApiKey{} = api_key) do
    api_key
    |> Ecto.Changeset.change(revoked_at: api_key.revoked_at || DateTime.utc_now())
    |> repo.update()
  end

  @doc """
  Issues a new key with the same owner, name, scopes and prefix, and makes the
  old key expire after a grace period, so clients can switch without downtime.

  Options:

    * `:grace` - seconds the old key keeps working, defaults to `0`. An
      earlier existing `expires_at` on the old key is kept.
    * `:expires_at` - expiry of the new key, defaults to none

  Both writes happen in one transaction. Revoked keys can't be rotated.
  """
  @spec rotate(Ecto.Repo.t(), ApiKey.t(), keyword()) ::
          {:ok, String.t(), ApiKey.t()} | {:error, :revoked | Ecto.Changeset.t()}
  def rotate(repo, api_key, opts \\ [])

  def rotate(_repo, %ApiKey{revoked_at: %DateTime{}}, _opts), do: {:error, :revoked}

  def rotate(repo, %ApiKey{} = api_key, opts) do
    grace_end = DateTime.add(DateTime.utc_now(), Keyword.get(opts, :grace, 0))

    old_expiry =
      if api_key.expires_at && DateTime.compare(api_key.expires_at, grace_end) == :lt,
        do: api_key.expires_at,
        else: grace_end

    new_opts = [
      name: api_key.name,
      scopes: api_key.scopes,
      prefix: api_key.prefix,
      expires_at: opts[:expires_at]
    ]

    repo.transact(fn ->
      with {:ok, _old} <-
             api_key |> Ecto.Changeset.change(expires_at: old_expiry) |> repo.update(),
           {:ok, full_key, new_key} <- create(repo, api_key.owner_id, new_opts) do
        {:ok, {full_key, new_key}}
      end
    end)
    |> case do
      {:ok, {full_key, new_key}} -> {:ok, full_key, new_key}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Lists all keys of an owner, newest first, including revoked and expired ones."
  @spec list(Ecto.Repo.t(), term()) :: [ApiKey.t()]
  def list(repo, owner_id) do
    repo.all(
      from k in ApiKey,
        where: k.owner_id == ^owner_id,
        order_by: [desc: k.inserted_at, desc: k.id]
    )
  end

  @doc "Returns true if the key has `scope`."
  @spec has_scope?(ApiKey.t(), String.t()) :: boolean()
  def has_scope?(%ApiKey{scopes: scopes}, scope), do: scope in scopes

  # Lookup id and secret have fixed lengths and no "_", so the prefix may contain "_".
  # Checking the shape first also keeps bytes Postgres can't store in text
  # (invalid UTF-8, NUL) away from the query.
  @key_format ~r/\A([a-z][a-z0-9_]*[a-z0-9])_([a-z2-7]{13})_([a-z2-7]{52})\z/

  defp parse(full_key) when byte_size(full_key) <= @max_key_length do
    case Regex.run(@key_format, full_key, capture: :all_but_first) do
      [prefix, lookup_id, secret] -> {:ok, prefix, lookup_id, secret}
      nil -> :error
    end
  end

  defp parse(_full_key), do: :error

  defp expired?(%ApiKey{expires_at: nil}, _now), do: false
  defp expired?(%ApiKey{expires_at: at}, now), do: DateTime.compare(at, now) != :gt

  defp touch(repo, api_key, now) do
    if api_key.last_used_at && DateTime.diff(now, api_key.last_used_at) < @touch_interval do
      api_key
    else
      repo.update_all(from(k in ApiKey, where: k.id == ^api_key.id), set: [last_used_at: now])
      %{api_key | last_used_at: now}
    end
  end

  defp random(bytes),
    do: bytes |> :crypto.strong_rand_bytes() |> Base.encode32(case: :lower, padding: false)

  defp hash(secret), do: :crypto.hash(:sha256, secret)
end
