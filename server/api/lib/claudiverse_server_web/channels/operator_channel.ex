defmodule ClaudiverseServerWeb.OperatorChannel do
  @moduledoc """
  The operator's app listens here. Scoped to the socket's own user; a host
  agent's token cannot join.

  `operator:human_requests` — seats asking for a human:
    "human_request"           the request object (also re-sent when updated)
    "human_request_resolved"  %{"id", "session_id"}
  and seats asking to write to a Trello board (Trello.WriteAccess):
    "trello_write_request"          the request (also re-sent when the seat
                                    asks again): approve or deny it with
                                    POST /api/trello/write_requests/:id/approve|deny
    "trello_write_request_decided"  the request, now "approved" or "denied"
    "trello_write_grant_revoked"    %{"id", "seat_title", "board"}

  `operator:events` — operator-facing events in general:
    "host_spawn"              %{"spawn_id", "host", "title", "ok", "error", "op", ...}
    "seat_restart"            one seat's restart: started, then restarted |
                              adopted | skipped | failed (Restarts)
    "restart_batch"           a bulk restart started, and done with its counts
    "host"                    %{"name", "online", "last_seen_at"}: a machine's
                              agent joined or left; refetch GET /api/hosts
    "runner"                  one runner slot as GET /api/fleets lists it, on
                              any change of its status, seat or task
    "pool"                    %{"change" => preferred|upgrade|degrade|cooling,
                              "by", "at", "current_id", "preferred_id"}: refetch
                              GET /api/anthropic_auths
    "profile"                 %{"op" => created|updated|deleted|start|stopped,
                              "profile" => as GET /api/profiles lists it}
    "host_reboot"             %{"host", "reboot"}: what a machine reports of its
                              safe reboot changed (Reboots)
    "host_reopen"             %{"reopen_id", "host", "state" => started|done,
                              "ok", "error", "result"}: a reopen of a machine's
                              seats after a reboot (Reboots)
  """
  use Phoenix.Channel

  alias ClaudiverseServer.{Hosts, HumanRequests}

  @impl true
  def join(topic, _params, socket) do
    user_id = socket.assigns.current_user.id

    cond do
      ClaudiverseServerWeb.UserSocket.host_token?(socket) ->
        {:error, %{reason: "host tokens cannot join operator topics"}}

      topic == "operator:human_requests" ->
        Phoenix.PubSub.subscribe(ClaudiverseServer.PubSub, HumanRequests.topic(user_id))
        {:ok, ClaudiverseServerWeb.NodeInfo.reply(), socket}

      topic == "operator:events" ->
        Phoenix.PubSub.subscribe(ClaudiverseServer.PubSub, Hosts.events_topic(user_id))
        Phoenix.PubSub.subscribe(ClaudiverseServer.PubSub, ClaudiverseServer.AnthropicAuths.pool_topic())
        {:ok, ClaudiverseServerWeb.NodeInfo.reply(), socket}

      true ->
        {:error, %{reason: "unknown topic"}}
    end
  end

  @events ~w(human_request human_request_resolved trello_write_request trello_write_request_decided trello_write_grant_revoked
              host_spawn host runner profile pool seat_restart restart_batch host_reboot host_reopen)

  @impl true
  def handle_info({event, payload}, socket) when event in @events do
    push(socket, event, payload)
    {:noreply, socket}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  # Which server copy this socket is on (NodeInfo).
  @impl true
  def handle_in("whoami", _payload, socket), do: {:reply, {:ok, ClaudiverseServerWeb.NodeInfo.reply()}, socket}
end
