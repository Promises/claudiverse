defmodule ClaudiverseServerWeb.TrelloController do
  @moduledoc """
  The operator's Trello credentials and what the seats watch of Trello
  (ClaudiverseServer.Trello). The credentials are app or super token only: a
  key and token read every board of the account. The board list, a board's
  lists and the subscriptions take any of the user's tokens: a seat reads
  them for itself (cv_trello_boards, cv_trello_subscriptions).

  - `GET /api/trello/tokens` (app) → `{tokens: [token], vault_configured}`
  - `POST /api/trello/tokens` (app) `{label, key, token}` → 201 `{token}`:
    checked against Trello first, then stored encrypted. 400 for a bad label,
    key or token shape, 409 for a label in use, 422 `{error}` when Trello
    refuses them (its sentence), 503 without CV_VAULT_KEY.
  - `POST /api/trello/tokens/:id/check` (app) → `{token}`: asks Trello again
  - `DELETE /api/trello/tokens/:id` (app) → 204
  - `GET /api/trello/boards` (any) → `{boards: [%{short_link, name, workspace,
    last_activity, url, token: %{id, label, can_write}, writable}]}`: every
    open board the tokens reach, with the token that reads it; `writable`
    when a token that can write reaches it. With `?self=<seat>`, each board
    also has `write`: "granted", "requested", "denied" or null, for that seat.
  - `GET /api/trello/boards/:board/lists` (any) → `{lists: [%{id, name}]}`:
    a board's open lists, for a `trello:<board>:<list id>` title. 404 when no
    token reaches the board.
  - `GET /api/trello/subscriptions` (any) → `{subscriptions: [%{title, seats,
    board, board_name, token, reached, unreached, last_read_at}]}`
  - `POST /api/trello/assign` (app) `{seat, titles: ["trello:…"]}` and
    `POST /api/trello/unassign` (app), the same body → `{seat, watch, previous}`:
    give a seat a board (or take it back) without touching its other titles.
    400 `{error, bad_titles}` for any title that is not a well-formed Trello
    one; 404 for a seat with no session.

  A token as listed (`serialize/1`): `{id, label, member_id, username,
  full_name, can_write, permissions ("read" | "read, write" | null),
  expires_at, boards_count, serving: [board], status ("ok" | "unauthorized"
  | "error"), last_error, checked_at}`. Neither the key nor the token is
  ever in a response.

  Writing (a seat asking for write access, the operator's decisions, the
  writes themselves) is TrelloWriteController.
  """
  use ClaudiverseServerWeb, :controller

  alias ClaudiverseServer.AnthropicAuths.Vault
  alias ClaudiverseServer.Trello

  # The lists a seat reads for itself; the credentials and the assignment are the operator's.
  plug :app_only when action not in [:boards, :lists, :subscriptions]

  def index(conn, _params) do
    serving = conn |> user_id() |> Trello.subscriptions() |> Trello.serving()
    tokens = for t <- Trello.list(user_id(conn)), do: t |> serialize() |> Map.put(:serving, Map.get(serving, t.id, []))
    json(conn, %{tokens: tokens, vault_configured: Vault.configured?()})
  end

  def subscriptions(conn, _params), do: json(conn, %{subscriptions: Trello.subscriptions(user_id(conn))})

  def boards(conn, params), do: json(conn, %{boards: Trello.boards(user_id(conn), params["self"])})

  def lists(conn, %{"board" => board}) do
    case Trello.board_ref(board) && Trello.lists(user_id(conn), Trello.board_ref(board)) do
      nil -> error(conn, :bad_request, "board is a board's shortLink or URL")
      {:ok, lists} -> json(conn, %{lists: lists})
      {:error, :unreached} -> error(conn, :not_found, "no Trello token reaches that board")
      {:error, {:trello, why}} -> error(conn, :bad_gateway, why)
    end
  end

  def create(conn, params) do
    case Trello.add(user_id(conn), params["label"], params["key"], params["token"]) do
      {:ok, t} -> conn |> put_status(:created) |> json(%{token: serialize(t)})
      {:error, :vault} -> error(conn, :service_unavailable, "CV_VAULT_KEY is not set on the server: a token is never stored unencrypted")
      {:error, :bad_label} -> error(conn, :bad_request, "label must be 1-64 of A-Z a-z 0-9 . _ - and spaces")
      {:error, :bad_key} -> error(conn, :bad_request, "that is not a Trello API key (32 hex characters, from trello.com/power-ups/admin)")
      {:error, :bad_token} -> error(conn, :bad_request, "that is not a Trello token (ATTA… or 64 hex characters)")
      {:error, :taken} -> error(conn, :conflict, "a token with that label exists")
      {:error, {:trello, why}} -> error(conn, :unprocessable_entity, why)
      {:error, %Ecto.Changeset{}} -> error(conn, :conflict, "a token with that label exists")
    end
  end

  def check(conn, %{"id" => id}) do
    with %Trello.Token{} = t <- Trello.get(user_id(conn), id),
         {:ok, t} <- Trello.check(t) do
      json(conn, %{token: serialize(t)})
    else
      nil -> error(conn, :not_found, "no such token")
    end
  end

  def delete(conn, %{"id" => id}) do
    case Trello.get(user_id(conn), id) do
      nil -> error(conn, :not_found, "no such token")
      t -> {:ok, _} = Trello.delete(t); send_resp(conn, :no_content, "")
    end
  end

  def assign(conn, params), do: change_seat(conn, params, :add)
  def unassign(conn, params), do: change_seat(conn, params, :remove)

  defp change_seat(conn, params, op) do
    seat = params["seat"]

    case Trello.assign(user_id(conn), seat, params["titles"], op) do
      {:ok, %{watch: watch, previous: previous}} -> json(conn, %{seat: seat, watch: watch, previous: previous})
      {:error, :no_seat} -> error(conn, :not_found, "no session titled #{inspect(seat)}")
      {:error, {:bad_titles, bad}} ->
        conn |> put_status(:bad_request)
        |> json(%{error: "titles must be one or more of trello:<board>, trello:<board>:<list id>, trello:card/<card>, trello:@me, @trello", bad_titles: bad})
    end
  end

  @doc "A token as the API shows it: what Trello said about it, never the key or the token."
  def serialize(t) do
    %{
      id: t.id, label: t.label, member_id: t.member_id, username: t.username, full_name: t.full_name,
      can_write: t.can_write, permissions: t.permissions, expires_at: t.expires_at, boards_count: t.boards_count,
      status: t.status, last_error: t.last_error, checked_at: t.checked_at
    }
  end

  defp app_only(conn, _opts) do
    if ClaudiverseServer.Accounts.app_powers?(conn.assigns[:token_context]),
      do: conn,
      else: conn |> error(:forbidden, "Trello tokens and assignments are app-only") |> halt()
  end

  defp user_id(conn), do: conn.assigns.current_user.id
  defp error(conn, status, message), do: conn |> put_status(status) |> json(%{error: message})
end
