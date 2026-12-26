defmodule EctoApiKeys.ApiKey do
  @moduledoc """
  Ecto schema for a row in the `api_keys` table.

  The type of `owner_id` is read at compile time from
  `config :ecto_api_keys, owner_type: ...` and defaults to `:id`. Set it to
  `:binary_id` if your owners use UUID primary keys.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  schema "api_keys" do
    field :owner_id, Application.compile_env(:ecto_api_keys, :owner_type, :id)
    field :name, :string
    field :prefix, :string
    field :lookup_id, :string
    field :secret_hash, :binary, redact: true
    field :scopes, {:array, :string}, default: []
    field :expires_at, :utc_datetime_usec
    field :last_used_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end
end
