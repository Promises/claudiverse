defmodule ClaudiverseServer.Active do
  @moduledoc """
  Which copy of the server is live, when two run against one database
  (blue/green: two containers behind a proxy, deploy/README.md).

  A copy is started with CLAUDIVERSE_NODE set to its name ("blue", "green").
  Exactly one holds the `active` lease (the server_leases row): it runs the
  live-only work and answers 200 on /api/health/active, which is how the proxy
  picks it. The other is a standby: up and migrated, its Endpoint answering
  only health checks, its live-only children not started.

  The live-only children are the ones that act on the shared database or the
  world on a timer, or read state only once at boot (measured, 2026-10-18):
  on a standby the zombie sweep would mark every running seat stopped (the
  standby has no Rooms), AutoResume would turn the live copy's in-flight
  streams into incidents and nudge them, the scheduler could fire a schedule
  twice, the usage and GitHub pollers would call twice and race a token
  refresh, and the notification router would hold the subscriptions it read
  at boot. They start when the copy takes the lease, so each reads the
  database as it is at that moment: AutoResume.boot sees exactly the streams
  the old copy is about to cut.

  The holder renews the lease every `tick_ms`; a lease not renewed for
  `ttl_ms` may be taken by the other copy, which is the automatic failover.
  A deploy moves it at once with `take_over/0`. A copy that finds it has lost
  the lease stops the VM (`System.stop/1`); Docker starts it again, as the
  standby, and every connection it held reconnects through the proxy to the
  new holder. A copy that stops while holding the lease gives it up, so the
  standby takes over within a tick.

  ## A busy database

  A renewal that fails or hangs (the database busy, locked or stalled) does
  not cost the lease. The row this copy last wrote names it until that
  write's `expires_ms` (`held_until`), and the other copy can take the lease
  only after that moment. So the holder stays live and retries every
  `retry_ms`, until its deadline, `held_until - margin_ms`: there it stops
  acting live, strictly before the other copy may start. Three things make
  the deadline hold even when the database does not answer at all:

  - each renewal runs in a task that is abandoned at the deadline, so a
    query that hangs cannot carry the holder past it;
  - the next tick is never scheduled later than the deadline;
  - `active?/0` (the proxy's check) compares the clock with the deadline
    itself, without asking this process, so the check answers 503 from the
    deadline on even if this process is stuck.

  Only a claim that names another holder makes the holder step down before
  its deadline. A copy that is not the holder never goes live on a failed
  claim. Both copies run on one host, so they share one clock.

  Without CLAUDIVERSE_NODE there is one copy (dev, tests, a single-server
  install): it is always active, and application.ex starts the live-only
  children in the main tree exactly as before. This module is then not
  started at all.
  """
  use GenServer
  require Logger

  alias ClaudiverseServer.Repo

  @lease "active"
  @tick_ms 2_000
  # 40 s, not 10 s. On 2026-12-20 the database stopped writes (and the
  # holder's renewals) for ~20 s at 08:43 and ~23 s at 07:37 (a 23.5 s read);
  # a 10 s lease ran out both times and the standby took it. The holder now
  # rides out ttl - margin = 32 s without a renewal. The cost: a holder that
  # hangs leaves the server without a live copy for up to 40 s before the
  # standby may take over. A holder that stops releases the lease, and one
  # that crashes and is restarted claims its own lease back at boot.
  @ttl_ms 40_000
  # How long before its lease runs out the holder stops acting live:
  # max(3 s, ttl / 5). It covers what may still run after that moment
  # (the live-only children shutting down, a write already in SQLite's 2 s
  # busy wait) and scheduling delay on a loaded host.
  @margin_ms 8_000
  # How soon a failed renewal is tried again.
  @retry_ms 500
  # How long the proxy's check waits for the lease row before answering from
  # this copy's own deadline (the proxy gives a check 2 s).
  @read_ms 1_000

  @doc "This copy's name, or nil when it runs alone."
  def node_name do
    case System.get_env("CLAUDIVERSE_NODE") do
      n when is_binary(n) and n != "" -> n
      _ -> nil
    end
  end

  @doc "Whether two copies may run (CLAUDIVERSE_NODE is set)."
  def blue_green?, do: node_name() != nil

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Whether this copy is the live one now: it acts live (it holds the lease
  and its deadline has not passed) and the lease row does not name another
  copy. The row is read, not only this process's last tick: right after a
  take-over the old copy answers false at once, so the proxy stops sending
  it traffic before it has noticed. When the row cannot be read in time (the
  database busy), the copy's own deadline answers alone; it is before the
  lease runs out, so the other copy cannot be live yet. Never calls the
  Active process, which may itself be waiting on the database.
  Always true for a copy that runs alone.
  """
  def active?(node \\ node_name(), now_ms \\ now(), read \\ &read_lease_quickly/0) do
    node == nil or (acting?(node, now_ms) and lease_agrees?(read.(), node, now_ms))
  end

  defp lease_agrees?({:ok, [holder, exp]}, node, now_ms), do: holder == node and exp > now_ms
  defp lease_agrees?({:ok, nil}, _node, _now_ms), do: false
  defp lease_agrees?(:error, _node, _now_ms), do: true

  @doc "Take the lease for this copy now (a deploy's switch). The old holder steps down at its next tick."
  def take_over(server \\ __MODULE__), do: GenServer.call(server, :take_over)

  # --- the lease -----------------------------------------------------------

  @doc """
  Claim or renew the lease for `node`: it gets it when it already holds it
  or the lease has expired (or there is none yet). True when `node` holds it
  until `now_ms + ttl_ms`.
  """
  def claim(node, now_ms, ttl_ms) do
    %{num_rows: n} =
      Repo.query!(
        """
        INSERT INTO server_leases (name, holder, expires_ms, inserted_at, updated_at)
        VALUES (?1, ?2, ?3, ?5, ?5)
        ON CONFLICT(name) DO UPDATE SET holder = excluded.holder, expires_ms = excluded.expires_ms,
          updated_at = excluded.updated_at
        WHERE server_leases.holder = excluded.holder OR server_leases.expires_ms < ?4
        """,
        [@lease, node, now_ms + ttl_ms, now_ms, stamp()]
      )

    n == 1
  end

  @doc "Give `node` the lease whoever holds it."
  def force(node, now_ms, ttl_ms) do
    Repo.query!(
      """
      INSERT INTO server_leases (name, holder, expires_ms, inserted_at, updated_at)
      VALUES (?1, ?2, ?3, ?4, ?4)
      ON CONFLICT(name) DO UPDATE SET holder = excluded.holder, expires_ms = excluded.expires_ms,
        updated_at = excluded.updated_at
      """,
      [@lease, node, now_ms + ttl_ms, stamp()]
    )

    :ok
  end

  @doc "Let the lease go now, if `node` holds it."
  def release(node) do
    Repo.query!("UPDATE server_leases SET expires_ms = 0, updated_at = ?3 WHERE name = ?1 AND holder = ?2", [@lease, node, stamp()])
    :ok
  end

  @doc "Whether `node` holds an unexpired lease at `now_ms`."
  def holds?(node, now_ms) do
    case read_lease() do
      {:ok, [^node, exp]} -> exp > now_ms
      _ -> false
    end
  end

  @doc "The lease row: `{:ok, [holder, expires_ms]}`, `{:ok, nil}` when there is none, :error when it cannot be read."
  def read_lease do
    case Repo.query("SELECT holder, expires_ms FROM server_leases WHERE name = ?1", [@lease]) do
      {:ok, %{rows: [row]}} -> {:ok, row}
      {:ok, %{rows: []}} -> {:ok, nil}
      _ -> :error
    end
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  defp read_lease_quickly do
    task = Task.async(&read_lease/0)

    case Task.yield(task, @read_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> :error
    end
  end

  # Until when this copy acts live (its deadline; 0 when it does not): one
  # atomic per node, written by its Active process and read by `active?/3`
  # without a call. Created once per node and VM, never replaced.
  defp acting_ref(node), do: :persistent_term.get({__MODULE__, :acting, node}, nil)

  defp acting?(node, now_ms) do
    case acting_ref(node) do
      nil -> false
      ref -> now_ms < :atomics.get(ref, 1)
    end
  end

  defp publish(state) do
    ref = acting_ref(state.node) || new_acting_ref(state.node)
    :atomics.put(ref, 1, if(state.sup, do: deadline(state), else: 0))
    state
  end

  defp new_acting_ref(node) do
    ref = :atomics.new(1, signed: true)
    :persistent_term.put({__MODULE__, :acting, node}, ref)
    ref
  end

  defp deadline(state), do: state.held_until - state.margin_ms

  # --- the process -----------------------------------------------------------

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    tick_ms = Keyword.get(opts, :tick_ms, @tick_ms)
    ttl_ms = Keyword.get(opts, :ttl_ms, @ttl_ms)
    margin_ms = Keyword.get(opts, :margin_ms, @margin_ms)

    # The holder must get a renewal in before its deadline.
    unless margin_ms > 0 and tick_ms < ttl_ms - margin_ms do
      raise ArgumentError,
            "Active needs 0 < margin_ms and tick_ms < ttl_ms - margin_ms (tick #{tick_ms}, ttl #{ttl_ms}, margin #{margin_ms})"
    end

    state = %{
      node: Keyword.fetch!(opts, :node),
      children: Keyword.fetch!(opts, :children),
      tick_ms: tick_ms,
      ttl_ms: ttl_ms,
      margin_ms: margin_ms,
      retry_ms: Keyword.get(opts, :retry_ms, @retry_ms),
      # Tests pass a claim that fails the way a busy database does, and a
      # clock they move by hand.
      claim: Keyword.get(opts, :claim, &claim/3),
      clock: Keyword.get(opts, :clock, &now/0),
      # What stepping down does; tests pass a function in place of stopping the VM.
      on_lost: Keyword.get(opts, :on_lost, fn -> System.stop(0) end),
      # Tests run two copies in one VM, so their supervisors need two names.
      sup_name: Keyword.get(opts, :sup_name, ClaudiverseServer.ActiveSupervisor),
      sup: nil,
      # The expires_ms this copy last wrote: until then nobody else can take
      # the lease, whether or not its later renewals got through.
      held_until: 0
    }

    # The first claim is made here, so a copy that is (or becomes) the holder
    # starts its live-only children before the Endpoint takes traffic.
    {:ok, state |> publish() |> tick()}
  end

  @impl true
  def handle_info(:tick, state), do: {:noreply, tick(state)}

  def handle_info({:EXIT, pid, reason}, %{sup: pid} = state) do
    # The live-only children's supervisor gave up: this copy can no longer do
    # the live work, so it lets the lease go rather than hold it doing nothing.
    Logger.error("[active] #{state.node}: live-only children stopped (#{inspect(reason)}); giving the lease up")
    state = publish(%{state | sup: nil})
    release_quietly(state.node)
    state.on_lost.()
    {:noreply, state}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  @impl true
  def handle_call(:take_over, _from, state) do
    now = state.clock.()
    force(state.node, now, state.ttl_ms)
    Logger.warning("[active] #{state.node} took the lease over")
    {:reply, :ok, become_active(%{state | held_until: now + state.ttl_ms})}
  end

  @impl true
  def terminate(_reason, state) do
    if state.sup do
      publish(%{state | sup: nil})
      release_quietly(state.node)
    end

    :ok
  end

  # One claim or renewal, then the next tick: after `tick_ms`, after
  # `retry_ms` when the holder's renewal failed, and for the holder never
  # later than its deadline, so it is awake to step down there.
  defp tick(state) do
    started = state.clock.()

    {state, next_ms} =
      if state.sup != nil and started >= deadline(state) do
        Logger.error("[active] #{state.node}: lease not renewed by its deadline (held until #{fmt(state.held_until)}); stepping down")
        {step_down(state), state.tick_ms}
      else
        settle(attempt(state, started), started, state)
      end

    next_ms = if state.sup, do: min(next_ms, max(deadline(state) - state.clock.(), 0)), else: next_ms
    Process.send_after(self(), :tick, next_ms)
    state
  end

  defp settle(true, started, state), do: {become_active(%{state | held_until: started + state.ttl_ms}), state.tick_ms}

  defp settle(false, _started, %{sup: nil} = state), do: {state, state.tick_ms}

  defp settle(false, _started, state) do
    Logger.warning("[active] #{state.node} lost the lease to the other copy; stepping down")
    {step_down(state), state.tick_ms}
  end

  # A copy that does not hold the lease never takes it on a failed claim.
  defp settle({:error, why}, _started, %{sup: nil} = state) do
    Logger.warning("[active] #{state.node}: lease claim failed: #{why}")
    {state, state.tick_ms}
  end

  # The holder's renewal failed: the lease is still its own until held_until,
  # so it stays live and tries again soon, up to its deadline.
  defp settle({:error, why}, _started, state) do
    if state.clock.() < deadline(state) do
      Logger.warning("[active] #{state.node}: lease renewal failed (#{why}); still held until #{fmt(state.held_until)}, retrying")
      {state, state.retry_ms}
    else
      Logger.error("[active] #{state.node}: lease renewal failed (#{why}) and its deadline passed (held until #{fmt(state.held_until)}); stepping down")
      {step_down(state), state.tick_ms}
    end
  end

  # A standby waits for its claim as long as it takes: until it holds the
  # lease, no deadline depends on it.
  defp attempt(%{sup: nil} = state, started), do: call_claim(state.claim, state.node, started, state.ttl_ms)

  # The holder waits no later than its deadline. A query still running then
  # is abandoned: if it commits after all, the row names this copy for
  # longer, which only delays the other copy; it never lets two act live.
  defp attempt(state, started) do
    %{claim: claim, node: node, ttl_ms: ttl} = state
    task = Task.async(fn -> call_claim(claim, node, started, ttl) end)

    case Task.yield(task, max(deadline(state) - state.clock.(), 0)) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} -> {:error, "exited: #{inspect(reason)}"}
      nil -> {:error, "no answer before the deadline"}
    end
  end

  defp call_claim(claim, node, started, ttl) do
    case claim.(node, started, ttl) do
      result when is_boolean(result) -> result
      other -> {:error, inspect(other)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, "exited: #{inspect(reason)}"}
  end

  defp become_active(%{sup: nil} = state) do
    Logger.warning("[active] #{state.node} is the live copy: starting its live-only work")
    {:ok, sup} = Supervisor.start_link(state.children, strategy: :one_for_one, name: state.sup_name)
    publish(%{state | sup: sup})
  end

  defp become_active(state), do: publish(state)

  defp step_down(%{sup: sup} = state) do
    # The proxy's check answers 503 from here on. The live-only work stops at
    # once, so none of it runs beside the new holder's while this VM shuts
    # down. Then the VM itself: the Rooms, sockets and long-polls this copy
    # holds must move to the new holder, and a fresh boot as the standby is
    # what moves them.
    state = publish(%{state | sup: nil})
    Supervisor.stop(sup, :shutdown)
    state.on_lost.()
    state
  end

  defp release_quietly(node) do
    release(node)
  rescue
    _ -> :ok
  end

  defp now, do: System.os_time(:millisecond)
  defp stamp, do: DateTime.utc_now() |> DateTime.to_iso8601()
  defp fmt(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
