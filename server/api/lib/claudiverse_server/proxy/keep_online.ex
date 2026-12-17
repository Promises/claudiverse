defmodule ClaudiverseServer.Proxy.KeepOnline do
  @moduledoc """
  "Keep online, semi cheap" (operator 2026-11-29: "GLM main, fail to deepseek
  if needed to compact, fail to sonnet5.5 if no glm service available,
  automigrate back when it can"), for a GLM seat with SeatSettings
  `keep_online`. ProxyPlug decides per request; this module holds the parts
  that are about the request alone.

  - **Too big for every GLM route** (each credential that could serve is over
    its size limit, Proxy.GlmRoutes, or sent nothing): the seat must compact.
    A normal turn is answered `prompt is too long: N tokens > M maximum`, the
    exact text Claude Code reacts to by compacting on its own (2.1.329:
    `compact_after_prompt_too_long`, reactive compaction); the compaction
    request that follows (`compaction?/2`) is answered by DeepSeek, which
    served stadia-flasher-glm's 534k-token compaction in 57 s on OpenCode Go
    (2026-11-29), where GLM sent nothing. Should the seat send the same turn
    again instead of compacting, DeepSeek answers it.
  - **No GLM credential left** (all spent): Sonnet 5 on the Anthropic pool
    (`sonnet_body/1`). Not Sonnet 5.5: its real-time cyber safeguards refused
    stadia-flasher-glm's firmware reverse-engineering turns (stop_reason
    "refusal", 2026-11-30 23:24Z: "can sometimes flag legitimate
    cybersecurity work"), where Sonnet 5 had run 187 turns of the same
    conversation without one (operator: "swap to glm fails to sonnet5").
  - Every request tries GLM first, so the seat is back on GLM as soon as a GLM
    route can take it.
  """

  @sonnet "claude-sonnet-5"
  @deepseek "deepseek-v4.1-flash"
  # Claude Code's own compaction instruction (2.1.329), in the request's last
  # message; `x-claude-code-request-class: compaction` says it outright when
  # the seat runs with CLAUDE_CODE_GATEWAY_HINT_HEADERS, which seats do not.
  @compaction_text "Your task is to create a detailed summary of the conversation so far"

  def sonnet, do: Application.get_env(:claudiverse_server, :keep_online_sonnet, @sonnet)
  def deepseek, do: @deepseek

  @doc "Whether this request is Claude Code compacting the conversation."
  def compaction?(headers, body) when is_binary(body) do
    ClaudiverseServer.Proxy.Request.header(headers, "x-claude-code-request-class") == "compaction" or
      :binary.match(body, @compaction_text) != :nomatch
  end

  @doc """
  The refusal that makes Claude Code compact: Anthropic's own words for a
  prompt over the model's window, which Claude Code matches exactly
  (`^prompt is too long: \\d+ tokens > \\d+ maximum$`).
  """
  def too_long_message(est, max) when is_integer(est) and is_integer(max),
    do: "prompt is too long: #{max(est, max + 1)} tokens > #{max} maximum"

  @doc """
  The body for the Sonnet fallback: the model renamed, the GLM turns' thinking blocks
  dropped (they carry no Anthropic signature, so the API would refuse them),
  and thinking off for this request (with it on, the API wants the last
  assistant turn's tool use to follow a signed thinking block, which a GLM
  turn cannot give). `context_management` goes too, since its edits may name
  thinking. Everything else passes as the seat sent it.
  """
  def sonnet_body(body) when is_binary(body) do
    with {:ok, %{} = req} <- Jason.decode(body) do
      req
      |> Map.put("model", sonnet())
      |> Map.drop(["thinking", "context_management"])
      |> Map.update("messages", [], &Enum.map(&1, fn m -> strip_thinking(m) end))
      |> Jason.encode!()
    else
      _ -> nil
    end
  end

  defp strip_thinking(%{"role" => "assistant", "content" => blocks} = m) when is_list(blocks) do
    kept = Enum.reject(blocks, &(is_map(&1) and &1["type"] in ["thinking", "redacted_thinking"]))
    %{m | "content" => if(kept == [], do: [%{"type" => "text", "text" => "(reasoning omitted)"}], else: kept)}
  end

  defp strip_thinking(m), do: m
end
