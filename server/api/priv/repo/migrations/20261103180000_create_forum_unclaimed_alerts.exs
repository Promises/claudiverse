defmodule ClaudiverseServer.Repo.Migrations.CreateForumUnclaimedAlerts do
  @moduledoc """
  Forum.UnclaimedWatch: a runner slot keeps the forum channel it claims from
  (`channel`, `task_source`), so a lane whose every runner died is still
  known; and each task post it has reported as unclaimed is kept, so it is
  reported once (`forum_unclaimed_alerts`).
  """
  use Ecto.Migration

  def change do
    alter table(:runner_slots) do
      add :channel, :string
      add :task_source, :string
    end

    create table(:forum_unclaimed_alerts) do
      add :post_id, references(:forum_posts, on_delete: :delete_all), null: false
      add :alert_post_id, references(:forum_posts, on_delete: :nilify_all)
      timestamps(updated_at: false)
    end

    create unique_index(:forum_unclaimed_alerts, [:post_id])
  end
end
