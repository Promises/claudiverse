defmodule ClaudiverseServerWeb.QueueSeatTest do
  @moduledoc """
  A queue seat (capability "queue", claudiverse-pi-seat 0.6.0) keeps its own
  queue: an app's Send while it is busy is queued there as a follow-up, with
  no server hold, and the apps delete or promote an entry it lists
  (Room.queue_entry/3). A SEAT's cv_send stays reject-busy, and reaches a pi
  seat as "[FROM -> TO] text" (operator 2026-10-27). Delivery is observed
  through the seat's inbox (SeatInbox.checkin/2 is its poll).
  """
  use ClaudiverseServerWeb.ConnCase, async: false

  import ClaudiverseServer.Fixtures

  alias ClaudiverseServer.{Accounts, SeatInbox}
  alias ClaudiverseServer.Sessions.{Room, Supervisor}

  setup do
    {user, api} = user_with_token()
    app = Accounts.create_user_api_token(user, "app")
    seat = start_seat(user, "queue-seat", ["queue"])
    plain = start_seat(user, "plain-seat", [])

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(ClaudiverseServer.Sessions.Supervisor), is_pid(pid),
          do: DynamicSupervisor.terminate_child(ClaudiverseServer.Sessions.Supervisor, pid)
    end)

    %{user: user, api: api, app: app, seat: seat, plain: plain}
  end

  # A busy inbox seat: started, a sidecar, and one poll (which marks it an inbox seat).
  defp start_seat(user, title, caps) do
    session = session_fixture(user, %{title: title, capabilities: caps})
    {:ok, _} = Supervisor.start_room(session.id, owner_id: user.id)
    Room.register_sidecar(session.id, self())
    [] = SeatInbox.checkin(user.id, title)
    session
  end

  defp as(token), do: build_conn() |> put_req_header("authorization", "Bearer " <> token)
  defp send!(token, session, body), do: as(token) |> post("/api/notify/send", Map.put(body, :session_id, session.id)) |> json_response(200)
  defp inbox(ctx, session), do: SeatInbox.checkin(ctx.user.id, session.title)
  defp listed(session, queue), do: Room.mirror_messages(session.id, [%{"type" => "prompt_queue", "queue" => queue}])

  defp entry(id, state, kind \\ "followUp"),
    do: %{"id" => id, "text" => "t #{id}", "queued_at" => "2026-10-26T18:00:00Z", "kind" => kind, "source" => "cv", "state" => state}

  test "registration stores capabilities; a re-POST without them is no news", ctx do
    body = %{title: "reg-seat", claude_session_id: "c-1", capabilities: ["queue"]}
    %{"session" => %{"id" => id}} = as(ctx.api) |> post("/api/sessions", body) |> json_response(201)
    assert ClaudiverseServer.Sessions.get_session(id).capabilities == ["queue"]
    as(ctx.api) |> post("/api/sessions", Map.delete(body, :capabilities)) |> json_response(201)
    assert ClaudiverseServer.Sessions.get_session(id).capabilities == ["queue"]
  end

  defp idle(session), do: Room.mirror_messages(session.id, [%{"type" => "idle"}])
  # What the seat would run: a plain send arrives as text, an app's as a map.
  defp texts(ctx, session), do: Enum.map(inbox(ctx, session), &SeatInbox.text/1)

  test "an app's plain Send to a busy queue seat is queued there as a follow-up, with an id", ctx do
    assert %{"status" => "queued", "position" => 1, "message_id" => id} = send!(ctx.app, ctx.seat, %{content: "later"})
    assert [%{"text" => "later", "id" => ^id, "deliver" => "followUp", "source" => "app"}] = inbox(ctx, ctx.seat)
  end

  test "a seat's cv_send to a busy queue seat is bounced, not queued", ctx do
    assert %{"status" => "busy"} = send!(ctx.api, ctx.seat, %{content: "later", self: "sender-seat"})
    assert inbox(ctx, ctx.seat) == []
    assert %{"status" => "busy"} = send!(ctx.api, ctx.plain, %{content: "later", self: "sender-seat"})
    assert inbox(ctx, ctx.plain) == []
  end

  test "a seat's cv_send reaches an idle pi seat as [FROM -> TO] text", ctx do
    idle(ctx.seat)
    assert %{"status" => "delivered"} = send!(ctx.api, ctx.seat, %{content: "hello", self: "sender-seat"})
    assert texts(ctx, ctx.seat) == ["[sender-seat -> queue-seat] hello"]
  end

  test "a Claude seat gets [FROM -> TO] too; without self only a pi seat is told 'a seat'; the operator's sends get no prefix", ctx do
    idle(ctx.seat)
    send!(ctx.api, ctx.seat, %{content: "anon"})
    assert texts(ctx, ctx.seat) == ["[a seat -> queue-seat] anon"]
    idle(ctx.plain)
    send!(ctx.api, ctx.plain, %{content: "to claude", self: "sender-seat"})
    assert texts(ctx, ctx.plain) == ["[sender-seat -> plain-seat] to claude"]
    idle(ctx.plain)
    send!(ctx.api, ctx.plain, %{content: "scripted"})
    assert texts(ctx, ctx.plain) == ["scripted"]
    idle(ctx.seat)
    send!(ctx.app, ctx.seat, %{content: "from the operator"})
    assert texts(ctx, ctx.seat) == ["from the operator"]
  end

  test "a full queue bounces, and says so", ctx do
    listed(ctx.seat, for(i <- 1..20, do: entry("e#{i}", "queued")))
    assert %{"status" => "busy", "hint" => hint} = send!(ctx.app, ctx.seat, %{content: "one more"})
    assert hint =~ "queue is full: 20 waiting"
    assert inbox(ctx, ctx.seat) == []
  end

  test "an app's Send to a busy queue seat goes straight to the seat, not held", ctx do
    assert %{"status" => "delivered", "message_id" => id} = send!(ctx.app, ctx.seat, %{content: "go", force: true})
    assert [%{"text" => "go", "id" => ^id}] = inbox(ctx, ctx.seat)
    assert Room.get_agent_replay(ctx.seat.id).held == []
  end

  test "an app deletes a waiting entry: the seat gets {cancel: id}", ctx do
    listed(ctx.seat, [entry("a", "queued")])
    assert %{"status" => "requested"} = as(ctx.app) |> delete("/api/sessions/#{ctx.seat.id}/queue/a") |> json_response(200)
    assert [%{"cancel" => "a"}] = inbox(ctx, ctx.seat)
  end

  test "an entry already entering the run is too late; an unlisted one is 404", ctx do
    listed(ctx.seat, [entry("s", "steering", "steer")])
    assert %{"status" => "too_late"} = as(ctx.app) |> delete("/api/sessions/#{ctx.seat.id}/queue/s") |> json_response(200)
    assert as(ctx.app) |> delete("/api/sessions/#{ctx.seat.id}/queue/nope") |> json_response(404)
    assert inbox(ctx, ctx.seat) == []
  end

  test "an app makes a waiting follow-up steer; a steer already is 'already'", ctx do
    listed(ctx.seat, [entry("f", "queued"), entry("g", "queued", "steer")])
    assert %{"status" => "requested"} = as(ctx.app) |> post("/api/sessions/#{ctx.seat.id}/queue/f/steer") |> json_response(200)
    assert %{"status" => "already"} = as(ctx.app) |> post("/api/sessions/#{ctx.seat.id}/queue/g/steer") |> json_response(200)
    assert [%{"promote" => "f"}] = inbox(ctx, ctx.seat)
  end

  test "a seat's queue is app-only", ctx do
    listed(ctx.seat, [entry("a", "queued")])
    assert as(ctx.api) |> delete("/api/sessions/#{ctx.seat.id}/queue/a") |> json_response(403)
    assert as(ctx.api) |> post("/api/sessions/#{ctx.seat.id}/queue/a/steer") |> json_response(403)
    assert inbox(ctx, ctx.seat) == []
  end

  test "a control item never reaches a plain-text poller as a prompt" do
    assert SeatInbox.text(%{"cancel" => "a"}) == nil
    assert SeatInbox.text(%{"text" => "x", "id" => "i"}) == "x"
  end

  describe "force_send (SeatSettings)" do
    defp grant(ctx, title, on),
      do: as(ctx.app) |> put("/api/seat_settings/#{title}", %{force_send: on}) |> json_response(200)

    test "a granted seat's forced cv_send steers a busy pi seat (enters its running run), prefixed", ctx do
      %{"force_send" => true, "accept_all" => false} = grant(ctx, "boss-seat", true)
      assert %{"status" => "delivered", "message_id" => id} =
               send!(ctx.api, ctx.seat, %{content: "do this next", self: "boss-seat", force: true})
      assert [%{"text" => "[boss-seat -> queue-seat] do this next", "id" => ^id, "deliver" => "steer", "source" => "cv"}] = inbox(ctx, ctx.seat)
      assert as(ctx.api) |> post("/api/notify/send", %{session_id: ctx.seat.id, content: "x", self: "boss-seat", interrupt: true}) |> json_response(403)
    end

    test "every other seat's force is refused, and so is a granted seat's once the grant is off", ctx do
      assert %{"error" => err} = as(ctx.api) |> post("/api/notify/send", %{session_id: ctx.seat.id, content: "x", self: "other-seat", force: true}) |> json_response(403)
      assert err =~ "force_send"
      grant(ctx, "boss-seat", true)
      grant(ctx, "boss-seat", false)
      assert as(ctx.api) |> post("/api/notify/send", %{session_id: ctx.seat.id, content: "x", self: "boss-seat", force: true}) |> json_response(403)
      assert inbox(ctx, ctx.seat) == []
    end

    test "only an app sets it; setting one switch leaves the other as it was", ctx do
      assert as(ctx.api) |> put("/api/seat_settings/boss-seat", %{force_send: true}) |> json_response(403)
      as(ctx.app) |> put("/api/seat_settings/boss-seat", %{accept_all: true}) |> json_response(200)
      assert %{"accept_all" => true, "force_send" => true} = grant(ctx, "boss-seat", true)
      assert %{"title" => "boss-seat", "accept_all" => true, "force_send" => true} = as(ctx.api) |> get("/api/seat_settings/boss-seat") |> json_response(200)
      assert as(ctx.app) |> put("/api/seat_settings/boss-seat", %{force_send: "yes"}) |> json_response(400)
    end

    test "a granted seat's forced cv_send to a busy Claude seat is held, not steered", ctx do
      grant(ctx, "boss-seat", true)
      assert %{"status" => "held"} = send!(ctx.api, ctx.plain, %{content: "later", self: "boss-seat", force: true})
      assert inbox(ctx, ctx.plain) == []
    end
  end
end
