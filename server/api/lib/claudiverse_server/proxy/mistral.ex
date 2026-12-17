defmodule ClaudiverseServer.Proxy.Mistral do
  @moduledoc """
  Mistral models for Claude Code seats (`mistral-*`, `codestral-*`), the
  operator's Vibe Pro plan (2026-11-23). Mistral has no Anthropic-compatible
  endpoint, only its OpenAI-style chat completions, so a request goes to a
  LiteLLM gateway beside the server (compose service `litellm`,
  deploy/litellm.yaml), which takes Anthropic Messages at `/v1/messages`,
  translates them to Mistral and the answer back, streaming and tool calls
  included. LiteLLM holds the Mistral key; this server holds only LiteLLM's
  own key.

  The model a seat asks for is the LiteLLM `model_name` (deploy/litellm.yaml
  maps each to the Vibe plan's model). Claude Code's `[1m]` suffix comes off.

  Configured by `CV_LITELLM_URL` (http://litellm:4000) and `CV_LITELLM_KEY`
  (its master key), read at call time; with either unset a Mistral request is
  refused, saying so.
  """
  alias ClaudiverseServer.Proxy.Glm

  @mistral ~r/\A(mistral|codestral)-/
  @one_m ~r/\[1m\]\z/i

  @doc "Whether `model` goes to Mistral through LiteLLM."
  def mistral?(model) when is_binary(model), do: Regex.match?(@mistral, model)
  def mistral?(_), do: false

  @doc "LiteLLM's base URL and key, or nil when it is not configured."
  def upstream do
    url = Application.get_env(:claudiverse_server, :litellm_url) || System.get_env("CV_LITELLM_URL")
    key = Application.get_env(:claudiverse_server, :litellm_key) || System.get_env("CV_LITELLM_KEY")
    if url not in [nil, ""] and key not in [nil, ""], do: {String.trim_trailing(url, "/"), key}
  end

  @doc "The body LiteLLM gets: unchanged but for the `[1m]` suffix off the model."
  def body(body, model),
    do: if(Regex.match?(@one_m, model), do: Glm.rewrite_model(body, model, Regex.replace(@one_m, model, "")), else: body)

  @doc """
  LiteLLM's model_name for a GLM or DeepSeek model Mistral hosts
  (deploy/litellm.yaml): `glm-5.3[1m]` → `mistral-glm-5.3`.
  """
  def hosted(model), do: "mistral-" <> Regex.replace(@one_m, model, "")

  @doc """
  What a seat is told when the Mistral credential is the one back first.
  Window "rate" is Mistral's short rate limit (MistralVibe.rate_limited?/1),
  which the proxy held this request through for `held_s` seconds (nil: this
  request was not held, it found the credential marked): never "usage limit
  reached", which agent/tools/cv-quota.mjs reads as a spent allowance.
  """
  def spent_message(label, window, resets_at, held_s \\ nil)

  def spent_message(label, "rate", resets_at, held_s) do
    held = if held_s, do: "the proxy held this request #{held_s} s and retried, and ", else: ""

    "cv-proxy: Mistral's short rate limit on credential #{inspect(label)} (tokens or requests per minute, not a spent allowance): " <>
      held <>
      "no other credential can take this request; retry after #{if resets_at, do: DateTime.to_iso8601(DateTime.truncate(resets_at, :second)), else: "a few seconds"}"
  end

  def spent_message(label, window, resets_at, _held_s) do
    "cv-proxy: usage limit reached on Mistral (credential #{inspect(label)}, #{allowance(window)}). " <>
      Glm.reset_sentence(resets_at, "The proxy tries it again within the hour.")
  end

  # Which allowance a window is: "month" is the account's API allowance,
  # "vibe" its Vibe one (until 2026-11-27 both were called "the Vibe plan's").
  defp allowance("month"), do: "its account's $30 API allowance; window month"
  defp allowance("vibe"), do: "its account's $300 Vibe allowance; window vibe"
  defp allowance(w), do: "window #{w || "?"}"

  @doc """
  The Vibe plan's monthly allowance, as Mistral's billing API reports it to
  the Vibe key (`GET /v1/billing/budget`, what the Vibe CLI's usage gauge
  reads; mistral-vibe 3.1.4 app_server/_billing.py). MEASURED 2026-11-23:
  `{"vibe_budget": {"usage_percentage": 0.0207, "initial_budget": 300.0,
  "currency": "USD", "reset_at": "2026-12-01T00:00:00Z", ...}, "api_budget":
  {... 30.0 ...}}`; the proxy's traffic counted against `vibe_budget`.

  Two allowances, and which one a request draws on depends on the MODEL, not
  the key. MEASURED 2026-11-25 21:45Z: one ~30k-token `zai-glm-5-3` request
  (LiteLLM cost $0.042) moved `api_budget` from 2.615% to 2.755% of $30
  (+$0.042) and left `vibe_budget` unchanged. So GLM and DeepSeek hosted by
  Mistral spend the $30 API allowance; only Mistral's own Vibe models
  (`mistral-vibe-cli-*`) spend the $300 Vibe one. Both have payg off: at 100%
  Mistral refuses (402).

  `{:ok, windows}` in a GLM key's window shape (percent and reset; no
  used/limit: dollars, not credits): "month", the API allowance, which the
  `mistral` credential (GLM/DeepSeek) spends and which stops it at 100%; and
  "vibe", the Vibe allowance, shown but never stopping the credential
  (Proxy.ZaiKeys). Or `{:error, sentence}`. The key is `CV_MISTRAL_API_KEY`,
  the same one LiteLLM holds.
  """
  def budget(own_key \\ nil) do
    base = Application.get_env(:claudiverse_server, :mistral_api_url, "https://api.mistral.ai")
    # A credential's own API key when it has one; else the server's.
    key = own_key || Application.get_env(:claudiverse_server, :mistral_api_key) || System.get_env("CV_MISTRAL_API_KEY")

    if key in [nil, ""] do
      {:error, "the server has no Mistral key to read usage with (CV_MISTRAL_API_KEY)"}
    else
      req = Finch.build(:get, base <> "/v1/billing/budget", [{"authorization", "Bearer " <> key}, {"accept", "application/json"}])

      case Finch.request(req, ClaudiverseServer.Zai.Finch, receive_timeout: 15_000) do
        {:ok, %Finch.Response{status: 200, body: raw}} ->
          budget_windows(raw)

        {:ok, %Finch.Response{status: s}} ->
          {:error, "Mistral's billing endpoint answered #{s}"}

        {:error, e} ->
          {:error, "Mistral's billing endpoint could not be reached: #{Exception.message(e)}"}
      end
    end
  end

  @doc """
  The windows of a `GET /v1/billing/budget` answer (its raw body), whichever
  credential read it: "month" (the API allowance) and "vibe" (the Vibe
  allowance). `{:ok, windows}` or `{:error, sentence}`.
  """
  def budget_windows(raw) do
    case Jason.decode(raw) do
      {:ok, %{"api_budget" => %{"usage_percentage" => p} = api} = all} when is_number(p) ->
        vibe =
          case all["vibe_budget"] do
            %{"usage_percentage" => v} = vb when is_number(v) -> [window("vibe", v, vb)]
            _ -> []
          end

        {:ok, [window("month", p, api) | vibe]}

      _ ->
        {:error, "Mistral's billing answer had no api_budget"}
    end
  end

  defp window(name, p, b),
    do: %{"window" => name, "percent" => percent(p), "resets_at" => b["reset_at"], "status" => "ok", "used" => nil, "limit" => nil, "remaining" => nil}

  # Whole percents, as the apps show them; any use at all reads at least 1.
  defp percent(p) when p <= 0, do: 0
  defp percent(p) when p < 1, do: 1
  defp percent(p), do: min(100, floor(p))

  @doc "The headers LiteLLM gets: the seat's credentials out, LiteLLM's key in."
  def upstream_headers(headers, key), do: Glm.without_credentials(headers) ++ [{"authorization", "Bearer " <> key}]
end
