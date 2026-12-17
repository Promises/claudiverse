defmodule ClaudiverseServer.Repo.Migrations.AddKeepOnlineToSeatSettings do
  use Ecto.Migration

  # "Keep online, semi cheap" (operator 2026-11-29): a GLM seat that no GLM
  # route can serve is kept working, on DeepSeek to compact and on Sonnet 5.5
  # when no GLM is left, and moves back by itself (ProxyPlug).
  def change do
    alter table(:seat_settings) do
      add :keep_online, :boolean, null: false, default: false
    end
  end
end
