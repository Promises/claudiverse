defmodule ClaudiverseServer.Repo.Migrations.CreateUsageRecords do
  use Ecto.Migration

  # One row per model call through the proxy (ClaudiverseServer.UsageStats,
  # 2026-11-30, operator: "we should start running statistics per seat, and
  # therefore maybe the fleets"): who asked (seat, fleet), what answered
  # (provider, account or credential, model), the tokens, the outcome, and an
  # API-list-price weight for Claude models.
  def change do
    create table(:usage_records) do
      add :user_id, :integer
      add :at, :utc_datetime, null: false
      add :seat, :string
      add :fleet, :string
      add :provider, :string, null: false
      add :account, :string
      add :model, :string
      add :input_tokens, :integer, null: false, default: 0
      add :cache_read_tokens, :integer, null: false, default: 0
      add :cache_write_tokens, :integer, null: false, default: 0
      add :output_tokens, :integer, null: false, default: 0
      add :status, :integer
      add :error, :string
      add :cost_usd, :float
    end

    create index(:usage_records, [:at])
    create index(:usage_records, [:seat, :at])
    create index(:usage_records, [:fleet, :at])
  end
end
