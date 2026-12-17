defmodule ClaudiverseServer.Repo.Migrations.AddFleetsToZaiKeys do
  use Ecto.Migration

  # The fleets a credential may serve (Proxy.ZaiKeys): NULL serves every
  # seat, as every credential did before this column, so existing rows are
  # unaffected; a list serves only seats whose fleet is in it, and a seat of
  # no known fleet is not. A Numes credential (free models, operator
  # 2026-12-07) is never NULL: it serves the fleets it names, ["stadia-fw"]
  # by default.
  def change do
    alter table(:zai_keys) do
      add :fleets, {:array, :string}
    end
  end
end
