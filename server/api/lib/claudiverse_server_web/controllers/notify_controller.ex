defmodule ClaudiverseServerWeb.NotifyController do
  @moduledoc """
  Orchestrator notification registry. A listener (by title) subscribes to watch
  other sessions; the Notifications.Router then delivers compact pings by
  injecting a turn into the listener when it goes idle. See Router.
  """
  use ClaudiverseServerWeb, :controller

  alias ClaudiverseServer.Accounts
  alias ClaudiverseServer.SeatSettings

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

    # A seat the operator gave force_send (SeatSettings) may force, never interrupt.
    seat_force = force and not interrupt and not app and SeatSettings.force_send?(conn.assigns.current_user.id, params["self"])

    cond do
      # A pi seat (capability "queue") takes it as a STEER: it enters the
      # running run at its next step, so it is delivered now (operator
      # 2026-10-28). A Claude seat is held, then queued, as the app's Send.
      seat_force ->
        meta = %{id: Room.message_id(), interrupt: false, client_send_id: nil, queue: true, source: "cv"}
        steer = fn sid -> if queue_target?(sid), do: Map.put(meta, :deliver, "steer"), else: meta end
        deliver_send(conn, params, &Room.queue_message(&1, &2, steer.(&1)), meta.id, &from_seat/3)

      force and not app ->
        conn |> put_status(:forbidden) |> json(%{error: "#{if interrupt, do: "interrupt", else: "force"} is app-only#{if interrupt, do: "", else: " unless the operator gives this seat force_send"}"})

      app ->
        meta = %{id: Room.message_id(), interrupt: interrupt, client_send_id: client_send_id(params), queue: true, source: "app"}
        deliver =
          cond do
            interrupt -> &Room.force_message(&1, &2, meta)
            force -> &Room.queue_message(&1, &2, meta)
            true -> &Room.send_message(&1, &2, meta)
          end

        deliver_send(conn, params, deliver, meta.id)

      # A seat's cv_send: reject-busy, to every seat (operator 2026-10-27: a
      # seat must not queue work into a busy pi seat), and says who sent it
      # (from_seat/3).
      true ->
        deliver_send(conn, params, &Room.send_message/2, nil, &from_seat/3)
    end
  end

  defp queue_target?(session_id) do
    case Sessions.get_session(session_id) do
      %{capabilities: caps} when is_list(caps) -> "queue" in caps
      _ -> false
    end
  end

  # A seat's prompt to another seat starts with "[FROM -> TO] ", FROM being
  # the sender's `self` (cv-mcp always sends it): pi has no other way to tell
  # another seat's prompt from the operator's (operator 2026-10-27), and the
  # operator made it the default for every seat (2026-10-30). A caller that
  # does not name itself keeps its exact text, except to a pi seat (capability
  # "queue"), which still gets "a seat".
  defp from_seat(%{title: to} = session, params, content) when is_binary(content) do
    # Not in front of a slash command: the seat would read "[A -> B] /compact"
    # as a prompt and submit it as text, not run it (2026-11-10).
    from =
      if inbox_command(content), do: nil, else: from_name(session, params)

    if from, do: "[#{from} -> #{to}] " <> content, else: content
  end

  defp from_seat(_session, _params, content), do: content

  defp from_name(session, params) do
    case params["self"] do
      s when is_binary(s) and s != "" -> s
      _ -> if queue_caps?(session), do: "a seat"
    end
  end

  defp queue_caps?(%{capabilities: caps}) when is_list(caps), do: "queue" in caps
  defp queue_caps?(_), do: false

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
  # command as its user, which the engine refuses; only these are run, as
  # commands. Refused here so the sender hears it: the seat only logged it,
  # and read busy for 35 min (lorem-orchestrator, 2026-10-08). A patched
  # seat types the text into its pane, so it is left alone.
  #   /compact                               claudiverse-seat 0.8.8+
  #   /mcp reconnect|enable|disable <name>   0.13.0+ (bare /mcp opens a panel
  #                                          nobody at the seat can answer)
  @mcp_since {0, 13, 0}
  @inbox_help "/compact, /mcp reconnect|enable|disable <server|all>"

  # {command, args} when the text is one slash command, else nil.
  defp inbox_command(content) when is_binary(content) do
    case Regex.run(~r{\A\s*/([A-Za-z][\w-]*)(?:\s+(.*))?\z}s, content) do
      [_, command] -> {command, ""}
      [_, command, args] -> {command, String.trim(args)}
      _ -> nil
    end
  end

  defp inbox_command(_), do: nil

  defp slash_refusal(%{client_version: v}, content) when is_binary(v) and is_binary(content) do
    with true <- String.contains?(v, "[claudiverse-mod"),
         {command, args} <- inbox_command(content) do
      case {command, mcp_verb?(args)} do
        {"compact", _} ->
          nil

        {"mcp", true} ->
          if mod_version(v) >= @mcp_since, do: nil,
            else: "/mcp #{args} needs claudiverse-seat 0.13.0+ on the seat (it runs #{mod_label(v)}); restart the seat onto the current mod. Not delivered"

        _ ->
          "a slash command cannot be sent to a seat; only #{@inbox_help} are run. /#{command}#{if args != "", do: " " <> args} was not delivered"
      end
    else
      _ -> nil
    end
  end

  defp slash_refusal(_session, _content), do: nil

  defp mcp_verb?(args), do: Regex.match?(~r/\A(reconnect|enable|disable)\s+\S/, args)

  # "[claudiverse-mod 0.12.4]" -> {0, 12, 4}; a mod that names no version
  # (before 0.12.1) is {0, 0, 0}.
  defp mod_version(v) do
    case Regex.run(~r/\[claudiverse-mod (\d+)\.(\d+)\.(\d+)/, v) do
      [_ | parts] -> parts |> Enum.map(&String.to_integer/1) |> List.to_tuple()
      _ -> {0, 0, 0}
    end
  end

  defp mod_label(v) do
    case Regex.run(~r/\[claudiverse-mod ([^\]]+)\]/, v) do
      [_, ver] -> "claudiverse-seat " <> ver
      _ -> "a claudiverse-seat older than 0.12.1"
    end
  end

  defp deliver_send(conn, params, deliver, message_id, label \\ fn _session, _params, content -> content end) do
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
            send_reply(deliver.(session.id, label.(session, params, content)), message_id)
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
  defp send_reply({:queued, position, id}, _), do: %{status: "queued", position: position, message_id: id}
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

  # DELETE /api/sessions/:id/queue/:item_id — delete an entry of a queue
  # seat's own queue (a pi seat's Outbox); POST .../steer makes a waiting
  # follow-up steer the running run. App-only, like the held messages: a
  # seat must not take back or push forward another sender's prompt.
  # {status: "requested"} (the seat's next prompt_queue row shows it gone or
  # steering), "already" (it steers already), "too_late" (it is entering the
  # run), 404 for an entry the seat does not list, 409 when the seat takes no
  # inbox items now.
  def queue_cancel(conn, params), do: on_queue_entry(conn, params, :cancel)
  def queue_steer(conn, params), do: on_queue_entry(conn, params, :promote)

  defp on_queue_entry(conn, %{"id" => sid, "item_id" => item}, action) do
    user_id = conn.assigns.current_user.id

    with true <- Accounts.app_powers?(conn.assigns[:token_context]) || :forbidden,
         %{} = session <- Sessions.get_user_session(user_id, sid) || :not_found,
         result <- Room.queue_entry(session.id, item, action) do
      case result do
        :unknown -> conn |> put_status(:not_found) |> json(%{error: "the seat does not list #{item}"})
        :not_connected -> conn |> put_status(:conflict) |> json(%{status: "not_connected"})
        r -> json(conn, %{status: Atom.to_string(r)})
      end
    else
      :forbidden -> conn |> put_status(:forbidden) |> json(%{error: "a seat's queue is app-only"})
      _ -> conn |> put_status(:not_found) |> json(%{error: "session not found"})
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
