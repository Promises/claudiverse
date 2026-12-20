defmodule ClaudiverseServer.ActiveTest do
  @moduledoc """
  Blue/green: one lease, held by one copy. Two copies run here in one VM, each
  an Active process with its own live-only child (an Agent named for it).
  """
  use ClaudiverseServer.DataCase, async: false

  alias ClaudiverseServer.Active

  @ttl 10_000

  test "a lease: claimed when free or expired, renewed by its holder, never taken while live" do
    assert Active.claim("blue", 1_000, @ttl)
    refute Active.claim("green", 2_000, @ttl), "blue holds it until 11_000"
    assert Active.holds?("blue", 2_000)
    refute Active.holds?("green", 2_000)
    assert Active.claim("blue", 9_000, @ttl), "the holder renews: now until 19_000"
    refute Active.claim("green", 12_000, @ttl), "renewed, so not expired at 12_000"
    assert Active.claim("green", 19_001, @ttl), "expired: the other copy takes it (failover)"
    refute Active.holds?("blue", 19_001)
  end

  test "force takes a live lease (a deploy's switch); release lets it go at once" do
    assert Active.claim("blue", 1_000, @ttl)
    :ok = Active.force("green", 2_000, @ttl)
    assert Active.holds?("green", 2_000)
    refute Active.claim("blue", 3_000, @ttl)
    :ok = Active.release("blue")
    assert Active.holds?("green", 3_000), "only the holder can release"
    :ok = Active.release("green")
    assert Active.claim("blue", 3_000, @ttl)
  end

  test "a copy alone is always active" do
    assert Active.active?(nil)
  end

  defp copy(name, opts \\ []) do
    test = self()
    clock = Keyword.get(opts, :clock, &now/0)

    child = %{
      id: :work,
      start: {Agent, :start_link, [fn -> send(test, {:started, name, clock.()}) && name end, [name: :"work_#{name}"]]}
    }

    opts =
      Keyword.merge(
        [name: :"active_#{name}", node: name, children: [child], tick_ms: 50, ttl_ms: 1_000, margin_ms: 200,
         sup_name: :"sup_#{name}", on_lost: fn -> send(test, {:lost, name, clock.()}) end],
        opts
      )
      # ttl_ms: :default (or margin_ms) leaves Active's own default.
      |> Enum.reject(fn {_, v} -> v == :default end)

    pid = start_supervised!({Active, opts}, id: name)
    {pid, :"work_#{name}"}
  end

  defp working?(work), do: Process.whereis(work) != nil

  defp now, do: System.os_time(:millisecond)

  defp wait_until(cond, ms) do
    cond do
      cond.() -> :ok
      ms <= 0 -> flunk("condition not met in time")
      true -> Process.sleep(10) && wait_until(cond, ms - 10)
    end
  end

  # A clock the test moves by hand, shared by both copies. It starts at the
  # real time, so the lease rows it writes look like real ones.
  defp fake_clock do
    c = :atomics.new(1, signed: true)
    :atomics.put(c, 1, now())
    {fn -> :atomics.get(c, 1) end, fn ms -> :atomics.put(c, 1, ms) end}
  end

  # A claim that works until it is switched to failing the way a busy
  # database fails, or to not answering, the way a stalled query does. Each
  # successful claim reports the expires_ms it wrote.
  defp switchable_claim do
    test = self()
    # 1: the mode (0 works, 1 "Database busy", 2 no answer); 2: failed attempts.
    sw = :atomics.new(2, [])

    claim = fn node, now_ms, ttl ->
      case :atomics.get(sw, 1) do
        0 ->
          held = Active.claim(node, now_ms, ttl)
          if held, do: send(test, {:renewed, node, now_ms + ttl})
          held

        1 ->
          :atomics.add(sw, 2, 1)
          raise Exqlite.Error, message: "Database busy"

        2 ->
          :atomics.add(sw, 2, 1)
          hang = fn hang -> if :atomics.get(sw, 1) == 2, do: Process.sleep(10) && hang.(hang) end
          hang.(hang)
          raise Exqlite.Error, message: "Database busy"
      end
    end

    {claim, sw}
  end

  defp attempts(sw), do: :atomics.get(sw, 2)

  # Waits until the copy has tried (and failed) `n` more times.
  defp wait_attempts(sw, n, ms \\ 5_000) do
    target = attempts(sw) + n
    wait_until(fn -> attempts(sw) >= target end, ms)
  end

  # The expires_ms of the latest renewal reported so far.
  defp last_renewal(node, latest \\ 0) do
    receive do
      {:renewed, ^node, held} -> last_renewal(node, max(held, latest))
    after
      0 -> latest
    end
  end

  # What the proxy's check answers on `node`'s copy.
  defp health(node) do
    previous = System.get_env("CLAUDIVERSE_NODE")
    System.put_env("CLAUDIVERSE_NODE", node)

    try do
      Phoenix.ConnTest.build_conn()
      |> Phoenix.ConnTest.dispatch(ClaudiverseServerWeb.Endpoint, :get, "/api/health/active")
      |> Map.fetch!(:status)
    after
      if previous, do: System.put_env("CLAUDIVERSE_NODE", previous), else: System.delete_env("CLAUDIVERSE_NODE")
    end
  end

  test "the first copy takes the lease and starts its live-only work; the second waits" do
    {_, blue} = copy("blue")
    {_, green} = copy("green")
    assert working?(blue)
    refute working?(green)
    assert Active.active?("blue")
    refute Active.active?("green")
  end

  test "a take-over moves the work: the new holder starts it, the old one stops its own and steps down" do
    {_, blue} = copy("blue")
    {_, green} = copy("green")
    :ok = Active.take_over(:active_green)
    assert working?(green)
    refute Active.active?("blue"), "the proxy's check answers false at once"
    assert_receive {:lost, "blue", _}, 1_000
    refute working?(blue)
    refute_received {:lost, "green", _}
  end

  test "failover: a holder that stops renewing loses the lease to the standby once it expires" do
    {bpid, blue} = copy("blue")
    {_, green} = copy("green")
    assert working?(blue)
    # Blue hangs: its process stops ticking (suspended), so the lease is not renewed.
    :sys.suspend(bpid)
    refute working?(green)
    wait_until(fn -> working?(green) end, 5_000)
    assert Active.active?("green"), "the lease expired after its ttl and green took it"
    refute Active.active?("blue"), "blue's own deadline passed too, though it never noticed"
    :sys.resume(bpid)
    assert_receive {:lost, "blue", _}, 1_000
  end

  test "a holder that stops gives the lease up, so the standby takes it within a tick" do
    {_, _blue} = copy("blue", ttl_ms: 60_000)
    {_, green} = copy("green", ttl_ms: 60_000)
    :ok = stop_supervised("blue")
    wait_until(fn -> working?(green) end, 5_000)
    assert Active.active?("green"), "released, not left to run out its 60 s"
  end


  # --- a busy database (2026-12-20) ------------------------------------------

  test "a renewal that fails while the lease is still held: the holder stays live, retries soon, and a later renewal extends the lease" do
    {claim, sw} = switchable_claim()
    # Ticks 5 s apart, retries 20 ms apart: three tries in 3 s can only be retries.
    {_, blue} = copy("blue", claim: claim, tick_ms: 5_000, ttl_ms: 20_000, margin_ms: 4_000, retry_ms: 20)
    assert working?(blue)
    held = last_renewal("blue")
    assert held > 0

    # The database turns busy; the next tick (sent now, not in 5 s) fails.
    :atomics.put(sw, 1, 1)
    send(:active_blue, :tick)
    wait_attempts(sw, 3, 3_000)
    assert now() < held - 4_000, "still inside the lease, before the deadline"
    assert working?(blue), "the live-only work keeps running"
    assert Active.active?("blue")
    assert health("blue") == 200
    refute_received {:lost, "blue", _}

    :atomics.put(sw, 1, 0)
    assert_receive {:renewed, "blue", later}, 3_000
    assert later > held, "the lease is extended"
    assert working?(blue)
    assert health("blue") == 200
    refute_received {:lost, "blue", _}
  end

  test "renewals that keep failing: the holder steps down at its deadline, strictly before the lease runs out; the standby starts only after it has" do
    {clock, set} = fake_clock()
    {claim, sw} = switchable_claim()
    common = [clock: clock, tick_ms: 20, retry_ms: 10, ttl_ms: 10_000, margin_ms: 2_000]
    {_, blue} = copy("blue", [claim: claim] ++ common)
    {_, green} = copy("green", common)
    held = last_renewal("blue")
    assert held == clock.() + 10_000
    deadline = held - 2_000

    :atomics.put(sw, 1, 1)
    set.(deadline - 1)
    wait_attempts(sw, 3)
    assert working?(blue), "one ms before its deadline the holder is still live"
    assert Active.active?("blue", deadline - 1)
    refute_received {:lost, "blue", _}

    set.(deadline)
    assert_receive {:lost, "blue", lost_at}, 5_000
    assert lost_at == deadline and lost_at < held
    refute working?(blue)
    refute Active.active?("blue", deadline)
    assert health("blue") == 503

    # The standby may take the lease only once it has run out (expires_ms < now).
    set.(held)
    Process.sleep(200)
    refute working?(green), "at held_until itself the lease is still blue's"
    set.(held + 1)
    assert_receive {:started, "green", green_at}, 5_000
    assert green_at > held and green_at > lost_at
    # Its check turns 200 once its children are up, a moment after they start.
    wait_until(fn -> health("green") == 200 end, 2_000)
    assert health("blue") == 503
  end

  test "the stall measured on 2026-12-20 (~23 s without a renewal) does not cost the default lease" do
    {clock, set} = fake_clock()
    {claim, sw} = switchable_claim()
    # The default ttl and margin; only the timers are quick.
    common = [clock: clock, tick_ms: 20, retry_ms: 10, ttl_ms: :default, margin_ms: :default]
    {_, blue} = copy("blue", [claim: claim] ++ common)
    {_, green} = copy("green", common)
    start = clock.()
    assert last_renewal("blue") > start

    # Up to one tick (2 s) since the last renewal, then 23.5 s of failures.
    :atomics.put(sw, 1, 1)

    for t <- 1_000..25_500//500 do
      set.(start + t)
      wait_attempts(sw, 1)
    end

    assert working?(blue)
    refute working?(green)
    refute_received {:lost, "blue", _}

    :atomics.put(sw, 1, 0)
    assert_receive {:renewed, "blue", _}, 5_000
    assert working?(blue)
    refute working?(green)
  end

  test "a renewal that never answers is abandoned at the deadline: the holder still steps down before its lease runs out" do
    {claim, sw} = switchable_claim()
    {_, blue} = copy("blue", claim: claim, ttl_ms: 3_000, margin_ms: 1_000)
    assert working?(blue)

    :atomics.put(sw, 1, 2)
    assert_receive {:lost, "blue", lost_at}, 5_000
    # Now a standby, it would wait on the stalled claim for good: let it go.
    :atomics.put(sw, 1, 1)
    held = last_renewal("blue")
    assert lost_at < held
    assert lost_at >= held - 1_000
    refute working?(blue)
    assert health("blue") == 503
  end

  test "a holder whose process is stuck: the proxy's check still turns 503 at its deadline" do
    {pid, _blue} = copy("blue", ttl_ms: 10_000, margin_ms: 2_000)
    %{held_until: held} = :sys.get_state(pid)
    :sys.suspend(pid)
    assert Active.active?("blue", held - 2_001)
    refute Active.active?("blue", held - 2_000), "the lease row is still blue's, the deadline answers"
    :sys.resume(pid)
  end

  test "another holder in the lease row: the holder steps down at once, long before its deadline" do
    {_, blue} = copy("blue", ttl_ms: 10_000, margin_ms: 2_000)
    %{held_until: held} = :sys.get_state(:active_blue)
    :ok = Active.force("green", now(), 10_000)
    assert_receive {:lost, "blue", lost_at}, 2_000
    assert lost_at < held - 2_000
    refute working?(blue)
    refute Active.active?("blue")
  end

  test "a standby whose claims fail never goes live, even with no holder at all" do
    claim = fn _node, _now, _ttl -> raise Exqlite.Error, message: "Database busy" end
    {_, green} = copy("green", claim: claim)
    Process.sleep(400)
    assert {:ok, nil} = Active.read_lease(), "nobody holds the lease"
    refute working?(green)
    refute Active.active?("green")
    refute Active.active?("green", now(), fn -> :error end)
    assert health("green") == 503
  end

  test "when the lease row cannot be read, the proxy's check answers from the copy's own deadline" do
    copy("blue")
    copy("green")
    unreadable = fn -> :error end
    assert Active.active?("blue", now(), unreadable)
    refute Active.active?("green", now(), unreadable)
  end

  test "a margin that leaves no time to renew is refused" do
    assert {:error, {{%ArgumentError{}, _}, _}} =
             start_supervised({Active, node: "blue", children: [], tick_ms: 50, ttl_ms: 300, margin_ms: 260, name: :active_bad})
  end
end
