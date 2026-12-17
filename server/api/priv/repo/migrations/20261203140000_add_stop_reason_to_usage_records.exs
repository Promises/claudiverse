defmodule ClaudiverseServer.Repo.Migrations.AddStopReasonToUsageRecords do
  use Ecto.Migration

  # The answer's stop_reason (end_turn, tool_use, max_tokens, refusal, …), so a
  # model's safeguard refusals are counted: a refusal is a 200 (operator
  # 2026-12-03: "if we can capture refusal or just watch for a while we can adapt").
  def change do
    alter table(:usage_records) do
      add :stop_reason, :string
    end

    create index(:usage_records, [:stop_reason])
  end
end
