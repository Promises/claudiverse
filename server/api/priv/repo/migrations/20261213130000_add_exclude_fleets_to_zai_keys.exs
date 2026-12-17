defmodule ClaudiverseServer.Repo.Migrations.AddExcludeFleetsToZaiKeys do
  use Ecto.Migration

  # The fleets a credential must NOT serve (Proxy.ZaiKeys), beside the
  # `fleets` allowlist: NULL excludes no one, as before this column, so
  # existing rows are unaffected; a list refuses a seat whose KNOWN fleet is
  # in it, and serves every other seat, a seat of no known fleet included.
  # The operator 2026-12-13: a renewed Z.ai plan serves every seat but the
  # stadia decomp fleet, and the seats that must keep it have no fleet, so an
  # allowlist could not say it.
  def change do
    alter table(:zai_keys) do
      add :exclude_fleets, {:array, :string}
    end
  end
end
