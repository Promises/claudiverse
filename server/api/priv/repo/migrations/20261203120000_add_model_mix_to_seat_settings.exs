defmodule ClaudiverseServer.Repo.Migrations.AddModelMixToSeatSettings do
  use Ecto.Migration

  # A runner slot's model mix (operator 2026-12-03: "set up the runners so they
  # can randomly use another model like opus/sonnet, then we can dynamically
  # adjust how many goes to glm/deepseek/claude").
  def change do
    alter table(:seat_settings) do
      # %{"default" => 70, "claude-sonnet-5" => 20, …}: weights per model; nil = off.
      add :model_mix, :map
      # One-shot: the model the slot's NEXT task runs on; cleared when used.
      add :model_next, :string
    end
  end
end
