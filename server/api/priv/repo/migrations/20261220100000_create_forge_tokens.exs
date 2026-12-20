defmodule ClaudiverseServer.Repo.Migrations.CreateForgeTokens do
  @moduledoc """
  The operator's Forgejo/Gitea tokens (Forge): per forge (`base_url`, its
  scheme, host and port), read-only, stored encrypted (Vault,
  "forge_tokens.v1"). What the forge said about each at its last check: the
  account and the server's version.
  """
  use Ecto.Migration

  def change do
    create table(:forge_tokens) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :base_url, :string, null: false
      add :label, :string, null: false
      add :token, :binary, null: false
      add :login, :string
      add :version, :string
      add :status, :string, null: false, default: "ok"
      add :last_error, :string
      add :checked_at, :utc_datetime
      timestamps()
    end

    create unique_index(:forge_tokens, [:user_id, :base_url, :label])
  end
end
