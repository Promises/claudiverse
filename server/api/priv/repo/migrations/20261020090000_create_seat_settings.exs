defmodule ClaudiverseServer.Repo.Migrations.CreateSeatSettings do
  @moduledoc """
  Per-seat settings the operator sets from the app (SeatSettings), keyed by
  the seat's title so they outlive its restarts. `accept_all`: every
  permission prompt the seat relays is answered yes, in accept-edits mode.
  """
  use Ecto.Migration

  def change do
    create table(:seat_settings) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :title, :string, null: false
      add :accept_all, :boolean, default: false, null: false
      timestamps()
    end

    create unique_index(:seat_settings, [:user_id, :title])
  end
end
