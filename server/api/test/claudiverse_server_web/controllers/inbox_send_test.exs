defmodule ClaudiverseServerWeb.InboxSendTest do
  @moduledoc """
  An app's send reaches a mod seat's inbox with its message id, and with
  interrupt: true for "send now" (claudiverse-seat 0.12.0). A poll with
  format=json gets each item as {"text", "id"?, "interrupt"?}; a poll
  without it (an older mod) gets the texts alone, as before.
  """
  use ClaudiverseServerWeb.ConnCase, async: false

  import ClaudiverseServer.Fixtures

  alias ClaudiverseServer.Accounts
  alias ClaudiverseServer.Sessions.Room

  setup do
    {user, api} = user_with_token()
    app = Accounts.create_user_api_token(user, "app")
    title = "outbox-seat-#{System.unique_integer([:positive])}"
    session = session_fixture(user, %{title: title})

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(ClaudiverseServer.Sessions.Supervisor), is_pid(pid),
          do: DynamicSupervisor.terminate_child(ClaudiverseServer.Sessions.Supervisor, pid)

      ClaudiverseServer.SeatInbox.forget(user.id, title)
    end)

    ctx = %{user: user, api: api, app: app, session: session, title: title}
    # One poll makes it an inbox seat (and starts its Room); later sends queue for the next poll.
    assert poll(ctx, "").status == 204
    ctx
  end

  defp poll(ctx, query),
    do: build_conn() |> put_req_header("authorization", "Bearer " <> ctx.api) |> get("/api/seats/#{ctx.title}/inbox?wait=1#{query}")

  defp send_as(token, body),
    do: build_conn() |> put_req_header("authorization", "Bearer " <> token) |> post("/api/notify/send", body) |> json_response(200)

  defp idle(ctx) do
    Room.mirror_messages(ctx.session.id, [%{"type" => "idle"}])
    Room.get_status(ctx.session.id)
  end

  test "format=json: an app's items carry their id and interrupt, a plain send is {text}", ctx do
    idle(ctx)
    assert send_as(ctx.api, %{session_id: ctx.session.id, content: "from a seat"}) == %{"status" => "delivered"}
    %{"message_id" => now} = send_as(ctx.app, %{session_id: ctx.session.id, content: "stop and do this", interrupt: true})
    # An idle seat's Send is delivered, not held.
    idle(ctx)
    %{"message_id" => later} = send_as(ctx.app, %{session_id: ctx.session.id, content: "after that", force: true})

    r = poll(ctx, "&format=json")
    assert r.status == 200
    assert ["application/json" <> _] = get_resp_header(r, "content-type")

    assert Jason.decode!(r.resp_body) == %{
             "prompts" => [
               %{"text" => "from a seat"},
               %{"text" => "stop and do this", "id" => now, "interrupt" => true},
               %{"text" => "after that", "id" => later}
             ]
           }
  end

  test "without format=json the texts alone, joined by a blank line, as an older mod reads them", ctx do
    send_as(ctx.app, %{session_id: ctx.session.id, content: "one", interrupt: true})
    idle(ctx)
    send_as(ctx.app, %{session_id: ctx.session.id, content: "two", force: true})

    r = poll(ctx, "")
    assert r.status == 200
    assert ["text/plain" <> _] = get_resp_header(r, "content-type")
    assert r.resp_body == "one\n\ntwo"
  end

  test "a waiting poller gets an app's item as JSON too", ctx do
    task = Task.async(fn -> build_conn() |> put_req_header("authorization", "Bearer " <> ctx.api) |> get("/api/seats/#{ctx.title}/inbox?wait=5&format=json") end)
    # The poller is registered once the seat reads linked.
    Enum.find_value(1..100, fn _ -> ClaudiverseServer.SeatLinks.linked?(:inbox, ctx.user.id, ctx.title) || (Process.sleep(20) && nil) end)
    %{"message_id" => id} = send_as(ctx.app, %{session_id: ctx.session.id, content: "live", interrupt: true})

    r = Task.await(task, 10_000)
    assert Jason.decode!(r.resp_body) == %{"prompts" => [%{"text" => "live", "id" => id, "interrupt" => true}]}
  end

  test "an inbox gone stale hands its queued app items to the sidecar as text", ctx do
    idle(ctx)
    send_as(ctx.app, %{session_id: ctx.session.id, content: "queued first", force: true})

    Room.register_sidecar(ctx.session.id, self())
    prev = Application.get_env(:claudiverse_server, :inbox_stale_ms)
    Application.put_env(:claudiverse_server, :inbox_stale_ms, 0)
    on_exit(fn -> if prev, do: Application.put_env(:claudiverse_server, :inbox_stale_ms, prev), else: Application.delete_env(:claudiverse_server, :inbox_stale_ms) end)
    Process.sleep(5)

    idle(ctx)
    send_as(ctx.app, %{session_id: ctx.session.id, content: "second", force: true})
    assert_receive {:forward_to_sidecar, "remote_input", %{"content" => "queued first"}}
    assert_receive {:forward_to_sidecar, "remote_input", %{"content" => "second"}}
  end
end
