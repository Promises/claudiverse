defmodule ClaudiverseServer.Proxy.Numes do
  @moduledoc """
  Numes (api.numes.ai, OpenAI-compatible, OpenRouter-style) as a GLM/DeepSeek
  credential (zai_keys provider "numes"), FREE MODELS ONLY (operator
  2026-12-07). Measured that day:

  - `POST /chat/completions`, `GET /models` (`data[].id`, `data[].pricing`
    with prices as strings, `data[].context_length`), `GET /key`.
  - A `:free` model id routes only to zero-priced endpoints, never to paid
    supply. Free then: deepseek/deepseek-v4.1-flash:free and
    amazon/ergo-1.0:free; GLM is paid there (z-ai/glm-5.3).
  - The free pool is often overloaded: 429 `provider_overloaded` ("provider
    capacity is exhausted"), 3 of 5 tries 20 s apart succeeded. Free requests
    may also get 429 `rate_limited` with a Retry-After, or 403
    `verified_email_required`.

  So a seat model is sent here only when `@free` maps it to a `:free` id, and
  the request builder (`build/2`) refuses any body whose model does not end in
  `:free`, whatever led to it. The translation is Proxy.MistralVibe's
  (Anthropic Messages to chat/completions and back).

  Zai.check/1 reads `GET /models` instead of usage windows (`availability/2`):
  a mapped model stays served only while its `:free` id is listed at price
  zero.
  """
  alias ClaudiverseServer.Proxy.MistralVibe
  alias ClaudiverseServer.Zai

  @finch ClaudiverseServer.Zai.Finch

  # Seat model -> the Numes id it is sent as. Only `:free` ids belong here.
  @free %{"deepseek-v4.1-flash" => "deepseek/deepseek-v4.1-flash:free"}

  @doc "The base URL (`:numes_api_url`, so tests serve a local plug)."
  def api, do: Application.get_env(:claudiverse_server, :numes_api_url, "https://api.numes.ai/api/v1")

  @doc "The seat models a new Numes credential serves: every one with a free mapping."
  def default_models, do: @free |> Map.keys() |> Enum.sort()

  @doc "The free Numes id for a seat model (`[1m]` ignored), or nil: never a paid one."
  def free_id(model) when is_binary(model), do: Map.get(@free, Zai.base_model(model))
  def free_id(_), do: nil

  @doc "Whether an upstream id is a free one: the `:free` suffix, nothing else."
  def free?(id), do: is_binary(id) and String.ends_with?(id, ":free")

  @doc """
  The chat/completions request for `payload`, or `{:error, why}` when its
  model is not a `:free` id. THE guard: every request to Numes is built here.
  """
  def build(key, %{"model" => model} = payload) when is_binary(key) do
    if free?(model) do
      headers = [
        {"authorization", "Bearer " <> key},
        {"content-type", "application/json"},
        {"accept", "application/json"},
        {"user-agent", "claudiverse"}
      ]

      {:ok, Finch.build(:post, api() <> "/chat/completions", headers, Jason.encode!(payload))}
    else
      {:error, "refused: #{inspect(model)} is not a free Numes model, and Numes is used for free models only"}
    end
  end

  def build(_key, _payload), do: {:error, "refused: no model, and Numes is used for free models only"}

  @doc """
  Ask Numes for `model` with lease `key` (Proxy.ZaiKeys): the seat's request
  translated, unstreamed. {:ok, %{status, headers, body}} or {:error, why};
  a model with no free mapping is refused before anything is sent.
  """
  def ask(%{provider: "numes", secret: key}, request, model) when is_binary(key) do
    with id when is_binary(id) <- free_id(model) || {:error, "#{model} has no free Numes model"},
         {:ok, payload} <- MistralVibe.chat_payload(request, id),
         {:ok, req} <- build(key, payload) do
      case Finch.request(req, @finch, receive_timeout: 300_000) do
        {:ok, %Finch.Response{status: s, headers: hs, body: body}} ->
          {:ok, %{status: s, headers: Map.new(hs, fn {k, v} -> {String.downcase(k), v} end), body: body}}

        {:error, e} ->
          {:error, Exception.message(e)}
      end
    end
  end

  def ask(_lease, _request, _model), do: {:error, "the Numes credential has no key"}

  @doc """
  A 429 that is about the free pool's moment, not the credential: `{:busy,
  why}` for `provider_overloaded`, and for `rate_limited` with a Retry-After;
  else nil. Such a request goes on to the next credential and the credential
  is not marked: the next request may well get through (3 of 5 did, 20 s
  apart).
  """
  def busy(429, headers, body) do
    kind = error_type(body)
    retry? = is_map(headers) and is_binary(headers["retry-after"])

    cond do
      kind == "provider_overloaded" -> {:busy, "provider_overloaded"}
      kind == "rate_limited" and retry? -> {:busy, "rate_limited"}
      true -> nil
    end
  end

  def busy(_status, _headers, _body), do: nil

  defp error_type(body) do
    case Jason.decode(to_string(body)) do
      {:ok, %{"error" => %{} = e}} ->
        get_in(e, ["metadata", "error_type"]) || (is_binary(e["type"]) && e["type"]) ||
          (is_binary(e["code"]) && e["code"]) || nil

      _ ->
        nil
    end
  end

  @doc """
  Which of `models` (seat model ids) Numes serves free right now, read from
  `GET /models` with `key`: `{:ok, unavailable}`, a map of model to why for
  each that is not (no free mapping, its `:free` id not listed, or a prompt or
  completion price that is not zero), or `{:error, why}` when the list could
  not be read.
  """
  def availability(key, models) when is_binary(key) and is_list(models) do
    req = Finch.build(:get, api() <> "/models", [{"authorization", "Bearer " <> key}, {"accept", "application/json"}, {"user-agent", "claudiverse"}])

    case Finch.request(req, @finch, receive_timeout: 15_000) do
      {:ok, %Finch.Response{status: 200, body: body}} ->
        case Jason.decode(body) do
          {:ok, %{"data" => listed}} when is_list(listed) ->
            by_id = for %{"id" => id} = m <- listed, is_binary(id), into: %{}, do: {id, m}
            {:ok,
             models
             |> Enum.map(&{&1, unavailable(&1, by_id)})
             |> Enum.reject(fn {_, why} -> why == nil end)
             |> Map.new()}

          _ ->
            {:error, "Numes's model list was not a list"}
        end

      {:ok, %Finch.Response{status: s}} when s in [401, 403] ->
        {:error, "Numes refused the key (#{s})"}

      {:ok, %Finch.Response{status: s}} ->
        {:error, "Numes's model list answered #{s}"}

      {:error, e} ->
        {:error, "Numes could not be reached: #{Exception.message(e)}"}
    end
  end

  defp unavailable(model, by_id) do
    id = free_id(model)

    cond do
      id == nil -> "#{model} has no free Numes model"
      not Map.has_key?(by_id, id) -> "#{id} is not listed by Numes"
      not zero_priced?(by_id[id]["pricing"]) -> "#{id} is not free on Numes (pricing #{Jason.encode!(by_id[id]["pricing"])})"
      true -> nil
    end
  end

  # Both prices present and zero; a missing or unreadable one is not free.
  defp zero_priced?(%{} = p), do: zero?(p["prompt"]) and zero?(p["completion"])
  defp zero_priced?(_), do: false

  defp zero?(n) when is_number(n), do: n == 0

  defp zero?(s) when is_binary(s) do
    case Float.parse(String.trim(s)) do
      {f, ""} -> f == 0.0
      _ -> false
    end
  end

  defp zero?(_), do: false

  @doc """
  What a seat is told when no credential is left after Numes: its free pool
  busy ("rate": retry after `resets_at`), or its key refused ("key").
  """
  def spent_message(label, "rate", resets_at),
    do:
      "cv-proxy: Numes's free pool is busy (credential #{inspect(label)}) and no other credential can take this request; " <>
        "retry #{if resets_at, do: "after #{DateTime.to_iso8601(resets_at)}", else: "shortly"}"

  def spent_message(label, _window, resets_at),
    do:
      "cv-proxy: Numes refused credential #{inspect(label)} (its key, or its account needs a verified email), and no other credential can take this request; " <>
        "it is not asked again until #{if resets_at, do: DateTime.to_iso8601(resets_at), else: "an hour has passed"}. Check it in the app"
end
