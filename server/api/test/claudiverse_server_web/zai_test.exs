defmodule ClaudiverseServerWeb.ZaiTest.MockZai do
  @moduledoc "Stands in for Z.ai's quota endpoint, answering as Z.ai did on 2026-10-27."
  use Plug.Router
  plug :match
  plug :dispatch

  @answer ~s({"code":200,"msg":"Operation successful","data":{"limits":[
    {"type":"CREDIT_LIMIT","unit":3,"number":5,"usage":12000,"currentValue":840,"remaining":11159,"percentage":7,"nextResetTime":1793150315342},
    {"type":"CREDIT_LIMIT","unit":6,"number":1,"usage":60000,"currentValue":52509,"remaining":7490,"percentage":87,"nextResetTime":1793606917946}],
    "level":"pro"},"success":true})

  # OpenCode Go's usage, as it answered the console OAuth token on 2026-11-18.
  get "/zen/go/v1/usage" do
    case get_req_header(conn, "authorization") do
      ["Bearer st_SECRETACCESS0123456789"] ->
        send_resp(conn, 200, ~s({"usage":{"rolling":{"status":"ok","percent":73,"resetsAt":"2026-11-19T00:22:53.000Z"},
          "weekly":{"status":"ok","percent":65,"resetsAt":"2026-11-23T00:00:00.000Z"},
          "monthly":{"status":"ok","percent":32.4,"resetsAt":"2026-12-18T09:06:17.000Z"}}}))

      _ ->
        send_resp(conn, 401, ~s({"error":"unauthorized"}))
    end
  end

  # Mistral's billing budget, as it answered the Vibe key on 2026-11-23.
  get "/v1/billing/budget" do
    case get_req_header(conn, "authorization") do
      ["Bearer mistral-TESTKEY"] ->
        send_resp(conn, 200, ~s({"vibe_budget":{"usage_percentage":42.7,"initial_budget":300.0,"currency":"USD","reset_at":"2026-12-01T00:00:00Z","payg_enabled":false},"api_budget":{"usage_percentage":0.0004,"initial_budget":30.0,"currency":"USD","reset_at":"2026-12-01T00:00:00Z","payg_enabled":false}}))

      _ ->
        send_resp(conn, 401, ~s({"detail":"Unauthorized"}))
    end
  end

  # Numes's model list (OpenRouter-style), as it answered on 2026-12-07.
  get "/numes/models" do
    case get_req_header(conn, "authorization") do
      ["Bearer nm-NUMESKEY-0123456789"] ->
        send_resp(conn, 200, ~s({"data":[{"id":"deepseek/deepseek-v4.1-flash:free","context_length":1048576,"pricing":{"prompt":"0","completion":"0"}}]}))

      _ ->
        send_resp(conn, 401, ~s({"error":{"code":401,"message":"No auth credentials found"}}))
    end
  end

  # omniroute-free's model list (Proxy.Omniroute): our names, an availability flag.
  get "/omni/v1/models" do
    case get_req_header(conn, "authorization") do
      ["Bearer om-OMNIKEY-0123456789"] ->
        send_resp(conn, 200, ~s({"object":"list","data":[{"id":"deepseek-v4.1-flash","object":"model","available":true}]}))

      _ ->
        send_resp(conn, 401, ~s({"error":{"type":"authentication_error","message":"bad key"}}))
    end
  end

  get "/api/monitor/usage/quota/limit" do
    case get_req_header(conn, "authorization") do
      ["Bearer 0123456789abcdef0123456789abcdef.SecretValue12345"] -> send_resp(conn, 200, @answer)
      _ -> send_resp(conn, 401, ~s({"code":401,"msg":"Authorization failed"}))
    end
  end
end

defmodule ClaudiverseServerWeb.ZaiTest do
  @moduledoc """
  Z.ai Coding Plan keys (ClaudiverseServer.Zai): added only from the apps,
  checked against Z.ai's quota endpoint first, stored encrypted, shown as
  each window's used / limit / percent / reset, never the key. A local plug
  stands in for Z.ai, answering as Z.ai did on 2026-10-27.
  """
  use ClaudiverseServerWeb.ConnCase, async: false

  import ClaudiverseServer.Fixtures

  alias ClaudiverseServer.{Accounts, OpencodeGo, Repo, Zai}

  @key "0123456789abcdef0123456789abcdef.SecretValue12345"
  # credential.json as `npx @opencode/console login` writes it.
  @credential %{"type" => "oauth", "server" => "https://opencode.ai/console", "access" => "st_SECRETACCESS0123456789",
                "refresh" => "rt_SECRETREFRESH0123456789", "expires" => 1_797_589_489_000, "accountID" => "acc_1",
                "email" => "someone@example.com", "orgID" => "org_1", "orgName" => "Org"}

  setup do
    {:ok, srv} = Bandit.start_link(plug: __MODULE__.MockZai, port: 0, ip: :loopback, startup_log: false)
    {:ok, {_, port}} = ThousandIsland.listener_info(srv)
    Application.put_env(:claudiverse_server, :zai_api_url, "http://127.0.0.1:#{port}")
    Application.put_env(:claudiverse_server, :opencode_go_url, "http://127.0.0.1:#{port}")

    on_exit(fn ->
      Application.delete_env(:claudiverse_server, :zai_api_url)
      Application.delete_env(:claudiverse_server, :opencode_go_url)
    end)
    {user, api} = user_with_token()
    %{user: user, api: api, app: Accounts.create_user_api_token(user, "app")}
  end

  defp as(token), do: build_conn() |> put_req_header("authorization", "Bearer " <> token)

  test "an app adds a key: checked against Z.ai, stored encrypted, shown as its windows, never itself", ctx do
    body = as(ctx.app) |> post("/api/zai/keys", %{label: "coding plan", key: @key}) |> json_response(201)

    assert %{"key" => %{"label" => "coding plan", "level" => "pro", "status" => "ok",
                        "windows" => [%{"window" => "5h", "used" => 840, "limit" => 12000, "percent" => 7, "resets_at" => "2026-10-28T01:18:35Z"},
                                      %{"window" => "week", "used" => 52509, "limit" => 60000, "remaining" => 7490, "percent" => 87}]}} = body

    listed = as(ctx.api) |> get("/api/zai/keys") |> json_response(200)
    assert [%{"label" => "coding plan", "level" => "pro"}] = listed["keys"]
    refute Jason.encode!([body, listed]) =~ "SecretValue"

    [row] = Repo.all(Zai.Key)
    refute row.key =~ "SecretValue"
    assert Zai.secret(row) == @key
  end

  test "a key Z.ai refuses is not stored; a malformed one is not even sent", ctx do
    assert %{"error" => "Z.ai refused the key (401)"} =
             as(ctx.app) |> post("/api/zai/keys", %{label: "bad", key: "ffffffffffffffffffffffffffffffff.Nope12345"}) |> json_response(422)

    assert as(ctx.app) |> post("/api/zai/keys", %{label: "bad", key: "not a key"}) |> json_response(400)
    assert Repo.all(Zai.Key) == []
  end

  test "adding, checking and removing are app-only; reading is any sign-in", ctx do
    assert as(ctx.api) |> post("/api/zai/keys", %{label: "x", key: @key}) |> json_response(403)
    %{"key" => %{"id" => id}} = as(ctx.app) |> post("/api/zai/keys", %{label: "x", key: @key}) |> json_response(201)
    assert as(ctx.api) |> post("/api/zai/keys/#{id}/check") |> json_response(403)
    assert as(ctx.api) |> delete("/api/zai/keys/#{id}") |> json_response(403)
    assert %{"key" => %{"status" => "ok"}} = as(ctx.app) |> post("/api/zai/keys/#{id}/check") |> json_response(200)
    assert as(ctx.app) |> delete("/api/zai/keys/999999") |> json_response(404)
    assert %{"deleted" => ^id} = as(ctx.app) |> delete("/api/zai/keys/#{id}") |> json_response(200)
    assert %{"keys" => []} = as(ctx.api) |> get("/api/zai/keys") |> json_response(200)
  end

  test "a check that fails keeps the last numbers and says why" , ctx do
    %{"key" => %{"id" => id}} = as(ctx.app) |> post("/api/zai/keys", %{label: "y", key: @key}) |> json_response(201)
    Application.put_env(:claudiverse_server, :zai_api_url, "http://127.0.0.1:1")
    assert %{"key" => %{"status" => "error", "last_error" => "Z.ai could not be reached" <> _, "windows" => [_, _]}} =
             as(ctx.app) |> post("/api/zai/keys/#{id}/check") |> json_response(200)
  end

  test "an older answer's TOKENS_LIMIT is read too; an unknown window is named by its unit" do
    body = ~s({"data":{"level":"lite","limits":[{"type":"TOKENS_LIMIT","unit":3,"number":5,"usage":10,"currentValue":5,"percentage":50},
               {"type":"CREDIT_LIMIT","unit":5,"number":1,"usage":1,"currentValue":0,"percentage":0},{"type":"OTHER"}]}})
    assert {:ok, %{level: "lite", windows: [%{"window" => "5h", "percent" => 50}, %{"window" => "1x5"}]}} = Zai.Client.parse(body)
    assert {:error, _} = Zai.Client.parse(~s({"code":500,"msg":"busy"}))
  end
  test "an app adds an OpenCode Go credential: stored encrypted, listed with its provider and expiry, never a token", ctx do
    body = as(ctx.app) |> post("/api/zai/keys/opencode-go", %{label: "go", credential: @credential}) |> json_response(201)
    assert %{"key" => %{"label" => "go", "provider" => "opencode-go", "status" => "ok", "billing" => nil, "priority" => 20,
                        "priority_set" => nil, "models" => [], "expires_at" => "2026-12-18T10:24:49Z", "windows" => []}} = body

    listed = as(ctx.api) |> get("/api/zai/keys") |> json_response(200)
    assert [%{"provider" => "opencode-go"}] = listed["keys"]
    refute Jason.encode!([body, listed]) =~ "SECRET"

    [row] = Repo.all(Zai.Key)
    refute row.key =~ "SECRET"
    assert Zai.secret(row) == "st_SECRETACCESS0123456789"
    assert OpencodeGo.credential(row) == %{"access" => "st_SECRETACCESS0123456789", "refresh" => "rt_SECRETREFRESH0123456789",
                                           "expires" => 1_797_589_489_000, "server" => "https://opencode.ai/console",
                                           "client_id" => "opencode-console-cli", "org_id" => "org_1"}

    # Its ciphertext is not a Z.ai key's: read as one, it does not decrypt.
    assert ClaudiverseServer.AnthropicAuths.Vault.decrypt(row.key, "zai_keys.v1") == nil
    assert as(ctx.app) |> post("/api/zai/keys/opencode-go", %{label: "go", credential: @credential}) |> json_response(409)
  end

  test "checking an OpenCode Go credential reads its usage windows for the apps; a refused read keeps the last", ctx do
    %{"key" => %{"id" => id}} = as(ctx.app) |> post("/api/zai/keys/opencode-go", %{label: "go", credential: @credential}) |> json_response(201)
    old = ~U[2026-11-18 10:00:00Z]
    Repo.get!(Zai.Key, id) |> Ecto.Changeset.change(checked_at: old) |> Repo.update!()
    %{"key" => key} = as(ctx.app) |> post("/api/zai/keys/#{id}/check") |> json_response(200)
    assert DateTime.after?(Repo.get!(Zai.Key, id).checked_at, old), "the card says when the usage was read"

    assert key["windows"] == [
             %{"window" => "5h", "percent" => 73, "resets_at" => "2026-11-19T00:22:53Z", "status" => "ok", "used" => nil, "limit" => nil, "remaining" => nil},
             %{"window" => "week", "percent" => 65, "resets_at" => "2026-11-23T00:00:00Z", "status" => "ok", "used" => nil, "limit" => nil, "remaining" => nil},
             %{"window" => "month", "percent" => 32, "resets_at" => "2026-12-18T09:06:17Z", "status" => "ok", "used" => nil, "limit" => nil, "remaining" => nil}
           ]
    assert key["status"] == "ok"
    refute Jason.encode!(key) =~ "SECRET"

    # OpenCode refusing the read says nothing of the credential: the last windows stay.
    row = Repo.get!(Zai.Key, id)
    row |> Ecto.Changeset.change(key: ClaudiverseServer.AnthropicAuths.Vault.encrypt(Jason.encode!(Map.put(OpencodeGo.credential(row), "access", "st_OTHERACCESS0123456789")), "zai_keys.opencode-go.v1")) |> Repo.update!()
    %{"key" => again} = as(ctx.app) |> post("/api/zai/keys/#{id}/check") |> json_response(200)
    assert again["windows"] == key["windows"]
    assert again["status"] == "ok"
  end

  test "a Mistral credential's check reads the API allowance it spends, and the Vibe one beside it; a failed read keeps them and says why", ctx do
    Application.put_env(:claudiverse_server, :mistral_api_url, Application.get_env(:claudiverse_server, :zai_api_url))
    Application.put_env(:claudiverse_server, :mistral_api_key, "mistral-TESTKEY")

    on_exit(fn ->
      Application.delete_env(:claudiverse_server, :mistral_api_url)
      Application.delete_env(:claudiverse_server, :mistral_api_key)
    end)

    %{"key" => %{"id" => id, "provider" => "mistral"}} = as(ctx.app) |> post("/api/zai/keys/mistral", %{label: "mistral"}) |> json_response(201)
    %{"key" => key} = as(ctx.app) |> post("/api/zai/keys/#{id}/check") |> json_response(200)

    assert key["windows"] == [
             %{"window" => "month", "percent" => 1, "resets_at" => "2026-12-01T00:00:00Z", "status" => "ok", "used" => nil, "limit" => nil, "remaining" => nil},
             %{"window" => "vibe", "percent" => 42, "resets_at" => "2026-12-01T00:00:00Z", "status" => "ok", "used" => nil, "limit" => nil, "remaining" => nil}
           ]
    assert key["status"] == "ok"
    refute Jason.encode!(key) =~ "TESTKEY"

    Application.put_env(:claudiverse_server, :mistral_api_key, "mistral-WRONG")
    %{"key" => again} = as(ctx.app) |> post("/api/zai/keys/#{id}/check") |> json_response(200)
    assert again["windows"] == key["windows"]
    assert again["status"] == "error" and again["last_error"] =~ "401"
  end

  test "a malformed OpenCode Go credential is refused, naming the field and never its value", ctx do
    for {bad, field} <- [{Map.delete(@credential, "refresh"), "refresh"}, {Map.put(@credential, "access", "short"), "access"},
                         {Map.put(@credential, "expires", "soon"), "expires"}, {Map.put(@credential, "type", "api"), "type"},
                         {Map.put(@credential, "server", "http://opencode.ai/console"), "server"}] do
      %{"error" => error} = as(ctx.app) |> post("/api/zai/keys/opencode-go", %{label: "go", credential: bad}) |> json_response(400)
      assert error =~ field
      refute error =~ "SECRET"
    end

    assert as(ctx.app) |> post("/api/zai/keys/opencode-go", %{label: "go"}) |> json_response(400)
    assert as(ctx.api) |> post("/api/zai/keys/opencode-go", %{label: "go", credential: @credential}) |> json_response(403)
    assert Repo.all(Zai.Key) == []
  end

  test "PATCH sets a credential's account (an email is fine); the apps group by it; null clears it", ctx do
    gid = as(ctx.app) |> post("/api/zai/keys/mistral", %{label: "mistral-a"}) |> json_response(201) |> get_in(["key", "id"])

    assert %{"key" => %{"account" => "operator@example.com"}} =
             as(ctx.app) |> patch("/api/zai/keys/#{gid}", %{account: " operator@example.com "}) |> json_response(200)

    assert [%{"account" => "operator@example.com"}] = as(ctx.api) |> get("/api/zai/keys") |> json_response(200) |> Map.fetch!("keys")
    assert as(ctx.app) |> patch("/api/zai/keys/#{gid}", %{account: "two\nlines"}) |> json_response(400)
    assert as(ctx.app) |> patch("/api/zai/keys/#{gid}", %{account: String.duplicate("a", 129)}) |> json_response(400)
    assert %{"key" => %{"account" => nil}} = as(ctx.app) |> patch("/api/zai/keys/#{gid}", %{account: nil}) |> json_response(200)
    assert as(ctx.api) |> patch("/api/zai/keys/#{gid}", %{account: "x"}) |> json_response(403), "app-only"
  end

  test "PATCH sets priority, priority_until and models; billing is Z.ai's only; app-only", ctx do
    %{"key" => %{"id" => zid, "priority" => 10}} = as(ctx.app) |> post("/api/zai/keys", %{label: "z", key: @key}) |> json_response(201)
    %{"key" => %{"id" => gid}} = as(ctx.app) |> post("/api/zai/keys/opencode-go", %{label: "go", credential: @credential}) |> json_response(201)

    assert as(ctx.api) |> patch("/api/zai/keys/#{gid}", %{priority: 5}) |> json_response(403)

    assert %{"key" => %{"priority" => 5, "priority_set" => 5, "priority_until" => "2099-11-22T00:00:00Z", "models" => ["glm-5.3"]}} =
             as(ctx.app) |> patch("/api/zai/keys/#{gid}", %{priority: 5, priority_until: "2099-11-22T01:00:00+01:00", models: ["glm-5.3[1m]"]}) |> json_response(200)

    # Past its priority_until, the default is in force; the stored one stays visible.
    assert %{"key" => %{"priority" => 20, "priority_set" => 5}} =
             as(ctx.app) |> patch("/api/zai/keys/#{gid}", %{priority_until: "2020-01-01T00:00:00Z"}) |> json_response(200)

    assert %{"key" => %{"priority" => 20, "priority_set" => nil, "models" => []}} =
             as(ctx.app) |> patch("/api/zai/keys/#{gid}", %{priority: nil, priority_until: nil, models: nil}) |> json_response(200)

    assert %{"key" => %{"billing" => "balance", "priority" => 30}} = as(ctx.app) |> patch("/api/zai/keys/#{zid}", %{billing: "balance"}) |> json_response(200)

    for {id, params} <- [{gid, %{billing: "balance"}}, {zid, %{billing: "credit"}}, {gid, %{priority: -1}}, {gid, %{priority: "5"}},
                         {gid, %{priority_until: "next friday"}}, {gid, %{models: ["claude-opus-4-6"]}}, {gid, %{models: "glm-5.3"}}, {gid, %{}}] do
      assert as(ctx.app) |> patch("/api/zai/keys/#{id}", params) |> json_response(400), inspect(params)
    end

    assert as(ctx.app) |> patch("/api/zai/keys/999999", %{priority: 1}) |> json_response(404)
    assert %{priority: nil, billing: "plan"} = Repo.get!(Zai.Key, gid)

    # Muse (Meta, on OpenCode Go): an OpenCode Go credential may list it, a Z.ai key may not.
    assert %{"key" => %{"models" => ["glm-5.3", "muse-ember-1.1-free"]}} =
             as(ctx.app) |> patch("/api/zai/keys/#{gid}", %{models: ["glm-5.3", "muse-ember-1.1-free"]}) |> json_response(200)
    assert as(ctx.app) |> patch("/api/zai/keys/#{zid}", %{models: ["muse-ember-1.1-free"]}) |> json_response(400)
  end

  test "an app adds an omniroute key: models read, [stadia-fw], priority 14, never the key; a refused key is not stored; fleets never null", ctx do
    prev = Application.get_env(:claudiverse_server, :omniroute_free_url)
    Application.put_env(:claudiverse_server, :omniroute_free_url, Application.get_env(:claudiverse_server, :zai_api_url) <> "/omni/v1")
    on_exit(fn -> Application.put_env(:claudiverse_server, :omniroute_free_url, prev) end)

    params = %{label: "omni", key: "om-OMNIKEY-0123456789"}
    assert as(ctx.api) |> post("/api/zai/keys/omniroute", params) |> json_response(403), "app-only"

    %{"key" => key} = as(ctx.app) |> post("/api/zai/keys/omniroute", params) |> json_response(201)
    assert %{"provider" => "omniroute", "fleets" => ["stadia-fw"], "priority" => 14, "models" => ["deepseek-v4.1-flash"], "windows" => [], "status" => "ok"} = key
    refute Jason.encode!(key) =~ "OMNIKEY"
    refute Jason.encode!(as(ctx.api) |> get("/api/zai/keys") |> json_response(200)) =~ "OMNIKEY"

    # Unlike Numes, a refused key is not stored: its models could not be read.
    assert %{"error" => "omniroute-free refused the key (401)"} =
             as(ctx.app) |> post("/api/zai/keys/omniroute", %{label: "omni-2", key: "om-WRONG-0123456789"}) |> json_response(400)

    refute Repo.get_by(Zai.Key, label: "omni-2")
    assert as(ctx.app) |> post("/api/zai/keys/omniroute", %{label: "omni-3", key: "short"}) |> json_response(400)
    assert as(ctx.app) |> post("/api/zai/keys/omniroute", params) |> json_response(409)

    id = key["id"]
    assert %{"key" => %{"fleets" => ["META"]}} = as(ctx.app) |> patch("/api/zai/keys/#{id}", %{fleets: ["META"]}) |> json_response(200)
    assert %{"error" => error} = as(ctx.app) |> patch("/api/zai/keys/#{id}", %{fleets: nil}) |> json_response(400)
    assert error =~ "cannot be null"
    assert Repo.get!(Zai.Key, id).fleets == ["META"]
  end

  test "an app adds a Numes key: free models, [stadia-fw], priority 15, no windows, never the key; fleets PATCHable, never null", ctx do
    prev = Application.get_env(:claudiverse_server, :numes_api_url)
    Application.put_env(:claudiverse_server, :numes_api_url, Application.get_env(:claudiverse_server, :zai_api_url) <> "/numes")
    on_exit(fn -> Application.put_env(:claudiverse_server, :numes_api_url, prev) end)

    assert as(ctx.api) |> post("/api/zai/keys/numes", %{label: "numes", key: "nm-NUMESKEY-0123456789"}) |> json_response(403), "app-only"

    %{"key" => key} = as(ctx.app) |> post("/api/zai/keys/numes", %{label: "numes", key: "nm-NUMESKEY-0123456789"}) |> json_response(201)
    assert %{"provider" => "numes", "fleets" => ["stadia-fw"], "priority" => 15, "models" => ["deepseek-v4.1-flash"], "windows" => [], "status" => "ok"} = key
    refute Jason.encode!(key) =~ "NUMESKEY"
    refute Jason.encode!(as(ctx.api) |> get("/api/zai/keys") |> json_response(200)) =~ "NUMESKEY"

    %{"key" => other} =
      as(ctx.app) |> post("/api/zai/keys/numes", %{label: "numes-2", key: "nm-NUMESKEY-0123456789", fleets: ["stadia-fw", "META"], priority: 5}) |> json_response(201)

    assert %{"fleets" => ["stadia-fw", "META"], "priority" => 5} = other

    # A refused key is stored, and says why (as the Mistral credential's check does).
    %{"key" => bad} = as(ctx.app) |> post("/api/zai/keys/numes", %{label: "numes-3", key: "nm-WRONG-0123456789"}) |> json_response(201)
    assert %{"status" => "error", "last_error" => "Numes refused the key (401)"} = bad

    for params <- [%{label: "x", key: "short"}, %{label: "x", key: "nm-NUMESKEY-0123456789", fleets: "stadia-fw"},
                   %{label: "x", key: "nm-NUMESKEY-0123456789", priority: "1"}] do
      assert as(ctx.app) |> post("/api/zai/keys/numes", params) |> json_response(400), inspect(params)
    end

    assert as(ctx.app) |> post("/api/zai/keys/numes", %{label: "numes", key: "nm-NUMESKEY-0123456789"}) |> json_response(409)

    id = key["id"]
    assert %{"key" => %{"fleets" => ["META"]}} = as(ctx.app) |> patch("/api/zai/keys/#{id}", %{fleets: ["META"]}) |> json_response(200)
    assert %{"error" => error} = as(ctx.app) |> patch("/api/zai/keys/#{id}", %{fleets: nil}) |> json_response(400)
    assert error =~ "cannot be null"
    assert as(ctx.app) |> patch("/api/zai/keys/#{id}", %{fleets: ["bad fleet"]}) |> json_response(400)
    assert as(ctx.app) |> patch("/api/zai/keys/#{id}", %{models: ["glm-5.3"]}) |> json_response(400), "no free mapping"
    assert Repo.get!(Zai.Key, id).fleets == ["META"]

    # Another provider: null is every seat, as before.
    gid = as(ctx.app) |> post("/api/zai/keys/mistral", %{label: "mistral"}) |> json_response(201) |> get_in(["key", "id"])
    assert %{"key" => %{"fleets" => ["stadia-fw"]}} = as(ctx.app) |> patch("/api/zai/keys/#{gid}", %{fleets: ["stadia-fw"]}) |> json_response(200)
    assert %{"key" => %{"fleets" => nil}} = as(ctx.app) |> patch("/api/zai/keys/#{gid}", %{fleets: nil}) |> json_response(200)
  end
end
