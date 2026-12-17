defmodule ClaudiverseServer.Repo.Migrations.CreateZaiKeys do
  @moduledoc """
  Z.ai Coding Plan keys (ClaudiverseServer.Zai): the key encrypted, as the
  GitHub tokens are, and its quota at the last check (each window's used,
  limit, percent and reset), shown beside the Anthropic accounts.
  """
  use Ecto.Migration

  def change do
    create table(:zai_keys) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :label, :string, null: false
      add :key, :binary, null: false
      add :level, :string
      add :windows, :map
      add :status, :string, null: false, default: "ok"
      add :last_error, :text
      add :checked_at, :utc_datetime
      timestamps()
    end

    create unique_index(:zai_keys, [:user_id, :label])
  end
end
