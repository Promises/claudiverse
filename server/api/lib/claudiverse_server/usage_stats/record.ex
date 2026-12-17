defmodule ClaudiverseServer.UsageStats.Record do
  @moduledoc "One model call through the proxy (ClaudiverseServer.UsageStats)."
  use Ecto.Schema
  import Ecto.Changeset

  schema "usage_records" do
    field :user_id, :integer
    field :at, :utc_datetime
    field :seat, :string
    field :fleet, :string
    field :provider, :string
    field :account, :string
    field :model, :string
    field :input_tokens, :integer, default: 0
    field :cache_read_tokens, :integer, default: 0
    field :cache_write_tokens, :integer, default: 0
    field :output_tokens, :integer, default: 0
    field :status, :integer
    field :error, :string
    field :cost_usd, :float
    # The answer's stop_reason: end_turn, tool_use, max_tokens, refusal, …
    field :stop_reason, :string
  end

  @fields ~w(user_id at seat fleet provider account model input_tokens cache_read_tokens cache_write_tokens output_tokens status error cost_usd stop_reason)a

  def changeset(record, attrs) do
    record
    |> cast(attrs, @fields)
    |> validate_required([:at, :provider])
    |> update_change(:error, &(&1 && String.slice(&1, 0, 240)))
  end
end
