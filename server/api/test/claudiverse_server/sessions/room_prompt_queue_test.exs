defmodule ClaudiverseServer.Sessions.RoomPromptQueueTest do
  @moduledoc """
  A seat's own prompt queue, the apps' Outbox (claudiverse-seat 0.12.0's
  prompt_queue rows): the latest queue replaces the last, is sent to viewers,
  stays out of main's replay (and of a resumed seat's earlier conversation),
  leaves readiness alone, and survives a Room restart.
  """
  use ClaudiverseServer.DataCase

  alias ClaudiverseServer.Sessions
  alias ClaudiverseServer.Sessions.Room
  import ClaudiverseServer.Fixtures

  setup do
    user = user_fixture()
    session = session_fixture(user)
    stop_room(session.id)
    {:ok, _} = ClaudiverseServer.Sessions.Supervisor.start_room(session.id, owner_id: user.id)
    on_exit(fn -> stop_room(session.id) end)
    %{user: user, session: session}
  end

  defp stop_room(id) do
    case Registry.lookup(ClaudiverseServer.Sessions.Registry, id) do
      [{pid, _}] -> ClaudiverseServer.Sessions.Supervisor.stop_room(pid)
      [] -> :ok
    end
  end

  defp item(id, state \\ "queued"), do: %{"id" => id, "text" => "prompt #{id}", "queued_at" => "2026-10-15T08:00:00.000Z", "state" => state}

  defp report(session, queue) do
    Room.mirror_messages(session.id, [%{"type" => "prompt_queue", "queue" => queue}])
    Room.get_status(session.id)
  end

  test "the latest queue replaces the last, reaches viewers, and stays out of main's replay", %{session: session} do
    Phoenix.PubSub.subscribe(ClaudiverseServer.PubSub, "session:#{session.id}")
    report(session, [item("a", "interrupting"), item("b")])
    assert_receive {"message", %{"type" => "prompt_queue", "queue" => [%{"id" => "a"}, %{"id" => "b"}]}}

    report(session, [item("b")])
    assert Room.get_agent_replay(session.id).prompt_queue == [item("b")]

    report(session, [])
    assert Room.get_agent_replay(session.id).prompt_queue == []

    assert Room.get_replay_buffer(session.id) == []
    assert Sessions.recent_payloads(session.id, 10) == []
  end

  test "a queue report is not a turn: an idle seat stays idle", %{session: session} do
    Room.mirror_messages(session.id, [%{"type" => "idle"}])
    assert report(session, [item("a")]).idle == true
  end

  test "a Room that starts again reports the stored queue", %{user: user, session: session} do
    report(session, [item("a"), item("b")])
    report(session, [item("b")])
    stop_room(session.id)
    {:ok, _} = ClaudiverseServer.Sessions.Supervisor.start_room(session.id, owner_id: user.id)

    assert Room.get_agent_replay(session.id).prompt_queue == [item("b")]
  end

  test "a seat that never reported has none, and so has a seat with no Room", %{session: session} do
    assert Room.get_agent_replay(session.id).prompt_queue == []
    stop_room(session.id)
    assert Room.get_agent_replay(session.id).prompt_queue == []
  end

  test "an earlier row's queue is not part of a resumed seat's earlier conversation", %{user: user} do
    conv = "5a0c7d2e-1b3f-4e6a-9c8d-7f6e5d4c3b2a"
    earlier = session_fixture(user, %{title: "r", claude_session_id: conv, status: :stopped})
    said = %{"type" => "assistant", "text" => "hi"}
    {:ok, _} = Sessions.create_message(%{type: "assistant", payload: said, sequence: 1, session_id: earlier.id})
    {:ok, _} = Sessions.create_message(%{type: "prompt_queue", payload: %{"type" => "prompt_queue", "queue" => [item("a")]}, sequence: 2, session_id: earlier.id})
    current = session_fixture(user, %{title: "r", claude_session_id: "6b1d8e3f-2c4a-4f7b-8d9e-8a7f6e5d4c3b"})
    {:ok, current} = current |> Ecto.Changeset.change(conversation_id: conv) |> ClaudiverseServer.Repo.update()

    assert Sessions.earlier_conversation(current.id) == [said]
  end
end
