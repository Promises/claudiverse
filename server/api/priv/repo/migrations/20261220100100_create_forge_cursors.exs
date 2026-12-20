defmodule ClaudiverseServer.Repo.Migrations.CreateForgeCursors do
  @moduledoc """
  Where each watched Forgejo/Gitea repository was read up to (Forge.Poller),
  keyed `host/owner/repo`: its window's end, its open pull requests and their
  checks. Kept so a restart fires nothing twice.
  """
  use Ecto.Migration

  def change do
    create table(:forge_cursors) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :key, :string, null: false
      add :state, :map, null: false, default: %{}
      timestamps()
    end

    create unique_index(:forge_cursors, [:user_id, :key])
  end
end
