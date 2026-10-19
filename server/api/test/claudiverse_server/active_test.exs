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
    child = %{id: :work, start: {Agent, :start_link, [fn -> name end, [name: :"work_#{name}"]]}}

    pid =
      start_supervised!(
        {Active,
         [name: :"active_#{name}", node: name, children: [child], tick_ms: 50, ttl_ms: Keyword.get(opts, :ttl_ms, 300),
          sup_name: :"sup_#{name}", on_lost: fn -> send(test, {:lost, name}) end]},
        id: name
      )

    {pid, :"work_#{name}"}
  end

  defp working?(work), do: Process.whereis(work) != nil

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
    assert_receive {:lost, "blue"}, 1_000
    refute working?(blue)
    refute_received {:lost, "green"}
  end

  test "failover: a holder that stops renewing loses the lease to the standby once it expires" do
    {bpid, blue} = copy("blue")
    {_, green} = copy("green")
    assert working?(blue)
    # Blue hangs: its process stops ticking (suspended), so the lease is not renewed.
    :sys.suspend(bpid)
    refute working?(green)
    Process.sleep(500)
    assert working?(green), "the lease expired after its ttl and green took it"
    assert Active.active?("green")
    :sys.resume(bpid)
    assert_receive {:lost, "blue"}, 1_000
  end

  test "a holder that stops gives the lease up, so the standby takes it within a tick" do
    {_, _blue} = copy("blue", ttl_ms: 60_000)
    {_, green} = copy("green", ttl_ms: 60_000)
    :ok = stop_supervised("blue")
    Process.sleep(200)
    assert working?(green), "released, not left to run out its 60 s"
  end
end
