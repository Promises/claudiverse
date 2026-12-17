defmodule ClaudiverseServer.Repo.Migrations.AddBillingToAnthropicAuths do
  use Ecto.Migration

  # How an API-key account is paid for (operator 2026-11-27): "free", a
  # monthly allowance that resets on the 1st and is leased by priority among
  # the subscriptions; or "credit", a prepaid balance (real money) leased only
  # after every subscription. Subscription rows carry the default and ignore it.
  def change do
    alter table(:anthropic_auths) do
      add :billing, :string, null: false, default: "credit"
    end
  end
end
