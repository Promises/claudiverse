defmodule ClaudiverseServer.Proxy.Glm do
  @moduledoc """
  Pure functions for the proxy's second upstream: a request whose model is a
  GLM model goes to Z.ai's Anthropic-compatible endpoint with the user's Z.ai
  Coding Plan key, not to the Anthropic API with a pool account
  (operator, 2026-11-12). Everything else is untouched by this module.

  ## The matcher

  A request is GLM when its TOP-LEVEL `model` starts with `glm-` (lower case,
  as Z.ai names them: `glm-5.3`, `glm-5.3-flash`), with or without the `[1m]`
  suffix. Only the top level counts: a Claude conversation's history carries
  `"model":"glm-…"` inside an Agent tool call that started a GLM subagent, and
  that conversation must still go to Anthropic. `GLM-5.3` is not matched: it
  reaches Anthropic, which refuses it as an unknown model, visibly.

  Read without decoding when it can be, because it runs on EVERY `/v1/`
  request of the fleet: Claude Code writes the model as the body's first key
  (2.1.316, `{model:VC(Z.model),messages:…}`), so `{"model":"` at byte 0 settles
  it. A body that does not start so (another client, a test's sorted keys) is
  decoded only if `"glm-` occurs in it at all; one that never mentions a GLM
  model costs one `:binary.match/2`.

  Nothing here sees a key's value except `upstream_headers/2`, which puts it
  where Z.ai reads it.
  """

  # GLM-routed models: GLM, DeepSeek (OpenCode Go, Mistral) and Mistral's own.
  # A fb- model (Proxy.Freebuff, the freebuff shim's aliases) rides the GLM
  # plane too: it never reaches the Anthropic pool, and the lease picks the
  # freebuff credential by its models list.
  # muse-: Meta's Muse Ember on OpenCode Go (operator 2026-12-09: "muse ember
  # is free on opencode until dec15, maybe the stadia fleet could use that").
  # Served only by a credential that lists it (Zai.serves?/2).
  @glm ~r/\A(glm|deepseek|mistral|codestral|fb|muse)-/
  @one_m ~r/\[1m\]\z/i
  @prefix ~s({"model":")
  # The id Z.ai is sent for a fleet model name, where they differ (operator
  # 2026-12-02: "since price is now the same for glm5.4, when calling zai lets
  # move all our glm5.3 to glm5.4"). Z.ai lists glm-5.4 for both our keys and
  # no glm-5.4-flash, so only glm-5.3 moves. Z.ai alone: Mistral, Vibe and
  # OpenCode Go keep the name the seat sent. `:zai_model_aliases` overrides it
  # (an empty map turns it off without a deploy).
  @zai_aliases %{"glm-5.3" => "glm-5.4"}

  @doc "The Z.ai base URL a GLM request goes to (`:zai_api_url`, as Zai.Client reads it)."
  def upstream,
    do:
      Application.get_env(:claudiverse_server, :zai_api_url, "https://api.z.ai") <>
        "/api/anthropic"

  @doc "Whether `model` is a GLM model (see the moduledoc)."
  def glm?(model) when is_binary(model), do: Regex.match?(@glm, model)
  def glm?(_), do: false

  @doc """
  The request's model when it is a GLM model, else nil. Only `/v1/` paths with
  a body are looked at; whatever cannot be read is not GLM, so it goes where
  every request went before this existed.
  """
  def model(path, body) when is_binary(path) and is_binary(body) and body != "" do
    if String.starts_with?(path, "/v1/") do
      case top_level_model(body) do
        m when is_binary(m) -> if glm?(m), do: m
        _ -> nil
      end
    end
  end

  def model(_, _), do: nil

  defp top_level_model(@prefix <> rest) do
    case :binary.split(rest, "\"") do
      # An escape inside the value: not a model id; let the decoder say.
      [m, _] -> if String.contains?(m, "\\"), do: decoded_model(@prefix <> rest), else: m
      _ -> nil
    end
  end

  defp top_level_model(body) do
    if :binary.match(body, [~s("glm-), ~s("deepseek-), ~s("mistral-), ~s("codestral-), ~s("fb-)]) ==
         :nomatch, do: nil, else: decoded_model(body)
  end

  defp decoded_model(body) do
    case Jason.decode(body) do
      {:ok, %{"model" => m}} when is_binary(m) -> m
      _ -> nil
    end
  end

  @doc """
  The body Z.ai gets: unchanged, except its model becomes `zai_model/1`: a
  `[1m]` suffix comes off (Claude Code's own marker, which opts a session into
  a 1M window; Z.ai's ids have no such suffix), and an aliased model is renamed
  (glm-5.3 is sent as glm-5.4). Model-first bodies are edited in place, byte
  for byte otherwise; any other body is re-encoded with its key order kept.
  """
  def body(body, model) do
    case zai_model(model) do
      ^model -> body
      target -> rewrite_model(body, model, target)
    end
  end

  @doc "The model id Z.ai is sent for the seat's `model`: `[1m]` off, then the alias, if any."
  def zai_model(model) do
    base = Regex.replace(@one_m, model, "")

    Map.get(
      Application.get_env(:claudiverse_server, :zai_model_aliases, @zai_aliases),
      base,
      base
    )
  end

  @doc """
  `body` with its top-level model `model` replaced by `target`: in place when
  the model is the body's first key (byte for byte otherwise), else
  re-encoded with its key order kept. Proxy.OpencodeGo uses it to name
  OpenCode Go's model ids.
  """
  def rewrite_model(body, model, target) do
    head = @prefix <> model <> "\""

    case body do
      <<^head::binary-size(byte_size(head)), rest::binary>> -> @prefix <> target <> "\"" <> rest
      _ -> reencode(body, target)
    end
  end

  defp reencode(body, bare) do
    body
    |> Jason.decode!(objects: :ordered_objects)
    |> put_in(["model"], bare)
    |> Jason.encode!()
  end

  @doc """
  The headers Z.ai gets, from the seat's (hop-by-hop and claudiverse headers
  already gone):

  - `authorization` and `x-api-key` are DROPPED: they hold the seat's Anthropic
    credential (its own OAuth token, or the `cv-pool` placeholder), which must
    never reach a third party;
  - `authorization: Bearer <key>` is ADDED: how Z.ai reads a key on its
    Anthropic endpoint (`ANTHROPIC_AUTH_TOKEN`, as the XPS 13 GLM runners
    send it, measured working 2026-11-06);
  - `anthropic-beta` loses its `oauth-*` flags, which Claude Code sends only
    because the seat logs in by OAuth; the rest stay as Claude Code sends them
    to Z.ai when it talks to it directly;
  - everything else passes as it came.
  """
  def upstream_headers(headers, secret),
    do: without_credentials(headers) ++ [{"authorization", "Bearer " <> secret}]

  @doc """
  The seat's headers less its Anthropic credential (`authorization`,
  `x-api-key`) and the `oauth-*` betas, which no third party is to see
  (`upstream_headers/2`; Proxy.OpencodeGo builds on it too).
  """
  def without_credentials(headers) do
    kept =
      for {k, v} <- headers, k not in ["authorization", "x-api-key"], reduce: [] do
        acc ->
          if k == "anthropic-beta" do
            case without_oauth(v) do
              "" -> acc
              betas -> [{k, betas} | acc]
            end
          else
            [{k, v} | acc]
          end
      end

    Enum.reverse(kept)
  end

  defp without_oauth(betas) do
    betas
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "oauth-")))
    |> Enum.join(",")
  end

  # Z.ai's Coding Plan, spent. Measured on the plan (pi seat's failover.ts):
  #   2026-10-25  429 {"code":"1308","message":"Usage limit reached for 5 hour. Your limit will reset at 2026-10-26 09:12:34"}
  #   2026-10-28  429 {"code":"1310","message":"Weekly/Monthly Limit Exhausted. Your limit will reset at 2026-11-02 16:08:37"}
  # The Anthropic-compatible endpoint may carry the code as the error's "type"
  # (agent/tools/cv-quota.mjs reads both). 1309 is matched as cv-quota does.
  @spent_code ~r/"(?:code|type)"\s*:\s*"?(13(?:08|09|10)|1113)"?/
  @spent_text ~r/usage limit reached|limit exhausted|limit will reset/i
  @reset_at ~r/reset at (\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2}):(\d{2})/i
  # Z.ai names its reset in Beijing time: the 1308 above lifted at 02:12 CET,
  # and 1310's matched the 2026-11-02T08:08:37Z of Z.ai's usage endpoint.
  @beijing_s 8 * 3600

  @doc """
  Whether a 429 body from Z.ai says the plan is spent (not a passing rate
  limit): `{:spent, window, resets_at}` (window "5h", "week" or nil; resets_at
  a UTC DateTime or nil), else nil.
  """
  def plan_spent(raw) when is_binary(raw) do
    code =
      case Regex.run(@spent_code, raw) do
        [_, c] -> c
        _ -> nil
      end

    if code || Regex.match?(@spent_text, raw), do: {:spent, window(code, raw), reset_at(raw)}
  end

  def plan_spent(_), do: nil

  @rate_code ~r/"(?:code|type)"\s*:\s*"?1302"?/
  @rate_text ~r/rate limit reached for requests/i

  @doc """
  Whether a Z.ai 429 is a PASSING request-rate limit (1302 "Rate limit reached
  for requests"), not a spent plan: the key is fine, it was asked too fast.
  MEASURED 2026-12-03 10–14Z, with all GLM on the one coding-plan key: 643 of
  1,745 glm-5.4 requests and 78 glm-5.3-flash ones came back 1302, mostly in
  bursts (stadia-an1: 203 of 239 in ten minutes). ProxyPlug sends such a
  request on to the next credential; the key is not marked.
  """
  def rate_limited?(raw) when is_binary(raw),
    do:
      is_nil(plan_spent(raw)) and (Regex.match?(@rate_code, raw) or Regex.match?(@rate_text, raw))

  def rate_limited?(_), do: false

  # 1113 "Insufficient balance": a balance key's prepaid money is used up.
  # It names no reset; the key is tried again in an hour (ZaiKeys).
  defp window("1113", _), do: "balance"
  defp window("1308", _), do: "5h"
  defp window("1310", _), do: "week"

  defp window(_, raw) do
    cond do
      raw =~ ~r/\b5 ?h(?:ours?)?\b/i -> "5h"
      raw =~ ~r/\bweek/i -> "week"
      true -> nil
    end
  end

  defp reset_at(raw) do
    with [_ | parts] <- Regex.run(@reset_at, raw),
         [y, mo, d, h, mi, s] = Enum.map(parts, &String.to_integer/1),
         {:ok, naive} <- NaiveDateTime.new(y, mo, d, h, mi, s) do
      naive |> DateTime.from_naive!("Etc/UTC") |> DateTime.add(-@beijing_s, :second)
    else
      _ -> nil
    end
  end

  @doc """
  What a seat is told when the plan is spent. Status 429 in the API's shape;
  the wording carries what agent/tools/cv-quota.mjs looks for in a worker's
  transcript ("usage limit reached", "limit will reset at <Beijing time>"),
  so a runner on --zai-quota reads a refusal from here as it reads Z.ai's own.
  """
  def spent_message(label, window, resets_at) do
    which =
      case window do
        "balance" -> "its prepaid balance is used up; add funds on Z.ai"
        nil -> "its credits are spent"
        w -> "its #{w} window is spent"
      end

    "cv-proxy: usage limit reached on the Z.ai Coding Plan (key #{inspect(label)}): #{which}. #{reset_sentence(resets_at, "Z.ai did not say when it resets.")}"
  end

  @doc """
  "Your limit will reset at <Beijing time> (UTC+8), <UTC>." for `resets_at`,
  or `unknown` when it is nil. Beijing time first, as cv-quota.mjs reads
  Z.ai's own; any provider's refusal from the proxy says it this way.
  """
  def reset_sentence(%DateTime{} = at, _unknown) do
    beijing = at |> DateTime.add(@beijing_s, :second) |> Calendar.strftime("%Y-%m-%d %H:%M:%S")

    "Your limit will reset at #{beijing} (UTC+8), #{at |> DateTime.truncate(:second) |> DateTime.to_iso8601()}."
  end

  def reset_sentence(nil, unknown), do: unknown
end
