defmodule ClaudiverseServer.Forge.Token do
  @moduledoc "A stored Forgejo/Gitea token (`forge_tokens`). `token` is the ciphertext; it never leaves the server."
  use Ecto.Schema

  schema "forge_tokens" do
    # scheme://host[:port], no path, no trailing slash (Forge.normalize_base_url/1).
    field :base_url, :string
    field :label, :string
    field :token, :binary, redact: true
    field :login, :string
    # The forge's version (GET /api/v1/version) at the last check.
    field :version, :string
    field :status, :string, default: "ok"
    field :last_error, :string
    field :checked_at, :utc_datetime
    belongs_to :user, ClaudiverseServer.Accounts.User
    timestamps()
  end
end
