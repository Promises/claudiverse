defmodule ClaudiverseServer.Repo.Migrations.AddAutoRestartSettings do
  @moduledoc """
  Auto-restart of outdated idle seats (AutoRestart): the operator's setting,
  `user_settings` (one row per user; no row = off, 300 s), and a fleet's
  override in `fleet_settings` (null = the user's setting).
  """
  use Ecto.Migration

  def change do
    create table(:user_settings) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :auto_restart_enabled, :boolean, default: false, null: false
      add :auto_restart_min_idle_s, :integer, default: 300, null: false
      timestamps()
    end

    create unique_index(:user_settings, [:user_id])

    alter table(:fleet_settings) do
      add :auto_restart_enabled, :boolean
      add :auto_restart_min_idle_s, :integer
    end
  end
end
