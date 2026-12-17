defmodule ClaudiverseServerWeb.HostPoolTokensTest do
  @moduledoc """
  HostChannel "pool_tokens": a host agent's local relay pulls the pool's
  current access tokens, to reach Anthropic itself while the server is away.
  Only a host token gets them; never a refresh token; the server refreshes a
  token near expiry before answering, the host never does.
  """
  use ClaudiverseServerWeb.ConnCase, async: false

  import ClaudiverseServer.Fixtures
  import Phoenix.ChannelTest, except: [connect: 2, connect: 3]

  @endpoint ClaudiverseServerWeb.Endpoint

  alias ClaudiverseServer.{Accounts, Repo}
  alias ClaudiverseServer.AnthropicAuths.{AnthropicAuth, Vault}
  alias ClaudiverseServerWeb.{HostChannel, UserSocket}

  setup do
    {user, api} = user_with_token()
    app = Accounts.create_user_api_token(user, "app")
    {:ok, host} = Accounts.create_host_token(user, "m5")
    prior = Application.get_env(:claudiverse_server, :pool_token_hosts)
    Application.put_env(:claudiverse_server, :pool_token_hosts, ["m5"])
    on_exit(fn -> Application.put_env(:claudiverse_server, :pool_token_hosts, prior || []) end)
    %{user: user, api: api, app: app, host: host}
  end

  defp at(s), do: DateTime.utc_now() |> DateTime.add(s, :second) |> DateTime.truncate(:second)

  defp account!(label, priority, attrs \\ []) do
    Repo.insert!(
      struct(
        %AnthropicAuth{
          label: label, priority: priority, status: "available", scopes: "user:inference",
          access_token: Vault.encrypt("ACCESS-" <> label), refresh_token: Vault.encrypt("REFRESH-" <> label),
          expires_at: at(3 * 3600)
        },
        attrs
      )
    )
  end

  defp pull(ctx) do
    {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => ctx.host})
    {:ok, _, chan} = subscribe_and_join(socket, HostChannel, "host:m5", %{"roots" => [], "version" => "0.24.0"})
    ref = Phoenix.ChannelTest.push(chan, "pool_tokens", %{})
    assert_reply ref, :ok, reply, 2_000
    reply
  end

  test "a host gets every usable subscription account's access token, never a refresh token", ctx do
    account!("Personal", 10)
    account!("Work", 20)
    Repo.insert!(%AnthropicAuth{label: "Key", kind: "api_key", billing: "free", priority: 5, status: "available",
                                scopes: "api_key", access_token: Vault.encrypt("KEY-SECRET")})

    reply = pull(ctx)
    tokens = Map.new(reply.accounts, &{&1.label, &1.access_token})
    assert tokens == %{"Personal" => "ACCESS-Personal", "Work" => "ACCESS-Work"}, "API keys are out of scope"
    assert Enum.all?(reply.accounts, &(Map.keys(&1) |> Enum.sort() == [:access_token, :cooldown_until, :expires_at, :id, :label, :status]))

    text = inspect(reply)
    refute text =~ "REFRESH-", "a refresh token left the server"
    refute text =~ "refresh_token"
    refute text =~ "KEY-SECRET"
    assert {:ok, _, 0} = DateTime.from_iso8601(reply.at)
  end

  test "order is the lease order: paced first, then priority; a margin-cooled account last; a 429-cooled one listed but not ordered", ctx do
    account!("Low", 30)
    account!("High", 10)
    account!("Paced", 50, pace_promoted_at: at(-60))
    account!("Hot", 5, status: "cooling_down", cooldown_until: at(3600), cooldown_reason: "rate limited (429 via proxy)")
    account!("Margin", 1, status: "cooling_down", cooldown_until: at(3600), cooldown_reason: "five_hour at 96% >= 95% (usage poll)",
             usage_snapshot: %{"limits" => [%{"percent" => 96}]})
    account!("Gone", 1, status: "needs_reauth")

    reply = pull(ctx)
    assert reply.order == ["Paced", "High", "Low", "Margin"]
    assert %{status: "cooling_down", cooldown_until: %DateTime{}} = Enum.find(reply.accounts, &(&1.label == "Hot"))
    refute Enum.any?(reply.accounts, &(&1.label == "Gone")), "a needs-reauth account's token is dead"
  end

  test "a token expiring within 10 min is refreshed by the server before the reply, not handed out to die", ctx do
    account!("Fresh", 10)
    # No refresh token stored: valid_token/2's refresh marks it needs_reauth,
    # which shows the refresh was attempted here, server-side.
    soon = account!("Soon", 20, expires_at: at(300), refresh_token: nil)

    reply = pull(ctx)
    assert Enum.map(reply.accounts, & &1.label) == ["Fresh"]
    assert Repo.get!(AnthropicAuth, soon.id).status == "needs_reauth"
  end

  test "a host NOT on the allowlist is refused on its own channel, and gets no token", ctx do
    account!("Personal", 10)
    {:ok, steam} = Accounts.create_host_token(ctx.user, "steambox")
    {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => steam})
    {:ok, _, chan} = subscribe_and_join(socket, HostChannel, "host:steambox", %{"roots" => [], "version" => "0.24.0"})
    ref = Phoenix.ChannelTest.push(chan, "pool_tokens", %{})
    assert_reply ref, :error, reply, 2_000
    assert reply == %{reason: "pool tokens are not enabled for this host"}
    refute inspect(reply) =~ "ACCESS-"
  end

  test "the allowlist defaults to nobody: an unset list refuses even the host that would be allowed", ctx do
    account!("Personal", 10)
    Application.put_env(:claudiverse_server, :pool_token_hosts, [])
    {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => ctx.host})
    {:ok, _, chan} = subscribe_and_join(socket, HostChannel, "host:m5", %{"roots" => [], "version" => "0.24.0"})
    ref = Phoenix.ChannelTest.push(chan, "pool_tokens", %{})
    assert_reply ref, :error, %{reason: _}, 2_000
    Application.delete_env(:claudiverse_server, :pool_token_hosts)
    ref = Phoenix.ChannelTest.push(chan, "pool_tokens", %{})
    assert_reply ref, :error, %{reason: _}, 2_000
  end

  test "no seat, app or other host's token can join the host topic to ask", ctx do
    account!("Personal", 10)

    for token <- [ctx.api, ctx.app] do
      {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})
      assert {:error, _} = subscribe_and_join(socket, HostChannel, "host:m5", %{})
    end

    {:ok, m1} = Accounts.create_host_token(ctx.user, "m1")
    {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => m1})
    assert {:error, _} = subscribe_and_join(socket, HostChannel, "host:m5", %{})
  end
end
