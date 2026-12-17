defmodule ClaudiverseServerWeb.HeldMessagesTest do
  @moduledoc """
  An app's Send to a busy seat is held for its cancel window (Room.queue_message/3):
  delivered when the seat goes idle or the window ends, whichever is first,
  in send order; cancellable until then; sendable at once with interrupt. A
  fake sidecar (the test process) makes delivery observable.
  """
  use ClaudiverseServerWeb.ConnCase, async: false

  import ClaudiverseServer.Fixtures
  import Phoenix.ChannelTest, except: [connect: 2, connect: 3]

  @endpoint ClaudiverseServerWeb.Endpoint

  alias ClaudiverseServer.{Accounts, HeldMessages}
  alias ClaudiverseServer.Sessions.{Room, Supervisor}
  alias ClaudiverseServerWeb.{SessionChannel, UserSocket}

  setup do
    # Long enough that nothing goes out by its deadline unless a test waits for it.
    Application.put_env(:claudiverse_server, :held_window_ms, 5_000)
    on_exit(fn -> Application.delete_env(:claudiverse_server, :held_window_ms) end)
    {user, api} = user_with_token()
    app = Accounts.create_user_api_token(user, "app")
    session = session_fixture(user, %{title: "busy-seat"})
    {:ok, _} = Supervisor.start_room(session.id, owner_id: user.id)
    Room.register_sidecar(session.id, self())
    Phoenix.PubSub.subscribe(ClaudiverseServer.PubSub, "session:#{session.id}")

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(ClaudiverseServer.Sessions.Supervisor), is_pid(pid),
          do: DynamicSupervisor.terminate_child(ClaudiverseServer.Sessions.Supervisor, pid)
    end)

    %{user: user, api: api, app: app, session: session}
  end

  defp as(token), do: build_conn() |> put_req_header("authorization", "Bearer " <> token)
  defp send!(ctx, body), do: as(ctx.app) |> post("/api/notify/send", Map.put(body, :session_id, ctx.session.id)) |> json_response(200)
  defp hold!(ctx, text), do: %{"status" => "held"} = send!(ctx, %{content: text, force: true})
  defp cancel(ctx, id, token \\ nil), do: as(token || ctx.app) |> delete("/api/notify/held/#{id}")
  defp now(ctx, id, token \\ nil), do: as(token || ctx.app) |> post("/api/notify/held/#{id}/now")
  defp idle(ctx), do: Room.mirror_messages(ctx.session.id, [%{"type" => "idle"}])
  # The next `n` prompts the seat got, in the order it got them (assert_receive
  # would match each anywhere in the mailbox, whatever the order).
  defp delivered(n) do
    for _ <- 1..n do
      receive do
        {:forward_to_sidecar, "remote_input", %{"content" => c}} -> c
      after
        1_500 -> flunk("fewer than #{n} prompts delivered")
      end
    end
  end

  defp held_ids(ctx), do: Enum.map(Room.get_agent_replay(ctx.session.id).held, & &1["id"])

  test "a Send to a busy seat is held, with its id and deadline, and not delivered", ctx do
    before = DateTime.utc_now()
    r = hold!(ctx, "later")
    assert %{"message_id" => id, "deliver_at" => at} = r
    {:ok, at, 0} = DateTime.from_iso8601(at)
    assert DateTime.diff(at, before, :millisecond) in 4_900..5_200
    assert held_ids(ctx) == [id]
    refute_receive {:forward_to_sidecar, "remote_input", _}, 300
  end

  test "an idle seat gets a Send at once, no hold", ctx do
    idle(ctx)
    assert %{"status" => "delivered", "message_id" => _} = send!(ctx, %{content: "now", force: true})
    assert_receive {:forward_to_sidecar, "remote_input", %{"content" => "now"}}
    assert held_ids(ctx) == []
  end

  test "held messages go out the moment the seat goes idle, in send order", ctx do
    for t <- ~w(one two three), do: hold!(ctx, t)
    refute_receive {:forward_to_sidecar, "remote_input", _}, 200
    idle(ctx)
    assert delivered(3) == ~w(one two three)
    assert held_ids(ctx) == []
  end

  test "a held message goes out at its deadline when the seat stays busy, after those held before it", ctx do
    Application.put_env(:claudiverse_server, :held_window_ms, 300)
    hold!(ctx, "first")
    hold!(ctx, "second")
    assert delivered(2) == ["first", "second"]
    assert held_ids(ctx) == []
  end

  test "cancel before: cancelled and never delivered; cancel after: too_late; unknown: 404", ctx do
    %{"message_id" => a} = hold!(ctx, "take me back")
    %{"message_id" => b} = hold!(ctx, "keep me")
    assert json_response(cancel(ctx, a), 200) == %{"status" => "cancelled"}
    assert json_response(cancel(ctx, a), 200) == %{"status" => "cancelled"}
    assert held_ids(ctx) == [b]

    idle(ctx)
    assert_receive {:forward_to_sidecar, "remote_input", %{"content" => "keep me"}}, 1_000
    refute_receive {:forward_to_sidecar, "remote_input", %{"content" => "take me back"}}, 300
    assert json_response(cancel(ctx, b), 200) == %{"status" => "too_late"}
    assert json_response(cancel(ctx, "no-such-id"), 404)
  end

  test "held/now delivers it at once with interrupt, those held before it first; later ones stay held", ctx do
    hold!(ctx, "before")
    %{"message_id" => id} = hold!(ctx, "this one")
    %{"message_id" => later} = hold!(ctx, "after")

    assert json_response(now(ctx, id), 200) == %{"status" => "delivered", "message_id" => id}
    assert delivered(2) == ["before", "this one"]
    assert held_ids(ctx) == [later]
    assert json_response(now(ctx, id), 200) == %{"status" => "too_late"}
  end

  test "held/now's interrupt reaches an inbox seat's item", %{user: user} = ctx do
    title = "inbox-held-#{System.unique_integer([:positive])}"
    s = session_fixture(user, %{title: title})
    poll = fn -> as(ctx.api) |> get("/api/seats/#{title}/inbox?wait=1&format=json") end
    assert poll.().status == 204
    on_exit(fn -> ClaudiverseServer.SeatInbox.forget(user.id, title) end)

    %{"status" => "held", "message_id" => id} = as(ctx.app) |> post("/api/notify/send", %{session_id: s.id, content: "go", force: true}) |> json_response(200)
    assert json_response(now(ctx, id), 200)["status"] == "delivered"
    assert Jason.decode!(poll.().resp_body) == %{"prompts" => [%{"text" => "go", "id" => id, "interrupt" => true}]}
  end

  test "a Send now of a new message takes the held ones with it, ahead of it", ctx do
    hold!(ctx, "held a")
    hold!(ctx, "held b")
    assert %{"status" => "delivered"} = send!(ctx, %{content: "urgent", interrupt: true})
    assert delivered(3) == ["held a", "held b", "urgent"]
    assert held_ids(ctx) == []
  end

  test "the api token can use neither endpoint, and its sends are never held", ctx do
    %{"message_id" => id} = hold!(ctx, "mine")
    assert json_response(cancel(ctx, id, ctx.api), 403) == %{"error" => "held messages are app-only"}
    assert json_response(now(ctx, id, ctx.api), 403) == %{"error" => "held messages are app-only"}
    assert held_ids(ctx) == [id]
    assert %{"status" => "busy"} = as(ctx.api) |> post("/api/notify/send", %{session_id: ctx.session.id, content: "x"}) |> json_response(200)
    assert held_ids(ctx) == [id]
  end

  test "another user's held message is not found", ctx do
    %{"message_id" => id} = hold!(ctx, "mine")
    {other, _} = user_with_token(%{email: "other@example.com"})
    other_app = Accounts.create_user_api_token(other, "app")
    assert json_response(cancel(ctx, id, other_app), 404)
    assert held_ids(ctx) == [id]
  end

  test "viewers get the whole held list on each change, never stored; and in the replay", ctx do
    %{"message_id" => a} = hold!(ctx, "a")
    assert_receive {"message", %{"type" => "held_messages", "held" => [%{"id" => ^a, "text" => "a", "held_at" => _, "deliver_at" => _}]}}
    %{"message_id" => b} = hold!(ctx, "b")
    assert_receive {"message", %{"type" => "held_messages", "held" => [%{"id" => ^a}, %{"id" => ^b}]}}
    cancel(ctx, a)
    assert_receive {"message", %{"type" => "held_messages", "held" => [%{"id" => ^b}]}}

    {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => ctx.app})
    {:ok, _, _} = subscribe_and_join(socket, SessionChannel, "session:#{ctx.session.id}", %{"role" => "observer"})
    assert_push "replay", %{"held" => [%{"id" => ^b, "text" => "b"}], "messages" => []}

    assert ClaudiverseServer.Sessions.recent_payloads(ctx.session.id, 10) == []
  end

  test "a Send over the channel is held too", ctx do
    {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => ctx.app})
    {:ok, _, chan} = subscribe_and_join(socket, SessionChannel, "session:#{ctx.session.id}", %{"role" => "observer"})
    ref = Phoenix.ChannelTest.push(chan, "send_message", %{"content" => "via channel", "force" => true})
    assert_reply ref, :ok, %{status: "held", message_id: id, deliver_at: _}
    assert held_ids(ctx) == [id]
  end

  test "a server restart drops nothing held: the next Room holds it again, and delivers it", %{user: user} = ctx do
    %{"message_id" => id} = hold!(ctx, "survive me")
    [{pid, _}] = Registry.lookup(ClaudiverseServer.Sessions.Registry, ctx.session.id)
    Supervisor.stop_room(pid)

    {:ok, _} = Supervisor.start_room(ctx.session.id, owner_id: user.id)
    Room.register_sidecar(ctx.session.id, self())
    assert held_ids(ctx) == [id]
    idle(ctx)
    assert_receive {:forward_to_sidecar, "remote_input", %{"content" => "survive me"}}, 1_000
    # The Room forwards the prompt, then marks it delivered in the same
    # callback: a call to it returns only once the mark is written. Read
    # straight after the receive, the row was still "held" (1 run in 3,
    # 2026-11-27).
    [{room, _}] = Registry.lookup(ClaudiverseServer.Sessions.Registry, ctx.session.id)
    :sys.get_state(room)
    assert [] = HeldMessages.held(ctx.session.id)
  end
end
