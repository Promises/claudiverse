defmodule ClaudiverseServer.Repo.Migrations.AddLastReopenIdToMachines do
  @moduledoc """
  `last_reopen_id`: the last safe-reboot reopen this machine's agent reported
  that the server acted on (Reboots.reopened/3). The agent repeats its last
  reopen in every join and status push, and the reply to reopen_seats carries
  it too; each mid-turn seat must get its one `continue` once per reopen, not
  once per report, across server restarts and both copies.
  """
  use Ecto.Migration

  def change do
    alter table(:machines) do
      add :last_reopen_id, :string
    end
  end
end
