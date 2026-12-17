defmodule ClaudiverseServer.Repo.Migrations.CreateTrelloTokens do
  @moduledoc """
  The operator's Trello credentials (Trello): an API key and a user token per
  account, both stored encrypted (Vault, "trello_tokens.v1"). What Trello said
  about each at its last check: the member, whether the token can write, its
  expiry, and the open boards it reaches (a JSON list), so each watched board
  is read with a token that sees it.
  """
  use Ecto.Migration

  def change do
    create table(:trello_tokens) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :label, :string, null: false
      add :key, :binary, null: false
      add :token, :binary, null: false
      add :member_id, :string
      add :username, :string
      add :full_name, :string
      add :can_write, :boolean, null: false, default: false
      add :permissions, :string
      add :expires_at, :utc_datetime
      add :boards, :text
      add :boards_count, :integer
      add :status, :string, null: false, default: "ok"
      add :last_error, :string
      add :checked_at, :utc_datetime
      timestamps()
    end

    create unique_index(:trello_tokens, [:user_id, :label])
  end
end
