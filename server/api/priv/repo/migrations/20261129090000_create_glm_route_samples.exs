defmodule ClaudiverseServer.Repo.Migrations.CreateGlmRouteSamples do
  use Ecto.Migration

  # One row per GLM/DeepSeek exchange with an upstream (Proxy.GlmRoutes,
  # 2026-11-29): what it asked for (model, estimated prompt size) and what
  # the provider delivered (outcome, real prompt size, time to first byte).
  # The size-aware routing learns each provider's limits from these.
  def change do
    create table(:glm_route_samples) do
      add :provider, :string, null: false
      add :label, :string
      add :model, :string, null: false
      add :seat, :string
      add :est_tokens, :integer
      add :prompt_tokens, :integer
      add :body_bytes, :integer
      add :outcome, :string, null: false
      add :status, :integer
      add :ttfb_ms, :integer

      timestamps(updated_at: false, type: :utc_datetime)
    end

    create index(:glm_route_samples, [:provider, :model, :inserted_at])
  end
end
