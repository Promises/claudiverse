defmodule ClaudiverseServer.Repo.Migrations.AddAccountToZaiKeys do
  use Ecto.Migration

  # The provider account a credential belongs to, as the operator names it
  # (an email, so "@" is allowed, unlike a label): the apps show one block per
  # account, e.g. one Mistral account's API key and Vibe session together
  # (operator 2026-11-27). Optional; null = not grouped.
  def change do
    alter table(:zai_keys) do
      add :account, :string
    end
  end
end
