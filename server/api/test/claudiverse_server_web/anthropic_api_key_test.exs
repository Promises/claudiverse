defmodule ClaudiverseServerWeb.AnthropicApiKeyTest.Models do
  @moduledoc false
  # api.anthropic.com's GET /v1/models: 200 for KEY-OK, 401 for anything else.
  import Plug.Conn
  def init(o), do: o

  def call(conn, _) do
    case {conn.request_path, get_req_header(conn, "x-api-key")} do
      {"/v1/models", ["KEY-OK"]} -> send_resp(conn, 200, ~s({"data":[]}))
      _ -> send_resp(conn, 401, ~s({"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}))
    end
  end
end

defmodule ClaudiverseServerWeb.AnthropicApiKeyTest do
  @moduledoc """
  A pay-per-token API key in the Anthropic pool (kind "api_key", 2026-11-27):
  added app-only through POST /api/anthropic_auths/api_key, checked with
  Anthropic first, and never handed to a seat. The proxy side is in
  ProxyPlugTest.
  """
  # Not async: SQLite has one writer.
  use ClaudiverseServerWeb.ConnCase, async: false

  import ClaudiverseServer.Fixtures

  alias ClaudiverseServer.{Accounts, AnthropicAuths, Repo}
  alias ClaudiverseServer.AnthropicAuths.{AnthropicAuth, Vault}

  setup do
    {:ok, up} = Bandit.start_link(plug: __MODULE__.Models, port: 0, ip: :loopback, startup_log: false)
    {:ok, {_, port}} = ThousandIsland.listener_info(up)
    prev = Application.get_env(:claudiverse_server, :proxy_upstream)
    Application.put_env(:claudiverse_server, :proxy_upstream, "http://127.0.0.1:#{port}")

    on_exit(fn ->
      if prev, do: Application.put_env(:claudiverse_server, :proxy_upstream, prev),
               else: Application.delete_env(:claudiverse_server, :proxy_upstream)
    end)

    if poller = Process.whereis(ClaudiverseServer.AnthropicAuths.UsagePoller) do
      Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), poller)
      on_exit(fn -> :sys.get_state(poller) end)
    end

    ClaudiverseServer.Proxy.Credentials.reset()
    {user, api} = user_with_token()
    %{api: api, app: Accounts.create_user_api_token(user, "app")}
  end

  defp as(token), do: build_conn() |> put_req_header("authorization", "Bearer " <> token)

  test "an app token adds a checked key: stored encrypted, never echoed", ctx do
    resp = as(ctx.app) |> post("/api/anthropic_auths/api_key", %{label: "Paid", key: " KEY-OK\n"})
    body = json_response(resp, 200)
    assert %{"label" => "Paid", "kind" => "api_key", "status" => "available", "priority" => 1000} = body
    refute resp.resp_body =~ "KEY-OK"

    row = Repo.get_by!(AnthropicAuth, label: "Paid")
    refute row.access_token == "KEY-OK"
    assert AnthropicAuth.decrypt_access_token(row) == "KEY-OK"
  end

  test "a key Anthropic refuses is not stored; a seat token may not add one", ctx do
    assert %{"detail" => "Anthropic answered 401 to the key"} =
             as(ctx.app) |> post("/api/anthropic_auths/api_key", %{label: "Paid", key: "KEY-BAD"}) |> json_response(400)

    assert as(ctx.api) |> post("/api/anthropic_auths/api_key", %{label: "Paid", key: "KEY-OK"}) |> json_response(403)
    assert Repo.get_by(AnthropicAuth, label: "Paid") == nil

    # Control: the same request with the app token and a good key stores it.
    as(ctx.app) |> post("/api/anthropic_auths/api_key", %{label: "Paid", key: "KEY-OK"}) |> json_response(200)
    assert Repo.get_by(AnthropicAuth, label: "Paid")
  end

  test "re-adding the label clears a spend cooldown; a subscription's label is refused", ctx do
    {:ok, key} = AnthropicAuths.add_api_key("Paid", "KEY-OK")
    until = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second)
    key |> Ecto.Changeset.change(status: "cooling_down", cooldown_until: until, cooldown_reason: "spend") |> Repo.update!()

    as(ctx.app) |> post("/api/anthropic_auths/api_key", %{label: "Paid", key: "KEY-OK"}) |> json_response(200)
    key = Repo.get!(AnthropicAuth, key.id)
    assert {key.status, key.cooldown_until} == {"available", nil}

    Repo.insert!(%AnthropicAuth{label: "Personal", priority: 10, status: "available"})
    assert %{"detail" => "Personal is a subscription account" <> _} =
             as(ctx.app) |> post("/api/anthropic_auths/api_key", %{label: "Personal", key: "KEY-OK"}) |> json_response(400)

    assert Repo.get_by!(AnthropicAuth, label: "Personal").kind == "oauth"
  end

  test "ahead_until leases a key by its priority among the subscriptions until then, and set over HTTP", ctx do
    top = Repo.insert!(%AnthropicAuth{label: "temporary", priority: 10, status: "available"})
    sub = Repo.insert!(%AnthropicAuth{label: "personal", priority: 20, status: "available"})
    until = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second)

    body =
      as(ctx.app)
      |> post("/api/anthropic_auths/api_key", %{label: "Personal API", key: "KEY-OK", priority: 11, ahead_until: DateTime.to_iso8601(until)})
      |> json_response(200)

    assert {body["priority"], body["ahead_until"]} == {11, DateTime.to_iso8601(until)}
    key = Repo.get_by!(AnthropicAuth, label: "Personal API")

    assert AnthropicAuths.pick().id == top.id, "a better-priority subscription still comes first"
    assert AnthropicAuths.pick([top.id]).id == key.id, "ahead of a worse-priority subscription"

    # After ahead_until it is behind every subscription again, priority or not.
    key |> Ecto.Changeset.change(ahead_until: DateTime.add(DateTime.utc_now(), -1) |> DateTime.truncate(:second)) |> Repo.update!()
    assert AnthropicAuths.pick([top.id]).id == sub.id
    assert AnthropicAuths.pick([top.id, sub.id]).id == key.id

    # A malformed time is refused, and nothing changes.
    assert %{"detail" => "ahead_until must be" <> _} =
             as(ctx.app) |> post("/api/anthropic_auths/api_key", %{label: "Personal API", key: "KEY-OK", ahead_until: "Dec 1"}) |> json_response(400)

    assert Repo.get!(AnthropicAuth, key.id).priority == 11
  end

  test "billing: a free key competes by priority among the subscriptions, a credit key comes after them all", ctx do
    top = Repo.insert!(%AnthropicAuth{label: "temporary", priority: 10, status: "available"})
    work = Repo.insert!(%AnthropicAuth{label: "work", priority: 50, status: "available"})

    free = as(ctx.app) |> post("/api/anthropic_auths/api_key", %{label: "Personal API", key: "KEY-OK", priority: 11, billing: "free"}) |> json_response(200)
    assert free["billing"] == "free"
    credit = as(ctx.app) |> post("/api/anthropic_auths/api_key", %{label: "Credit API", key: "KEY-OK", priority: 5}) |> json_response(200)
    assert credit["billing"] == "credit", "credit is the default: real money is never spent ahead of a subscription by accident"

    assert AnthropicAuths.pick().id == top.id
    assert AnthropicAuths.pick([top.id]).id == free["id"], "the free key comes before work"
    assert AnthropicAuths.pick([top.id, free["id"]]).id == work.id, "the credit key waits behind work despite priority 5"
    assert AnthropicAuths.pick([top.id, free["id"], work.id]).id == credit["id"]
  end

  test "without a key, only an existing API key's settings change; its key and cooldown stay", ctx do
    {:ok, key} = AnthropicAuths.add_api_key("Paid", "KEY-OK")
    until = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second)
    key |> Ecto.Changeset.change(status: "cooling_down", cooldown_until: until, cooldown_reason: "spend") |> Repo.update!()

    body = as(ctx.app) |> post("/api/anthropic_auths/api_key", %{label: "Paid", billing: "free", priority: 12}) |> json_response(200)
    assert {body["billing"], body["priority"], body["status"]} == {"free", 12, "cooling_down"}
    assert AnthropicAuth.decrypt_access_token(Repo.get!(AnthropicAuth, key.id)) == "KEY-OK"

    assert %{"detail" => "no API key is labelled Nope" <> _} =
             as(ctx.app) |> post("/api/anthropic_auths/api_key", %{label: "Nope", billing: "free"}) |> json_response(400)

    assert %{"error" => "invalid"} =
             as(ctx.app) |> post("/api/anthropic_auths/api_key", %{label: "Paid", billing: "gratis"}) |> json_response(400)

    assert Repo.get!(AnthropicAuth, key.id).billing == "free"
  end

  test "a seat leasing directly never gets the key: with only the key left the pool is empty to it", ctx do
    {:ok, _} = AnthropicAuths.add_api_key("Paid", "KEY-OK")

    resp = as(ctx.api) |> post("/api/anthropic_auths/lease", %{})
    assert %{"error" => "no_available_auth"} = json_response(resp, 503)
    refute resp.resp_body =~ "KEY-OK"

    # Control: a subscription account is leased to the seat as before.
    Repo.insert!(%AnthropicAuth{label: "Personal", priority: 10, status: "available", scopes: "user:inference",
      access_token: Vault.encrypt("TOKEN-SUB"),
      expires_at: DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)})

    assert %{"label" => "Personal", "access_token" => "TOKEN-SUB"} =
             as(ctx.api) |> post("/api/anthropic_auths/lease", %{}) |> json_response(200)
  end

  test "an API key cannot be made preferred, and making another preferred leaves it last", ctx do
    {:ok, key} = AnthropicAuths.add_api_key("Paid", "KEY-OK")
    sub = Repo.insert!(%AnthropicAuth{label: "Personal", priority: 10, status: "available"})

    assert as(ctx.app) |> post("/api/anthropic_auths/#{key.id}/preferred") |> json_response(400)
    as(ctx.app) |> post("/api/anthropic_auths/#{sub.id}/preferred") |> json_response(200)
    assert Repo.get!(AnthropicAuth, key.id).priority == 1000
  end
end
