defmodule ClaudiverseServerWeb.NotifyController do
  @moduledoc """
  Orchestrator notification registry. A listener (by title) subscribes to watch
  other sessions; the Notifications.Router then delivers compact pings by
  injecting a turn into the listener when it goes idle. See Router.
  """
  use ClaudiverseServerWeb, :controller

  alias ClaudiverseServer.Accounts

  alias ClaudiverseServer.Sessions
  alias ClaudiverseServer.Sessions.Room
  alias ClaudiverseServer.Notifications.Router

  # POST /api/notify/subscribe  %{"self" => title, "watch" => [titles], "mode" => replace|add|remove}
  # Replace (the default) sets the list to `watch`; add and remove change it by
  # `watch`. The reply names the previous list and what was dropped, so a
  # replace cannot silently lose a watch (lorem-admin lost its two task channels
  # to one on 2026-10-07).
  def subscribe(conn, params) do
    user = conn.assigns.current_user
    self_title = Map.get(params, "self")
    given = Map.get(params, "watch", [])

    case resolve(user.id, self_title) do
      nil ->
        conn |> put_status(:not_found) |> json(%{error: "no running session titled #{self_title}"})

      session ->
        previous = Router.watching(self_title)

        watch =
          case Map.get(params, "mode", "replace") do
            "add" -> Enum.uniq(previous ++ given)
            "remove" -> previous -- given
            _ -> given
          end

        {:ok, _} = Router.subscribe(self_title, session.id, watch)

        json(conn, %{ok: true, listener: self_title, listener_session_id: session.id, watch: watch,
                     previous: previous, dropped: previous -- watch})
    end
  end

  # POST /api/notify/ack  %{"self" => title, "target" => title | "all", "acted" => bool}
  # Clears only pings the listener was shown (Router: cv_pending marks them);
  # `acted` (cv_send/cv_answer/cv_decline on that title) clears its queued ones.
  # Answers how many it cleared and how many stay for the next idle.
  def ack(conn, params) do
    self_title = Map.get(params, "self")
    target = case Map.get(params, "target", "all") do
      "all" -> :all
      t -> t
    end

    mode = if params["acted"] in [true, "true"], do: :acted, else: :shown
    %{cleared: cleared, kept: kept} = Router.ack(self_title, target, mode)
    json(conn, %{ok: true, cleared: cleared, kept: kept})
  end

  # GET /api/notify/pending?self=title — what is queued; listing it marks it
  # shown, so cv_ack may clear it.
  def pending(conn, params) do
    self_title = Map.get(params, "self")
    json(conn, %{queue: Router.pending(self_title) |> Enum.map(&Map.delete(&1, :shown))})
  end

  # POST /api/notify/send  %{"session_id" => id, "content" => text}
  # Reject-busy: delivers only if the target agent is idle; else returns busy+hint
  # so the caller holds it and re-decides on the target's next idle.
  # POST /api/notify/send  %{"session_id" => id, "content" => text, "force" => bool, "interrupt" => bool}
  #
  # `force: true` delivers to a busy seat. `interrupt: true` (implies force)
  # asks the seat to end its current turn and then run the prompt: the mod
  # (claudiverse-seat 0.12.0) does that; any other seat takes it as a force.
  # 🔴 BOTH APP-ONLY: every seat carries the shared "api" token, so honouring
  # them for it would let any seat push into, or stop, any other mid-turn.
  # Refused with 403 before the session is even looked up — a refusal must
  # never be readable as "busy".
  #
  # An app's send is given a `message_id`, returned with "delivered" and
  # carried by the seat's inbox item, so the app can match it to the seat's
  # prompt_queue row (its Outbox).
  #
  # A retry is not a new message: a send repeating one of the last 120 s (the
  # same `client_send_id`, else the same text) is answered with that one's
  # status and message_id, and nothing is sent again (Room: app_send).
  #
  # An app's force send (not interrupt) to a busy seat is HELD for its cancel
  # window: {status: "held", message_id, deliver_at}. It goes out when the
  # seat goes idle or at deliver_at, whichever is first (Room.queue_message/3);
  # DELETE /api/notify/held/:id takes it back, POST .../now sends it at once.
  def send(conn, params) do
    interrupt = params["interrupt"] in [true, "true"]
    force = interrupt or params["force"] in [true, "true"]
    app = Accounts.app_powers?(conn.assigns[:token_context])

    cond do
      force and not app ->
        conn |> put_status(:forbidden) |> json(%{error: "#{if interrupt, do: "interrupt", else: "force"} is app-only"})

      app ->
        meta = %{id: Room.message_id(), interrupt: interrupt, client_send_id: client_send_id(params)}
        deliver =
          cond do
            interrupt -> &Room.force_message(&1, &2, meta)
            force -> &Room.queue_message(&1, &2, meta)
            true -> &Room.send_message(&1, &2, meta)
          end

        deliver_send(conn, params, deliver, meta.id)

      true ->
        deliver_send(conn, params, &Room.send_message/2, nil)
    end
  end

  # 🔴 A STOPPED ROW IS NOT A DELIVERY. A seat that restarts lands on a NEW row,
  # and a sender holding the old id was told "delivered" while the message went
  # nowhere: the stopped row's Room still answered, with no seat behind it.
  # MEASURED 2026-10-05: lorem-admin's YES for a server swap, sent to Failover's
  # pre-restart row 203677, came back "delivered" and never arrived. Say
  # "stopped" instead, and where the seat went (its title's live row), so the
  # sender can tell this from a real delivery and re-address it.
  defp stopped(user_id, session) do
    live =
      Sessions.list_sessions_by_title(user_id, session.title, status: :running, limit: 1)
      |> Enum.find(&(&1.type != :proxy))

    %{status: "stopped", error: "session #{session.id} (#{session.title}) is #{session.status}; nothing was delivered",
      live_session_id: live && live.id}
  end

  # A mod seat submits an inbox text as a prompt, and a "/" text would run a
  # command as its user, which the engine refuses; only /compact is run (as a
  # command, claudiverse-seat 0.8.8). Refused here so the sender hears it:
  # the seat only logged it, and read busy for 35 min (lorem-orchestrator,
  # 2026-10-08). A patched seat types the text into its pane, so it is left alone.
  @inbox_commands ~w(compact)

  defp slash_refusal(%{client_version: v}, content) when is_binary(v) and is_binary(content) do
    with true <- String.contains?(v, "[claudiverse-mod"),
         [_, command] <- Regex.run(~r{\A\s*/([A-Za-z][\w-]*)}, content),
         false <- command in @inbox_commands do
      "a slash command cannot be sent to a seat; only #{Enum.map_join(@inbox_commands, ", ", &("/" <> &1))} is run (claudiverse-seat 0.8.8+). /#{command} was not delivered"
    else
      _ -> nil
    end
  end

  defp slash_refusal(_session, _content), do: nil

  defp deliver_send(conn, params, deliver, message_id) do
    user = conn.assigns.current_user
    content = Map.get(params, "content", "")

    with id when not is_nil(id) <- Map.get(params, "session_id"),
         %{} = session <- Sessions.get_user_session(user.id, id) do
      refusal = slash_refusal(session, content)

      result =
        cond do
          session.status != :running ->
            stopped(user.id, session)

          refusal ->
            %{status: "refused", error: refusal}

          true ->
            send_reply(deliver.(session.id, content), message_id)
        end

      json(conn, result)
    else
      _ -> conn |> put_status(:not_found) |> json(%{error: "session not found"})
    end
  end

  # A retry of a recent app send (Room: app_send) is answered as that send.
  defp send_reply({:duplicate, id, reply}, _message_id), do: send_reply(reply, id)
  defp send_reply(:delivered, message_id) when is_binary(message_id), do: %{status: "delivered", message_id: message_id}
  defp send_reply(:delivered, _), do: %{status: "delivered"}
  defp send_reply({:held, item}, message_id), do: %{status: "held", message_id: message_id, deliver_at: item["deliver_at"]}
  defp send_reply({:busy, hint}, _), do: %{status: "busy", hint: hint}
  defp send_reply({:error, _}, _), do: %{status: "error", error: "not connected"}

  # An app's own id for one send (its retries carry the same), or nil.
  def client_send_id(%{"client_send_id" => id}) when is_binary(id) and byte_size(id) in 1..128, do: id
  def client_send_id(_params), do: nil

  # DELETE /api/notify/held/:message_id — take back an app's held Send.
  # {status: "cancelled"} (never delivered; again if asked twice), {status:
  # "too_late"} (it went out), 404 for an id that is not one of the user's.
  # App-only, like the send that held it.
  def cancel_held(conn, %{"message_id" => id}), do: on_held(conn, id, &Room.cancel_held/2)

  # POST /api/notify/held/:message_id/now — send a held message at once,
  # with interrupt (the seat ends its turn, then runs it); the messages held
  # before it go out ahead of it. {status: "delivered", message_id}, or as
  # for a cancel: "too_late", "cancelled", 404.
  def held_now(conn, %{"message_id" => id}), do: on_held(conn, id, &Room.held_now/2)

  defp on_held(conn, id, act) do
    user_id = conn.assigns.current_user.id

    with true <- Accounts.app_powers?(conn.assigns[:token_context]) || :forbidden,
         %{} = row <- ClaudiverseServer.HeldMessages.get_for_user(user_id, id) || :not_found,
         # A Room starting (after a server restart) holds its rows again first.
         {:ok, _} <- ClaudiverseServer.Sessions.Supervisor.start_room(row.session_id, owner_id: user_id),
         result when result != :unknown <- act.(row.session_id, id) do
      json(conn, held_reply(result, id))
    else
      :forbidden -> conn |> put_status(:forbidden) |> json(%{error: "held messages are app-only"})
      _ -> conn |> put_status(:not_found) |> json(%{error: "no such held message"})
    end
  end

  defp held_reply(:delivered, id), do: %{status: "delivered", message_id: id}
  defp held_reply(:cancelled, _id), do: %{status: "cancelled"}
  defp held_reply(:too_late, _id), do: %{status: "too_late"}

  # POST /api/notify/report  %{"self" => worker_title, "text" => text}
  # A worker pushes a discrete report UP to whoever watches it (the orchestrator).
  def report(conn, params) do
    self_title = Map.get(params, "self")
    text = Map.get(params, "text", "")

    if is_binary(self_title) and self_title != "" do
      Router.report(self_title, text)
      json(conn, %{ok: true})
    else
      conn |> put_status(:bad_request) |> json(%{error: "missing self"})
    end
  end

  # POST /api/notify/direct  %{"self" => sender_title, "to" => seat_title, "text" => text}
  # One seat, by title, whether it watches anything or not (Router.direct/3):
  # a runner telling the seat that wrote a task its worker needs a human. Only
  # a seat of the caller's own (any row by that title, running or not: a seat
  # not seen yet gets it when it is). 404 otherwise.
  def direct(conn, params) do
    user = conn.assigns.current_user
    {from, to, text} = {params["self"], params["to"], params["text"]}

    cond do
      not (is_binary(from) and from != "" and is_binary(to) and to != "" and is_binary(text) and text != "") ->
        conn |> put_status(:bad_request) |> json(%{error: "self, to and text are required"})

      not Sessions.user_has_title?(user.id, to) ->
        conn |> put_status(:not_found) |> json(%{error: "no seat titled #{to}"})

      true ->
        Router.direct(to, from, String.slice(text, 0, 2000))
        json(conn, %{ok: true})
    end
  end

  # GET /api/notify/status?session_id=<id>  → %{idle, status, sidecar_connected}
  def status(conn, params) do
    user = conn.assigns.current_user
    id = Map.get(params, "session_id")

    case id && Sessions.get_user_session(user.id, id) do
      %{} = session ->
        case Registry.lookup(ClaudiverseServer.Sessions.Registry, session.id) do
          [{_pid, _}] -> json(conn, Room.get_status(session.id))
          [] -> json(conn, %{idle: false, sidecar_connected: false, status: "not_connected"})
        end

      _ ->
        conn |> put_status(:not_found) |> json(%{error: "not found"})
    end
  end

  defp resolve(_user_id, nil), do: nil

  defp resolve(user_id, title) do
    sessions = Sessions.list_sessions_by_title(user_id, title)
    Enum.find(sessions, &(&1.status == :running)) || List.first(sessions)
  end
end
