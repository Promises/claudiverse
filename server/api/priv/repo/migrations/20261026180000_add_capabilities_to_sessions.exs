defmodule ClaudiverseServer.Repo.Migrations.AddCapabilitiesToSessions do
  @moduledoc """
  What a seat's runtime says it can do, as it registers. `queue`: a busy seat
  takes prompts into its own queue (follow-up or steer) and deletes one on an
  inbox `{cancel: id}` (claudiverse-pi-seat 0.6.0), so a cv_send to it is
  queued there instead of bounced.
  """
  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add :capabilities, {:array, :string}, null: false, default: []
    end
  end
end
