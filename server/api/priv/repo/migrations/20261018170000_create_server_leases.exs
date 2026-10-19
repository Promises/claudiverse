defmodule ClaudiverseServer.Repo.Migrations.CreateServerLeases do
  use Ecto.Migration

  # Which copy of the server is live when two run against this database
  # (blue/green, ClaudiverseServer.Active). One row, "active": its holder runs
  # the background work and is the copy the proxy sends traffic to, until
  # expires_ms (unix ms), which the holder keeps pushing forward.
  def change do
    create table(:server_leases, primary_key: false) do
      add :name, :string, primary_key: true
      add :holder, :string, null: false
      add :expires_ms, :bigint, null: false
      timestamps(type: :utc_datetime_usec)
    end
  end
end
