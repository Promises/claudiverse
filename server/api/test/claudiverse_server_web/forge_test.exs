defmodule ClaudiverseServerWeb.ForgeTest.MockForge do
  @moduledoc false
  # A stand-in for a Forgejo server's /api/v1 (reached as forge.example.com
  # through `:forge_origins`): answers GET /user by the token it is given, and
  # GET /version as Forgejo 17 does.
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    send(:persistent_term.get({__MODULE__, :owner}), {:forge_auth, conn.request_path, get_req_header(conn, "authorization")})
    conn = put_resp_content_type(conn, "application/json")

    case {conn.request_path, get_req_header(conn, "authorization")} do
      {_, ["token dead" <> _]} -> send_resp(conn, 401, ~s({"message":"user does not exist [uid: 0, name: ]"}))
      {_, ["token 5c0e" <> _]} -> send_resp(conn, 403, ~s|{"message":"token does not have at least one of required scope(s): [read:user]"}|)
      {"/api/v1/user", ["token " <> _]} -> send_resp(conn, 200, ~s({"id":1,"login":"example-user","full_name":""}))
      {"/api/v1/version", _} -> send_resp(conn, 200, ~s({"version":"17.0.4+gitea-1.22.0"}))
      _ -> send_resp(conn, 404, ~s({"message":"Not Found"}))
    end
  end
end

defmodule ClaudiverseServerWeb.ForgeTest do
  use ClaudiverseServerWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import ClaudiverseServer.Fixtures

  alias ClaudiverseServer.AnthropicAuths.Vault
  alias ClaudiverseServer.{Accounts, Forge, Repo}

  @secret "abcdef0123456789abcdef0123456789abcdef01"
  @revoked "dead0123456789abcdef0123456789abcdef0123"
  @no_scope "5c0e0123456789abcdef0123456789abcdef0123"

  setup do
    :persistent_term.put({__MODULE__.MockForge, :owner}, self())
    {:ok, fj} = Bandit.start_link(plug: __MODULE__.MockForge, port: 0, ip: :loopback, startup_log: false)
    {:ok, {_, port}} = ThousandIsland.listener_info(fj)
    prev = Application.get_env(:claudiverse_server, :forge_origins)
    origin = "http://127.0.0.1:#{port}"
    Application.put_env(:claudiverse_server, :forge_origins, %{"forge.example.com" => origin, "git.example.org:3000" => origin})

    on_exit(fn ->
      if prev, do: Application.put_env(:claudiverse_server, :forge_origins, prev), else: Application.delete_env(:claudiverse_server, :forge_origins)
    end)

    {user, api} = user_with_token()
    %{user: user, api: api, app: Accounts.create_user_api_token(user, "app")}
  end

  defp as(token), do: build_conn() |> put_req_header("authorization", "Bearer " <> token)

  defp add(ctx, base_url, label, secret),
    do: as(ctx.app) |> post("/api/forge/tokens", %{base_url: base_url, label: label, token: secret})

  test "a token: checked with the forge, stored encrypted, shown by what the forge said, never itself", ctx do
    body = add(ctx, "https://Forge.Example.com/", "personal", @secret) |> json_response(201)

    assert %{"token" => %{"base_url" => "https://forge.example.com", "host" => "forge.example.com", "label" => "personal",
                          "login" => "example-user", "version" => "17.0.4+gitea-1.22.0", "status" => "ok"}} = body
    assert_received {:forge_auth, "/api/v1/user", ["token " <> @secret]}

    listed = as(ctx.app) |> get("/api/forge/tokens") |> json_response(200)
    assert %{"vault_configured" => true, "tokens" => [%{"label" => "personal"}]} = listed
    refute Jason.encode!([body, listed]) =~ @secret

    # In the database: ciphertext, readable only as a forge token.
    [row] = Repo.all(Forge.Token)
    refute row.token =~ @secret
    assert Forge.secret(row) == @secret
    assert Vault.decrypt(row.token, "github_tokens.v1") == nil, "GitHub's label must not open it"
    assert Vault.decrypt(row.token) == nil, "nor the pool's"
  end

  test "a token the forge refuses is not stored; a stored one revoked later says so when checked", ctx do
    assert %{"error" => "the forge refused the token (401)" <> _} = add(ctx, "https://forge.example.com", "bad", @revoked) |> json_response(422)
    assert %{"error" => "the forge answered 403: token does not have" <> _} = add(ctx, "https://forge.example.com", "narrow", @no_scope) |> json_response(422)
    assert Repo.all(Forge.Token) == []

    %{"token" => %{"id" => id}} = add(ctx, "https://forge.example.com", "personal", @secret) |> json_response(201)
    Repo.update_all(Forge.Token, set: [token: Vault.encrypt(@revoked, "forge_tokens.v1")])
    assert %{"token" => %{"status" => "unauthorized", "last_error" => "the forge refused the token (401)" <> _}} =
             as(ctx.app) |> post("/api/forge/tokens/#{id}/check") |> json_response(200)
  end

  test "the base URL: http or https, a host and a port, no path; the label unique per forge", ctx do
    for bad <- ["forge.example.com", "ftp://forge.example.com", "https://forge.example.com/sub/path", "https://user@example.com", "https://", "https://forge.example.com?x=1"] do
      assert %{"error" => "base_url must be" <> _} = add(ctx, bad, "x", @secret) |> json_response(400), bad
    end

    assert %{"token" => %{"base_url" => "http://git.example.org:3000", "host" => "git.example.org:3000"}} =
             add(ctx, "http://git.example.org:3000/", "personal", @secret) |> json_response(201)
    assert %{"token" => %{"base_url" => "https://forge.example.com"}} = add(ctx, "https://forge.example.com:443", "personal", @secret) |> json_response(201)
    assert add(ctx, "https://forge.example.com", "personal", @secret) |> json_response(409)
    assert %{"error" => "label must be" <> _} = add(ctx, "https://forge.example.com", "", @secret) |> json_response(400)
    assert %{"error" => "that is not a Forgejo/Gitea token" <> _} = add(ctx, "https://forge.example.com", "y", "not a token") |> json_response(400)
  end

  test "the token never reaches the log, even at debug level with every request's parameters", ctx do
    prev = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: prev) end)

    log =
      capture_log([level: :debug], fn ->
        %{"token" => %{"id" => id}} = add(ctx, "https://forge.example.com", "personal", @secret) |> json_response(201)
        as(ctx.app) |> post("/api/forge/tokens/#{id}/check") |> json_response(200)
      end)

    assert log =~ "/api/forge/tokens", "the requests were logged"
    refute log =~ @secret
  end

  test "app or super only, but a seat reads its own subscriptions; delete", ctx do
    assert %{"error" => "forge tokens are app-only"} = as(ctx.api) |> get("/api/forge/tokens") |> json_response(403)
    assert as(ctx.api) |> post("/api/forge/tokens", %{base_url: "https://forge.example.com", label: "x", token: @secret}) |> json_response(403)
    refute_received {:forge_auth, _, _}

    %{"token" => %{"id" => id}} = add(ctx, "https://forge.example.com", "personal", @secret) |> json_response(201)
    s = session_fixture(ctx.user, %{title: "seat-a", status: :running})
    {:ok, _} = ClaudiverseServer.Notifications.Router.subscribe("seat-a", s.id, ["fj:forge.example.com/example-org/example-repo:prs", "fj:elsewhere.example.com/a/b", "@forge", "gh:a/b"])

    subs = as(ctx.api) |> get("/api/forge/subscriptions") |> json_response(200) |> Map.fetch!("subscriptions")
    by = Map.new(subs, &{&1["title"], &1})
    assert Map.keys(by) == ["@forge", "fj:elsewhere.example.com/a/b", "fj:forge.example.com/example-org/example-repo:prs"]

    assert %{"seats" => ["seat-a"], "host" => "forge.example.com", "repo" => "example-org/example-repo", "base_url" => "https://forge.example.com",
             "token" => %{"id" => ^id, "label" => "personal"}, "last_read_at" => nil} = by["fj:forge.example.com/example-org/example-repo:prs"]
    assert %{"token" => nil, "base_url" => "https://elsewhere.example.com"} = by["fj:elsewhere.example.com/a/b"]
    assert %{"repo" => nil} = by["@forge"]

    assert as(ctx.api) |> delete("/api/forge/tokens/#{id}") |> json_response(403)
    assert as(ctx.app) |> delete("/api/forge/tokens/#{id}") |> response(204)
    assert as(ctx.app) |> delete("/api/forge/tokens/#{id}") |> json_response(404)
    assert as(ctx.app) |> post("/api/forge/tokens/#{id}/check") |> json_response(404)
  end
end
