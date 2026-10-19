defmodule ClaudiverseServer.AutoRestartTest do
  @moduledoc """
  AutoRestart.Job: outdated idle seats restarted on their own, where the
  operator turned it on, through the app's restart path; the machine's
  restart_plan / restart_seat played by the test process over a real host
  channel (as in RestartTest).
  """
  use ClaudiverseServerWeb.ConnCase, async: false

  import ClaudiverseServer.Fixtures
  import Ecto.Query
  import Phoenix.ChannelTest, except: [connect: 2, connect: 3]

  @endpoint ClaudiverseServerWeb.Endpoint

  alias ClaudiverseServer.{Accounts, AutoRestart, Fleets, Hosts, Repo}
  alias ClaudiverseServer.AutoRestart.Job
  alias ClaudiverseServer.Profiles.Profile
  alias ClaudiverseServer.Sessions.Session
  alias ClaudiverseServerWeb.{HostChannel, UserSocket}

  @old "2.1.296 (Claude Code) [claudiverse-mod 0.12.1]"
  @current "2.1.300 (Claude Code) [claudiverse-mod 0.12.1]"
  @spawn %{"options" => ["model"], "runtime" => "stock+mod", "version" => "2.1.300"}
  @runtimes [%{"name" => "stock+mod", "version" => "2.1.300", "mod_version" => "0.12.1"}, %{"name" => "patched", "version" => "2.1.289"}]

  setup do
    {user, _api} = user_with_token()
    {:ok, host} = Accounts.create_host_token(user, "m5")
    {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => host})
    {:ok, _, chan} =
      subscribe_and_join(socket, HostChannel, "host:m5", %{"roots" => ["/srv"], "version" => "0.16.0", "spawn" => @spawn, "runtimes" => @runtimes})

    Phoenix.PubSub.subscribe(ClaudiverseServer.PubSub, Hosts.events_topic(user.id))
    Application.put_env(:claudiverse_server, :restart_register_ms, 2_000)
    on_exit(fn -> Application.delete_env(:claudiverse_server, :restart_register_ms) end)
    %{user: user, chan: chan}
  end

  defp on!(ctx, attrs \\ %{"enabled" => true}), do: {:ok, _} = AutoRestart.put(ctx.user.id, attrs)

  # A running seat on m5, connected, idle (or busy), last active `idle_s` ago.
  defp seat!(ctx, attrs) do
    {busy, attrs} = Map.pop(attrs, :busy, false)
    {idle_s, attrs} = Map.pop(attrs, :idle_s, 600)

    s = session_fixture(ctx.user, Map.merge(%{host: "m5", status: :running, claude_session_id: Ecto.UUID.generate(),
                                              client_version: @old, working_directory: "/srv/a"}, attrs))
    at = NaiveDateTime.utc_now() |> NaiveDateTime.add(-idle_s) |> NaiveDateTime.truncate(:second)
    Repo.update_all(from(x in Session, where: x.id == ^s.id), set: [inserted_at: at, updated_at: at])
    {:ok, pid} = ClaudiverseServer.Sessions.Supervisor.start_room(s.id, owner_id: ctx.user.id)
    me = self()
    :sys.replace_state(pid, &%{&1 | idle: not busy, readiness_known: true, sidecar_channel_pid: me})
    on_exit(fn -> if Process.alive?(pid), do: ClaudiverseServer.Sessions.Supervisor.stop_room(pid) end)
    Repo.get!(Session, s.id)
  end

  defp tick, do: Task.async(fn -> Job.tick() end)

  # The machine's plan for each seat it is asked about; returns their claude session ids.
  defp answer_plans(chan, n) do
    for _ <- 1..n do
      assert_push "request", %{"request_id" => rid, "op" => "restart_plan", "args" => %{"session_id" => sid}}, 2_000
      Phoenix.ChannelTest.push(chan, "reply", %{"request_id" => rid, "ok" => true,
        "result" => %{"action" => "restart", "via" => "spawn", "target_version" => "2.1.300", "argv" => [], "env" => []}})
      sid
    end
  end

  # The machine restarts `s`: it comes back on its row as `version`.
  defp answer_restart(chan, s, version \\ @current) do
    assert_push "request", %{"request_id" => rid, "op" => "restart_seat", "args" => %{"session_id" => sid}}, 3_000
    assert sid == s.claude_session_id
    Repo.update_all(from(x in Session, where: x.id == ^s.id),
      set: [client_version: version, updated_at: NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)])
    Phoenix.ChannelTest.push(chan, "reply", %{"request_id" => rid, "ok" => true, "result" => %{"action" => "restart", "target_version" => "2.1.300"}})
  end

  test "off until the operator turns it on: nothing is planned or asked", ctx do
    seat!(ctx, %{title: "old"})
    assert AutoRestart.get(ctx.user.id) == %{enabled: false, min_idle_s: 300}
    assert Job.tick() == :nothing
    refute_push "request", _, 300
  end

  test "only outdated seats idle long enough, never busy, protected, runner or paused ones; one at a time, origin auto", ctx do
    on!(ctx)
    a = seat!(ctx, %{title: "a-old"})
    b = seat!(ctx, %{title: "b-old"})
    seat!(ctx, %{title: "c-current", client_version: @current})
    seat!(ctx, %{title: "d-recent", idle_s: 120})
    seat!(ctx, %{title: "e-busy", busy: true})
    {:ok, p} = Repo.insert(%Profile{user_id: ctx.user.id, name: "f-ceo", machine: "m5", folder: "/srv/a", runtime: "stock+mod",
                                    permission_mode: "auto", revision: 1, mcp: [], protected: true})
    seat!(ctx, %{title: "f-ceo", profile_id: p.id})
    seat!(ctx, %{title: "g-worker", origin: "runner"})
    :ok = Fleets.set_paused(ctx.user.id, "lorem-fleet", true)
    seat!(ctx, %{title: "h-paused", fleet: "lorem-fleet"})

    t = tick()
    assert Enum.sort(answer_plans(ctx.chan, 2)) == Enum.sort([a.claude_session_id, b.claude_session_id])
    uid = ctx.user.id
    assert {:started, ^uid, "m5", ["a-old", "b-old"]} = Task.await(t, 10_000)
    refute_push "request", %{"op" => "restart_plan"}, 300

    assert_receive {"restart_batch", %{state: "started", host: "m5", total: 2, origin: "auto", batch_id: batch}}, 2_000
    answer_restart(ctx.chan, a)
    # One at a time: b's restart is not asked for until a's is done.
    assert_receive {"seat_restart", %{title: "a-old", outcome: "restarted", origin: "auto", batch_id: ^batch, new_version: "2.1.300"}}, 5_000
    answer_restart(ctx.chan, b)
    assert_receive {"seat_restart", %{title: "b-old", outcome: "restarted", origin: "auto"}}, 5_000
    assert_receive {"restart_batch", %{state: "done", origin: "auto", counts: %{"restarted" => 2}}}, 2_000
    refute_receive {"seat_restart", %{outcome: "skipped"}}, 100
  end

  test "b's restart waits for a's", ctx do
    on!(ctx)
    a = seat!(ctx, %{title: "a-old"})
    seat!(ctx, %{title: "b-old"})
    t = tick()
    answer_plans(ctx.chan, 2)
    Task.await(t, 10_000)
    assert_push "request", %{"op" => "restart_seat", "args" => %{"session_id" => sid}}, 3_000
    assert sid == a.claude_session_id
    refute_push "request", %{"op" => "restart_seat"}, 500
  end

  test "the mod's version counts: an older or unversioned mod is outdated on the same Claude Code", ctx do
    on!(ctx)
    older = seat!(ctx, %{title: "m-older", client_version: "2.1.300 (Claude Code) [claudiverse-mod 0.12.0]"})
    bare = seat!(ctx, %{title: "m-unversioned", client_version: "2.1.300 (Claude Code) [claudiverse-mod]"})
    seat!(ctx, %{title: "m-current", client_version: @current})

    t = tick()
    assert Enum.sort(answer_plans(ctx.chan, 2)) == Enum.sort([older.claude_session_id, bare.claude_session_id])
    assert {:started, _, "m5", ["m-older", "m-unversioned"]} = Task.await(t, 10_000)
  end

  test "a fleet's override: on for its fleet while the user's is off, with its own min_idle_s", ctx do
    :ok = AutoRestart.put_fleet(ctx.user.id, "ipsum-fleet", %{"enabled" => true, "min_idle_s" => 900})
    long = seat!(ctx, %{title: "ipsum-long", fleet: "ipsum-fleet", idle_s: 1_200})
    seat!(ctx, %{title: "ipsum-short", fleet: "ipsum-fleet", idle_s: 600})
    seat!(ctx, %{title: "loose", idle_s: 1_200})

    t = tick()
    assert answer_plans(ctx.chan, 1) == [long.claude_session_id]
    assert {:started, _, "m5", ["ipsum-long"]} = Task.await(t, 10_000)
  end

  test "never more than one batch in flight", ctx do
    on!(ctx)
    seat!(ctx, %{title: "a-old"})
    t = tick()
    answer_plans(ctx.chan, 1)
    assert {:started, _, _, _} = Task.await(t, 10_000)
    assert_push "request", %{"op" => "restart_seat"}, 3_000
    seat!(ctx, %{title: "z-old"})
    assert Job.tick() == :in_flight
    refute_push "request", _, 300
  end

  test "a machine that refuses is backed off", ctx do
    on!(ctx)
    seat!(ctx, %{title: "a-old"})
    t = tick()
    assert_push "request", %{"request_id" => rid, "op" => "restart_plan"}, 2_000
    Phoenix.ChannelTest.push(ctx.chan, "reply", %{"request_id" => rid, "ok" => false, "code" => "limit", "error" => "would exceed max_seats"})
    assert Task.await(t, 10_000) == :nothing
    assert Job.tick() == :nothing
    refute_push "request", _, 300
  end

  test "a seat that is not Claude Code (a pi seat) is never planned, though the runtime has a mod", ctx do
    on!(ctx)
    seat!(ctx, %{title: "a-pi", client_version: "pi [claudiverse-pi-seat 0.2.0]"})
    seat!(ctx, %{title: "b-unversioned", client_version: nil})
    cc = seat!(ctx, %{title: "c-old"})

    t = tick()
    assert answer_plans(ctx.chan, 1) == [cc.claude_session_id]
    assert {:started, _, "m5", ["c-old"]} = Task.await(t, 10_000)
    refute_push "request", %{"op" => "restart_plan"}, 300
  end

  # The machine refuses one seat's plan with `code`, then a second seat is
  # outdated too: is the machine asked about it, and about the first again?
  defp refuse_one_then_add(ctx, code) do
    on!(ctx)
    seat!(ctx, %{title: "a-old"})
    t = tick()
    assert_push "request", %{"request_id" => rid, "op" => "restart_plan"}, 2_000
    Phoenix.ChannelTest.push(ctx.chan, "reply", %{"request_id" => rid, "ok" => false, "code" => code, "error" => "#{code}: a-old"})
    assert Task.await(t, 10_000) == :nothing
    seat!(ctx, %{title: "b-old"})
    Task.async(fn -> Job.tick() end)
  end

  test "a seat its machine refuses alone is left for the hour; the machine is not backed off", ctx do
    for code <- ["not_allowed", "not_found"] do
      t = refuse_one_then_add(ctx, code)
      # Only b is asked about: a is cooling, the machine is not.
      [sid] = answer_plans(ctx.chan, 1)
      assert {:started, _, "m5", ["b-old"]} = Task.await(t, 10_000), code
      assert sid == Repo.one!(from(x in Session, where: x.title == "b-old" and x.user_id == ^ctx.user.id, select: x.claude_session_id))
      refute_push "request", %{"op" => "restart_plan"}, 300
      # Clean slate for the next code.
      :sys.replace_state(Job, &%{&1 | batch: nil, backoff: %{}, cooldown: %{}})
      Repo.delete_all(from(x in Session, where: x.user_id == ^ctx.user.id))
      assert_push "request", %{"op" => "restart_seat"}, 3_000
    end
  end

  test "a seat refused alone at its restart does not back the machine off", ctx do
    on!(ctx)
    seat!(ctx, %{title: "a-old"})
    t = tick()
    answer_plans(ctx.chan, 1)
    Task.await(t, 10_000)
    assert_push "request", %{"request_id" => rid, "op" => "restart_seat"}, 3_000
    Phoenix.ChannelTest.push(ctx.chan, "reply", %{"request_id" => rid, "ok" => false, "code" => "not_allowed", "error" => "not this seat"})
    assert_receive {"seat_restart", %{title: "a-old", outcome: "skipped", reason_code: "not_allowed"}}, 5_000
    assert_receive {"restart_batch", %{state: "done"}}, 2_000
    :sys.get_state(Job)

    b = seat!(ctx, %{title: "b-old"})
    t = tick()
    assert answer_plans(ctx.chan, 1) == [b.claude_session_id]
    assert {:started, _, "m5", ["b-old"]} = Task.await(t, 10_000)
  end

  test "a seat that comes back still outdated is not restarted again within the hour", ctx do
    on!(ctx)
    a = seat!(ctx, %{title: "a-old"})
    t = tick()
    answer_plans(ctx.chan, 1)
    Task.await(t, 10_000)
    answer_restart(ctx.chan, a, @old)
    assert_receive {"restart_batch", %{state: "done"}}, 5_000
    # Let the job hear its batch end.
    :sys.get_state(Job)
    Repo.update_all(from(x in Session, where: x.id == ^a.id), set: [updated_at: ~N[2026-01-01 00:00:00], inserted_at: ~N[2026-01-01 00:00:00]])
    assert Job.tick() == :nothing
    refute_push "request", _, 300
  end
end
