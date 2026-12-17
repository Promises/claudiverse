defmodule ClaudiverseServer.Repo.Migrations.AddPacingToAnthropicAuths do
  use Ecto.Migration

  # AnthropicAuths.Pacing (operator 2026-12-02): an account with a pace target
  # is promoted ahead of the priority order late in its week, just early
  # enough to spend its weekly limit down to the target by its reset.
  def change do
    alter table(:anthropic_auths) do
      # The weekly percent to reach by the reset; nil = not paced.
      add :pace_target, :integer
      # Set while the account is promoted (leased before every other).
      add :pace_promoted_at, :utc_datetime
      # The last decision, in words (the panel and GET /api/anthropic_auths).
      add :pace_note, :string
      # Learned: list-price USD per 1% of this account's week.
      add :pace_usd_per_pct, :float
      # The weekly reset a run-dry warning was already sent for (once per week).
      add :pace_warned_for, :utc_datetime
    end
  end
end
