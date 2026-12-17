defmodule ClaudiverseServerWeb.NotifyForceTest do
  @moduledoc """
  `force: true` on POST /api/notify/send delivers into a busy seat, and only
  for an "app" token. A fake sidecar (the test process) is registered on the
  Room, so delivery is observable as {:forward_to_sidecar, ...}.
  """
  use ClaudiverseServerWeb.ConnCase, async: false

  import ClaudiverseServer.Fixtures

  alias ClaudiverseServer.Accounts
  alias ClaudiverseServer.Sessions.{Room, Supervisor}

  setup do
    {user, api} = user_with_token()
    app = Accounts.create_user_api_token(user, "app")
    session = session_fixture(user, %{title: "busy-seat"})
    {:ok, _} = Supervisor.start_room(session.id, owner_id: user.id)
    Room.register_sidecar(session.id, self())

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(ClaudiverseServer.Sessions.Supervisor), is_pid(pid),
          do: DynamicSupervisor.terminate_child(ClaudiverseServer.Sessions.Supervisor, pid)
    end)

    %{api: api, app: app, session: session}
  end

  defp send_as(token, body) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> token)
    |> post("/api/notify/send", body)
  end

  test "the seat starts busy: an unforced send is refused as busy", ctx do
    assert %{"status" => "busy"} = send_as(ctx.api, %{session_id: ctx.session.id, content: "x"}) |> json_response(200)
    refute_receive {:forward_to_sidecar, "remote_input", _}, 200
  end

  test "force with the shared api token is 403 and delivers nothing", ctx do
    for force <- [true, "true"] do
      r = send_as(ctx.api, %{session_id: ctx.session.id, content: "pushed", force: force})
      assert json_response(r, 403) == %{"error" => "force is app-only unless the operator gives this seat force_send"}
    end

    refute_receive {:forward_to_sidecar, "remote_input", _}, 300
  end

  test "force with the app token reaches a busy seat: held for its cancel window, then delivered", ctx do
    r = send_as(ctx.app, %{session_id: ctx.session.id, content: "pushed", force: true})
    assert %{"status" => "held"} = json_response(r, 200)
    Room.mirror_messages(ctx.session.id, [%{"type" => "idle"}])
    assert_receive {:forward_to_sidecar, "remote_input", %{"content" => "pushed"}}
  end

  test "a mod seat is sent no slash command but /compact; a patched seat is left alone", ctx do
    ClaudiverseServer.Repo.update!(Ecto.Changeset.change(ctx.session, client_version: "2.1.292 (Claude Code) [claudiverse-mod]"))
    r = send_as(ctx.app, %{session_id: ctx.session.id, content: "/model opus", force: true}) |> json_response(200)
    assert %{"status" => "refused", "error" => error} = r
    assert error =~ "/model opus was not delivered"
    refute_receive {:forward_to_sidecar, "remote_input", _}, 200

    # Not refused: held, as any Send to a busy seat.
    assert %{"status" => "held"} = send_as(ctx.app, %{session_id: ctx.session.id, content: "/compact", force: true}) |> json_response(200)
    assert %{"status" => "held"} = send_as(ctx.app, %{session_id: ctx.session.id, content: "see a/b /model", force: true}) |> json_response(200)

    ClaudiverseServer.Repo.update!(Ecto.Changeset.change(ctx.session, client_version: "2.1.289 (Claude Code) [claudiverse]"))
    assert %{"status" => "held"} = send_as(ctx.app, %{session_id: ctx.session.id, content: "/model opus", force: true}) |> json_response(200)
  end

  test "/mcp reconnect|enable|disable reaches a mod seat on 0.13.0+; bare /mcp and other verbs never do", ctx do
    send = fn content -> send_as(ctx.app, %{session_id: ctx.session.id, content: content, force: true}) |> json_response(200) end

    ClaudiverseServer.Repo.update!(Ecto.Changeset.change(ctx.session, client_version: "2.1.316 (Claude Code) [claudiverse-mod 0.13.0]"))
    for ok <- ["/mcp reconnect all", "/mcp enable playwright", "/mcp disable gmail"],
        do: assert(%{"status" => "held"} = send.(ok))

    for no <- ["/mcp", "/mcp remove playwright", "/mcp reconnect"] do
      assert %{"status" => "refused", "error" => error} = send.(no)
      assert error =~ "only /compact, /mcp reconnect|enable|disable <server|all> are run"
    end

    # An older mod would refuse it on the seat, where its sender never hears.
    ClaudiverseServer.Repo.update!(Ecto.Changeset.change(ctx.session, client_version: "2.1.316 (Claude Code) [claudiverse-mod 0.12.4]"))
    assert %{"status" => "refused", "error" => error} = send.("/mcp reconnect all")
    assert error =~ "needs claudiverse-seat 0.13.0+"
    assert error =~ "claudiverse-seat 0.12.4"
    assert %{"status" => "held"} = send.("/compact")
  end

  test "a seat's slash command goes out without the [FROM -> TO] label; its prompt keeps it", ctx do
    ClaudiverseServer.Repo.update!(Ecto.Changeset.change(ctx.session, client_version: "2.1.316 (Claude Code) [claudiverse-mod 0.13.0]"))
    Room.mirror_messages(ctx.session.id, [%{"type" => "idle"}])

    assert %{"status" => "delivered"} = send_as(ctx.api, %{session_id: ctx.session.id, content: "/mcp reconnect all", self: "Failover"}) |> json_response(200)
    assert_receive {:forward_to_sidecar, "remote_input", %{"content" => "/mcp reconnect all"}}

    Room.mirror_messages(ctx.session.id, [%{"type" => "idle"}])
    assert %{"status" => "delivered"} = send_as(ctx.api, %{session_id: ctx.session.id, content: "please run /mcp", self: "Failover"}) |> json_response(200)
    assert_receive {:forward_to_sidecar, "remote_input", %{"content" => "[Failover -> busy-seat] please run /mcp"}}
  end

  test "interrupt with the shared api token is 403 and delivers nothing", ctx do
    for interrupt <- [true, "true"] do
      r = send_as(ctx.api, %{session_id: ctx.session.id, content: "stop and do this", interrupt: interrupt})
      assert json_response(r, 403) == %{"error" => "interrupt is app-only"}
    end

    refute_receive {:forward_to_sidecar, "remote_input", _}, 300
  end

  test "an app's send is given a fresh message_id; interrupt implies force and reaches a sidecar as the text", ctx do
    # Held (the seat is busy), with its id.
    r1 = send_as(ctx.app, %{session_id: ctx.session.id, content: "pushed", force: true}) |> json_response(200)
    assert %{"status" => "held", "message_id" => id1} = r1
    assert id1 =~ ~r/\A[A-Za-z0-9_-]{16}\z/

    # The seat is busy and no force is given: interrupt alone delivers, the held one ahead of it.
    r2 = send_as(ctx.app, %{session_id: ctx.session.id, content: "now", interrupt: true}) |> json_response(200)
    assert %{"status" => "delivered", "message_id" => id2} = r2
    assert id2 != id1

    assert_receive {:forward_to_sidecar, "remote_input", %{"content" => "pushed"}}
    assert_receive {:forward_to_sidecar, "remote_input", %{"content" => "now"}}
  end

  test "a send that is not delivered carries no message_id", ctx do
    r = send_as(ctx.app, %{session_id: ctx.session.id, content: "x"}) |> json_response(200)
    assert r["status"] == "busy"
    refute Map.has_key?(r, "message_id")
  end

  test "the app token without force still respects busy", ctx do
    assert %{"status" => "busy"} = send_as(ctx.app, %{session_id: ctx.session.id, content: "x"}) |> json_response(200)
    refute_receive {:forward_to_sidecar, "remote_input", _}, 200
  end

  test "a send to a stopped row is not reported delivered; it names the title's live row", ctx do
    {:ok, old} = ClaudiverseServer.Sessions.update_session(ctx.session, %{status: :stopped})
    live = session_fixture(ctx.session.user_id |> ClaudiverseServer.Accounts.get_user!(), %{title: "busy-seat"})

    for token <- [ctx.api, ctx.app], body <- [%{session_id: old.id, content: "hi"}, %{session_id: old.id, content: "hi", force: true}],
        token == ctx.app or not Map.has_key?(body, :force) do
      assert %{"status" => "stopped", "live_session_id" => live_id} = send_as(token, body) |> json_response(200)
      assert live_id == live.id
    end

    refute_receive {:forward_to_sidecar, "remote_input", _}, 200
  end
end
