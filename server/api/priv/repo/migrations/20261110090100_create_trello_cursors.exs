defmodule ClaudiverseServer.Repo.Migrations.CreateTrelloCursors do
  @moduledoc """
  Where each Trello source was read up to (Trello.Poller): a board's long id,
  name and `since`, a watched card's board, a member's notifications. Kept so
  a restart fires nothing twice.
  """
  use Ecto.Migration

  def change do
    create table(:trello_cursors) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :source, :string, null: false
      add :data, :map, null: false, default: %{}
      timestamps()
    end

    create unique_index(:trello_cursors, [:user_id, :source])
  end
end
