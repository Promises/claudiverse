defmodule ClaudiverseServer.Forge.Client do
  @moduledoc """
  A Forgejo or Gitea server's REST API (`<base_url>/api/v1`), read-only, with
  a token or without one (a public repository reads without).

  A token goes in `Authorization: token <token>`, Gitea's own form. Nothing
  here logs a request or its headers: the token is in them.

  `:forge_origins` (host => origin, empty by default) reaches a host somewhere
  other than its base URL: the tests point an example host at a local
  stand-in, so no test calls a real forge.

  🔴 READ-ONLY. `request/5` refuses every method but GET.
  """

  @finch ClaudiverseServer.Forge.Finch
  @timeout 15_000

  @doc """
  GET `path` (under /api/v1) of the forge at `base_url`, with `token` (nil:
  none). {:ok, %{status, headers (lowercase names), body (decoded JSON, or
  nil), date (the Date header as a DateTime, or nil)}} or {:error, reason}.
  """
  def get(base_url, token, path, headers \\ []), do: request(:get, base_url, token, path, headers)

  @doc "The one way to a forge. Any method but GET is refused, before anything is sent: {:error, :read_only}."
  def request(method, base_url, token, path, headers \\ [])

  def request(method, _base_url, _token, _path, _headers) when method != :get, do: {:error, :read_only}

  def request(:get, base_url, token, path, headers) do
    auth = if is_binary(token), do: [{"authorization", "token " <> token}], else: []
    req = Finch.build(:get, origin(base_url) <> "/api/v1" <> path, auth ++ [{"accept", "application/json"}, {"user-agent", "claudiverse"} | headers])

    case Finch.request(req, @finch, receive_timeout: @timeout) do
      {:ok, %Finch.Response{status: status, headers: hs, body: body}} ->
        hs = Map.new(hs, fn {k, v} -> {String.downcase(k), v} end)
        {:ok, %{status: status, headers: hs, body: decode(body), date: http_date(hs["date"])}}

      {:error, e} ->
        {:error, Exception.message(e)}
    end
  end

  defp origin(base_url) do
    host = URI.parse(base_url).authority
    Map.get(Application.get_env(:claudiverse_server, :forge_origins, %{}), host, base_url)
  end

  defp decode(""), do: nil

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, v} -> v
      _ -> nil
    end
  end

  @doc ~S|An HTTP date ("Sun, 20 Dec 2026 00:20:09 GMT") as a DateTime, or nil.|
  def http_date(d) when is_binary(d) do
    with [_, day, mon, year, time] <- Regex.run(~r/\A\w{3}, (\d{2}) (\w{3}) (\d{4}) (\d{2}:\d{2}:\d{2}) GMT\z/, d),
         m when is_integer(m) <- Enum.find_index(~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec), &(&1 == mon)),
         {:ok, t, _} <- DateTime.from_iso8601("#{year}-#{String.pad_leading("#{m + 1}", 2, "0")}-#{day}T#{time}Z") do
      t
    else
      _ -> nil
    end
  end

  def http_date(_), do: nil
end
