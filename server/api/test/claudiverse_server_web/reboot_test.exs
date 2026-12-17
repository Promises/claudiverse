defmodule ClaudiverseServerWeb.RebootTest do
  @moduledoc """
  Safe reboot (Reboots): the app-only endpoints, the machine's
  prepare_reboot / reopen_seats played by the test process over a real host
  channel, one `continue` for each seat that was mid-turn (through each
  seat's Room, whose sidecar is a relay to the test), and no double start
  with the machine's profile autostart.
  """
  use ClaudiverseServerWeb.ConnCase, async: false

  import ClaudiverseServer.Fixtures
  import ExUnit.CaptureLog
  import Phoenix.ChannelTest, except: [connect: 2, connect: 3]

  @endpoint ClaudiverseServerWeb.Endpoint

  alias ClaudiverseServer.{Accounts, AutoResume, Hosts, Profiles}
  alias ClaudiverseServer.AutoResume.{Server, Stall}
  alias ClaudiverseServer.Sessions.{Room, Supervisor}
  alias ClaudiverseServerWeb.{HostChannel, UserSocket}

  @busy_sid "0b5e4c2a-1111-4222-8333-944455556666"
  @idle_sid "1c6f5d3b-2222-4333-8444-a55566667777"
  @fresh_sid "2d7a6e4c-3333-4444-8555-b66677778888"
  @failed_sid "3e8b7f5d-4444-4555-8666-c77788889999"

  # What an agent offers after an unexpected reboot.
  @recoverable %{"kind" => "rolling", "taken_at" => "2026-11-10T08:00:00.000Z", "checked_at" => "2026-11-10T08:30:00.000Z",
                 "boot_time" => "2026-11-10T08:35:00.000Z", "busy" => 1,
                 "seats" => [%{"title" => "busy-one", "busy" => true}, %{"title" => "client-app", "busy" => false}],
                 "runners" => [%{"slot" => "ipsum-w5"}]}

  setup do
    prev = Application.get_env(:claudiverse_server, AutoResume)
    Application.put_env(:claudiverse_server, AutoResume, enabled: false, track: false, grace_s: 60, reboot_timeout_s: 1800)
    Application.put_env(:claudiverse_server, :host_spawn_interval_ms, 50)
    Application.put_env(:claudiverse_server, :host_adopt_timeout_ms, 500)

    on_exit(fn ->
      Application.put_env(:claudiverse_server, AutoResume, prev)
      Application.delete_env(:claudiverse_server, :host_spawn_interval_ms)
      Application.delete_env(:claudiverse_server, :host_adopt_timeout_ms)

      for {_, pid, _, _} <- DynamicSupervisor.which_children(ClaudiverseServer.Sessions.Supervisor), is_pid(pid),
          do: DynamicSupervisor.terminate_child(ClaudiverseServer.Sessions.Supervisor, pid)
    end)

    {user, api} = user_with_token()
    app = Accounts.create_user_api_token(user, "app")
    super_token = Accounts.create_user_api_token(user, "super", "desktop")
    {:ok, host} = Accounts.create_host_token(user, "m5")
    Phoenix.PubSub.subscribe(ClaudiverseServer.PubSub, Hosts.events_topic(user.id))
    %{user: user, api: api, app: app, super: super_token, host: host}
  end

  defp agent!(ctx, reboot \\ %{"recoverable" => @recoverable}, live \\ nil) do
    {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => ctx.host})
    join = Map.merge(%{"roots" => ["/srv"], "version" => "0.23.0", "reboot" => reboot}, if(live, do: %{"live_seats" => live}, else: %{}))
    {:ok, _, chan} = subscribe_and_join(socket, HostChannel, "host:m5", join)
    chan
  end

  defp as(token), do: build_conn() |> put_req_header("authorization", "Bearer " <> token)

  # A running seat with a Room whose sidecar relays what it is sent to the
  # test as {title, message}. Busy until it goes idle.
  defp seat!(ctx, title, sid) do
    s = session_fixture(ctx.user, %{title: title, host: "m5", claude_session_id: sid, working_directory: "/srv/" <> title})
    {:ok, _} = Supervisor.start_room(s.id, owner_id: ctx.user.id)
    me = self()
    relay = spawn(fn -> relay(me, title) end)
    Room.register_sidecar(s.id, relay)
    s
  end

  defp relay(to, title) do
    receive do
      msg ->
        send(to, {title, msg})
        relay(to, title)
    end
  end

  defp go_idle(seat) do
    Room.mirror_messages(seat.id, [%{"type" => "idle"}])
    Room.get_status(seat.id)
    :sys.get_state(ClaudiverseServer.Notifications.Router)
    :sys.get_state(Server)
  end

  defp continues(title, timeout \\ 300) do
    receive do
      {^title, {:forward_to_sidecar, "remote_input", %{"content" => "continue"}}} -> 1 + continues(title, timeout)
    after
      timeout -> 0
    end
  end

  # The machine's outcome, as reopen_seats answers it and its join repeats it.
  defp report(id, at \\ DateTime.utc_now()) do
    seat = fn title, sid, busy, resumed, outcome -> %{"title" => title, "session_id" => sid, "busy" => busy, "resumed" => resumed, "outcome" => outcome} end

    %{"id" => id, "kind" => "rolling", "taken_at" => "2026-11-10T08:00:00.000Z", "reopened_at" => DateTime.to_iso8601(at),
      "seats" => [seat.("busy-one", @busy_sid, true, true, "started"), seat.("idle-one", @idle_sid, false, true, "started"),
                  # Busy, but it had no conversation to resume: nothing to continue.
                  seat.("fresh-one", @fresh_sid, true, false, "started"),
                  seat.("failed-one", @failed_sid, true, true, "failed")],
      "runners" => [%{"slot" => "ipsum-w5", "tmux" => "ipsum-runner-w5", "outcome" => "started"}],
      "counts" => %{"seats" => %{"started" => 3, "skipped" => 0, "failed" => 1}, "runners" => %{"started" => 1, "skipped" => 0, "failed" => 0}}}
  end

  test "every endpoint is app-only, and the machine is not asked", ctx do
    agent!(ctx)

    for t <- [ctx.api], {method, path} <- [{:post, "prepare_reboot"}, {:get, "reboot"}, {:post, "reopen_seats"}] do
      conn = as(t) |> dispatch(@endpoint, method, "/api/hosts/m5/#{path}", %{})
      assert %{"error" => "rebooting machines is app-only"} = json_response(conn, 403)
    end

    refute_push "request", _
    # Control: the app token reaches it.
    assert %{"online" => true} = as(ctx.app) |> get("/api/hosts/m5/reboot") |> json_response(200)
  end

  test "prepare: the machine writes its list down and answers its summary", ctx do
    chan = agent!(ctx, %{})
    t = Task.async(fn -> as(ctx.app) |> post("/api/hosts/m5/prepare_reboot", %{}) end)
    assert_push "request", %{"request_id" => rid, "op" => "prepare_reboot"}, 2_000
    summary = %{"kind" => "prepared", "seats" => [%{"title" => "busy-one", "busy" => true}], "runners" => [%{"slot" => "ipsum-w5", "tmux" => "ipsum-runner-w5"}],
                "workers" => 2, "others" => ["panic-pi"], "excluded" => []}
    Phoenix.ChannelTest.push(chan, "reply", %{"request_id" => rid, "ok" => true, "result" => summary})
    assert json_response(Task.await(t), 200) == summary

    # The machine then reports its prepared list: the apps hear it, and the host list shows it.
    Phoenix.ChannelTest.push(chan, "reboot_status", %{"prepared" => %{"kind" => "prepared", "seats" => [%{"title" => "busy-one", "busy" => true}]}, "recoverable" => nil})
    assert_receive {"host_reboot", %{"host" => "m5", "reboot" => %{"prepared" => %{"kind" => "prepared"}, "recoverable" => nil}}}, 2_000
    assert [%{"name" => "m5", "reboot" => %{"prepared" => %{"kind" => "prepared"}}}] = as(ctx.app) |> get("/api/hosts") |> json_response(200) |> Map.fetch!("hosts")
  end

  test "status: what the machine's join offers; offline is said", ctx do
    assert %{"online" => false, "reboot" => nil} = as(ctx.app) |> get("/api/hosts/m5/reboot") |> json_response(200)
    agent!(ctx)
    assert %{"online" => true, "reboot" => %{"recoverable" => @recoverable, "prepared" => nil, "last_reopen" => nil}} =
             as(ctx.app) |> get("/api/hosts/m5/reboot") |> json_response(200)
    assert %{"error" => "host m1 is offline"} = as(ctx.app) |> post("/api/hosts/m1/reopen_seats", %{}) |> json_response(504)
  end

  test "a machine that offers nothing has nothing to reopen, and is not asked", ctx do
    agent!(ctx, %{"recoverable" => nil, "prepared" => nil})
    assert %{"error" => "m5 has no seats to reopen"} = as(ctx.app) |> post("/api/hosts/m5/reopen_seats", %{}) |> json_response(404)
    refute_push "request", %{"op" => "reopen_seats"}
  end

  test "reopen: 202 at once; one continue, to the seat that was mid-turn and came back, once it is idle; never twice", ctx do
    chan = agent!(ctx)
    busy = seat!(ctx, "busy-one", @busy_sid)
    idle = seat!(ctx, "idle-one", @idle_sid)
    fresh = seat!(ctx, "fresh-one", @fresh_sid)
    failed = seat!(ctx, "failed-one", @failed_sid)
    go_idle(idle)
    go_idle(fresh)
    go_idle(failed)

    assert %{"reopen_id" => id} = as(ctx.app) |> post("/api/hosts/m5/reopen_seats", %{}) |> json_response(202)
    assert_receive {"host_reopen", %{"reopen_id" => ^id, "state" => "started"}}, 2_000
    assert_push "request", %{"request_id" => rid, "op" => "reopen_seats", "args" => %{"taken_at" => "2026-11-10T08:00:00.000Z"}}, 2_000
    # A second press while it runs.
    assert json_response(as(ctx.app) |> post("/api/hosts/m5/reopen_seats", %{}), 409)

    r = report("m5-1")
    Phoenix.ChannelTest.push(chan, "reply", %{"request_id" => rid, "ok" => true, "result" => r})
    assert_receive {"host_reopen", %{"reopen_id" => ^id, "state" => "done", "ok" => true, "result" => %{"counts" => _}}}, 2_000
    :sys.get_state(Server)

    assert continues("busy-one") == 0, "busy: it gets it when it is idle, not before"
    assert %Stall{state: "stalled", reason: "reboot", waiting: "busy"} = AutoResume.get(ctx.user.id, "busy-one")
    go_idle(busy)
    assert continues("busy-one") == 1

    for t <- ["idle-one", "fresh-one", "failed-one"], do: assert(continues(t, 50) == 0, "#{t} was not mid-turn and back on its conversation")
    assert AutoResume.get(ctx.user.id, "idle-one") == nil

    # The machine repeats the outcome (its push, then a rejoin): nothing more.
    Phoenix.ChannelTest.push(chan, "reboot_status", %{"last_reopen" => r})
    assert_receive {"host_reboot", %{"host" => "m5"}}, 2_000
    agent!(ctx, %{"last_reopen" => r})
    assert_receive {"host_reboot", %{"host" => "m5"}}, 2_000
    Process.sleep(200)
    go_idle(busy)
    Server.tick(DateTime.utc_now())
    assert continues("busy-one") == 0
    refute_received {"host_reopen", %{"reopen_id" => nil}}
    for s <- [idle, fresh, failed], do: assert(continues(s.title, 10) == 0)
  end

  test "after a prepared reboot the machine reports the reopen it did in its join: the continue goes out once", ctx do
    busy = seat!(ctx, "busy-one", @busy_sid)
    agent!(ctx, %{"last_reopen" => report("m5-2")}, ["busy-one", "idle-one"])
    assert_receive {"host_reopen", %{"reopen_id" => nil, "state" => "done", "result" => %{"id" => "m5-2"}}}, 2_000
    :sys.get_state(Server)
    go_idle(busy)
    assert continues("busy-one") == 1

    # The agent reconnects (a network blip): the same reopen, not acted on again.
    agent!(ctx, %{"last_reopen" => report("m5-2")}, ["busy-one", "idle-one"])
    assert_receive {"host_reboot", %{"host" => "m5"}}, 2_000
    Process.sleep(200)
    go_idle(busy)
    assert continues("busy-one") == 0
    refute_received {"host_reopen", %{"reopen_id" => nil}}

    # A reopen long ago (a machine that stayed up for days) opens nothing either.
    agent!(ctx, %{"last_reopen" => report("m5-3", DateTime.add(DateTime.utc_now(), -7200))})
    Process.sleep(200)
    go_idle(busy)
    assert continues("busy-one") == 0
    assert %Stall{state: "nudged", reason: "reboot"} = AutoResume.get(ctx.user.id, "busy-one"), "no incident opened for it"
  end

  test "a mid-turn seat that is not back and idle in time gets nothing, and that is logged", ctx do
    chan = agent!(ctx)
    assert %{"reopen_id" => _} = as(ctx.app) |> post("/api/hosts/m5/reopen_seats", %{}) |> json_response(202)
    assert_push "request", %{"request_id" => rid, "op" => "reopen_seats"}, 2_000
    Phoenix.ChannelTest.push(chan, "reply", %{"request_id" => rid, "ok" => true, "result" => report("m5-4")})
    assert_receive {"host_reopen", %{"state" => "done"}}, 2_000
    :sys.get_state(Server)
    assert %Stall{state: "stalled", waiting: "seat"} = AutoResume.get(ctx.user.id, "busy-one")

    log = capture_log(fn -> Server.tick(DateTime.add(DateTime.utc_now(), 1801, :second)) end)
    assert log =~ "busy-one: no continue after its machine's reboot"
    assert %Stall{state: "clear", waiting: "gave_up"} = AutoResume.get(ctx.user.id, "busy-one")

    # It turns up later: too late for the turn it lost.
    seat = seat!(ctx, "busy-one", @busy_sid)
    go_idle(seat)
    Server.tick(DateTime.utc_now())
    assert continues("busy-one") == 0
  end

  # --- no double start --------------------------------------------------------------------

  @base %{"machine" => "m5", "folder" => "/srv/ipsum", "permission_mode" => "auto", "autostart" => true}

  defp profile!(ctx, name) do
    as(ctx.super) |> post("/api/profiles", Map.put(@base, "name", name)) |> json_response(201) |> Map.fetch!("profile")
  end

  test "while a reopen runs, the machine's autostart leaves the profile seats it is starting", ctx do
    chan = agent!(ctx)
    profile!(ctx, "client-app")
    profile!(ctx, "other")

    assert %{"reopen_id" => _} = as(ctx.app) |> post("/api/hosts/m5/reopen_seats", %{}) |> json_response(202)
    assert_push "request", %{"request_id" => rid, "op" => "reopen_seats"}, 2_000

    # The agent rejoins meanwhile (autostart runs at every join).
    started = Task.async(fn -> Profiles.autostart(ctx.user.id, "m5", nil) end)
    assert_push "request", %{"op" => "start_profile", "args" => %{"name" => "other"}}, 2_000
    refute_push "request", %{"op" => "start_profile", "args" => %{"name" => "client-app"}}, 500
    assert Task.await(started) == ["other"]

    # Once the reopen is done, client-app is not held back any more (it runs by
    # then, and autostart sees it running; if it did not start, autostart may).
    Phoenix.ChannelTest.push(chan, "reply", %{"request_id" => rid, "ok" => true, "result" => report("m5-5")})
    assert_receive {"host_reopen", %{"state" => "done"}}, 2_000
    # (The reopen's task lets go of its titles as it ends, just after "done".)
    assert eventually(fn -> ClaudiverseServer.Reboots.reopening(ctx.user.id, "m5") == MapSet.new() end)
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  test "after a prepared reboot the reopened profile seat is live at the join, and autostart does not start it again", ctx do
    p = profile!(ctx, "client-app")
    profile!(ctx, "gone")
    # Its row from before the reboot reads running; the agent reopened it before it joined.
    session_fixture(ctx.user, %{title: "client-app", profile_id: p["id"], host: "m5"})
    agent!(ctx, %{"last_reopen" => report("m5-6")}, ["client-app"])
    assert_push "request", %{"op" => "start_profile", "args" => %{"name" => "gone"}}, 2_000
    refute_push "request", %{"op" => "start_profile"}, 1_000
  end
end
