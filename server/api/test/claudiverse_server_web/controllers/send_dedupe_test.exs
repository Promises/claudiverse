defmodule ClaudiverseServerWeb.SendDedupeTest do
  @moduledoc """
  An app's send is idempotent against retries (Room: app_send): a repeat of
  one of the last 120 s, by client_send_id when given, else by text, is
  answered with that message and sends nothing. MEASURED 2026-10-16: an app
  that did not know "held" re-sent one message to vm_management-5185 27 times
  in 100 s, and every copy reached Claude's queue.
  """
  use ClaudiverseServerWeb.ConnCase, async: false

  import ClaudiverseServer.Fixtures
  import ExUnit.CaptureLog
  import Ecto.Query
  import Phoenix.ChannelTest, except: [connect: 2, connect: 3]

  @endpoint ClaudiverseServerWeb.Endpoint

  alias ClaudiverseServer.{Accounts, HeldMessages, Repo}
  alias ClaudiverseServer.Sessions.{Room, Supervisor}
  alias ClaudiverseServerWeb.{SessionChannel, UserSocket}

  setup do
    Application.put_env(:claudiverse_server, :held_window_ms, 5_000)
    on_exit(fn ->
      Application.delete_env(:claudiverse_server, :held_window_ms)
      Application.delete_env(:claudiverse_server, :send_dedupe_ms)
    end)

    {user, api} = user_with_token()
    app = Accounts.create_user_api_token(user, "app")
    session = seat!(user, "vm_management-5185")

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(ClaudiverseServer.Sessions.Supervisor), is_pid(pid),
          do: DynamicSupervisor.terminate_child(ClaudiverseServer.Sessions.Supervisor, pid)
    end)

    %{user: user, api: api, app: app, session: session}
  end

  # A busy seat whose deliveries reach the test process.
  defp seat!(user, title) do
    s = session_fixture(user, %{title: title})
    {:ok, _} = Supervisor.start_room(s.id, owner_id: user.id)
    Room.register_sidecar(s.id, self())
    s
  end

  defp send!(ctx, session, body),
    do: build_conn() |> put_req_header("authorization", "Bearer " <> ctx.app) |> post("/api/notify/send", Map.put(body, :session_id, session.id)) |> json_response(200)

  defp rows(session), do: from(h in HeldMessages, where: h.session_id == ^session.id) |> Repo.aggregate(:count)
  defp idle(session), do: Room.mirror_messages(session.id, [%{"type" => "idle"}])

  defp delivered do
    receive do
      {:forward_to_sidecar, "remote_input", %{"content" => c}} -> [c | delivered()]
    after
      300 -> []
    end
  end

  test "27 rapid identical Sends are one message: one row, one id, delivered once, each retry logged", ctx do
    log =
      capture_log(fn ->
        replies = for _ <- 1..27, do: send!(ctx, ctx.session, %{content: "restart the VM", force: true})
        assert [%{"status" => "held", "message_id" => id, "deliver_at" => at}] = Enum.uniq(replies)
        assert is_binary(id) and is_binary(at)
      end)

    assert length(Regex.scan(~r/\[held\] duplicate send suppressed session=#{ctx.session.id} id=/, log)) == 26
    assert rows(ctx.session) == 1
    idle(ctx.session)
    assert delivered() == ["restart the VM"]
  end

  test "a retry after it went out is answered delivered, with its id, and not sent again", ctx do
    idle(ctx.session)
    %{"status" => "delivered", "message_id" => id} = send!(ctx, ctx.session, %{content: "once", force: true})
    assert send!(ctx, ctx.session, %{content: "once", force: true}) == %{"status" => "delivered", "message_id" => id}
    assert delivered() == ["once"]
  end

  test "the same text after the window is a real repeat: a new message", ctx do
    Application.put_env(:claudiverse_server, :send_dedupe_ms, 200)
    %{"message_id" => first} = send!(ctx, ctx.session, %{content: "again", force: true})
    idle(ctx.session)
    assert delivered() == ["again"]
    Process.sleep(300)
    %{"message_id" => second} = send!(ctx, ctx.session, %{content: "again", force: true})
    assert second != first
    assert rows(ctx.session) == 2
  end

  test "a message still held counts, however long ago it was sent", ctx do
    Application.put_env(:claudiverse_server, :send_dedupe_ms, 100)
    %{"message_id" => id} = send!(ctx, ctx.session, %{content: "still held", force: true})
    Process.sleep(200)
    assert %{"status" => "held", "message_id" => ^id} = send!(ctx, ctx.session, %{content: "still held", force: true})
  end

  test "another seat is not deduplicated", ctx do
    other = seat!(ctx.user, "other-seat")
    %{"message_id" => a} = send!(ctx, ctx.session, %{content: "same text", force: true})
    %{"message_id" => b} = send!(ctx, other, %{content: "same text", force: true})
    assert a != b
    assert {rows(ctx.session), rows(other)} == {1, 1}
  end

  test "client_send_id decides when given: the same id is one message, a new id a new one", ctx do
    %{"message_id" => a} = send!(ctx, ctx.session, %{content: "x", force: true, client_send_id: "c-1"})
    assert %{"message_id" => ^a} = send!(ctx, ctx.session, %{content: "x (edited)", force: true, client_send_id: "c-1"})
    %{"message_id" => b} = send!(ctx, ctx.session, %{content: "x", force: true, client_send_id: "c-2"})
    assert b != a
    assert rows(ctx.session) == 2
  end

  test "a cancelled message sent again is meant: a new message", ctx do
    %{"message_id" => a} = send!(ctx, ctx.session, %{content: "oops", force: true})
    build_conn() |> put_req_header("authorization", "Bearer " <> ctx.app) |> delete("/api/notify/held/#{a}") |> json_response(200)
    %{"status" => "held", "message_id" => b} = send!(ctx, ctx.session, %{content: "oops", force: true})
    assert b != a
  end

  test "a repeated Send now maps to the first and does not interrupt twice; a Send is not a Send now", ctx do
    %{"status" => "delivered", "message_id" => a} = send!(ctx, ctx.session, %{content: "stop", interrupt: true})
    assert send!(ctx, ctx.session, %{content: "stop", interrupt: true}) == %{"status" => "delivered", "message_id" => a}
    assert delivered() == ["stop"]
    %{"status" => "held", "message_id" => b} = send!(ctx, ctx.session, %{content: "stop", force: true})
    assert b != a
  end

  test "a retry over the channel is the same message", ctx do
    {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => ctx.app})
    {:ok, _, chan} = subscribe_and_join(socket, SessionChannel, "session:#{ctx.session.id}", %{"role" => "observer"})
    ref = Phoenix.ChannelTest.push(chan, "send_message", %{"content" => "hi", "force" => true})
    assert_reply ref, :ok, %{status: "held", message_id: id}
    ref = Phoenix.ChannelTest.push(chan, "send_message", %{"content" => "hi", "force" => true})
    assert_reply ref, :ok, %{status: "held", message_id: ^id}
    assert rows(ctx.session) == 1
  end
end
