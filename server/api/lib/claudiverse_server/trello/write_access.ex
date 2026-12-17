defmodule ClaudiverseServer.Trello.WriteAccess do
  @moduledoc """
  Which seat may write to which Trello board. Writing is opt-in per seat and
  per board, and only the operator opts a seat in:

  1. A seat asks (`cv_trello_request_write board=<URL or shortLink>`): a
     request, open until decided. At most ONE open request per seat title
     and board: asking again refreshes it (its reason, its time), as
     HumanRequests keeps one per seat, so a seat that loops cannot spam the
     operator's phone. A runner seat never may ask: runner workers are
     driven by their runner, not the operator (HumanRequests' rule).
  2. The operator approves or denies it in the apps (app token only). An
     approval is a grant, by (seat title, board), until revoked. Each
     decision and revocation is told to the seat (Router.direct/3), so it
     does not poll.
  3. A write (Trello.Writes) checks the grant for the board it writes to,
     the board of the card it touches resolved from Trello, never from the
     caller.

  Every change is broadcast on HumanRequests.topic/1, the operator channel
  the apps already listen on for a seat asking for a human:
  "trello_write_request" (the request, also re-sent when refreshed),
  "trello_write_request_decided" (the request, now approved or denied),
  "trello_write_grant_revoked" (%{"id", "seat_title", "board"}).

  ## Which seat is asking

  Seats share one API token (the fleet's), so the token says which user,
  not which seat. The seat is the title it gives (`self`, cv-mcp's
  CLAUDIVERSE_SELF or the title the server resolved for it), which must be
  a session of the user's. When the request also carries a Claude session id
  (cv-mcp sends CLAUDE_CODE_SESSION_ID) and the server has seen a seat with
  that id, the title must be that seat's: a seat that names another seat by
  mistake is refused. 🔴 It is not proof: a caller holding the fleet token
  can name any seat and leave the id out. The grant is the operator's
  decision about what a seat may do, not a defence against the fleet's own
  token.
  """
  import Ecto.Query
  require Logger

  alias ClaudiverseServer.{HumanRequests, Repo, Sessions, Trello}
  alias ClaudiverseServer.Notifications.Router
  alias ClaudiverseServer.Sessions.Session
  alias ClaudiverseServer.Trello.{WriteGrant, WriteRequest}

  @recent_days 30
  @recent_max 50

  # --- which seat ---------------------------------------------------------------------

  @doc """
  The seat a request comes from: the running session of `user_id`'s titled
  `self` (the caller passes the X-Claudiverse-Client title when there is no
  `self`, as HumanRequestController does). {:ok, session}, {:error,
  :no_seat} or {:error, :identity} (the Claude session id it carries
  belongs to a seat of another title).
  """
  def seat(user_id, self, claude_session_id) do
    with title when is_binary(title) and title != "" <- self,
         %Session{} = session <- user_id |> Sessions.list_sessions_by_title(title) |> Enum.find(&(&1.status == :running)),
         :ok <- same_seat(user_id, title, claude_session_id) do
      {:ok, session}
    else
      {:error, :identity} = e -> e
      _ -> {:error, :no_seat}
    end
  end

  defp same_seat(_user_id, _title, id) when not is_binary(id) or id == "", do: :ok

  defp same_seat(user_id, title, id) do
    case Repo.all(from s in Session, where: s.user_id == ^user_id and s.claude_session_id == ^id, select: s.title) do
      # Not registered yet (a seat's first moments): the title alone.
      [] -> :ok
      titles -> if title in titles, do: :ok, else: {:error, :identity}
    end
  end

  # --- a seat asks --------------------------------------------------------------------

  @doc """
  Open (or refresh) `session`'s request to write to `board_ref` (a board's
  URL or shortLink). {:ok, request}, {:ok, :granted} (it may already),
  {:error, :runner} (nothing is written), {:error, :bad_board}, {:error,
  :unreached} (no token of the user's reaches that board), or {:error,
  changeset}.
  """
  def request(%Session{origin: "runner"}, _board_ref, _reason), do: {:error, :runner}

  def request(%Session{} = session, board_ref, reason) do
    board = Trello.board_ref(board_ref)
    reason = if is_binary(reason) and String.trim(reason) != "", do: String.trim(reason)

    cond do
      board == nil -> {:error, :bad_board}
      granted?(session.user_id, session.title, board) -> {:ok, :granted}
      true ->
        case board_name(session.user_id, board) do
          :unreached -> {:error, :unreached}
          name -> open(session, board, name, reason)
        end
    end
  end

  defp open(session, board, name, reason) do
    result =
      case open_for(session.user_id, session.title, board) do
        nil ->
          %WriteRequest{}
          |> WriteRequest.changeset(%{seat_title: session.title, board: board, board_name: name, reason: reason,
                                      status: "open", session_id: session.id, user_id: session.user_id})
          |> Repo.insert()

        existing ->
          # Set explicitly: Ecto skips an update that changes nothing, which
          # would leave a repeated ask looking old.
          existing
          |> WriteRequest.changeset(%{reason: reason, board_name: name, session_id: session.id})
          |> Ecto.Changeset.force_change(:updated_at, DateTime.utc_now() |> DateTime.truncate(:second))
          |> Repo.update()
      end

    with {:ok, req} <- result do
      Logger.info("[trello] #{session.title} asks to write to board #{board} (request #{req.id})")
      broadcast(session.user_id, "trello_write_request", serialize(req))
      {:ok, req}
    end
  end

  defp open_for(user_id, seat_title, board) do
    Repo.one(from r in WriteRequest, where: r.user_id == ^user_id and r.seat_title == ^seat_title and r.board == ^board and r.status == "open", limit: 1)
  end

  # The board's name from a token that reaches it, or :unreached.
  defp board_name(user_id, board) do
    user_id
    |> Trello.list()
    |> Trello.usable()
    |> Enum.flat_map(&(&1.boards || []))
    |> Enum.find_value(:unreached, &(&1["short_link"] == board && (&1["name"] || "")))
  end

  # --- the operator decides -----------------------------------------------------------

  @doc "`user_id`'s open requests, newest first, then those decided in the last #{30} days (at most #{50})."
  def list(user_id) do
    since = DateTime.utc_now() |> DateTime.add(-@recent_days * 86_400) |> DateTime.truncate(:second)
    open = Repo.all(from r in WriteRequest, where: r.user_id == ^user_id and r.status == "open", order_by: [desc: r.updated_at, desc: r.id])

    decided =
      Repo.all(from r in WriteRequest, where: r.user_id == ^user_id and r.status != "open" and r.decided_at >= ^since,
                                       order_by: [desc: r.decided_at, desc: r.id], limit: @recent_max)

    Enum.map(open ++ decided, &serialize/1)
  end

  @doc """
  Approve (`:approve`, which grants) or deny (`:deny`) an open request.
  {:ok, request, grant | nil}, {:error, :not_found} or {:error, :decided}.
  """
  def decide(user_id, id, decision) when decision in [:approve, :deny] do
    with %WriteRequest{} = req <- Repo.one(from r in WriteRequest, where: r.user_id == ^user_id and r.id == ^id) || {:error, :not_found},
         "open" <- req.status || {:error, :decided} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      status = if decision == :approve, do: "approved", else: "denied"

      {:ok, {req, grant}} =
        Repo.transaction(fn ->
          req = req |> WriteRequest.changeset(%{status: status, decided_at: now}) |> Repo.update!()
          {req, if(decision == :approve, do: grant!(req))}
        end)

      Logger.info("[trello] the operator #{status} #{req.seat_title} writing to board #{req.board} (request #{req.id})")
      broadcast(user_id, "trello_write_request_decided", serialize(req))
      Router.direct(req.seat_title, "the operator", decision_text(req, status))
      {:ok, req, grant}
    else
      {:error, _} = e -> e
      _ -> {:error, :decided}
    end
  end

  defp grant!(req) do
    Repo.insert!(%WriteGrant{user_id: req.user_id, seat_title: req.seat_title, board: req.board, board_name: req.board_name, request_id: req.id},
      on_conflict: [set: [request_id: req.id, board_name: req.board_name, updated_at: DateTime.utc_now() |> DateTime.truncate(:second)]],
      conflict_target: [:user_id, :seat_title, :board],
      returning: true
    )
  end

  defp decision_text(req, "approved"),
    do: "Trello write access to #{board_label(req)} approved by the operator: cv_trello_create_card, cv_trello_update_card, cv_trello_move_card and cv_trello_comment now work on it"

  defp decision_text(req, "denied"), do: "Trello write access to #{board_label(req)} denied by the operator"

  defp board_label(%{board: board, board_name: name}) do
    case ClaudiverseServer.GitHub.Events.quote_title(name) do
      "" -> "board #{board}"
      quoted -> String.trim_leading(quoted) <> " (#{board})"
    end
  end

  @doc "`user_id`'s grants, by seat then board."
  def grants(user_id) do
    Repo.all(from g in WriteGrant, where: g.user_id == ^user_id, order_by: [g.seat_title, g.board]) |> Enum.map(&serialize_grant/1)
  end

  @doc "Revoke a grant; the seat is told. :ok or {:error, :not_found}."
  def revoke(user_id, id) do
    case Repo.one(from g in WriteGrant, where: g.user_id == ^user_id and g.id == ^id) do
      nil ->
        {:error, :not_found}

      g ->
        {:ok, _} = Repo.delete(g)
        Logger.info("[trello] the operator revoked #{g.seat_title} writing to board #{g.board}")
        broadcast(user_id, "trello_write_grant_revoked", %{"id" => g.id, "seat_title" => g.seat_title, "board" => g.board})
        Router.direct(g.seat_title, "the operator", "Trello write access to #{board_label(g)} revoked by the operator")
        :ok
    end
  end

  @doc "Whether the seat titled `seat_title` may write to `board`."
  def granted?(user_id, seat_title, board) do
    Repo.exists?(from g in WriteGrant, where: g.user_id == ^user_id and g.seat_title == ^seat_title and g.board == ^board)
  end

  @doc """
  What the seat titled `seat_title` may do on each board it asked about:
  board => "granted", "requested" (open) or "denied" (its latest decision).
  """
  def seat_status(user_id, seat_title) do
    granted = Repo.all(from g in WriteGrant, where: g.user_id == ^user_id and g.seat_title == ^seat_title, select: g.board)

    asked =
      Repo.all(from r in WriteRequest, where: r.user_id == ^user_id and r.seat_title == ^seat_title, order_by: [asc: r.updated_at, asc: r.id],
                                       select: {r.board, r.status})
      |> Map.new(fn {board, status} -> {board, if(status == "open", do: "requested", else: status)} end)
      # An approval that was later revoked is not access.
      |> Map.reject(fn {_board, status} -> status == "approved" end)

    Map.merge(asked, Map.new(granted, &{&1, "granted"}))
  end

  def serialize(%WriteRequest{} = r) do
    %{
      "id" => r.id, "session_id" => r.session_id, "seat_title" => r.seat_title, "board" => r.board,
      "board_name" => r.board_name, "board_url" => "https://trello.com/b/" <> r.board, "reason" => r.reason,
      "status" => r.status, "decided_at" => r.decided_at, "inserted_at" => r.inserted_at, "updated_at" => r.updated_at
    }
  end

  def serialize_grant(%WriteGrant{} = g) do
    %{"id" => g.id, "seat_title" => g.seat_title, "board" => g.board, "board_name" => g.board_name,
      "request_id" => g.request_id, "granted_at" => g.updated_at}
  end

  defp broadcast(user_id, event, payload) do
    Phoenix.PubSub.broadcast(ClaudiverseServer.PubSub, HumanRequests.topic(user_id), {event, payload})
  end
end
