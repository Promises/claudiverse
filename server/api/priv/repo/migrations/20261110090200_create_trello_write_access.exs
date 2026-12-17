defmodule ClaudiverseServer.Repo.Migrations.CreateTrelloWriteAccess do
  @moduledoc """
  Which seat may write to which Trello board (Trello.WriteAccess). A seat asks
  (`trello_write_requests`, at most one open per seat title and board); the
  operator approves or denies it in the apps; an approval is a grant
  (`trello_write_grants`, one per seat title and board) until it is revoked.
  """
  use Ecto.Migration

  def change do
    create table(:trello_write_requests) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :session_id, references(:sessions, on_delete: :nilify_all)
      add :seat_title, :string, null: false
      add :board, :string, null: false
      add :board_name, :string
      add :reason, :string
      add :status, :string, null: false, default: "open"
      add :decided_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end

    create index(:trello_write_requests, [:user_id, :status])
    # One open request per seat and board: asking again refreshes it.
    create unique_index(:trello_write_requests, [:user_id, :seat_title, :board], where: "status = 'open'", name: :trello_write_requests_one_open)

    create table(:trello_write_grants) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :seat_title, :string, null: false
      add :board, :string, null: false
      add :board_name, :string
      add :request_id, references(:trello_write_requests, on_delete: :nilify_all)
      timestamps(type: :utc_datetime)
    end

    create unique_index(:trello_write_grants, [:user_id, :seat_title, :board])
  end
end
