defmodule ClaudiverseServer.Trello.Client do
  @moduledoc """
  Trello's REST API with one credential, `{key, token}`. The base URL is
  `:trello_api_url` (https://api.trello.com), so tests serve fixtures from a
  local plug: no test calls Trello.

  The key and token go in the `Authorization: OAuth oauth_consumer_key="…",
  oauth_token="…"` header, never in the URL (MEASURED 2026-11-10: Trello
  accepts the header on GET /1/members/me). A URL is what ends up in a log
  line, an error or a proxy's access log; a header is not. Nothing here logs
  a request or its headers. The one URL that does carry a token is
  `/1/tokens/{token}`, the only way Trello reports a token's permissions:
  it is built here and never leaves this module.

  🔴 WRITES ARE A CLOSED LIST. `get/2` is all the poller and the boards list
  use. `write/4` sends exactly three requests, each with only the fields
  named in @writes: create a card, edit or move a card (its fields, labels,
  members, list and position), and comment on one. No archive, no delete,
  no change to a label, list, board or the board's membership can be
  expressed, so no bug upstream of this module can make one.
  """

  @finch ClaudiverseServer.Trello.Finch
  @timeout 15_000
  @id ~r/\A[0-9a-f]{24}\z/

  # {method, route} => the body fields it may carry.
  @writes %{
    {:post, :cards} => ~w(idList name desc due idLabels idMembers pos),
    {:put, :card} => ~w(idList pos name desc due dueComplete idLabels idMembers),
    {:post, :comment} => ~w(text)
  }

  @doc """
  GET `path`. {:ok, %{status, headers (lowercase names), body (decoded JSON,
  or the text Trello sent: its errors are plain text)}} or {:error, reason}.
  """
  def get({key, token}, path), do: send_request(:get, key, token, path, nil)

  @doc """
  GET the token's own record (`/1/tokens/{token}`): its permissions and
  expiry. The token is in this path, so it is built here, not by a caller.
  """
  def token_info({key, token}), do: send_request(:get, key, token, "/1/tokens/#{token}?fields=permissions,dateExpires", nil)

  @doc """
  One of the three writes: `POST /1/cards`, `PUT /1/cards/{id}`, `POST
  /1/cards/{id}/actions/comments`, with only the fields that write may carry.
  Anything else is refused before anything is sent: {:error, :not_allowed}.
  """
  def write(method, creds, path, body)

  def write(method, {key, token}, path, body) when is_map(body) do
    with {:ok, route} <- route(method, path),
         allowed = Map.fetch!(@writes, {method, route}),
         [] <- Map.keys(body) -- allowed do
      send_request(method, key, token, path, body)
    else
      _ -> {:error, :not_allowed}
    end
  end

  def write(_method, _creds, _path, _body), do: {:error, :not_allowed}

  defp route(:post, "/1/cards"), do: {:ok, :cards}

  defp route(method, "/1/cards/" <> rest) do
    case {method, String.split(rest, "/")} do
      {:put, [id]} -> if(Regex.match?(@id, id), do: {:ok, :card}, else: :error)
      {:post, [id, "actions", "comments"]} -> if(Regex.match?(@id, id), do: {:ok, :comment}, else: :error)
      _ -> :error
    end
  end

  defp route(_method, _path), do: :error

  defp send_request(method, key, token, path, body) do
    headers = [
      {"authorization", ~s(OAuth oauth_consumer_key="#{key}", oauth_token="#{token}")},
      {"accept", "application/json"},
      {"user-agent", "claudiverse"}
    ]

    {headers, payload} = if body, do: {[{"content-type", "application/json"} | headers], Jason.encode!(body)}, else: {headers, nil}
    req = Finch.build(method, base_url() <> path, headers, payload)

    case Finch.request(req, @finch, receive_timeout: @timeout) do
      {:ok, %Finch.Response{status: status, headers: hs, body: body}} ->
        {:ok, %{status: status, headers: Map.new(hs, fn {k, v} -> {String.downcase(k), v} end), body: decode(body)}}

      # Mint's errors name the reason, not the request: no URL in them.
      {:error, e} ->
        {:error, Exception.message(e)}
    end
  end

  defp decode(""), do: nil

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, v} -> v
      _ -> String.slice(body, 0, 200)
    end
  end

  defp base_url, do: Application.get_env(:claudiverse_server, :trello_api_url, "https://api.trello.com")
end
