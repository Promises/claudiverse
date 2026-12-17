defmodule ClaudiverseServer.UsageStats.Prices do
  @moduledoc """
  API list prices, USD per million tokens, used as a common WEIGHT for the
  seats' usage: subscription accounts are not billed per token, but a call's
  list price tracks how much of an account's limits it uses far better than
  raw tokens do (a turn that is 95% cache reads is cheap; Opus output is not).

  From the Claude API reference (claude-api skill, models.md, read
  2026-11-30): Opus 5.5 $4/$20, cache reads $0.20; Opus 5 and Opus 4.8 $5/$25; Sonnet 5.5
  $2/$10, cache reads $0.10; Haiku 5.5 $0.10/$0.50 for prompts of 100K tokens
  or fewer and $0.50/$2.50 above; Fable 5.2 $8/$40, cache reads $0.20,
  5-minute cache writes $10; Fable 5.1 $10/$50, cache reads $0.25.
  Where the reference names no cache price, the usual multiples stand in:
  reads 0.1x input, 5-minute writes 1.25x input. These are approximations.

  GLM and DeepSeek have no entry: their plans are not priced per token here,
  so their rows carry tokens and no weight.
  """

  # {input, output, cache_read, cache_write}
  @table %{
    "claude-opus-5-5" => {4.0, 20.0, 0.20, 5.0},
    "claude-opus-5" => {5.0, 25.0, 0.50, 6.25},
    "claude-opus-4-8" => {5.0, 25.0, 0.50, 6.25},
    "claude-sonnet-5-5" => {2.0, 10.0, 0.10, 2.5},
    "claude-sonnet-5" => {2.0, 10.0, 0.20, 2.5},
    "claude-fable-5-2" => {8.0, 40.0, 0.20, 10.0},
    "claude-fable-5-1" => {10.0, 50.0, 0.25, 12.5},
    "claude-haiku-5-5" => :haiku
  }

  @doc "The model id as the table knows it: `[1m]` and any date suffix dropped."
  def base(nil), do: nil

  def base(model) do
    m = model |> String.replace(~r/\[1m\]\z/i, "") |> String.replace(~r/-\d{8}\z/, "")
    if Map.has_key?(@table, m), do: m, else: nil
  end

  @doc """
  The call's weight in USD, or nil for a model without a price (GLM, DeepSeek,
  anything unknown). `t` holds input, cache_read, cache_write and output tokens.
  """
  def cost(model, t) do
    case base(model) && Map.fetch!(@table, base(model)) do
      nil -> nil
      :haiku -> haiku(t)
      {i, o, r, w} -> per_m(t, i, o, r, w)
    end
  end

  # Haiku 5.5's price steps up above a 100K-token prompt.
  defp haiku(t) do
    prompt = t.input + t.cache_read + t.cache_write
    if prompt <= 100_000, do: per_m(t, 0.10, 0.50, 0.01, 0.125), else: per_m(t, 0.50, 2.50, 0.05, 0.625)
  end

  defp per_m(t, i, o, r, w),
    do: (t.input * i + t.output * o + t.cache_read * r + t.cache_write * w) / 1_000_000
end
