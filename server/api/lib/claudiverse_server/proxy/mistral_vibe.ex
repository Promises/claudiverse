defmodule ClaudiverseServer.Proxy.MistralVibe do
  @moduledoc """
  The Vibe credential: the operator's signed-in Mistral Vibe OIDC session as
  a GLM credential (zai_keys provider "vibe"), whose requests draw on the
  $300 "Vibe & Studio" allowance instead of the $30 API one — port of the
  operator's mistral-cc-proxy (~/Documents/projects/mistral-cc-proxy,
  2026-11-26; its README is docs/reference/server/vibe-oidc.md).

  The routing switch is the body's `metadata.call_source: "vibe_code"`:
  MEASURED (mistral-cc-proxy README, verified by per-request budget deltas)
  an ID-token request without it falls back to the $30 API allowance, with it
  the request bills Vibe.

  The token bundle lives encrypted in the zai_keys row (`oidc`); there is no
  macOS keychain on the server. The issuer rotates the refresh token on
  EVERY grant and keeps only a grace window for the old one, so a refresh is
  one serialized step per credential: a :global lock keyed on the row, a
  re-read inside it, and the new bundle written before the lock is dropped
  (below).

  Translation mirrors the port's src/translate.js and src/stream.js, which
  mirror the Vibe CLI 3.1.4's adapters/mistral.py.
  """
  require Logger
  alias ClaudiverseServer.Repo
  alias ClaudiverseServer.AnthropicAuths.Vault
  alias ClaudiverseServer.Zai.Key

  @aad "zai_keys.v1"
  @vibe_cli "3.1.4"
  # MEASURED: an ID token lives ~15 min; refresh 30 s before it expires.
  @fresh_margin_s 30

  # The same override Proxy.Mistral.budget/0 reads, so tests serve a local plug.
  defp api,
    do: Application.get_env(:claudiverse_server, :mistral_api_url, "https://api.mistral.ai")

  # --- the bundle -----------------------------------------------------------

  # jf: the guard would need Access.get; the plain checks below suffice.

  @doc "The row's decrypted bundle, or nil (none stored, or it does not decrypt)."
  def bundle(%Key{provider: "vibe", oidc: ct}) when is_binary(ct) do
    case Vault.decrypt(ct, @aad) do
      %{} = b ->
        b

      # decrypt answers the plaintext string; the bundle is its JSON.
      s when is_binary(s) ->
        case Jason.decode(s) do
          {:ok, %{} = b} -> b
          _ -> nil
        end

      _ ->
        nil
    end
  end

  def bundle(_), do: nil

  defp encode_bundle(b), do: Vault.encrypt(Jason.encode!(b), @aad)

  @doc "Store a bundle from the operator's `vibe` sign-in (the row's new secret)."
  def store_bundle!(%Key{} = k, b) do
    k
    |> Ecto.Changeset.change(%{
      oidc: encode_bundle(b),
      status: "ok",
      last_error: nil,
      checked_at: now()
    })
    |> Repo.update!()
  end

  @doc "Seconds the stored ID token is still good for (:expired when it is not)."
  def fresh_for(%Key{} = k) do
    case bundle(k) do
      %{"id_token_expires_at" => exp} when is_number(exp) ->
        for = round(exp - System.os_time(:second))
        if for > @fresh_margin_s, do: {:ok, for}, else: :expired

      _ ->
        :expired
    end
  end

  # --- the refresh, serialized ---------------------------------------------

  @doc """
  A current ID token for the row's stored session: the stored one when it is
  still fresh, else a refresh. Serialized on a :global lock per row (below).
  """
  def id_token(%Key{} = k), do: id_token(k, System.os_time(:second))

  def id_token(%Key{} = k, now_s) do
    case fresh_for(k) do
      {:ok, _} -> {:ok, bundle(k)["id_token"]}
      :expired -> refresh_locked(k, now_s)
    end
  end

  defp refresh_locked(%Key{provider: "vibe"} = k, now_s) do
    # :global (proven 2026-11-26, OTP 28): set_lock(Id, Nodes, Retries) with
    # Id = {resource, self()} — the requester rides IN the id — Nodes a node
    # list, and Retries 40: a caller that loses the race waits for the leader, then finds the row fresh.
    # The lock dies with the global server's holder on a node down, so a
    # crashed refresh cannot wedge the credential.
    lock = {{:mistral_vibe_refresh, k.id}, self()}

    if :global.set_lock(lock, [node()], 40) do
      try do
        # A concurrent refresh may have landed between our read and the lock:
        # re-read, and serve it when it is fresh now.
        k2 = Repo.reload!(k)

        case fresh_for(k2) do
          {:ok, _} ->
            {:ok, bundle(k2)["id_token"]}

          :expired ->
            refresh_once(k2, now_s)
        end
      after
        :global.del_lock(lock, [node()])
      end
    else
      {:error, "another refresh of this credential is running"}
    end
  end

  defp refresh_once(%Key{} = k, now_s) do
    b = bundle(k)

    # with, not a raise: an issuer that is down or slow must reach the caller
    # as {:error, _} so the proxy falls through to the next credential (it
    # raised before 2026-11-26 and the seat got a 500).
    case with({:ok, meta} <- discover(b["issuer"]), do: token_endpoint(meta, b)) do
      {:ok, raw} ->
        # Nothing between the grant and the write may raise: the issuer has
        # retired the old refresh token already, and only this row holds the
        # new one. Map.merge (not %{b | ..}) and a non-raising expiry.
        new_b =
          Map.merge(b, %{
            "id_token" => raw["id_token"],
            "access_token" => raw["access_token"] || b["access_token"],
            # Rotated on every grant; keep the old one only if withheld.
            "refresh_token" => raw["refresh_token"] || b["refresh_token"],
            "expires_at" => now_s + (raw["expires_in"] || 3600),
            "id_token_expires_at" => jwt_exp(raw["id_token"]) || now_s + 840
          })

        # Persist BEFORE serving: a crash here would leave the dead old token
        # in the row, and the issuer has already retired its refresh token.
        k2 = store_bundle!(k, new_b)

        Logger.info(
          "mistral_vibe: credential #{k.id} refreshed (id token good #{fresh_for_str(k2)})"
        )

        {:ok, new_b["id_token"]}

      {:error, why} ->
        # invalid_grant: the session is dead; the operator signs in again.
        dead = String.contains?(why, "invalid_grant")

        k
        |> Ecto.Changeset.change(%{
          status: if(dead, do: "unauthorized", else: "error"),
          last_error: why,
          checked_at: now()
        })
        |> Repo.update!()

        {:error, why}
    end
  end

  defp fresh_for_str(k) do
    case fresh_for(k) do
      {:ok, s} -> "#{s}s"
      :expired -> "not at all"
    end
  end

  # --- OIDC ----------------------------------------------------------------

  @doc "The issuer's OpenID configuration (GET /.well-known/openid-configuration): `{:ok, meta}` or `{:error, sentence}`, never a raise."
  def discover(issuer) when is_binary(issuer) do
    case request(
           :get,
           issuer <> "/.well-known/openid-configuration",
           [{"accept", "application/json"}],
           nil
         ) do
      {:ok, %{status: 200, body: %{"token_endpoint" => _} = meta}} -> {:ok, meta}
      {:ok, %{status: s}} -> {:error, "the issuer's discovery answered #{s}"}
      # request/4 gives the reason as a string already.
      {:error, why} -> {:error, "the issuer could not be reached: #{why}"}
    end
  end

  def discover(_), do: {:error, "the stored session names no issuer"}

  defp token_endpoint(meta, b) do
    body =
      URI.encode_query(%{
        "grant_type" => "refresh_token",
        "refresh_token" => b["refresh_token"],
        "client_id" => b["client_id"]
      })

    case request(
           :post,
           meta["token_endpoint"],
           [
             {"content-type", "application/x-www-form-urlencoded"},
             {"accept", "application/json"}
           ],
           body
         ) do
      {:ok, %{status: 200, body: raw}} ->
        # The answer holds tokens: it is decoded, never put in an error.
        case Jason.decode(raw) do
          {:ok, %{"id_token" => _} = tokens} -> {:ok, tokens}
          _ -> {:error, "the issuer answered 200 without an id_token"}
        end

      {:ok, %{status: s, body: raw}} ->
        {:error, "refresh failed: #{s} #{issuer_error(raw)}"}

      {:error, e} ->
        {:error, e}
    end
  end

  # The issuer's own error fields only (RFC 6749 §5.2): never the whole body.
  defp issuer_error(raw) do
    case Jason.decode(raw) do
      {:ok, %{"error" => e} = m} when is_binary(e) ->
        d =
          if is_binary(m["error_description"]),
            do: ": " <> String.slice(m["error_description"], 0, 160),
            else: ""

        e <> d

      _ ->
        ""
    end
  end

  defp jwt_exp(token) do
    {payload, _} = decode_jwt(token)
    if is_number(payload["exp"]), do: payload["exp"]
  rescue
    _ -> nil
  end

  @doc "A JWT's {payload, header}; the payloads here carry exp, iss, aud."
  def decode_jwt(token) when is_binary(token) do
    case String.split(token, ".") do
      [h, p | _] ->
        payload = Jason.decode!(Base.url_decode64!(p, padding: false))
        header = Jason.decode!(Base.url_decode64!(h, padding: false))
        {payload, header}

      _ ->
        raise "not a JWT"
    end
  end

  @finch ClaudiverseServer.Zai.Finch

  # Finch, the GitHub.Client/Mistral.budget way: {:ok, %{status, headers
  # (lowercase names), body (decoded JSON for GET, binary for POST)}}.
  defp request(:post, url, headers, body) do
    Finch.build(:post, url, headers, body)
    |> Finch.request(@finch, receive_timeout: 300_000)
    |> case do
      {:ok, %Finch.Response{status: status, headers: hs, body: body}} ->
        {:ok,
         %{
           status: status,
           headers: Map.new(hs, fn {k, v} -> {String.downcase(k), v} end),
           body: body
         }}

      {:error, e} ->
        {:error, Exception.message(e)}
    end
  end

  defp request(:get, url, headers, _) do
    Finch.build(:get, url, headers)
    |> Finch.request(@finch, receive_timeout: 15_000)
    |> case do
      {:ok, %Finch.Response{status: status, headers: hs, body: body}} ->
        {:ok,
         %{
           status: status,
           headers: Map.new(hs, fn {k, v} -> {String.downcase(k), v} end),
           body: decode(body)
         }}

      {:error, e} ->
        {:error, Exception.message(e)}
    end
  end

  defp decode(raw) do
    case Jason.decode(raw) do
      {:ok, v} -> v
      _ -> raw
    end
  end

  def headers(%{} = b) do
    tenant = b["tenant"] || %{}
    org = tenant["organization_id"]

    if org in [nil, ""] do
      {:error, "no organization id: tenant not discovered"}
    else
      hs = [{"authorization", "Bearer " <> b["id_token"]}, {"x-external-organization-id", org}]

      case tenant["workspace_id"] do
        wid when wid in [nil, ""] -> {:ok, hs}
        wid -> {:ok, hs ++ [{"x-external-workspace-id", wid}]}
      end
    end
  end

  # --- translation: Anthropic -> Mistral -----------------------------------

  # Seat model id -> the id Mistral actually hosts (deploy/litellm.yaml,
  # measured 2026-11-23); anything else passes through.
  @hosted %{
    "glm-5.3" => "zai-glm-5-3",
    "glm-5.3-flash" => "zai-glm-5-3-flash",
    # Listed for the account keys 2026-12-03. A seat that asks for glm-5.4 by
    # name could only be served by Z.ai until then, so its requests were
    # refused, not failed over, when Z.ai's 5h window was spent (steamos,
    # 18:17Z). The credentials' `models` lists name glm-5.4 too.
    "glm-5.4" => "zai-glm-5-4",
    "deepseek-v4.1-flash" => "deepseek-v4-1-flash-1017"
  }

  @doc "The body Mistral's /v1/chat/completions gets for an Anthropic request."
  def body(body, model) do
    model =
      model
      |> then(&Regex.replace(~r/\[1m\]\z/i, &1, ""))
      |> then(&Map.get(@hosted, &1, &1))

    b = anthropic_to_mistral(body, model)
    # The routing switch to the Vibe allowance (see the moduledoc), and the
    # session id the x-affinity header carries.
    # Only these two: Claude Code's own metadata (user_id: its Anthropic
    # account uuid and device id) is none of Mistral's business.
    Map.put(b, "metadata", %{"call_source" => "vibe_code", "session_id" => session_id(body)})
  end

  @doc """
  The conversation's id for Mistral's `x-affinity` header, which (as for the
  Vibe CLI, one UUID per conversation) keeps a conversation's turns on the
  backend that holds its prompt cache. STABLE across a conversation's turns:
  until 2026-11-26 a fresh UUID was minted for every Claude Code request,
  which can only defeat that cache. From, in order: `metadata.session_id`;
  the `session_id` in Claude Code's `metadata.user_id` JSON; else a hash of
  the conversation's opening (its system prompt and first message), which
  every later turn of it repeats.
  """
  def session_id(%{"metadata" => %{"session_id" => s}}) when is_binary(s) and s != "", do: s

  def session_id(%{"metadata" => %{"user_id" => uid}} = body) when is_binary(uid) do
    case Jason.decode(uid) do
      {:ok, %{"session_id" => s}} when is_binary(s) and s != "" -> s
      _ -> opening_hash(body)
    end
  end

  def session_id(body), do: opening_hash(body)

  defp opening_hash(body) when is_map(body) do
    opening = [body["system"], List.first(body["messages"] || [])]
    hash = :crypto.hash(:sha256, :erlang.term_to_binary(opening)) |> Base.encode16(case: :lower)
    # UUID-shaped, as the CLI sends.
    <<a::binary-8, b::binary-4, c::binary-4, d::binary-4, e::binary-12, _::binary>> = hash
    Enum.join([a, b, c, d, e], "-")
  end

  defp opening_hash(_), do: opening_hash(%{})

  defp anthropic_to_mistral(body, model) do
    %{
      "model" => model,
      "messages" => system_to_messages(body["system"], body["messages"] || []),
      "stream" => body["stream"] == true,
      "max_tokens" => body["max_tokens"] || 8192,
      "metadata" => %{}
    }
    |> maybe_put("temperature", body["temperature"])
    |> maybe_put("top_p", body["top_p"])
    |> tools(body["tools"], body["tool_choice"])
    |> stream_options(body["stream"] == true)
    |> thinking(body["thinking"])
  end

  defp maybe_put(b, _, nil), do: b
  defp maybe_put(b, k, v), do: Map.put(b, k, v)

  defp tools(b, nil, _), do: b
  defp tools(b, [], _), do: b

  defp tools(b, ts, choice) do
    b
    |> Map.put("tools", Enum.map(ts, &tool(&1)))
    |> Map.put("parallel_tool_calls", true)
    # Left off when the request names none: Mistral rejects a null
    # tool_choice (422, enum), and Claude Code sends tools without one
    # (MEASURED 2026-11-26, a real 2.1.329 turn through the Vibe credential).
    |> maybe_put("tool_choice", tool_choice(choice))
  end

  defp tool(%{"name" => n} = t),
    do: %{
      "type" => "function",
      "function" => %{
        "name" => n,
        "description" => t["description"] || "",
        "parameters" => t["input_schema"] || %{"type" => "object", "properties" => %{}}
      }
    }

  defp tool_choice(nil), do: nil
  defp tool_choice(%{"type" => "auto"}), do: "auto"
  defp tool_choice(%{"type" => "any"}), do: "required"
  defp tool_choice(%{"type" => "none"}), do: "none"

  defp tool_choice(%{"type" => "tool", "name" => n}),
    do: %{"type" => "function", "function" => %{"name" => n}}

  defp tool_choice(_), do: nil

  defp stream_options(b, true),
    do: Map.put(b, "stream_options", %{"include_usage" => true, "stream_tool_calls" => true})

  defp stream_options(b, false), do: b

  # thinking: Anthropic sends {type: enabled, budget_tokens}; Mistral takes
  # reasoning_effort (the CLI sends "high"). Anything else (disabled) is left off.
  defp thinking(b, %{"type" => "enabled"}), do: Map.put(b, "reasoning_effort", "high")
  defp thinking(b, _), do: b

  defp system_to_messages(nil, msgs), do: Enum.flat_map(msgs, &message/1)

  # MEASURED live 2026-11-26 (Claude Code 2.1.329): besides the top-level
  # `system`, it puts a role:"system" MESSAGE in `messages` (the environment
  # block, content blocks with cache_control). Mistral takes a system message
  # only with a string, and one up front: every system text, top-level or in
  # the conversation, is folded into the single leading system message.
  defp system_to_messages(system, msgs) do
    {sys_msgs, rest} = Enum.split_with(msgs, &(&1["role"] == "system"))

    text =
      [system_text(system) | Enum.map(sys_msgs, &system_text(&1["content"]))]
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n\n")

    if(text == "", do: [], else: [%{"role" => "system", "content" => text}]) ++
      Enum.flat_map(rest, &message/1)
  end

  defp system_text(text) when is_binary(text), do: text

  defp system_text(blocks) when is_list(blocks),
    do: blocks |> Enum.filter(&(&1["type"] == "text")) |> Enum.map_join("\n\n", & &1["text"])

  defp system_text(_), do: ""

  # One Anthropic message -> one or more Mistral messages. Tool results (in a
  # user message) become role:"tool" messages, and any text/images ride along
  # in a user message behind them (as Claude Code actually sends).
  defp message(%{"role" => "user", "content" => content}) when is_binary(content),
    do: [%{"role" => "user", "content" => content}]

  # An assistant turn: text and tool_use become one assistant message;
  # thinking blocks (and anything else) are dropped on replay, as the port
  # does. MEASURED live 2026-11-26: this clause did not exist, the user-block
  # translation ran on assistant blocks too and raised on `thinking`.
  defp message(%{"role" => "assistant", "content" => content}) when is_list(content),
    do: [assistant(content)]

  defp message(%{"role" => "user", "content" => content}) when is_list(content) do
    {tool_msgs, rest} =
      Enum.reduce(content, {[], []}, fn
        %{"type" => "tool_result"} = tr, {out, rest} ->
          text = tool_result_text(tr)

          {out ++
             [
               %{
                 "role" => "tool",
                 "tool_call_id" => tr["tool_use_id"],
                 "name" => tr["name"] || "tool",
                 "content" => text
               }
             ], rest}

        block, {out, rest} ->
          {out, rest ++ [block]}
      end)

    user =
      if(rest == [],
        do: [],
        else: [%{"role" => "user", "content" => Enum.map(rest, &content_block/1)}]
      )

    tool_msgs ++ user
  end

  defp message(%{"role" => role, "content" => content})
       when role == "assistant" and is_binary(content),
       do: [%{"role" => "assistant", "content" => content}]

  defp message(m), do: [%{"role" => m["role"], "content" => m["content"]}]

  # mistral-cc-proxy src/translate.js: text parts joined, images become
  # "[Image]" (the API drops them), an error result is marked.
  defp tool_result_text(tr) do
    text =
      case tr["content"] do
        c when is_binary(c) ->
          c

        c when is_list(c) ->
          joined =
            c
            |> Enum.map(&((&1["type"] == "text" && &1["text"]) || "[non-text]"))
            |> Enum.join("\n\n")

          if Enum.any?(c, &(&1["type"] == "image")), do: joined <> "\n\n[Image]", else: joined

        _ ->
          ""
      end

    if tr["is_error"] == true, do: "[ERROR] " <> text, else: text
  end

  defp assistant(content) do
    {text_parts, tool_calls} =
      Enum.reduce(content, {[], []}, fn
        %{"type" => "text", "text" => t}, {ts, cs} when is_binary(t) and t != "" ->
          {ts ++ [t], cs}

        %{"type" => "tool_use", "id" => id, "name" => n, "input" => input}, {ts, cs} ->
          {ts,
           cs ++
             [
               %{
                 "id" => id,
                 "type" => "function",
                 "function" => %{"name" => n, "arguments" => Jason.encode!(input || {})}
               }
             ]}

        # Mistral accepts thinking on replay per its CLI; the port leaves it
        # out and the models work fine without it.
        _, acc ->
          acc
      end)

    %{"role" => "assistant", "content" => Enum.join(text_parts, "\n\n")}
    |> maybe_put("tool_calls", if(tool_calls != [], do: tool_calls))
  end

  defp content_block(%{"type" => "text", "text" => t}), do: %{"type" => "text", "text" => t || ""}

  defp content_block(%{
         "type" => "image",
         "source" => %{"type" => "base64", "media_type" => mt, "data" => d}
       }),
       do: %{"type" => "image_url", "image_url" => %{"url" => "data:#{mt};base64,#{d}"}}

  defp content_block(b), do: raise("unsupported content block: #{b["type"]}")

  # --- translation: Mistral -> Anthropic (non-streaming) -------------------

  @doc "The Anthropic message an answer's non-streaming body becomes."
  def answer(mistral_body, request_model) do
    choice = Enum.at(mistral_body["choices"] || [], 0) || %{}
    msg = choice["message"] || %{}
    tool_calls = msg["tool_calls"] || []

    content = answer_content(msg["content"], tool_calls)

    %{
      "id" => "msg_" |> answer_id(mistral_body["id"]),
      "type" => "message",
      "role" => "assistant",
      "model" => request_model,
      "content" => content,
      "stop_reason" => stop_reason(choice["finish_reason"], tool_calls != []),
      "stop_sequence" => nil,
      "usage" => usage(mistral_body["usage"])
    }
  end

  # Anthropic counts cached prompt tokens apart from input_tokens; Mistral
  # reports them inside prompt_tokens, as prompt_tokens_details.cached_tokens
  # (what the Vibe CLI 3.1.4 reads and prices at its cached rate).
  defp usage(u) when is_map(u) do
    prompt = u["prompt_tokens"] || 0
    cached = min(get_in(u, ["prompt_tokens_details", "cached_tokens"]) || 0, prompt)

    %{
      "input_tokens" => prompt - cached,
      "cache_read_input_tokens" => cached,
      "cache_creation_input_tokens" => 0,
      "output_tokens" => u["completion_tokens"] || 0
    }
  end

  defp usage(_), do: usage(%{})

  defp answer_id(fallback, raw) do
    (raw && String.replace(raw, ~r/[^a-zA-Z0-9]/, "")) || fallback ||
      Integer.to_string(System.unique_integer([:positive]))
  end

  defp answer_content(mistral_content, tool_calls) do
    text = text_of(mistral_content)

    cs =
      for c <- tool_calls do
        %{
          "type" => "tool_use",
          "id" => c["id"] || "toolu_" <> Integer.to_string(System.unique_integer([:positive])),
          "name" => c["function"]["name"],
          "input" => safe_parse(c["function"]["arguments"])
        }
      end

    case if(text == "", do: [], else: [%{"type" => "text", "text" => text}]) ++ cs do
      [] -> [%{"type" => "text", "text" => ""}]
      blocks -> blocks
    end
  end

  defp text_of(c) when is_binary(c), do: c

  defp text_of(c) when is_list(c),
    do: c |> Enum.filter(&(&1["type"] == "text")) |> Enum.map(& &1["text"]) |> Enum.join("")

  defp text_of(_), do: ""

  defp safe_parse(json) do
    case Jason.decode(json || "") do
      {:ok, v} when is_map(v) -> v
      _ -> %{"_raw" => json}
    end
  end

  defp stop_reason("length", _), do: "max_tokens"
  defp stop_reason(_, true), do: "tool_use"
  defp stop_reason(_, _), do: "end_turn"

  @doc """
  This credential's OWN allowances (`GET /v1/billing/budget` read with its
  signed-in session, as the Vibe CLI 3.1.4 reads them), as
  Proxy.Mistral.budget_windows/1 gives them. Until 2026-11-27 a Vibe
  credential's windows were read with the server's API key, which belongs to
  ONE account: a second Vibe account (vibe-2) showed the first one's spend,
  and would have been stopped by it.
  """
  def budget(%Key{} = k) do
    with %{} = b <- bundle(k) || {:error, "its stored session does not decrypt"},
         {:ok, token} <- id_token(k),
         {:ok, b} <- with_tenant(k, Map.put(b, "id_token", token), token),
         {:ok, hs} <- headers(b) do
      headers = hs ++ [{"accept", "application/json"}, {"user-agent", "mistral-client-python/Mistral-Vibe/#{@vibe_cli}"}]

      case Finch.request(Finch.build(:get, api() <> "/v1/billing/budget", headers), @finch, receive_timeout: 15_000) do
        {:ok, %Finch.Response{status: 200, body: raw}} -> ClaudiverseServer.Proxy.Mistral.budget_windows(raw)
        {:ok, %Finch.Response{status: s}} -> {:error, "Mistral's billing endpoint answered #{s} to this session"}
        {:error, e} -> {:error, "Mistral's billing endpoint could not be reached: #{Exception.message(e)}"}
      end
    end
  end

  # --- the upstream call ----------------------------------------------------

  @doc """
  The whole ask: token -> headers -> POST /v1/chat/completions, with the Vibe
  metadata. {:ok, %{status, headers, body}} for a finished answer; a stream's
  Req.Stream passes through (the caller's job).
  """
  # The proxy holds a lease (ZaiKeys: %{id, label, provider, ...}), not the
  # row: load it. `request` is the seat's raw body (a binary) or a decoded map.
  # A mistral credential with its OWN API key (2026-11-27): the same
  # translation, sent with the key. No call_source: an API key draws on the
  # account's $30 API allowance whatever the body says (measured 2026-11-25).
  def ask(%{provider: "mistral", direct: true, secret: key}, request, model) when is_binary(key) do
    with {:ok, decoded} <- decode_request(request),
         {:ok, payload} <- translate(decoded, model) do
      payload = Map.delete(payload, "metadata")

      headers = [
        {"authorization", "Bearer " <> key},
        {"content-type", "application/json"},
        {"accept", "application/json"},
        {"user-agent", "mistral-client-python/Mistral-Vibe/#{@vibe_cli}"},
        {"x-affinity", session_id(decoded)}
      ]

      Finch.build(:post, api() <> "/v1/chat/completions", headers, Jason.encode!(payload))
      |> Finch.request(@finch, receive_timeout: 300_000)
      |> case do
        {:ok, %Finch.Response{status: s, headers: hs, body: body}} ->
          {:ok, %{status: s, headers: Map.new(hs, fn {k, v} -> {String.downcase(k), v} end), body: body}}

        {:error, e} ->
          {:error, Exception.message(e)}
      end
    end
  end

  def ask(%{id: id, provider: "vibe"} = lease, request, model) when not is_struct(lease),
    do: ask(Repo.get!(Key, id), request, model)

  def ask(%Key{} = k, request, model) do
    # Translate first: a request Vibe cannot take fails before any refresh, as
    # an {:error, _} the proxy answers elsewhere, never as a raise (a 500).
    with {:ok, decoded} <- decode_request(request),
         {:ok, payload} <- translate(decoded, model),
         %{} = b <- bundle(k) || {:error, "its stored session does not decrypt"},
         {:ok, token} <- id_token(k),
         {:ok, b} <- with_tenant(k, Map.put(b, "id_token", token), token),
         {:ok, hs} <- headers(b) do
      headers =
        hs ++
          [
            {"content-type", "application/json"},
            {"accept", if(payload["stream"], do: "text/event-stream", else: "application/json")},
            {"user-agent", "mistral-client-python/Mistral-Vibe/#{@vibe_cli}"},
            {"x-affinity", payload["metadata"]["session_id"]}
          ]

      Finch.build(:post, api() <> "/v1/chat/completions", headers, Jason.encode!(payload))
      |> Finch.request(@finch, receive_timeout: 300_000)
      |> case do
        {:ok, %Finch.Response{status: s, headers: hs, body: body}} ->
          {:ok,
           %{
             status: s,
             headers: Map.new(hs, fn {k, v} -> {String.downcase(k), v} end),
             body: body
           }}

        {:error, e} ->
          {:error, Exception.message(e)}
      end
    end
  end

  @doc """
  Whether a 429 body is Mistral's SHORT rate limit: the account's tokens per
  minute or requests per second, which lifts within seconds, not a spent
  allowance (that is a 402). MEASURED 2026-12-07:
  `{"object":"error","message":"Rate limit exceeded","type":"rate_limited","param":null,"code":"1300"}`.
  """
  def rate_limited?(body) do
    case Jason.decode(to_string(body)) do
      {:ok, %{} = e} -> short_rate?(e) or short_rate?(e["error"])
      _ -> false
    end
  end

  defp short_rate?(%{} = e), do: e["type"] == "rate_limited" or to_string(e["code"]) == "1300"
  defp short_rate?(_), do: false

  @doc """
  The seat's request (raw body or decoded map) as an OpenAI chat/completions
  body for `upstream_model`, unstreamed and without the Vibe metadata: the
  same translation for an OpenAI-compatible upstream that is not Mistral
  (Proxy.Numes). {:ok, payload} or {:error, why}, never a raise.
  """
  def chat_payload(request, upstream_model) do
    with {:ok, decoded} <- decode_request(request),
         {:ok, payload} <- translate(decoded, upstream_model),
         do: {:ok, Map.delete(payload, "metadata")}
  end

  # Always non-streaming upstream: the proxy answers a streaming seat from the
  # finished answer (sse/1).
  defp translate(decoded, model) do
    {:ok, body(Map.put(decoded, "stream", false), model)}
  rescue
    e -> {:error, "this request cannot be translated: " <> Exception.message(e)}
  end

  defp decode_request(nil), do: {:ok, %{}}
  defp decode_request(%{} = m), do: {:ok, m}

  defp decode_request(raw) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, %{} = m} -> {:ok, m}
      _ -> {:error, "the request body is not a JSON object"}
    end
  end

  @doc "Whether the seat's request asked for a streamed answer."
  def wants_stream?(request) do
    case decode_request(request) do
      {:ok, %{"stream" => true}} -> true
      _ -> false
    end
  end

  @doc """
  An Anthropic message (answer/2) as the server-sent events a streaming seat
  reads: the same blocks, delivered whole. Mistral is asked without streaming,
  so the seat waits for the full answer and then gets it in one burst.
  """
  def sse(%{"content" => content} = m) do
    usage = m["usage"] || %{}

    start = %{
      "type" => "message_start",
      "message" => %{
        m
        | "content" => [],
          "stop_reason" => nil,
          "usage" => %{"input_tokens" => usage["input_tokens"] || 0, "output_tokens" => 0}
      }
    }

    blocks =
      content
      |> Enum.with_index()
      |> Enum.flat_map(fn {block, i} -> block_events(block, i) end)

    finish = [
      {"message_delta",
       %{
         "type" => "message_delta",
         "delta" => %{"stop_reason" => m["stop_reason"], "stop_sequence" => nil},
         "usage" => %{"output_tokens" => usage["output_tokens"] || 0}
       }},
      {"message_stop", %{"type" => "message_stop"}}
    ]

    [{"message_start", start} | blocks ++ finish]
    |> Enum.map(fn {event, data} ->
      ["event: ", event, "\ndata: ", Jason.encode!(data), "\n\n"]
    end)
  end

  defp block_events(%{"type" => "text", "text" => t}, i) do
    [
      {"content_block_start",
       %{
         "type" => "content_block_start",
         "index" => i,
         "content_block" => %{"type" => "text", "text" => ""}
       }},
      {"content_block_delta",
       %{
         "type" => "content_block_delta",
         "index" => i,
         "delta" => %{"type" => "text_delta", "text" => t}
       }},
      {"content_block_stop", %{"type" => "content_block_stop", "index" => i}}
    ]
  end

  defp block_events(%{"type" => "tool_use", "id" => id, "name" => name, "input" => input}, i) do
    [
      {"content_block_start",
       %{
         "type" => "content_block_start",
         "index" => i,
         "content_block" => %{"type" => "tool_use", "id" => id, "name" => name, "input" => %{}}
       }},
      {"content_block_delta",
       %{
         "type" => "content_block_delta",
         "index" => i,
         "delta" => %{"type" => "input_json_delta", "partial_json" => Jason.encode!(input)}
       }},
      {"content_block_stop", %{"type" => "content_block_stop", "index" => i}}
    ]
  end

  @doc """
  The tenant (organization and workspace) the ID token may act in, from the
  workspaces list the Vibe CLI itself reads. A fresh sign-in stores none: the
  CLI finds it on first use (mistral-cc-proxy src/oidc.js discoverWorkspace),
  and so must this. {:ok, %{"organization_id", "workspace_id"}} | {:error, why};
  an error names a status, never a body (it may hold a token).
  """
  def discover_tenant(id_token) do
    case request(
           :get,
           api() <> "/v1/users/me/workspaces?limit=100",
           [{"authorization", "Bearer " <> id_token}],
           nil
         ) do
      {:ok, %{status: 200, body: %{"workspaces" => [%{"organization_id" => org} = ws | _]}}}
      when is_binary(org) and org != "" ->
        {:ok, %{"organization_id" => org, "workspace_id" => ws["id"]}}

      {:ok, %{status: 200}} ->
        {:error, "the workspaces list had no workspace with an organization"}

      {:ok, %{status: s}} ->
        {:error, "the workspaces list answered #{s}"}

      {:error, e} ->
        {:error, "the workspaces list could not be read: #{e}"}
    end
  end

  # A bundle with no tenant (a fresh sign-in) gets one found, and kept. The
  # write is a read-modify-write of the row that holds the ONLY live refresh
  # token, so it runs under the refresh's own lock and on the row as it is NOW
  # (a caller's struct may predate a refresh: writing it back would restore a
  # refresh token the issuer has already retired).
  defp with_tenant(%Key{} = k, %{} = b, token) do
    if get_in(b, ["tenant", "organization_id"]) not in [nil, ""] do
      {:ok, b}
    else
      case discover_tenant(token) do
        {:ok, tenant} -> store_tenant(k, tenant, token)
        {:error, why} -> {:error, "no organization id and none could be discovered: #{why}"}
      end
    end
  end

  defp store_tenant(%Key{} = k, tenant, token) do
    lock = {{:mistral_vibe_refresh, k.id}, self()}

    if :global.set_lock(lock, [node()], 40) do
      try do
        fresh = Repo.reload!(k)
        nb = fresh |> bundle() |> Map.put("tenant", tenant)
        store_bundle!(fresh, nb)
        {:ok, Map.put(nb, "id_token", token)}
      after
        :global.del_lock(lock, [node()])
      end
    else
      {:error, "its session is being refreshed; try again"}
    end
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
