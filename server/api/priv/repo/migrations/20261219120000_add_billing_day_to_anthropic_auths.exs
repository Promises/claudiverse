defmodule ClaudiverseServer.Repo.Migrations.AddBillingDayToAnthropicAuths do
  use Ecto.Migration

  # API keys only: the day of the month (1..31) the account's Console spend
  # limit or monthly allowance resets, its billing day. NULL is unknown, and a
  # spent key without a date in Anthropic's refusal is then assumed to reset on
  # the 1st (ProxyPlug), as every key was before this column.
  def change do
    alter table(:anthropic_auths) do
      add :billing_day, :integer
    end
  end
end
