defmodule ClaudiverseServer.Reboots do
  @moduledoc """
  Safe reboot (operator 2026-11-10: "all seats currently running is queued
  for reopening after reboot, ignoring the 1 seat every 10 seconds, and not
  adopting them into profiles"). The host agent (0.23+, its lib/reboot.mjs)
  writes down every seat and cv-runner slot on its machine, and starts them
  again after a reboot, each seat on its own conversation. The list, with the
  runners' environment, stays on the machine: the server only ever sees
  titles, flags and the names of options.

  Two ways a list is taken, and two ways it comes back:

  - **Prepare reboot** (`prepare/2`, the agent's `prepare_reboot`): the
    agent reopens that list BY ITSELF after the reboot, before it connects.
    Its join then carries the outcome (`reboot.last_reopen`), and the seats
    it reopened are in the join's `live_seats`, so the profile autostart the
    join triggers does not start them again (Profiles.autostart/3).
  - **Unexpected reboot or power loss**: the agent's rolling list (taken every
    minute) is only OFFERED, as `reboot.recoverable` in its join; nothing comes
    back until the operator asks (`reopen/3`, the agent's `reopen_seats`).
    While that runs, autostart leaves its titles alone (`reopening/2`); the
    agent refuses a title that already runs either way.

  Either way the outcome goes through `reopened/3`: each seat that was
  mid-turn when the list was taken and came back on its conversation gets ONE
  `continue` through AutoResume once it is back and idle, as a seat whose
  stream a server restart cut does. Once per reopen, however often the
  outcome is reported (every join repeats it; `machines.last_reopen_id`).

  Events on `Hosts.events_topic/1`:
  - "host_reboot" `%{"host", "reboot"}`: what the machine reports changed
    (`reboot`: `%{"recoverable", "prepared", "last_reopen", "reopening"}`);
  - "host_reopen" `%{"reopen_id", "host", "state" => "started" | "done",
    "ok", "error", "result"}`: a reopen the app asked for (`reopen_id` nil
    for one the machine did itself after a prepared reboot, sent once).
  """
  require Logger

  import Ecto.Query

  alias ClaudiverseServer.{Hosts, Repo}
  alias ClaudiverseServer.AutoResume
  alias ClaudiverseServer.Hosts.Machine

  @registry ClaudiverseServer.Reboots.Registry
  @prepare_timeout_ms 60_000
  # Seats are started four at a time, each checked 5 s after its start, then
  # the runners one at a time, 3 s each: 40 seats and 15 runners take ~2 min.
  @reopen_timeout_ms 900_000
  @parts ~w(recoverable prepared last_reopen reopening)

  def child_specs, do: [Supervisor.child_spec({Registry, keys: :unique, name: @registry}, id: @registry)]

  @doc """
  The `reboot` an agent's join or push carries, kept as the agent said it
  (string keys), only its known parts and only maps; nil from an older agent.
  """
  def clean(%{} = reboot), do: Map.new(@parts, fn k -> {k, if(is_map(reboot[k]), do: reboot[k])} end)
  def clean(_), do: nil

  @doc "What host `host`'s agent last reported: `{:ok, reboot | nil}`, or `{:error, :offline}`."
  def status(user_id, host) do
    case Hosts.lookup(user_id, host) do
      {:ok, _pid, meta} -> {:ok, meta[:reboot]}
      :offline -> {:error, :offline}
    end
  end

  @doc """
  Ask `host`'s agent to write down what runs there as its prepared list:
  `{:ok, summary}` (titles, busy flags, runner slots: never a value), or as
  Hosts.request/5 fails; `{:error, :old_agent}` from an agent before 0.23.
  """
  def prepare(user_id, host) do
    case Hosts.request(user_id, host, "prepare_reboot", %{}, prepare_timeout_ms()) do
      {:ok, summary} ->
        Logger.info("[reboots] #{host}: prepared, #{length(summary["seats"] || [])} seats, #{length(summary["runners"] || [])} runners")
        {:ok, summary}

      {:error, "bad_request", "unknown op" <> _} ->
        {:error, :old_agent}

      other ->
        other
    end
  end

  @doc """
  Reopen what `host` offers as recoverable, in the background: `{:ok,
  reopen_id}`, the outcome later as "host_reopen". `{:error, :offline |
  :nothing | :reopening}` up front: no agent, no recoverable list, a reopen
  of this machine already running.
  """
  def reopen(user_id, host) do
    with {:ok, _pid, meta} <- Hosts.lookup(user_id, host),
         %{"recoverable" => %{} = list} <- meta[:reboot] || %{} do
      titles = for %{"title" => t} <- List.wrap(list["seats"]), is_binary(t), do: t
      start(user_id, host, list["taken_at"], titles)
    else
      :offline -> {:error, :offline}
      _ -> {:error, :nothing}
    end
  end

  # The task holds the machine's entry in the registry for as long as it runs
  # (autostart reads its titles), and it is the entry that keeps two reopens
  # of one machine apart: the second cannot register.
  defp start(user_id, host, taken_at, titles) do
    parent = self()
    ref = make_ref()
    id = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)

    {:ok, _} =
      Task.Supervisor.start_child(ClaudiverseServer.Tasks, fn ->
        case Registry.register(@registry, {user_id, host}, MapSet.new(titles)) do
          {:ok, _} ->
            send(parent, {ref, :ok})
            run(user_id, host, id, taken_at)

          {:error, {:already_registered, _}} ->
            send(parent, {ref, :reopening})
        end
      end)

    receive do
      {^ref, :ok} -> {:ok, id}
      {^ref, :reopening} -> {:error, :reopening}
    after
      5_000 -> {:error, :timeout}
    end
  end

  defp run(user_id, host, id, taken_at) do
    announce(user_id, "host_reopen", %{"reopen_id" => id, "host" => host, "state" => "started"})
    args = if is_binary(taken_at), do: %{"taken_at" => taken_at}, else: %{}

    event =
      case Hosts.request(user_id, host, "reopen_seats", args, reopen_timeout_ms()) do
        {:ok, result} ->
          reopened(user_id, host, result)
          %{"ok" => true, "error" => nil, "result" => result}

        {:error, code, message} ->
          %{"ok" => false, "error" => "#{code}: #{message}", "result" => nil}

        {:error, reason} ->
          %{"ok" => false, "error" => to_string(reason), "result" => nil}
      end

    Logger.info("[reboots] #{host}: reopen #{id}: #{if event["ok"], do: inspect(event["result"]["counts"]), else: event["error"]}")
    announce(user_id, "host_reopen", Map.merge(event, %{"reopen_id" => id, "host" => host, "state" => "done"}))
  end

  @doc "The titles a reopen of `host` is starting now (Profiles.autostart/3 leaves them alone)."
  def reopening(user_id, host) do
    case Registry.lookup(@registry, {user_id, host}) do
      [{_pid, titles}] -> titles
      [] -> MapSet.new()
    end
  end

  @doc """
  A reopen's outcome, as the agent reported it (the reply to reopen_seats, or
  `last_reopen` in a join or push). The first report of a reopen, while it is
  recent (`AutoResume.reboot_timeout_s/0`), hands each seat that was mid-turn
  and came back on its conversation (`busy` and `resumed`, `outcome`
  started) to AutoResume for its one continue; any later report of it does
  nothing. Returns `{:ok, [{title, conversation}]}` or `:seen`.
  """
  def reopened(user_id, host, %{"id" => id} = report) when is_binary(id) do
    at = at(report["reopened_at"])

    if at && DateTime.diff(DateTime.utc_now(), at) <= AutoResume.reboot_timeout_s() && first?(user_id, host, id) do
      seats =
        for %{"title" => t, "session_id" => sid, "outcome" => "started", "busy" => true, "resumed" => true} <- List.wrap(report["seats"]),
            is_binary(t) and is_binary(sid),
            do: {t, sid}

      Logger.info("[reboots] #{host}: reopen #{id}: #{length(seats)} seat(s) were mid-turn and get a continue")
      if seats != [], do: AutoResume.Server.reboot_reopened(user_id, seats, at)
      {:ok, seats}
    else
      :seen
    end
  end

  def reopened(_user_id, _host, _report), do: :seen

  @doc """
  The agent reported its state (a join, or a "reboot_status" push): the apps
  hear of it, and a reopen it did by itself is acted on (`reopened/3`), and
  announced once as "host_reopen" with no reopen_id.
  """
  def reported(user_id, host, reboot) do
    announce(user_id, "host_reboot", %{"host" => host, "reboot" => reboot})

    with %{"last_reopen" => %{} = last} <- reboot,
         {:ok, _} <- reopened(user_id, host, last) do
      announce(user_id, "host_reopen", %{"reopen_id" => nil, "host" => host, "state" => "done", "ok" => true, "error" => nil, "result" => last})
    end

    :ok
  end

  # Marks `id` as the machine's last reopen acted on; true only for the first
  # report of it. One UPDATE, so a join and a push racing cannot both win.
  defp first?(user_id, host, id) do
    {n, _} =
      from(m in Machine, where: m.user_id == ^user_id and m.name == ^host and (is_nil(m.last_reopen_id) or m.last_reopen_id != ^id))
      |> Repo.update_all(set: [last_reopen_id: id])

    n == 1
  end

  defp at(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, t, _} -> t
      _ -> nil
    end
  end

  defp at(_), do: nil

  defp announce(user_id, event, payload),
    do: Phoenix.PubSub.broadcast(ClaudiverseServer.PubSub, Hosts.events_topic(user_id), {event, payload})

  defp prepare_timeout_ms, do: Application.get_env(:claudiverse_server, :reboot_prepare_timeout_ms, @prepare_timeout_ms)
  defp reopen_timeout_ms, do: Application.get_env(:claudiverse_server, :reboot_reopen_timeout_ms, @reopen_timeout_ms)
end
