defmodule ClaudiverseServer.Repo.Migrations.CreateHeldMessages do
  @moduledoc """
  An app's Send to a busy seat, held for its cancel window (HeldMessages,
  Room): the Room holds it in memory; this row lets a cancel find its seat,
  answer "too_late" once it went out, and carries a hold over a server restart.
  """
  use Ecto.Migration

  def change do
    create table(:held_messages) do
      add :session_id, references(:sessions, on_delete: :delete_all), null: false
      add :message_id, :string, null: false
      add :text, :text, null: false
      add :status, :string, null: false, default: "held"
      add :held_at, :utc_datetime_usec, null: false
      timestamps()
    end

    create unique_index(:held_messages, [:message_id])
    create index(:held_messages, [:session_id, :status])
  end
end
