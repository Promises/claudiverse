defmodule ClaudiverseServer.Repo.Migrations.AddForceSendToSeatSettings do
  @moduledoc """
  `force_send`: the operator lets this seat's cv_send force a prompt into a
  busy seat (queued there, not bounced), which every other seat's cv_send
  may not (SeatSettings, NotifyController).
  """
  use Ecto.Migration

  def change do
    alter table(:seat_settings) do
      add :force_send, :boolean, null: false, default: false
    end
  end
end
