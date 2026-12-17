defmodule ClaudiverseServer.Proxy.GlmRoutes.Sample do
  @moduledoc "One GLM/DeepSeek exchange with an upstream (Proxy.GlmRoutes)."
  use Ecto.Schema
  import Ecto.Changeset

  @outcomes ~w(ok no_first_byte invalid aborted error)

  schema "glm_route_samples" do
    field :provider, :string
    field :label, :string
    field :model, :string
    field :seat, :string
    field :est_tokens, :integer
    field :prompt_tokens, :integer
    field :body_bytes, :integer
    field :outcome, :string
    field :status, :integer
    field :ttfb_ms, :integer

    timestamps(updated_at: false, type: :utc_datetime)
  end

  def outcomes, do: @outcomes

  def changeset(sample, attrs) do
    sample
    |> cast(attrs, [:provider, :label, :model, :seat, :est_tokens, :prompt_tokens, :body_bytes, :outcome, :status, :ttfb_ms])
    |> validate_required([:provider, :model, :outcome])
    |> validate_inclusion(:outcome, @outcomes)
  end
end
