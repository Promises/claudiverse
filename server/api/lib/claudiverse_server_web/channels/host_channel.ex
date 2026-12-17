defmodule ClaudiverseServerWeb.HostChannel do
  @moduledoc """
  `host:<name>` — a machine's host agent (see Hosts). Only that host's own
  token (context "host:<name>") may join it: a seat's shared token, the app
  token, or another host's token is refused.

  Join payload: %{"roots" => [path], "version" => string, "remote_roots" => bool}
  (remote_roots: whether this machine accepts whitelist additions from the
  desktop; the agent enforces it, this only lets the app show the option),
  and from agents with `start_profile`: "modes" [mode], "runtimes" [%{"name",
  "version", "mod_version"}] (mod_version: 0.16.0, the version of the mod in
  that runtime's checkout, nil for a runtime with none), "mcp" [catalog name]
  — the choices a profile may make there.
  From 0.13: "spawn" %{"options" [model|pooled|runtime|write], "pool_only", "pooled"},
  what a plain spawn may ask for there (nil from an older agent); from 0.14
  also "runtime" and "version", what a plain or restarted seat runs there;
  from 0.17 "runtimes", the kinds of seat New seat may start (claude, pi).
  From 0.23 "reboot" %{"recoverable", "prepared", "last_reopen", "reopening"},
  the machine's safe reboot (Reboots), also pushed as "reboot_status" when it
  changes.
  Server -> agent: "request" %{"request_id", "op", "args"}.
  Agent -> server: "reply" %{"request_id", "ok", "result" | "code", "error"}.
  Agent -> server, replied (the relay's pool sync): "pool_tokens" -> %{"accounts",
  "order", "at"} (AnthropicAuths.host_pool/1), the pool's current access
  tokens for the agent's local relay to use while this server is away.
  🔴 Served HERE only: a host token is refused by the HTTP API and the proxy,
  and only that host's own token joins this topic, so no seat or app token
  can ever read a pool token.
  🔴 And only for a host on the :pool_token_hosts allowlist (runtime env
  CV_POOL_TOKEN_HOSTS, comma-separated host names, default NONE). Every host
  agent holds a host token, including machines whose GLM/DeepSeek workers run
  as the same user (the Steam box, the XPS13 lane) and could ask that agent's
  relay for the pool; the agent's own config is writable by those workers, so
  the decision lives here. Refusals are logged with the host name.
  """
  use Phoenix.Channel

  import Ecto.Query

  require Logger

  alias ClaudiverseServer.{AnthropicAuths, Hosts, Repo}
  alias ClaudiverseServer.Sessions.{Room, Session}

  @modes ~w(default acceptEdits plan auto)

  @impl true
  def join("host:" <> name, params, socket) do
    if socket.assigns[:token_context] == "host:" <> name do
      meta = %{
        roots: for(r <- List.wrap(params["roots"]), is_binary(r), do: r),
        version: if(is_binary(params["version"]), do: params["version"], else: nil),
        remote_roots: params["remote_roots"] == true,
        modes: for(m <- List.wrap(params["modes"]), is_binary(m), do: m),
        runtimes:
          for(%{"name" => n} = r <- List.wrap(params["runtimes"]), is_binary(n),
              do: %{name: n, version: r["version"], mod_version: if(is_binary(r["mod_version"]), do: r["mod_version"])}),
        mcp: for(m <- List.wrap(params["mcp"]), is_binary(m), do: m),
        spawn: spawn_choices(params["spawn"]),
        reboot: ClaudiverseServer.Reboots.clean(params["reboot"]),
        ip: socket.assigns[:peer_ip]
      }

      :ok = Hosts.register(socket.assigns.current_user.id, name, meta)
      Hosts.seen(socket.assigns.current_user.id, name, true)
      Hosts.place_waiting(socket.assigns.current_user.id, meta.ip)
      # After the join completes, so the agent can be asked to start seats.
      send(self(), :autostart)
      # A reopen the agent did after a prepared reboot, before it connected:
      # its mid-turn seats get their continue (once, however often reported).
      if meta.reboot, do: send(self(), :reboot_reported)
      # The seats that live on the machine now (agent 0.12+): a profile whose
      # row reads running with none there is a leftover. nil from an older
      # agent, or one that could not ask tmux.
      live = if is_list(params["live_seats"]), do: for(t <- params["live_seats"], is_binary(t), do: t)
      {:ok, socket |> assign(:host_name, name) |> assign(:live_seats, live)}
    else
      {:error, %{reason: "this token may not join host:#{name}"}}
    end
  end

  @impl true
  def handle_in("reply", %{"request_id" => rid} = payload, socket) when is_binary(rid) do
    Hosts.reply(rid, payload)
    {:noreply, socket}
  end

  # The modes the machine's seats are in, read from their footers by the agent
  # (0.9.3+), as {title => mode}: a mod seat reports none itself. Only this
  # machine's running seats are touched, by exact title.
  def handle_in("seat_modes", %{"modes" => modes}, socket) when is_map(modes) do
    user_id = socket.assigns.current_user.id
    host = socket.assigns[:host_name]
    valid = for {title, mode} <- modes, is_binary(title) and mode in @modes, into: %{}, do: {title, mode}

    if host && valid != %{} do
      from(s in Session,
        where: s.user_id == ^user_id and s.host == ^host and s.status == :running and s.type != :proxy and s.title in ^Map.keys(valid),
        select: {s.id, s.title}
      )
      |> Repo.all()
      |> Enum.each(fn {id, title} -> Room.report_permission_mode(id, valid[title]) end)
    end

    {:noreply, socket}
  end

  # The safe reboot's state changed on the machine (a prepare, a reopen).
  def handle_in("reboot_status", payload, socket) when is_map(payload) do
    reboot = ClaudiverseServer.Reboots.clean(payload)
    Hosts.update_meta(socket.assigns.current_user.id, socket.assigns.host_name, &Map.put(&1, :reboot, reboot))
    send(self(), :reboot_reported)
    {:noreply, socket}
  end

  # The relay's copy of the pool (moduledoc). Answered off the channel
  # process: a token near expiry is refreshed first, an HTTP call that must
  # not hold up the requests this channel carries. Logged without tokens.
  def handle_in("pool_tokens", _payload, socket) do
    host = socket.assigns.host_name

    if host in pool_token_hosts() do
      send_pool(socket, host)
    else
      Logger.warning("[host] #{host} asked for the pool's tokens: refused (not in CV_POOL_TOKEN_HOSTS)")
      {:reply, {:error, %{reason: "pool tokens are not enabled for this host"}}, socket}
    end
  end

  def handle_in(_event, _payload, socket), do: {:noreply, socket}

  defp pool_token_hosts, do: Application.get_env(:claudiverse_server, :pool_token_hosts, [])

  defp send_pool(socket, host) do
    ref = socket_ref(socket)

    Task.Supervisor.start_child(ClaudiverseServer.Tasks, fn ->
      try do
        pool = AnthropicAuths.host_pool()
        Logger.info("[host] #{host} pulled the pool's tokens: #{length(pool.accounts)} accounts")
        reply(ref, {:ok, pool})
      rescue
        e ->
          Logger.error("[host] #{host} pool pull failed: #{Exception.message(e)}")
          reply(ref, {:error, %{reason: "pool unavailable"}})
      end
    end)

    {:noreply, socket}
  end

  # The machine is online: start its autostart profiles (Profiles.autostart/2),
  # in a task, as starts are spaced by the per-machine start interval.
  @impl true
  def handle_info(:autostart, socket) do
    user_id = socket.assigns.current_user.id
    name = socket.assigns.host_name
    live = socket.assigns[:live_seats]
    Task.Supervisor.start_child(ClaudiverseServer.Tasks, fn -> ClaudiverseServer.Profiles.autostart(user_id, name, live) end)
    {:noreply, socket}
  end

  # Off the channel process: it reads and writes the database.
  def handle_info(:reboot_reported, socket) do
    user_id = socket.assigns.current_user.id
    name = socket.assigns.host_name

    with {:ok, _pid, %{reboot: %{} = reboot}} <- Hosts.lookup(user_id, name) do
      Task.Supervisor.start_child(ClaudiverseServer.Tasks, fn -> ClaudiverseServer.Reboots.reported(user_id, name, reboot) end)
    end

    {:noreply, socket}
  end

  @impl true
  def handle_info({:host_request, rid, op, args}, socket) do
    push(socket, "request", %{"request_id" => rid, "op" => op, "args" => args})
    {:noreply, socket}
  end

  # A newer connection for this host took over.
  def handle_info(:host_replaced, socket), do: {:stop, :normal, assign(socket, :replaced, true)}

  def handle_info(_msg, socket), do: {:noreply, socket}

  # The agent left: when it was last here. Not when a newer connection of the
  # same machine replaced this one: that one is online.
  @impl true
  def terminate(_reason, socket) do
    if socket.assigns[:host_name] && !socket.assigns[:replaced] do
      Hosts.seen(socket.assigns.current_user.id, socket.assigns.host_name, false)
    end

    :ok
  end

  @spawn_options ~w(model pooled runtime write effort system_prompt)
  @spawn_runtimes ~w(claude pi)
  @prompt_name ~r/\A[A-Za-z0-9_-][A-Za-z0-9._-]{0,63}\z/
  defp spawn_choices(%{"options" => options} = s) when is_list(options) do
    %{options: Enum.filter(options, &(&1 in @spawn_options)), pool_only: s["pool_only"] == true, pooled: s["pooled"] == true,
      # 0.14: the runtime a plain (or restarted) seat gets, and its version.
      runtime: if(is_binary(s["runtime"]), do: s["runtime"]), version: if(is_binary(s["version"]), do: s["version"]),
      # 0.17: the kinds of seat New seat may start there (claude, pi); an
      # older agent starts Claude seats only.
      runtimes: if(is_list(s["runtimes"]), do: Enum.filter(s["runtimes"], &(&1 in @spawn_runtimes)), else: ["claude"]),
      # 0.19: what a pi seat may pick there, its models ({id, label}, the
      # default first) and thinking levels.
      pi: pi_choices(s["pi"])}
  end

  defp spawn_choices(_), do: nil

  defp pi_choices(%{"models" => models} = p) when is_list(models) do
    models =
      for %{"id" => id, "label" => label} <- models, is_binary(id), is_binary(label), byte_size(id) <= 200, byte_size(label) <= 120,
          do: %{id: id, label: label}

    %{models: models, default_model: if(is_binary(p["default_model"]), do: p["default_model"]),
      efforts: if(is_list(p["efforts"]), do: Enum.filter(p["efforts"], &is_binary/1), else: []),
      # The system prompts a pi seat may be started with there: the stems of
      # the .md files in its prompts folder (operator 2026-12-13). [] from an
      # agent that has none, or none to offer.
      system_prompts:
        if(is_list(p["system_prompts"]),
          do: p["system_prompts"] |> Enum.filter(&(is_binary(&1) and Regex.match?(@prompt_name, &1))) |> Enum.take(200),
          else: [])}
  end

  defp pi_choices(_), do: nil
end
