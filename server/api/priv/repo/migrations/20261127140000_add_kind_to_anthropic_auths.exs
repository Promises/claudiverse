defmodule ClaudiverseServer.Repo.Migrations.AddKindToAnthropicAuths do
  use Ecto.Migration

  # A pool account is a subscription login ("oauth": refreshed, usage-polled)
  # or an API key ("api_key", 2026-11-27): pay per token, never refreshed,
  # last in line, capped by the operator's Console spend limit.
  def change do
    alter table(:anthropic_auths) do
      add :kind, :string, null: false, default: "oauth"
    end
  end
end
