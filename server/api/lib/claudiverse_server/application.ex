defmodule ClaudiverseServer.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # {:live, child}: live-only work (ClaudiverseServer.Active). Started in
    # place when this copy runs alone; with two copies (blue/green), only on
    # the copy holding the lease.
    children = [
      ClaudiverseServerWeb.Telemetry,
      ClaudiverseServer.Repo,
      {Ecto.Migrator,
       repos: Application.fetch_env!(:claudiverse_server, :ecto_repos), skip: skip_migrations?()},
      {DNSCluster, query: Application.get_env(:claudiverse_server, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: ClaudiverseServer.PubSub},
      # Background work started from a request, a channel or a Room (a spawn's
      # outcome, a restart batch, a profile autostart): supervised, so it is
      # logged when it crashes and can be found (tests stop it between tests).
      {Task.Supervisor, name: ClaudiverseServer.Tasks},
      {Registry, keys: :unique, name: ClaudiverseServer.Sessions.Registry},
      ClaudiverseServer.Sessions.Supervisor,
      # Stops "running" rows nothing can stop any more (no Room, long idle).
      {:live, ClaudiverseServer.Sessions.ZombieSweep},
      # Reports forum tasks no runner has claimed for 30+ min (once each).
      {:live, ClaudiverseServer.Forum.UnclaimedWatch},
      {:live, ClaudiverseServer.Notifications.Router},
      {:live, ClaudiverseServer.Knowledge.Custodian},
      # Serialises Anthropic token refresh per account. Not an optimisation:
      # concurrent refreshes can leave one caller holding a superseded token,
      # and the failure is silent (both get HTTP 200) until a later 401.
      ClaudiverseServer.AnthropicAuths.RefreshLock,
      # Slow background read of each account's usage. Also the only way a rate
      # limit gets noticed without a client patch: seats run stock and cannot
      # report a 429 themselves.
      {:live, ClaudiverseServer.AnthropicAuths.UsagePoller},
      {:live, ClaudiverseServer.AnthropicAuths.UsageDaily},
      # The API proxy (ClaudiverseServerWeb.ProxyPlug): its upstream client and
      # one observer per Claude session it carries.
      {Finch, name: ClaudiverseServer.Proxy.Finch, pools: %{default: [size: 64, conn_max_idle_time: 60_000]}},
      # GitHub's API, for the operator's subscriptions (GitHub).
      {Finch, name: ClaudiverseServer.GitHub.Finch},
      # Forgejo and Gitea servers, the same way (Forge).
      {Finch, name: ClaudiverseServer.Forge.Finch},
      # Trello's API, the same way (Trello).
      {Finch, name: ClaudiverseServer.Trello.Finch},
      {Finch, name: ClaudiverseServer.Zai.Finch},
      {Registry, keys: :unique, name: ClaudiverseServer.Proxy.Registry},
      {DynamicSupervisor, name: ClaudiverseServer.Proxy.Supervisor, strategy: :one_for_one},
      # The pool credential pooled proxy seats go out with (Proxy.Credentials).
      ClaudiverseServer.Proxy.Credentials,
      # Which pool account holds each server-side thread (Proxy.Threads).
      ClaudiverseServer.Proxy.Threads,
      # The Z.ai plan key GLM requests go out with (Proxy.ZaiKeys).
      ClaudiverseServer.Proxy.ZaiKeys,
      # What each GLM/DeepSeek provider delivered: size limits and estimates (Proxy.GlmRoutes).
      ClaudiverseServer.Proxy.GlmRoutes,
      # Per-seat/fleet/account usage of the calls the proxy carries (UsageStats).
      ClaudiverseServer.UsageStats,
      # The weekly work/other report and its cache (UsageStats.Weekly).
      ClaudiverseServer.UsageStats.Weekly,
      # Live channel streams and held questions, per seat (SeatLinks).
      ClaudiverseServer.SeatLinks,
      # AskUserQuestion holds the mod polls, and answers between its polls.
      ClaudiverseServer.QuestionHolds,
      # Prompts for seats that take them through an asyncRewake hook.
      ClaudiverseServer.SeatInbox,
      ClaudiverseServer.LoginThrottle,
      # The first account's one-time setup code, while there is no account.
      ClaudiverseServer.Setup,
      ClaudiverseServer.Runners,
      # Scheduled prompts: fires due schedules every 30 s, and first at boot.
      {:live, ClaudiverseServer.Schedules.Scheduler},
      # A seat whose turn died on an empty pool or a restart gets one
      # "continue" when the server can serve it again (AutoResume).
      {:live, ClaudiverseServer.AutoResume.Server},
      # Reads GitHub for the gh: titles seats watch (GitHub.Poller).
      {:live, ClaudiverseServer.GitHub.Poller},
      # Reads Forgejo/Gitea servers for the fj: titles seats watch (Forge.Poller).
      {:live, ClaudiverseServer.Forge.Poller},
      # Reads Trello for the trello: titles seats watch (Trello.Poller).
      {:live, ClaudiverseServer.Trello.Poller},
      # Reads the Z.ai Coding Plan keys' quota (Zai.QuotaPoller).
      {:live, ClaudiverseServer.Zai.QuotaPoller},
      # Restarts outdated idle seats where the operator turned it on (AutoRestart.Job).
      {:live, ClaudiverseServer.AutoRestart.Job},
    ] ++ ClaudiverseServer.Hosts.child_specs() ++ ClaudiverseServer.Reboots.child_specs() ++ [
      ClaudiverseServerWeb.Endpoint
    ]

    children = arrange(children, ClaudiverseServer.Active.node_name())

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: ClaudiverseServer.Supervisor]

    # Attached before the tree starts so no query — migrations included — runs
    # unobserved. See ClaudiverseServer.SlowQueryLog for why queue time matters.
    ClaudiverseServer.SlowQueryLog.attach()
    # Every 5xx, recorded on the /data volume so a count survives a swap.
    ClaudiverseServer.IncidentLog.attach()

    Supervisor.start_link(children, opts)
  end

  # Before the tree stops: a response still streaming through the proxy now is
  # cut by this stop, and must read in flight at the next boot (AutoResume).
  @impl true
  def prep_stop(state) do
    ClaudiverseServer.AutoResume.Server.shutting_down()
    state
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    ClaudiverseServerWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  # Alone (no CLAUDIVERSE_NODE): every child in place, as it always was. One of
  # two copies: the live-only children go to ClaudiverseServer.Active, which
  # starts them when this copy takes the lease. It is placed before the
  # Endpoint, after everything they use, so a copy that is the holder at boot
  # runs them before it takes traffic.
  defp arrange(children, nil), do: Enum.map(children, fn {:live, c} -> c; c -> c end)

  defp arrange(children, node) do
    live = for {:live, c} <- children, do: c
    {shared, [endpoint]} = children |> Enum.reject(&match?({:live, _}, &1)) |> Enum.split(-1)
    shared ++ [{ClaudiverseServer.Active, node: node, children: live}, endpoint]
  end

  defp skip_migrations?() do
    # By default, sqlite migrations are run when using a release
    System.get_env("RELEASE_NAME") == nil
  end
end
