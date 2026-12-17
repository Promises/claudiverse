defmodule ClaudiverseServer.Proxy.Omniroute do
  @moduledoc """
  omniroute-free as a GLM/DeepSeek credential (zai_keys provider
  "omniroute"): our own OpenAI-compatible facade (a FastAPI container on the
  docker host) over FREE providers it has validated. The credential's secret
  is the service's key.

  - `POST /chat/completions` takes OUR model names ("deepseek-v4.1-flash"):
    the service maps them to its providers, so the model goes out unchanged.
    A 200 is the provider's own OpenAI answer, usage as the provider counted
    it, plus `x-omniroute-provider` and `x-omniroute-upstream-model`.
  - `GET /models` lists the models it serves (`data[].id`, `available`).
  - 401 is a bad key, 404 a model it does not serve, and 429
    `all_providers_spent` every provider of the model spent or overloaded,
    with a Retry-After to the EARLIEST real reset (hours, for a daily wall).

  The translation is Proxy.MistralVibe's (Anthropic Messages to
  chat/completions and back), as for Numes.
  """
  alias ClaudiverseServer.Proxy.MistralVibe

  @finch ClaudiverseServer.Zai.Finch

  @doc "The base URL (`:omniroute_free_url`; OMNIROUTE_FREE_URL in production)."
  def api, do: Application.get_env(:claudiverse_server, :omniroute_free_url, "http://127.0.0.1:8118/v1")

  @doc """
  Ask omniroute-free for `model` with lease `key` (Proxy.ZaiKeys): the seat's
  request translated, unstreamed, the model as the seat named it (the service
  maps it). {:ok, %{status, headers, body}} or {:error, why}.
  """
  def ask(%{provider: "omniroute", secret: key}, request, model) when is_binary(key) do
    model = ClaudiverseServer.Zai.base_model(model)

    with {:ok, payload} <- MistralVibe.chat_payload(request, model) do
      # The translator renames a model Mistral hosts under its own id
      # (deepseek-v4.1-flash to Mistral's); the service knows ours only.
      payload = Map.put(payload, "model", model)
      req = Finch.build(:post, api() <> "/chat/completions", headers(key, [{"content-type", "application/json"}]), Jason.encode!(payload))

      case Finch.request(req, @finch, receive_timeout: 300_000) do
        {:ok, %Finch.Response{status: s, headers: hs, body: body}} ->
          {:ok, %{status: s, headers: Map.new(hs, fn {k, v} -> {String.downcase(k), v} end), body: body}}

        {:error, e} ->
          {:error, Exception.message(e)}
      end
    end
  end

  def ask(_lease, _request, _model), do: {:error, "the omniroute credential has no key"}

  @doc """
  The model ids the service serves, read with `key`: {:ok, ids} (at least
  one), or {:error, why} when it cannot be reached, refuses the key, or lists
  nothing. Listed ids are kept whatever their `available` says: that is the
  providers' moment, which a 429 with its Retry-After marks exactly.
  """
  def models(key) when is_binary(key) do
    case Finch.build(:get, api() <> "/models", headers(key, [])) |> Finch.request(@finch, receive_timeout: 15_000) do
      {:ok, %Finch.Response{status: 200, body: body}} ->
        case Jason.decode(body) do
          {:ok, %{"data" => listed}} when is_list(listed) ->
            ids = for %{"id" => id} <- listed, is_binary(id), uniq: true, do: id
            if ids == [], do: {:error, "omniroute-free lists no models"}, else: {:ok, Enum.sort(ids)}

          _ ->
            {:error, "omniroute-free's model list was not a list"}
        end

      {:ok, %Finch.Response{status: s}} when s in [401, 403] ->
        {:error, "omniroute-free refused the key (#{s})"}

      {:ok, %Finch.Response{status: s}} ->
        {:error, "omniroute-free's model list answered #{s}"}

      {:error, e} ->
        {:error, "omniroute-free could not be reached: #{Exception.message(e)}"}
    end
  end

  def models(_key), do: {:error, "no key"}

  @doc """
  Seconds a 429's Retry-After names (the seconds form), else `default`.
  Uncapped: the service's Retry-After is the earliest real reset, and a daily
  wall is hours away; a cap would have the proxy ask a spent service again.
  """
  def retry_after_s(headers, default) when is_map(headers) do
    case Integer.parse(String.trim(to_string(headers["retry-after"] || ""))) do
      {n, ""} when n > 0 -> n
      _ -> default
    end
  end

  def retry_after_s(_headers, default), do: default

  @doc "The window a spent mark of `seconds` is: \"rate\" under an hour (Claude Code waits it out), else \"day\"."
  def window(seconds) when is_integer(seconds) and seconds < 3600, do: "rate"
  def window(_seconds), do: "day"

  @doc """
  What a seat is told when no credential is left after omniroute-free: every
  free provider it routes to is spent ("rate": a short wait; "day": a daily
  wall), or its key refused ("key").
  """
  def spent_message(label, window, resets_at) when window in ["rate", "day"],
    do:
      "cv-proxy: omniroute-free (credential #{inspect(label)}) has every free provider for this model spent or overloaded, and no other credential can take this request; " <>
        "it is asked again #{if resets_at, do: "after #{DateTime.to_iso8601(resets_at)}", else: "later"}"

  def spent_message(label, _window, resets_at),
    do:
      "cv-proxy: omniroute-free refused credential #{inspect(label)} (its key), and no other credential can take this request; " <>
        "it is not asked again until #{if resets_at, do: DateTime.to_iso8601(resets_at), else: "an hour has passed"}. Check it in the app"

  defp headers(key, extra),
    do: [{"authorization", "Bearer " <> key}, {"accept", "application/json"}, {"user-agent", "claudiverse"} | extra]
end
