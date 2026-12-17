defmodule ClaudiverseServer.Repo.Migrations.AddAheadUntilToAnthropicAuths do
  use Ecto.Migration

  # Until this time an API-key account competes with the subscriptions by its
  # priority instead of waiting behind them (operator 2026-11-27: spend the
  # keys' monthly allowance before it resets on the 1st). Null: always last.
  def change do
    alter table(:anthropic_auths) do
      add :ahead_until, :utc_datetime
    end
  end
end
