defmodule ClaudiverseServerWeb.TrelloWriteController do
  @moduledoc """
  Seats writing to Trello, and the operator deciding which may
  (Trello.WriteAccess, Trello.Writes).

  The seat's side, any token: the seat is `self` (else the calling seat's
  X-Claudiverse-Client title), a running session of the user's; with
  `claude_session_id` (cv-mcp sends CLAUDE_CODE_SESSION_ID) it must be that
  seat's (403 otherwise). See WriteAccess on what this identity is worth.

  - `POST /api/trello/write_requests` `{self, board, reason?}` → 200
    `{status: "open", request}`, or `{status: "granted"}` when the seat may
    already. `board` is a board's URL or shortLink. 403 for a runner seat
    (nothing is stored); 400 for a board that is neither; 404 for a board
    no token of the operator's reaches, or no such seat.
  - `POST /api/trello/cards` `{self, board, list, name, desc?, due?,
    labels?: [name], position?: "top"|"bottom"}` → 201 `{card, url, board,
    list}`: `list` is a list's id or exact name on that board.
  - `POST /api/trello/cards/:card/move` `{self, list, position?}` → 200
  - `POST /api/trello/cards/:card/update` `{self, name?, desc?, due?, due_complete?, labels?}` → 200
  - `GET /api/trello/cards/:card?self=…&comments=true` → 200 the card read back
    (Trello.Reads), on a board the seat watches or may write to; else 403 `not_allowed`
    `{card, url, board, list}`: to a list on the card's own board.
  - `POST /api/trello/cards/:card/comments` `{self, text}` → 201 `{card, url,
    board, list: null}`: plain text, 1-4000 characters.

  A write's refusal is `{error, reason}` with `reason` one of "bad_input"
  (400), "no_grant" (403: the error says to call cv_trello_request_write),
  "no_write_token" (409: the operator must add a token that can write),
  "not_found" (404: a card no token sees, a list or label not on the board),
  "trello" (502: Trello refused or failed; its own sentence).

  The operator's side, app or super token only (403 otherwise):

  - `GET /api/trello/write_requests` → `{requests: [request]}`: the open
    ones newest first, then those decided in the last 30 days
  - `POST /api/trello/write_requests/:id/approve` → `{request, grant}`
  - `POST /api/trello/write_requests/:id/deny` → `{request}`
    (both 404 for no such request, 409 for one already decided)
  - `GET /api/trello/grants` → `{grants: [grant]}`
  - `DELETE /api/trello/grants/:id` → 204

  A request: `{id, session_id, seat_title, board, board_name, board_url,
  reason, status ("open" | "approved" | "denied"), decided_at, inserted_at,
  updated_at}`. A grant: `{id, seat_title, board, board_name, request_id,
  granted_at}`. Every change is pushed on the operator channel
  `operator:human_requests` (OperatorChannel): "trello_write_request",
  "trello_write_request_decided", "trello_write_grant_revoked".
  """
  use ClaudiverseServerWeb, :controller

  alias ClaudiverseServer.Accounts
  alias ClaudiverseServer.Trello.{Reads, WriteAccess, Writes}

  plug :app_only when action in [:index, :approve, :deny, :grants, :revoke]

  # --- the seat's side ------------------------------------------------------------------

  def request(conn, params) do
    with {:ok, session} <- seat(conn, params) do
      case WriteAccess.request(session, params["board"], params["reason"]) do
        {:ok, :granted} -> json(conn, %{status: "granted"})
        {:ok, req} -> json(conn, %{status: "open", request: WriteAccess.serialize(req)})
        {:error, :runner} -> error(conn, :forbidden, "runner seats cannot ask for Trello write access: their runner drives them, not the operator")
        {:error, :bad_board} -> error(conn, :bad_request, "board is a board's URL (https://trello.com/b/<shortLink>/…) or its shortLink")
        {:error, :unreached} -> error(conn, :not_found, "no Trello token of the operator's reaches that board (cv_trello_boards lists those it does)")
        {:error, %Ecto.Changeset{} = cs} -> error(conn, :unprocessable_entity, changeset_error(cs))
      end
    end
  end

  def create_card(conn, params) do
    with {:ok, session} <- seat(conn, params) do
      session |> Writes.create_card(params) |> reply(conn, :created)
    end
  end

  def move_card(conn, %{"card" => card} = params) do
    with {:ok, session} <- seat(conn, params) do
      session |> Writes.move_card(card, params) |> reply(conn, :ok)
    end
  end

  def update_card(conn, %{"card" => card} = params) do
    with {:ok, session} <- seat(conn, params) do
      session |> Writes.update_card(card, params) |> reply(conn, :ok)
    end
  end

  # A card read back, on a board the seat watches or may write to (Trello.Reads).
  def show_card(conn, %{"card" => card} = params) do
    with {:ok, session} <- seat(conn, params) do
      session |> Reads.get_card(card, comments: params["comments"] in [true, "true", "1"]) |> reply(conn, :ok)
    end
  end

  def comment(conn, %{"card" => card} = params) do
    with {:ok, session} <- seat(conn, params) do
      session |> Writes.comment(card, params["text"]) |> reply(conn, :created)
    end
  end

  defp reply({:ok, result}, conn, status), do: conn |> put_status(status) |> json(result)

  defp reply({:error, kind, why}, conn, _status) do
    status = %{bad_input: :bad_request, no_grant: :forbidden, not_allowed: :forbidden, no_write_token: :conflict, not_found: :not_found, trello: :bad_gateway}[kind]
    conn |> put_status(status) |> json(%{error: why, reason: Atom.to_string(kind)})
  end

  # {:ok, session}, or the conn already answered.
  defp seat(conn, params) do
    self = params["self"] || get_in(conn.assigns, [:client_identity, :title])
    claude_id = params["claude_session_id"] || get_in(conn.assigns, [:client_identity, :claude_session_id])

    case WriteAccess.seat(conn.assigns.current_user.id, self, claude_id) do
      {:ok, session} -> {:ok, session}
      {:error, :no_seat} -> error(conn, :not_found, "which seat? pass self, a running seat's title")
      {:error, :identity} -> error(conn, :forbidden, "self names another seat than the Claude session this request comes from")
    end
  end

  # --- the operator's side -------------------------------------------------------------

  def index(conn, _params), do: json(conn, %{requests: WriteAccess.list(user_id(conn))})

  def approve(conn, %{"id" => id}), do: decide(conn, id, :approve)
  def deny(conn, %{"id" => id}), do: decide(conn, id, :deny)

  defp decide(conn, id, decision) do
    case WriteAccess.decide(user_id(conn), id, decision) do
      {:ok, req, nil} -> json(conn, %{request: WriteAccess.serialize(req)})
      {:ok, req, grant} -> json(conn, %{request: WriteAccess.serialize(req), grant: WriteAccess.serialize_grant(grant)})
      {:error, :not_found} -> error(conn, :not_found, "no such request")
      {:error, :decided} -> error(conn, :conflict, "that request was already decided")
    end
  end

  def grants(conn, _params), do: json(conn, %{grants: WriteAccess.grants(user_id(conn))})

  def revoke(conn, %{"id" => id}) do
    case WriteAccess.revoke(user_id(conn), id) do
      :ok -> send_resp(conn, :no_content, "")
      {:error, :not_found} -> error(conn, :not_found, "no such grant")
    end
  end

  defp app_only(conn, _opts) do
    if Accounts.app_powers?(conn.assigns[:token_context]),
      do: conn,
      else: conn |> error(:forbidden, "deciding Trello write access is app-only") |> halt()
  end

  defp changeset_error(cs) do
    Enum.map_join(cs.errors, "; ", fn {field, {msg, _}} -> "#{field} #{msg}" end)
  end

  defp user_id(conn), do: conn.assigns.current_user.id
  defp error(conn, status, message), do: conn |> put_status(status) |> json(%{error: message})
end
