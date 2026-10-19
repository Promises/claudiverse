defmodule ClaudiverseServer.AutoRestart.Job do
  @moduledoc """
  Restarts outdated idle seats on their own, where the operator turned it on
  (AutoRestart), so an upgrade reaches every seat without anyone pressing
  Restart.

  Every minute, for each user with it on and each of their online machines:
  `Restarts.plan/4` of the machine's running seats whose setting (the fleet's,
  else the user's) is on, with `only_outdated` and the seat's `min_idle_s`,
  and every other check the app's restart makes: so a busy, protected or
  runner seat, or one in a paused fleet, is never planned. The first machine
  with a seat to restart gets a batch, through the same path as the app's
  bulk restart (`Restarts.run_batch/5`), one seat at a time, its events
  marked origin "auto". Only the seats it restarts are announced: a seat
  skipped every minute would be noise.

  Never more than one batch in flight. A machine that refuses (its
  restart_plan or restart_seat) or fails a restart is backed off, 5 min
  doubling to an hour, and a seat is not auto-restarted again for an hour
  after: one that comes back still outdated is not restarted in a loop.
  """
  use GenServer
  require Logger

  import Ecto.Query

  alias ClaudiverseServer.{AutoRestart, Hosts, Repo, Restarts, Sessions}
  alias ClaudiverseServer.Sessions.Session

  @tick_ms 60_000
  @backoff_first_ms 5 * 60_000
  @backoff_max_ms 60 * 60_000
  @seat_cooldown_ms 60 * 60_000
  # A refusal from the machine, at its plan or before its stop, or a failure:
  # the machine is backed off.
  @refusals ~w(refused max_seats not_restarted)
  # A refusal about one seat only (the machine cannot find or may not restart
  # THAT seat): the seat is left alone for the hour, the machine is not, so
  # its other seats still move.
  @seat_refusals ~w(not_found not_allowed)

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Run one pass now (what the minute's tick does), and say what it did:
  `{:started, user_id, host, [title]}`, `:nothing`, or `:in_flight` (a batch
  still runs). The batch itself runs on, in the background.
  """
  def tick(timeout \\ 120_000), do: GenServer.call(__MODULE__, :tick, timeout)

  @impl true
  def init(nil) do
    if enabled?(), do: Process.send_after(self(), :tick, @tick_ms)
    {:ok, %{batch: nil, backoff: %{}, cooldown: %{}}}
  end

  defp enabled?, do: Keyword.get(Application.get_env(:claudiverse_server, __MODULE__, []), :enabled, true)

  @impl true
  def handle_call(:tick, _from, state) do
    {result, state} = pass(state)
    {:reply, result, state}
  end

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, @tick_ms)
    {_, state} = pass(state)
    {:noreply, state}
  end

  def handle_info({ref, results}, %{batch: %{ref: ref} = b} = state) do
    Process.demonitor(ref, [:flush])
    # Each of its seats is already in its hour's cooldown (start/5).
    refused = Enum.filter(results, &(&1.reason_code not in @seat_refusals and (&1.outcome == "failed" or &1.reason_code in @refusals)))
    {:noreply, %{state | batch: nil} |> judge(b.user_id, b.host, refused == [])}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{batch: %{ref: ref} = b} = state) do
    Logger.warning("[auto-restart] the batch on #{b.host} ended: #{inspect(reason)}")
    {:noreply, %{state | batch: nil} |> judge(b.user_id, b.host, false)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # --- one pass --------------------------------------------------------------------

  defp pass(%{batch: %{}} = state), do: {:in_flight, state}

  defp pass(state) do
    now = now()
    state = %{state | cooldown: Map.reject(state.cooldown, fn {_, until} -> until <= now end)}

    work =
      for user_id <- AutoRestart.users_enabled(),
          {host, _meta} <- Enum.sort(Hosts.online(user_id)),
          not backed_off?(state, user_id, host, now),
          do: {user_id, host}

    Enum.reduce_while(work, {:nothing, state}, fn {user_id, host}, {_, state} ->
      %{todo: todo, refused: refused, seat_refused: seats} = plan(user_id, host, state)
      state = cool_seats(state, user_id, host, seats, now)

      cond do
        todo != [] ->
          {:halt, {{:started, user_id, host, Enum.map(todo, & &1.title)}, start(state, user_id, host, todo, now)}}

        refused != [] ->
          Logger.info("[auto-restart] #{host} refused (#{Enum.join(refused, ", ")}); backing off")
          {:cont, {:nothing, judge(state, user_id, host, false)}}

        true ->
          {:cont, {:nothing, state}}
      end
    end)
  end

  # The machine's seats to restart now (`todo`), its refusals that back it off
  # (`refused`, codes), and the seats it refused alone (`seat_refused`, entries).
  defp plan(user_id, host, state) do
    global = AutoRestart.get(user_id)
    overrides = AutoRestart.fleet_overrides(user_id)

    entries =
      from(s in Session,
        where: s.user_id == ^user_id and s.host == ^host and s.status == :running and s.type != :proxy,
        order_by: [asc: s.title],
        select: s.id
      )
      |> Repo.all()
      # With last_activity_at (a computed field), which the idle check reads.
      |> Enum.map(&Sessions.get_user_session(user_id, &1))
      |> Enum.reject(&is_nil/1)
      |> Enum.reject(&Map.has_key?(state.cooldown, {user_id, host, &1.title}))
      |> Enum.map(&{&1, AutoRestart.effective(global, overrides, &1.fleet)})
      |> Enum.filter(fn {_s, setting} -> setting.enabled end)
      # One plan per idle threshold; each the app's own checks.
      |> Enum.group_by(fn {_s, setting} -> setting.min_idle_s end, fn {s, _} -> s end)
      |> Enum.flat_map(fn {min_idle_s, seats} ->
        Restarts.plan(user_id, seats, %{"only_outdated" => true, "min_idle_s" => min_idle_s, :auto => true})
      end)

    %{
      todo: Enum.reject(entries, &(&1.action == "skip")),
      refused: entries |> Enum.filter(&(&1.reason_code in @refusals)) |> Enum.map(& &1.reason_code) |> Enum.uniq(),
      seat_refused: Enum.filter(entries, &(&1.reason_code in @seat_refusals))
    }
  end

  defp cool_seats(state, _user_id, _host, [], _now), do: state

  defp cool_seats(state, user_id, host, entries, now) do
    Logger.info("[auto-restart] #{host} refused #{Enum.map_join(entries, ", ", &"#{&1.title} (#{&1.reason_code})")}; leaving those seats for an hour")
    %{state | cooldown: for(e <- entries, into: state.cooldown, do: {{user_id, host, e.title}, now + cooldown_ms()})}
  end

  defp start(state, user_id, host, entries, now) do
    Logger.info("[auto-restart] #{host}: #{Enum.map_join(entries, ", ", & &1.title)}")
    task = Task.Supervisor.async_nolink(ClaudiverseServer.Tasks, fn -> Restarts.run_batch(user_id, entries, host, "auto") end)
    cooldown = for e <- entries, into: state.cooldown, do: {{user_id, host, e.title}, now + cooldown_ms()}
    %{state | batch: %{ref: task.ref, user_id: user_id, host: host}, cooldown: cooldown}
  end

  # A machine that did its restarts is clear; one that refused or failed waits, longer each time.
  defp judge(state, user_id, host, true), do: %{state | backoff: Map.delete(state.backoff, {user_id, host})}

  defp judge(state, user_id, host, false) do
    step =
      case state.backoff[{user_id, host}] do
        {_until, last} -> min(last * 2, @backoff_max_ms)
        nil -> backoff_first_ms()
      end

    %{state | backoff: Map.put(state.backoff, {user_id, host}, {now() + step, step})}
  end

  defp backed_off?(state, user_id, host, now) do
    case state.backoff[{user_id, host}] do
      {until, _} -> until > now
      nil -> false
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp backoff_first_ms, do: Application.get_env(:claudiverse_server, :auto_restart_backoff_ms, @backoff_first_ms)
  defp cooldown_ms, do: Application.get_env(:claudiverse_server, :auto_restart_seat_cooldown_ms, @seat_cooldown_ms)
end
