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
  @ttl_ms 10_000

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
  Whether this copy is the live one now. Read from the database, not from
  this process's last tick: right after a take-over the old copy answers
  false at once, so the proxy stops sending it traffic before it has noticed.
  Always true for a copy that runs alone.
  """
  def active?(node \\ node_name(), now_ms \\ now()) do
    node == nil or holds?(node, now_ms)
  end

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
    case Repo.query("SELECT holder, expires_ms FROM server_leases WHERE name = ?1", [@lease]) do
      {:ok, %{rows: [[^node, exp]]}} -> exp > now_ms
      _ -> false
    end
  end

  # --- the process -----------------------------------------------------------

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      node: Keyword.fetch!(opts, :node),
      children: Keyword.fetch!(opts, :children),
      tick_ms: Keyword.get(opts, :tick_ms, @tick_ms),
      ttl_ms: Keyword.get(opts, :ttl_ms, @ttl_ms),
      # What stepping down does; tests pass a function in place of stopping the VM.
      on_lost: Keyword.get(opts, :on_lost, fn -> System.stop(0) end),
      # Tests run two copies in one VM, so their supervisors need two names.
      sup_name: Keyword.get(opts, :sup_name, ClaudiverseServer.ActiveSupervisor),
      sup: nil,
      # Until when the last successful claim holds the lease.
      until: 0
    }

    # The first claim is made here, so a copy that is (or becomes) the holder
    # starts its live-only children before the Endpoint takes traffic.
    state = tick(state)
    Process.send_after(self(), :tick, state.tick_ms)
    {:ok, state}
  end

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, state.tick_ms)
    {:noreply, tick(state)}
  end

  def handle_info({:EXIT, pid, reason}, %{sup: pid} = state) do
    # The live-only children's supervisor gave up: this copy can no longer do
    # the live work, so it lets the lease go rather than hold it doing nothing.
    Logger.error("[active] #{state.node}: live-only children stopped (#{inspect(reason)}); giving the lease up")
    release_quietly(state.node)
    state.on_lost.()
    {:noreply, %{state | sup: nil}}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  @impl true
  def handle_call(:take_over, _from, state) do
    now = now()
    force(state.node, now, state.ttl_ms)
    Logger.warning("[active] #{state.node} took the lease over")
    {:reply, :ok, become_active(%{state | until: now + state.ttl_ms})}
  end

  @impl true
  def terminate(_reason, state) do
    if state.sup, do: release_quietly(state.node)
    :ok
  end

  defp tick(state) do
    now = now()

    case safe_claim(state.node, now, state.ttl_ms) do
      true ->
        become_active(%{state | until: now + state.ttl_ms})

      false when state.sup != nil ->
        Logger.warning("[active] #{state.node} lost the lease to the other copy; stepping down")
        step_down(state)

      false ->
        state

      # The database did not answer. Hold on while the last claim still covers
      # us; the other copy cannot take the lease before then either.
      :error when state.sup != nil and now < state.until ->
        state

      :error when state.sup != nil ->
        Logger.error("[active] #{state.node} could not renew the lease before it ran out; stepping down")
        step_down(state)

      :error ->
        state
    end
  end

  defp become_active(%{sup: nil} = state) do
    Logger.warning("[active] #{state.node} is the live copy: starting its live-only work")
    {:ok, sup} = Supervisor.start_link(state.children, strategy: :one_for_one, name: state.sup_name)
    %{state | sup: sup}
  end

  defp become_active(state), do: state

  defp step_down(state) do
    # The live-only work stops at once, so none of it runs beside the new
    # holder's while this VM shuts down. Then the VM itself: the Rooms,
    # sockets and long-polls this copy holds must move to the new holder, and
    # a fresh boot as the standby is what moves them.
    Supervisor.stop(state.sup, :shutdown)
    state.on_lost.()
    %{state | sup: nil}
  end

  defp safe_claim(node, now, ttl) do
    claim(node, now, ttl)
  rescue
    e ->
      Logger.warning("[active] #{node}: lease claim failed: #{Exception.message(e)}")
      :error
  end

  defp release_quietly(node) do
    release(node)
  rescue
    _ -> :ok
  end

  defp now, do: System.os_time(:millisecond)
  defp stamp, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
