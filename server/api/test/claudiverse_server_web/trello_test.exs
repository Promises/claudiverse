defmodule ClaudiverseServerWeb.TrelloTest do
  use ClaudiverseServerWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Ecto.Query, only: [from: 2]
  import ClaudiverseServer.Fixtures

  alias ClaudiverseServer.AnthropicAuths.Vault
  alias ClaudiverseServer.MockTrello
  alias ClaudiverseServer.Notifications.Router
  alias ClaudiverseServer.{Accounts, Repo, Trello}

  @key "0123456789abcdef0123456789abcdef"
  @read "ATTAREADexample0123456789abcdefSecretValue0123456789abcdef0123456789abcdef"
  @write "ATTAWRITEexample0123456789abcdefSecretValue0123456789abcdef0123456789abcde"
  @revoked "ATTAREVOKEDexample0123456789abcdefSecretValue0123456789abcdef0123456789ab"
  @doing "5f00000000000000000001a2"

  setup do
    MockTrello.serve("Tue, 10 Nov 2026 10:00:00 GMT")
    on_exit(MockTrello.start())
    {user, api} = user_with_token()
    %{user: user, api: api, app: Accounts.create_user_api_token(user, "app")}
  end

  defp as(token), do: build_conn() |> put_req_header("authorization", "Bearer " <> token)
  defp add(ctx, label, secret, key \\ @key), do: as(ctx.app) |> post("/api/trello/tokens", %{label: label, key: key, token: secret})

  # Neither secret, nor any part of one long enough to mean anything, in a response.
  defp refute_secrets(body) do
    encoded = Jason.encode!(body)
    refute encoded =~ "SecretValue"
    refute encoded =~ @key
  end

  defp watch!(user, title, watch) do
    s = session_fixture(user, %{title: title, status: :running})
    {:ok, _} = Router.subscribe(title, s.id, watch)
    s
  end

  test "a read-only credential: checked, both halves stored encrypted, shown by what Trello said, never itself", ctx do
    body = add(ctx, "personal", @read) |> json_response(201)

    assert %{"token" => %{"label" => "personal", "username" => "example_user", "full_name" => "Example User",
                          "member_id" => "60000000000000000000e000", "can_write" => false, "permissions" => "read",
                          "expires_at" => nil, "boards_count" => 2, "status" => "ok"}} = body
    listed = as(ctx.app) |> get("/api/trello/tokens") |> json_response(200)
    checked = as(ctx.app) |> post("/api/trello/tokens/#{body["token"]["id"]}/check") |> json_response(200)
    refute_secrets([body, listed, checked])

    [row] = Repo.all(Trello.Token)
    refute row.token =~ "SecretValue"
    refute row.key =~ @key
    assert Trello.secret(row) == {@key, @read}
    assert Vault.decrypt(row.token) == nil, "the pool's label must not open it"
    assert Vault.decrypt(row.token, "github_tokens.v1") == nil, "nor GitHub's"

    # Each board it reaches, with its workspace's name where the member is in it.
    assert [%{"short_link" => "AbCd1234", "workspace" => "Example Workspace", "url" => "https://trello.com/b/AbCd1234"},
            %{"short_link" => "XyZw9876", "workspace" => nil}] = row.boards
  end

  test "a credential that can write says so; it is accepted (Trello.Writes needs one)", ctx do
    assert %{"token" => %{"can_write" => true, "permissions" => "read, write"}} = add(ctx, "writer", @write) |> json_response(201)
  end

  test "a credential Trello refuses is not stored; a stored one revoked later says so when checked", ctx do
    assert %{"error" => "Trello refused the key and token (401)" <> _} = add(ctx, "bad", @revoked) |> json_response(422)
    assert Repo.all(Trello.Token) == []

    %{"token" => %{"id" => id}} = add(ctx, "personal", @read) |> json_response(201)
    Repo.update_all(Trello.Token, set: [token: Vault.encrypt(@revoked, "trello_tokens.v1")])
    assert %{"token" => %{"status" => "unauthorized", "last_error" => "Trello refused" <> _}} =
             as(ctx.app) |> post("/api/trello/tokens/#{id}/check") |> json_response(200)
  end

  test "the key and token never reach the log, even at debug level with every request's parameters", ctx do
    prev = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: prev) end)

    log =
      capture_log([level: :debug], fn ->
        %{"token" => %{"id" => id}} = add(ctx, "personal", @read) |> json_response(201)
        as(ctx.app) |> post("/api/trello/tokens/#{id}/check") |> json_response(200)
      end)

    assert log =~ "/api/trello/tokens", "the requests were logged"
    refute log =~ "SecretValue"
    refute log =~ @key
  end

  test "app or super only; a malformed key, token or label is refused before Trello is asked", ctx do
    assert %{"error" => "Trello tokens and assignments are app-only"} = as(ctx.api) |> get("/api/trello/tokens") |> json_response(403)
    assert as(ctx.api) |> post("/api/trello/tokens", %{label: "x", key: @key, token: @read}) |> json_response(403)
    assert as(ctx.api) |> delete("/api/trello/tokens/1") |> json_response(403)
    assert %{"error" => "that is not a Trello API key" <> _} = add(ctx, "x", @read, "not-a-key") |> json_response(400)
    assert %{"error" => "that is not a Trello token" <> _} = add(ctx, "x", "short") |> json_response(400)
    assert %{"error" => "label must be" <> _} = add(ctx, "", @read) |> json_response(400)
    refute_received {:trello_saw, _, _, _, _, _}
    add(ctx, "personal", @read) |> json_response(201)
    assert add(ctx, "personal", @write) |> json_response(409)
  end

  test "the boards: any token reads them; each with the token that reads it, preferring one that cannot write", ctx do
    %{"token" => %{"id" => rid}} = add(ctx, "read", @read) |> json_response(201)
    %{"token" => %{"id" => wid}} = add(ctx, "write", @write) |> json_response(201)
    Repo.update_all(from(t in Trello.Token, where: t.id == ^rid), set: [boards: [%{"short_link" => "AbCd1234", "name" => "Example Board"}]])

    body = as(ctx.api) |> get("/api/trello/boards") |> json_response(200)
    refute_secrets(body)

    assert [%{"short_link" => "XyZw9876", "name" => "Another Board", "token" => %{"id" => ^wid, "can_write" => true}, "writable" => true},
            %{"short_link" => "AbCd1234", "token" => %{"id" => ^rid, "label" => "read", "can_write" => false}, "writable" => true}] =
             Enum.sort_by(body["boards"], & &1["name"])

    assert %{"lists" => [%{"id" => "5f00000000000000000001a1", "name" => "📂 Backlog"} | _]} =
             as(ctx.api) |> get("/api/trello/boards/AbCd1234/lists") |> json_response(200)
    assert_received {:trello_saw, "GET", "/1/boards/AbCd1234/lists", _, @read, _}
    assert as(ctx.api) |> get("/api/trello/boards/Nope5678/lists") |> json_response(404)
    assert as(ctx.api) |> get("/api/trello/boards/https%3A%2F%2Ftrello.com%2Fb%2FAbCd1234%2Fx/lists") |> json_response(200)
  end

  test "which token reads each subscription, and which subscriptions each token serves", ctx do
    %{"token" => %{"id" => rid}} = add(ctx, "read", @read) |> json_response(201)
    watch!(ctx.user, "seat-a", ["trello:AbCd1234", "trello:AbCd1234:#{@doing}", "trello:@me", "other-seat", "gh:o/r"])
    watch!(ctx.user, "seat-b", ["trello:Nope5678", "trello:card/Card0002", "@trello"])
    {other, _} = user_with_token(%{email: "other@example.com"})
    watch!(other, "their-seat", ["trello:Secr3t00"])

    subs = as(ctx.api) |> get("/api/trello/subscriptions") |> json_response(200) |> Map.fetch!("subscriptions")
    by = Map.new(subs, &{&1["title"], &1})

    assert Map.keys(by) == ["@trello", "trello:@me", "trello:AbCd1234", "trello:AbCd1234:#{@doing}", "trello:Nope5678", "trello:card/Card0002"]
    assert %{"seats" => ["seat-a"], "board" => "AbCd1234", "board_name" => "Example Board", "token" => %{"label" => "read"}, "reached" => true, "unreached" => nil} = by["trello:AbCd1234:#{@doing}"]
    assert %{"token" => nil, "reached" => false, "unreached" => "no_token"} = by["trello:Nope5678"]
    assert %{"board" => nil, "reached" => false, "unreached" => "card_not_resolved"} = by["trello:card/Card0002"]
    assert %{"board" => nil, "reached" => true} = by["trello:@me"]

    # Once the poller has looked the card up, it is its board's.
    ClaudiverseServer.Trello.Cursor.put(ctx.user.id, "card:Card0002", %{"board" => "AbCd1234"})
    subs = as(ctx.api) |> get("/api/trello/subscriptions") |> json_response(200) |> Map.fetch!("subscriptions")
    assert %{"board" => "AbCd1234", "reached" => true} = Enum.find(subs, &(&1["title"] == "trello:card/Card0002"))

    tokens = as(ctx.app) |> get("/api/trello/tokens") |> json_response(200) |> Map.fetch!("tokens")
    assert [%{"id" => ^rid, "serving" => ["AbCd1234"]}] = tokens
  end

  test "the operator gives a seat a board: app-only, Trello's titles only, the seat's other titles untouched", ctx do
    watch!(ctx.user, "seat-a", ["other-seat", "gh:o/r", "@pool"])
    titles = ["trello:AbCd1234", "trello:card/Card0002"]

    assert %{"error" => "Trello tokens and assignments are app-only"} =
             as(ctx.api) |> post("/api/trello/assign", %{seat: "seat-a", titles: titles}) |> json_response(403)
    assert Enum.sort(Router.watching("seat-a")) == ["@pool", "gh:o/r", "other-seat"]

    assert %{"seat" => "seat-a", "watch" => watch, "previous" => previous} =
             as(ctx.app) |> post("/api/trello/assign", %{seat: "seat-a", titles: titles}) |> json_response(200)
    assert Enum.sort(previous) == ["@pool", "gh:o/r", "other-seat"]
    assert Enum.sort(watch) == ["@pool", "gh:o/r", "other-seat", "trello:AbCd1234", "trello:card/Card0002"]
    assert Enum.sort(Router.watching("seat-a")) == Enum.sort(watch)

    # Anything not a well-formed Trello title is refused, and nothing changes.
    for bad <- [["other-seat"], ["gh:o/r"], ["@pool"], ["trello:AbCd1234", "seat-b"], ["trello:AbCd1234:Doing"], [], "trello:AbCd1234"] do
      assert %{"bad_titles" => _} = as(ctx.app) |> post("/api/trello/unassign", %{seat: "seat-a", titles: bad}) |> json_response(400), inspect(bad)
    end

    assert Enum.sort(Router.watching("seat-a")) == Enum.sort(watch)

    assert %{"watch" => after_unassign} =
             as(ctx.app) |> post("/api/trello/unassign", %{seat: "seat-a", titles: ["trello:AbCd1234"]}) |> json_response(200)
    assert Enum.sort(after_unassign) == ["@pool", "gh:o/r", "other-seat", "trello:card/Card0002"]

    assert as(ctx.app) |> post("/api/trello/assign", %{seat: "no-such-seat", titles: titles}) |> json_response(404)
  end

  test "a seat with no listener yet gets one, bound to its session, so the poller reads its board", ctx do
    s = session_fixture(ctx.user, %{title: "fresh-seat", status: :running})
    as(ctx.app) |> post("/api/trello/assign", %{seat: "fresh-seat", titles: ["trello:AbCd1234"]}) |> json_response(200)
    assert "trello:AbCd1234" in Router.watched(ctx.user.id)
    assert [{"fresh-seat", ["trello:AbCd1234"]}] = Router.watchers(ctx.user.id)
    assert s.id
  end
end
