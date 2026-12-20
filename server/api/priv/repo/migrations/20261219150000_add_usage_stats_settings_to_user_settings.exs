defmodule ClaudiverseServer.Repo.Migrations.AddUsageStatsSettingsToUserSettings do
  @moduledoc """
  The weekly usage statistics' settings (UsageStats.Settings), on the
  operator's own settings row: the path that marks a seat as work
  (`usage_work_path`), the pool accounts work pays for
  (`usage_work_accounts`) and each subscription account's plan
  (`usage_plans`, label => pro | max | ultra). NULL = the default, so
  existing rows are unaffected.

  `usage_records(at)`, which the weekly reads search by, is indexed since
  20261130150000.
  """
  use Ecto.Migration

  def change do
    alter table(:user_settings) do
      add :usage_work_path, :string
      add :usage_work_accounts, {:array, :string}
      add :usage_plans, :map
    end
  end
end
