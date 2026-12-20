defmodule ClaudiverseServer.Sessions.RowTimeTest do
  @moduledoc """
  Every stored and replayed row carries a "timestamp": the row's own when it
  has one, else its arrival time (mod rows carry none), else, for rows stored
  before arrival times were stamped, the time the row was stored.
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
    %{session: session}
  end

  defp stop_room(id) do
    case Registry.lookup(ClaudiverseServer.Sessions.Registry, id) do
      [{pid, _}] -> ClaudiverseServer.Sessions.Supervisor.stop_room(pid)
      [] -> :ok
    end
  end

  defp row(uuid, extra \\ %{}),
    do: Map.merge(%{"type" => "assistant", "uuid" => uuid, "message" => %{"role" => "assistant", "content" => []}}, extra)

  defp iso?(t), do: match?({:ok, _, 0}, DateTime.from_iso8601(t))

  test "a row with no time gets its arrival time; a row's own time wins", %{session: session} do
    Room.mirror_messages(session.id, [row("bare"), row("own", %{"timestamp" => "2026-10-09T07:30:24.437Z"})])
    Room.get_status(session.id)

    [own, bare] = Sessions.recent_payloads(session.id, 10)
    assert bare["uuid"] == "bare" and iso?(bare["timestamp"])
    assert own["timestamp"] == "2026-10-09T07:30:24.437Z"
  end

  test "an agent_message's inner row is stamped too", %{session: session} do
    Room.mirror_messages(session.id, [%{"type" => "agent_message", "agent_id" => "a1", "message" => row("inner")}])
    Room.get_status(session.id)

    [agent_row] = Sessions.recent_agent_payloads(session.id, 10)
    assert iso?(agent_row["timestamp"])
    assert agent_row["message"]["timestamp"] == agent_row["timestamp"]
  end

  test "the agent buffer is the newest agent_* rows of every type, newest first, other rows left out", %{session: session} do
    types = ~w(agent_started agent_message assistant agent_turn_complete agent_message user agent_ended agents agent_message)

    for {type, seq} <- Enum.with_index(types, 100) do
      {:ok, _} = Sessions.create_message(%{type: type, payload: row("r#{seq}", %{"type" => type}), sequence: seq, session_id: session.id})
    end

    rows = Sessions.recent_agent_payloads(session.id, 5)
    assert Enum.map(rows, & &1["uuid"]) == ~w(r108 r107 r106 r104 r103)
    assert Enum.all?(rows, &(&1["type"] not in ["assistant", "user"]))
    assert length(Sessions.recent_agent_payloads(session.id, 50)) == 7
  end

  test "the replay read is bounded: rows far behind a run of stream events are not read", %{session: session} do
    {:ok, _} = Sessions.create_message(%{type: "assistant", payload: row("old"), sequence: 1, session_id: session.id})

    # 2 wanted rows look back at most 2 × 40 sequence numbers; 100 stream
    # events after "old" put it out of reach.
    for seq <- 2..101,
        do: {:ok, _} = Sessions.create_message(%{type: "stream_event", payload: %{"type" => "stream_event"}, sequence: seq, session_id: session.id})

    {:ok, _} = Sessions.create_message(%{type: "assistant", payload: row("new"), sequence: 102, session_id: session.id})

    assert Enum.map(Sessions.recent_payloads(session.id, 2), & &1["uuid"]) == ["new"]
    # A wide enough window still finds both, newest first.
    assert Enum.map(Sessions.recent_payloads(session.id, 3), & &1["uuid"]) == ["new", "old"]
  end

  test "a row stored with no time replays with the time it was stored", %{session: session} do
    {:ok, stored} = Sessions.create_message(%{type: "assistant", payload: row("old"), sequence: 0, session_id: session.id})

    [old] = Sessions.recent_payloads(session.id, 10)
    assert old["timestamp"] == NaiveDateTime.to_iso8601(stored.inserted_at) <> "Z"
  end
end
