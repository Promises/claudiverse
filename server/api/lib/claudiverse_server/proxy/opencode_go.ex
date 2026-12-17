defmodule ClaudiverseServer.Proxy.OpencodeGo do
  @moduledoc """
  Pure functions for a GLM request that goes to OpenCode Go rather than Z.ai
  (Proxy.ZaiKeys chose an OpenCode Go credential; ClaudiverseServer.OpencodeGo
  keeps it refreshed). Proxy.Glm's counterpart, built on it.

  MEASURED 2026-11-18 (the operator, live, by hand):

  - the endpoint speaks Anthropic's format at
    `https://opencode.ai/inference/anthropic/v1/messages`;
  - the Go subscription's model ids are `opencode-go/glm-5.3`,
    `opencode-go/glm-5.3-flash`, `opencode-go/glm-5.2`; the answer's `model`
    read `glm-5.3-flash` and `usage.opencode.billing_source` read `go`. A bare
    `glm-5.3` there may bill per token, so the prefix is never left off;
  - accepted: `authorization: Bearer <access>` AND `x-api-key: <access>`
    (Claude Code's apiKeyHelper sends both), `x-opencode-plugin:
    <client>/<version>` (OpenCode's own setup sends opencode-console/0.1.14;
    `claudiverse/1.0` worked), a stable `x-opencode-session` per
    conversation, and Claude Code's own User-Agent.

  MEASURED 2026-11-18 (directly, not through the proxy): `POST
  /v1/messages/count_tokens` with `opencode-go/glm-5.3` answers 200
  `{"input_tokens":18}`; a made-up `st_…` token answers 401
  `{"type":"error","error":{"type":"authentication_error","message":"Invalid
  credential"}}`, which is what sends the proxy to refresh.

  Not measured: what OpenCode Go answers when the subscription's allowance is
  used up (`spent/3`).
  """
  alias ClaudiverseServer.Proxy.{Glm, Request}
  alias ClaudiverseServer.Zai

  @plugin "claudiverse/1.0"
  @prefix "opencode-go/"
  # PROVISIONAL (nothing seen yet): how long a 429 keeps the credential out.
  @allowance_s 3600
  @rate_s 60
  @min_s 60
  # MEASURED 2026-11-19/20, the two 429s OpenCode Go has sent:
  #   {"type":"error","error":{"type":"GoUsageLimitError","message":"OpenCode Go usage li…"}}   allowance used up
  #   {"type":"error","error":{"type":"rate_limit_error","message":"Rate limit exceeded. Please try again later."}}   per-minute rate
  # The second carries "limit" twice, so a rate limit is recognised first.
  @rate_words ~r/rate limit exceeded|too many requests|slow down|try again later/i
  @allowance_words ~r/GoUsageLimitError|limit|quota|allowance|usage|exceeded|exhausted|insufficient|subscription/i
  @iso ~r/\b(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2}))\b/

  @doc "Where a request goes: `:opencode_go_url` (https://opencode.ai) + /inference/anthropic."
  def upstream,
    do:
      Application.get_env(:claudiverse_server, :opencode_go_url, "https://opencode.ai") <>
        "/inference/anthropic"

  # Models a seat reaches through OpenCode in BILLING mode: the bare model id
  # bills the account's OpenCode credits ("pay-as-you-go, billed to OpenCode
  # Models credits"), not the Go subscription. MEASURED 2026-11-22:
  # deepseek-v4.1-flash bare answered 200 with usage.opencode.billing_source
  # "balance" on an account with credits, 402 "Insufficient balance" on one
  # without; "opencode/deepseek-v4.1-flash" is "Model is unavailable".
  #
  # NONE by default since 2026-11-28: DeepSeek is a Go subscription model.
  # MEASURED that day: `opencode-go/deepseek-v4.1-flash` answered 400 "hosted
  # outside Europe and the United States. Select Global …" until the operator
  # set the account's region to Global, then 200 with billing_source
  # "go-plus". It now goes like GLM: the prefixed id, to the OpenCode Go
  # credentials whose `models` list it. Neither account has credits, so the
  # billing lane only ever answered 402. Set `:opencode_billing_models` (base
  # ids) to send a model to credits again.
  @doc "Whether `model` goes to OpenCode in billing mode (credits), not the Go subscription."
  def billing?(model) when is_binary(model),
    do: Zai.base_model(model) in Application.get_env(:claudiverse_server, :opencode_billing_models, [])

  def billing?(_), do: false

  @doc """
  Whether `model` is one of OpenCode's free promotional models (its id ends in
  `-free`). MEASURED 2026-12-09 on an account whose Go month was spent (100%):
  `opencode-go/muse-ember-1.1-free` answered 200 with billing_source "go-plus"
  and allowance 0. A spent Go window does not stop it, so it is a lane of its
  own (Proxy.ZaiKeys): its marks are its own, and the Go windows never block it.
  """
  def free?(model) when is_binary(model), do: String.ends_with?(Zai.base_model(model), "-free")
  def free?(_), do: false

  @doc """
  OpenCode's id for a model: under the Go subscription prefixed
  (`glm-5.3[1m]` → `opencode-go/glm-5.3`, `deepseek-v4.1-flash` →
  `opencode-go/deepseek-v4.1-flash`), a billing-mode model bare.
  """
  def model(model), do: if(billing?(model), do: Zai.base_model(model), else: @prefix <> Zai.base_model(model))

  @doc "The body OpenCode Go gets: the seat's, with the top-level model renamed (`model/1`)."
  def body(body, model), do: Glm.rewrite_model(body, model, model(model))

  @doc """
  The headers OpenCode Go gets, from the seat's (hop-by-hop and claudiverse
  headers already gone):

  - the seat's `authorization`, `x-api-key` and `oauth-*` betas DROPPED, as for
    Z.ai (Glm.without_credentials/1);
  - `authorization: Bearer <access>` and `x-api-key: <access>` ADDED, as
    measured;
  - `x-opencode-plugin: claudiverse/1.0` SET (replacing any the seat sent);
  - `x-opencode-session: <session>` ADDED only when the seat sent none and
    there is one (`session/3`);
  - everything else, Claude Code's User-Agent and `x-claude-code-*` included,
    passes as it came.
  """
  def upstream_headers(headers, access, session) do
    kept =
      headers |> Glm.without_credentials() |> Enum.reject(&(elem(&1, 0) == "x-opencode-plugin"))

    own =
      if session == nil or List.keymember?(kept, "x-opencode-session", 0),
        do: [],
        else: [{"x-opencode-session", session}]

    kept ++
      own ++
      [
        {"authorization", "Bearer " <> access},
        {"x-api-key", access},
        {"x-opencode-plugin", @plugin}
      ]
  end

  @doc """
  A stable session id for the conversation: Claude Code's own
  `x-claude-code-session-id`, else one derived from the user and the seat (a
  hash, so the seat's title does not go to OpenCode), else nil.
  """
  def session(headers, user_id, seat) do
    case Request.header(headers, "x-claude-code-session-id") do
      sid when is_binary(sid) and sid != "" ->
        sid

      _ when is_binary(seat) ->
        "cv-" <>
          (:crypto.hash(:sha256, "#{user_id}:#{seat}")
           |> Base.encode16(case: :lower)
           |> binary_part(0, 32))

      _ ->
        nil
    end
  end

  @doc """
  What a 429 from OpenCode Go means: `{window, until}`, the credential to be
  left alone until `until`. PROVISIONAL: OpenCode Go's answer for a used-up
  allowance has not been seen. So every 429 falls through to the next
  credential:

  - a body that speaks of a limit, quota, allowance or usage: window
    "allowance", for an hour;
  - any other 429: window "rate", for 15 minutes (conservative: a passing rate
    limit costs the next request a provider, not a failed turn);
  - either way a reset the answer names (a `retry-after` in seconds, or an
    ISO 8601 time with its offset in the body) wins, but never under a minute.

  Tighten this once a real answer is captured.
  """
  def spent(headers, raw, now \\ DateTime.utc_now()) do
    raw = raw || ""

    {window, default_s} =
      cond do
        String.contains?(raw, "GoUsageLimitError") -> {"allowance", @allowance_s}
        Regex.match?(@rate_words, raw) -> {"rate", @rate_s}
        Regex.match?(@allowance_words, raw) -> {"allowance", @allowance_s}
        true -> {"rate", @rate_s}
      end

    until =
      case named_reset(headers, raw, now) do
        %DateTime{} = at -> Enum.max([at, DateTime.add(now, @min_s, :second)], DateTime)
        nil -> DateTime.add(now, default_s, :second)
      end

    {window, DateTime.truncate(until, :second)}
  end

  defp named_reset(headers, raw, now) do
    with nil <- retry_after(headers, now) do
      case Regex.run(@iso, raw) do
        [_, iso] ->
          case DateTime.from_iso8601(iso) do
            {:ok, at, _} -> if DateTime.after?(at, now), do: at
            _ -> nil
          end

        _ ->
          nil
      end
    end
  end

  defp retry_after(headers, now) do
    with v when is_binary(v) <- Request.header(headers, "retry-after"),
         {s, ""} when s > 0 <- Integer.parse(String.trim(v)) do
      DateTime.add(now, s, :second)
    else
      _ -> nil
    end
  end

  @doc """
  What a seat is told when every credential is spent and OpenCode Go's comes
  back first. Worded as Glm.spent_message/3 ("usage limit reached", "limit
  will reset at <Beijing time>"), so agent/tools/cv-quota.mjs reads it alike.
  """
  def spent_message(label, "balance", _resets_at) do
    "cv-proxy: usage limit reached on OpenCode credits (credential #{inspect(label)}): its OpenCode Models balance is used up; " <>
      "top up on opencode.ai (Billing → credits). The proxy tries it again within the hour."
  end

  def spent_message(label, "rate", resets_at) do
    "cv-proxy: OpenCode Go is rate-limiting requests on credential #{inspect(label)} (too many at once, not a used-up allowance); " <>
      "retry after #{Glm.reset_sentence(resets_at, "a minute")}"
  end

  def spent_message(label, window, resets_at) do
    which =
      case window do
        "allowance" -> "OpenCode answered that a limit is reached"
        _ -> "OpenCode answered 429"
      end

    "cv-proxy: usage limit reached on OpenCode Go (credential #{inspect(label)}): #{which}. " <>
      Glm.reset_sentence(resets_at, "") <>
      " That is when the proxy tries it again; how OpenCode Go reports a used-up allowance has not been seen yet, so the time is the proxy's own unless OpenCode named one."
  end
end
