defmodule ClaudiverseServer.Proxy.Freebuff do
  @moduledoc """
  Freebuff (CodebuffAI's free CLI tier) as a GLM/DeepSeek credential: the
  free models of a signed-in CLI account, served through the freebuff shim
  (deploy/fbshim5.py, localhost, stateless auth). The account's authToken +
  device key live in the VAULT as the credential's secret (operator
  2026-12-07: "claudiverse should store the auth/refresh"); nothing here
  reads them except the shim header.

  ## What the shim does (measured that day, both accounts)

  - The eight-gate recipe (fbshim's): `x-freebuff-sse-gzip-recovery: 1`, the
    ai-sdk UA prefix, the Buffy preamble + current-date system message,
    `cost_mode: free`, `freebuff_multi_session: 1`, an admitted session's
    instance id, a live run id. Device signing happens in the shim.
  - Session admission per account+model, renewed on 428/409; the slot limit
    (5 an hour) is released before re-admitting.
  - Bidirectional tool translation (Write/Edit/Read/Bash/Glob/Grep to
    freebuff's write_file/str_replace/read_files/run_terminal_command/… and
    back), streaming SSE included.
  - Prompt-policy strikes: a 403 `prompt_policy_refused` from freebuff counts
    toward the ACCOUNT's day. The shim answers this same error with the
    account's strike count, and the proxy marks the credential spent for the
    rest of the day (a strike is not a passing condition).

  ## What this module does

  - `serves?/2`: a `freebuff` credential serves a model when the shim lists
    it (`models` on the credential, as `add_freebuff/4` reads them).
  - `ask/3`: the lease's secret (the JSON account bundle) rides the
    `x-fb-creds` header; the request body is the seat's Anthropic Messages,
    passed through untouched — the shim translates.
  - `strike?/1`: a 403 policy refusal (the credential is then marked spent
    until the next day; `spent_message/3` says when).
  - `models/1`: the shim's model list for a new credential (`add_freebuff`
    stores it so the lease can route; an unreadable shim is a refused add).
  """

  @finch ClaudiverseServer.Zai.Finch

  # Our seat model -> the shim's fb- alias, so stadia's runners reach freebuff
  # by the name they already run (operator 2026-12-07: "map"). Only names whose
  # fb- alias the account's models list holds are served (serves?/2).
  @alias %{"deepseek-v4.1-flash" => "fb-deepseek-v41-flash"}

  @doc "The shim's base URL (`:freebuff_shim_url`, localhost in production)."
  def api, do: Application.get_env(:claudiverse_server, :freebuff_shim_url, "http://127.0.0.1:8792")

  @doc "Whether an account bundle `secret` parses and names its token (the add form's probe)."
  def bundle?(secret) when is_binary(secret) do
    case Jason.decode(secret) do
      {:ok, %{"token" => t, "device_key" => %{"privateKey" => _}}} when is_binary(t) -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  @doc """
  The model list a new credential serves, read from the shim with the account
  bundle `secret`: the `fb-…` ids. `{:error, why}` when the shim is down or
  the bundle does not work — the add form refuses rather than store a
  credential that has never answered.
  """
  def models(secret) when is_binary(secret) do
    case Finch.build(:get, api() <> "/v1/models", [{"x-fb-creds", secret}])
         |> Finch.request(@finch, receive_timeout: 15_000) do
      {:ok, %Finch.Response{status: 200, body: body}} ->
        case Jason.decode(body) do
          {:ok, %{"data" => listed}} when is_list(listed) ->
            ids = for %{"id" => id} <- listed, is_binary(id), do: id
            if ids == [], do: {:error, "the shim listed no models"}, else: {:ok, ids}

          _ ->
            {:error, "the shim's model list was not a list"}
        end

      {:ok, %Finch.Response{status: s}} ->
        {:error, "the shim answered #{s} (is the account bundle right?)"}

      {:error, e} ->
        {:error, "the freebuff shim could not be reached: #{Exception.message(e)}"}
    end
  end

  @doc """
  Ask the shim for `request` (the seat's Anthropic Messages body, decoded or
  raw) as `model`, with lease `key` (Proxy.ZaiKeys): the account bundle rides
  `x-fb-creds`, the body passes through, the answer comes back as the seat's
  wire shape (the shim answers Anthropic Messages; a streaming seat gets SSE
  when the request streamed). `{:ok, %{status, headers, body}}` or
  `{:error, why}`.
  """
  def ask(%{secret: bundle}, request, model) when is_binary(bundle) do
    headers = [
      {"x-fb-creds", bundle},
      {"content-type", "application/json"},
      {"accept", "application/json"},
      {"user-agent", "claudiverse"}
    ]

    model = shim_model(model)

    body =
      case request do
        %{} = m -> Jason.encode!(Map.put(m, "model", model))
        raw when is_binary(raw) -> rewrite_model(raw, model)
      end

    case Finch.build(:post, api() <> "/v1/messages", headers, body)
         |> Finch.request(@finch, receive_timeout: 600_000) do
      {:ok, %Finch.Response{status: s, headers: hs, body: b}} ->
        {:ok, %{status: s, headers: Map.new(hs, fn {k, v} -> {String.downcase(k), v} end), body: b}}

      {:error, e} ->
        {:error, Exception.message(e)}
    end
  end

  def ask(_lease, _request, _model), do: {:error, "the freebuff credential has no account bundle"}

  @doc """
  A 403 that is a prompt-policy strike (the account, not the request): the
  shim answers `prompt_policy_refused` with the strike count. The credential
  is marked spent for the day; a strike never goes quietly to the next
  credential's request.
  """
  def strike?(403, body) do
    case Jason.decode(to_string(body)) do
      {:ok, %{"error" => "prompt_policy_refused"}} -> true
      _ -> false
    end
  end

  def strike?(_status, _body), do: false

  @doc """
  The model the shim is asked for: a mapped seat model (`@alias`, `[1m]`
  ignored) as its fb- alias; a seat's own `fb-…` name, or anything else, as it is.
  """
  def shim_model(model) when is_binary(model) do
    base = ClaudiverseServer.Zai.base_model(model)
    Map.get(@alias, base, model)
  end

  @doc "Whether a freebuff credential with `models` serves the seat's `model`: its fb- name, or a mapped one."
  def serves?(models, model) when is_list(models) and is_binary(model),
    do: ClaudiverseServer.Zai.base_model(model) in models or shim_model(model) in models

  def serves?(_models, _model), do: false

  @doc """
  Whether `seat` is a runner worker (`<slot>-t<task id>`): the only seats
  freebuff serves (operator 2026-12-07: "only for the runners in stadia"),
  never an interactive seat of the same fleet (stadia-orch, the lead). The
  rule is Proxy.ZaiKeys's, which applies it to omniroute too.
  """
  defdelegate runner?(seat), to: ClaudiverseServer.Proxy.ZaiKeys, as: :runner_worker?

  @doc """
  The usage and stop reason of an answer the shim sent, for the usage record:
  `{usage, stop_reason}`, usage in Anthropic's shape (input_tokens,
  output_tokens, cache_*). A JSON body carries them whole; a streamed one in
  `message_start` (input) and `message_delta` (output, stop reason). Anything
  unreadable gives `{%{}, nil}`: the request is still recorded.
  """
  def usage(body, "text/event-stream" <> _) do
    body
    |> to_string()
    |> String.split("\n")
    |> Enum.flat_map(fn
      "data:" <> json ->
        case Jason.decode(String.trim(json)) do
          {:ok, %{} = ev} -> [ev]
          _ -> []
        end

      _ ->
        []
    end)
    |> Enum.reduce({%{}, nil}, fn
      %{"type" => "message_start", "message" => %{"usage" => %{} = u}}, {acc, stop} -> {Map.merge(acc, u), stop}
      %{"type" => "message_delta"} = ev, {acc, stop} -> {Map.merge(acc, ev["usage"] || %{}), get_in(ev, ["delta", "stop_reason"]) || stop}
      _, acc -> acc
    end)
  end

  def usage(body, _type) do
    case Jason.decode(to_string(body)) do
      {:ok, %{} = m} -> {(is_map(m["usage"]) && m["usage"]) || %{}, m["stop_reason"]}
      _ -> {%{}, nil}
    end
  end

  # A raw body's top-level model, replaced in place when it is the first key
  # (Proxy.Glm's shape; the seat writes model-first), else re-encoded.
  defp rewrite_model(raw, model) do
    prefix = ~s({"model":")

    case raw do
      <<^prefix::binary-size(10), rest::binary>> ->
        case :binary.split(rest, "\"") do
          [_, tail] when byte_size(tail) > 0 -> prefix <> model <> "\"" <> tail
          _ -> encoded(raw, model)
        end

      _ ->
        encoded(raw, model)
    end
  end

  defp encoded(raw, model),
    do: raw |> Jason.decode!(objects: :ordered_objects) |> put_in(["model"], model) |> Jason.encode!()

  @doc """
  What a seat is told when the freebuff credential is struck: the account's
  policy strikes are done for the day. `resets_at` is local midnight of the
  next day (strikes reset at midnight, freebuff's own message).
  """
  def spent_message(label, "day", resets_at),
    do: spent_words(label, "hit its prompt-policy strike ceiling for the day (repeated or scripted-looking prompts; vary them)", resets_at, "midnight (freebuff resets strikes then)")

  def spent_message(label, _window, resets_at),
    do: spent_words(label, "is spent for now, and no other credential can take this request", resets_at, "later")

  defp spent_words(label, why, resets_at, when_nil) do
    "cv-proxy: freebuff account #{inspect(label)} #{why}; it is not asked again until " <>
      if(resets_at, do: DateTime.to_iso8601(resets_at), else: when_nil)
  end
end
