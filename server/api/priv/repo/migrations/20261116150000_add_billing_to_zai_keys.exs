defmodule ClaudiverseServer.Repo.Migrations.AddBillingToZaiKeys do
  use Ecto.Migration

  # "plan": the key draws on the Coding Plan's 5-hour and weekly windows.
  # "balance": it draws on the account's prepaid balance (a Standard key on
  # the Anthropic endpoint), so the plan's windows do not stop it.
  def change do
    alter table(:zai_keys) do
      add :billing, :string, null: false, default: "plan"
    end
  end
end
