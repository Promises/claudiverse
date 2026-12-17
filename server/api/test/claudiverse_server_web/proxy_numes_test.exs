defmodule ClaudiverseServerWeb.ProxyNumesTest.Upstream do
  @moduledoc false
  # Stands in for Numes under /numes (GET /models, POST /chat/completions) and
  # for Mistral's API under /mistral (an own-key Mistral credential, the
  # credential a busy Numes passes a request on to). Every request is reported
  # to the test as {:numes_saw, _} or {:mistral_saw, _}. Numes answers as
  # {__MODULE__, :numes} says, :ok by default; /models lists what
  # {__MODULE__, :models} holds.
  import Plug.Conn

  def init(opts), do: opts

  def call(%{request_path: "/numes/models"} = conn, _opts) do
    send(owner(), {:numes_models_asked, get_req_header(conn, "authorization")})
    json(conn, 200, %{"data" => :persistent_term.get({__MODULE__, :models}, [])})
  end

  def call(%{request_path: "/numes" <> _} = conn, _opts) do
    {:ok, body, conn} = read_body(conn, length: 100_000_000)
    send(owner(), {:numes_saw, %{path: conn.request_path, headers: conn.req_headers, body: Jason.decode!(body)}})

    case :persistent_term.get({__MODULE__, :numes}, :ok) do
      :ok ->
        completion(conn, "numes-marker answer")

      :overloaded ->
        json(conn, 429, %{
          "error" => %{
            "code" => 429,
            "message" => "provider capacity is exhausted",
            "metadata" => %{"error_type" => "provider_overloaded"}
          }
        })

      :rate_limited ->
        conn
        |> put_resp_header("retry-after", "7")
        |> json(429, %{"error" => %{"code" => 429, "message" => "rate limited", "metadata" => %{"error_type" => "rate_limited"}}})

      :unverified ->
        json(conn, 403, %{"error" => %{"code" => 403, "message" => "verify your email", "metadata" => %{"error_type" => "verified_email_required"}}})
    end
  end

  def call(%{request_path: "/mistral" <> _} = conn, _opts) do
    {:ok, body, conn} = read_body(conn, length: 100_000_000)
    send(owner(), {:mistral_saw, %{path: conn.request_path, body: Jason.decode!(body)}})
    completion(conn, "mistral-marker answer")
  end

  defp completion(conn, text),
    do:
      json(conn, 200, %{
        "id" => "gen-1",
        "object" => "chat.completion",
        "choices" => [%{"index" => 0, "message" => %{"role" => "assistant", "content" => text}, "finish_reason" => "stop"}],
        "usage" => %{"prompt_tokens" => 12, "completion_tokens" => 3, "prompt_tokens_details" => %{"cached_tokens" => 2}}
      })

  defp owner, do: :persistent_term.get({__MODULE__, :owner})

  defp json(conn, status, map),
    do: conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(map))
end

defmodule ClaudiverseServerWeb.ProxyNumesTest.Front do
  @moduledoc false
  # The proxy plug alone, as the endpoint mounts it.
  def init(opts), do: opts

  def call(conn, _opts) do
    conn = ClaudiverseServerWeb.ProxyPlug.call(conn, [])
    if conn.halted, do: conn, else: Plug.Conn.send_resp(conn, 404, "not proxied")
  end
end

defmodule ClaudiverseServerWeb.ProxyNumesTest do
  @moduledoc """
  The Numes credential (Proxy.Numes, operator 2026-12-07): free models only,
  guarded where the request is built; only for the fleets it names (the
  `fleets` allowlist, default-deny for Numes); its free pool's overload 429s
  pass a request on without benching it; availability read from /models
  instead of usage windows.
  """
  use ClaudiverseServer.DataCase, async: false

  import ClaudiverseServer.Fixtures
  import Ecto.Query

  alias ClaudiverseServer.{Repo, Zai}
  alias ClaudiverseServer.Proxy.{Numes, ZaiKeys}
  alias ClaudiverseServer.Sessions.Session
  alias ClaudiverseServer.UsageStats.Record, as: UsageRecord
  alias ClaudiverseServerWeb.ProxyNumesTest.Upstream

  @numes_key "nm-TESTKEY-free-only-0123456789"
  @mistral_key "sk-mistral-OWNKEY-0123456789"
  @free_listing [
    %{
      "id" => "deepseek/deepseek-v4.1-flash:free",
      "context_length" => 1_048_576,
      "pricing" => %{"prompt" => "0", "completion" => "0", "request" => "0"}
    },
    %{"id" => "z-ai/glm-5.3", "pricing" => %{"prompt" => "0.0000006", "completion" => "0.0000022"}}
  ]

  setup do
    :persistent_term.put({Upstream, :owner}, self())
    :persistent_term.put({Upstream, :models}, @free_listing)
    :persistent_term.put({Upstream, :numes}, :ok)

    {:ok, up} = Bandit.start_link(plug: Upstream, port: 0, ip: :loopback, startup_log: false)
    {:ok, {_, up_port}} = ThousandIsland.listener_info(up)
    {:ok, front} = Bandit.start_link(plug: ClaudiverseServerWeb.ProxyNumesTest.Front, port: 0, ip: :loopback, startup_log: false)
    {:ok, {_, port}} = ThousandIsland.listener_info(front)

    keys = [:numes_api_url, :mistral_api_url, :proxy_idle_ms]
    prev = for k <- keys, do: {k, Application.get_env(:claudiverse_server, k)}
    Application.put_env(:claudiverse_server, :numes_api_url, "http://127.0.0.1:#{up_port}/numes")
    Application.put_env(:claudiverse_server, :mistral_api_url, "http://127.0.0.1:#{up_port}/mistral")
    Application.put_env(:claudiverse_server, :proxy_idle_ms, 60)

    on_exit(fn ->
      for {k, v} <- prev,
          do: if(v, do: Application.put_env(:claudiverse_server, k, v), else: Application.delete_env(:claudiverse_server, k))

      :persistent_term.erase({Upstream, :numes})
      :persistent_term.erase({Upstream, :models})
    end)

    ZaiKeys.reset()
    ClaudiverseServer.Proxy.GlmRoutes.reset()

    if routes = Process.whereis(ClaudiverseServer.Proxy.GlmRoutes) do
      Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), routes)
      on_exit(fn -> ClaudiverseServer.Proxy.GlmRoutes.flush() end)
    end

    {user, token} = user_with_token()

    # A Stadia runner worker, a vm_management-style seat of another fleet, and
    # (by not registering it) a seat whose fleet nobody knows.
    seat!(user, "stadia-v1-t3872", "stadia-fw")
    seat!(user, "vm-mgmt-1", "META")

    %{base: "http://127.0.0.1:#{port}", user: user, token: token}
  end

  # --- helpers ---------------------------------------------------------------

  defp seat!(user, title, fleet),
    do: Repo.insert!(%Session{title: title, fleet: fleet, user_id: user.id, type: :sidecar, status: :running})

  defp numes!(ctx, opts \\ []) do
    {:ok, k} = Zai.add_numes(ctx.user.id, Keyword.get(opts, :label, "numes"), @numes_key, opts)
    ZaiKeys.reset()
    k
  end

  # An own-key Mistral credential: no fleet list, serves DeepSeek V4.1 Flash too.
  defp mistral!(ctx, priority \\ nil) do
    {:ok, k} = Zai.add_mistral(ctx.user.id, "mistral", @mistral_key)
    k = if priority, do: elem(Zai.update(k, %{"priority" => priority}), 1), else: k
    ZaiKeys.reset()
    k
  end

  defp lease(ctx, seat, model \\ "deepseek-v4.1-flash", only \\ nil),
    do: ZaiKeys.lease(ctx.user.id, model, only, nil, seat)

  defp call(ctx, seat, model \\ "deepseek-v4.1-flash", headers \\ []) do
    body =
      Jason.encode!(%{
        model: model,
        max_tokens: 100,
        stream: false,
        messages: [%{role: "user", content: [%{type: "text", text: "numes-marker prompt"}]}]
      })

    hs =
      [
        {"content-type", "application/json"},
        {"anthropic-version", "2023-06-01"},
        {"authorization", "Bearer sk-ant-oat01-SEAT-OWN"},
        {"x-claude-code-session-id", "s-numes-#{seat}"},
        {"x-claudiverse-token", ctx.token}
      ] ++ headers

    {:ok, resp} =
      Finch.build(:post, "#{ctx.base}/proxy/seat/#{seat}/v1/messages", hs, body)
      |> Finch.request(ClaudiverseServer.Proxy.Finch)

    resp
  end

  defp drain(tag) do
    receive do
      {^tag, seen} -> [seen | drain(tag)]
    after
      100 -> []
    end
  end

  # --- free only --------------------------------------------------------------

  test "the mapping: a seat model goes to its :free Numes id, [1m] off; a model without one has none" do
    assert Numes.free_id("deepseek-v4.1-flash") == "deepseek/deepseek-v4.1-flash:free"
    assert Numes.free_id("deepseek-v4.1-flash[1m]") == "deepseek/deepseek-v4.1-flash:free"
    assert Numes.free_id("glm-5.3") == nil
    assert Numes.default_models() == ["deepseek-v4.1-flash"]
  end

  test "THE guard: the request builder refuses a model that is not :free, and builds one that is" do
    assert {:error, "refused: " <> _} = Numes.build(@numes_key, %{"model" => "z-ai/glm-5.3", "messages" => []})
    assert {:error, "refused: " <> _} = Numes.build(@numes_key, %{"model" => "deepseek/deepseek-v4.1-flash:free-ish"})
    assert {:error, "refused: " <> _} = Numes.build(@numes_key, %{"messages" => []})

    # Positive control: the same builder passes a :free id.
    assert {:ok, %Finch.Request{method: "POST", path: path, body: body}} =
             Numes.build(@numes_key, %{"model" => "deepseek/deepseek-v4.1-flash:free", "messages" => []})

    assert String.ends_with?(path, "/chat/completions")
    assert Jason.decode!(body)["model"] == "deepseek/deepseek-v4.1-flash:free"
  end

  test "ask/3 for a model with no free mapping sends nothing; a mapped one goes out as its :free id" do
    lease = %{provider: "numes", secret: @numes_key, id: 1, label: "n"}
    raw = Jason.encode!(%{"messages" => [%{"role" => "user", "content" => "hi"}]})

    assert {:error, "glm-5.3 has no free Numes model"} = Numes.ask(lease, raw, "glm-5.3")
    assert drain(:numes_saw) == []

    assert {:ok, %{status: 200}} = Numes.ask(lease, raw, "deepseek-v4.1-flash[1m]")
    assert [seen] = drain(:numes_saw)
    assert seen.path == "/numes/chat/completions"
    assert seen.body["model"] == "deepseek/deepseek-v4.1-flash:free"
    assert seen.body["stream"] == false
    refute Map.has_key?(seen.body, "metadata"), "no Vibe routing switch, no Claude Code metadata"
    assert {"authorization", "Bearer " <> @numes_key} in seen.headers
  end

  test "a Numes credential is never leased for a model without a free mapping, even to its fleet", ctx do
    numes!(ctx)
    assert {:ok, %{provider: "numes"}} = lease(ctx, "stadia-v1-t3872")
    assert {:error, :no_key} = lease(ctx, "stadia-v1-t3872", "glm-5.3")
    assert {:error, :no_key} = lease(ctx, "stadia-v1-t3872", nil)
  end

  # --- the fleet allowlist ------------------------------------------------------

  test "a Numes credential defaults to [stadia-fw] and priority 15, and is never created with null fleets", ctx do
    k = numes!(ctx)
    assert k.fleets == ["stadia-fw"]
    assert k.models == ["deepseek-v4.1-flash"]
    assert Zai.priority(k) == 15
    assert {:error, {"fleets", _}} = Zai.update(k, %{"fleets" => nil})

    other = numes!(ctx, label: "numes-2", fleets: ["a", "b"], priority: 5)
    assert other.fleets == ["a", "b"]
    assert Zai.priority(other) == 5
  end

  test "the fleet allowlist: stadia-fw gets Numes; another fleet and no fleet never do, pinned or not", ctx do
    numes!(ctx)
    mistral!(ctx)

    assert {:ok, %{provider: "numes", label: "numes"}} = lease(ctx, "stadia-v1-t3872")
    # Another fleet, an unknown seat, no seat at all: the nil-fleet credential.
    assert {:ok, %{provider: "mistral"}} = lease(ctx, "vm-mgmt-1")
    assert {:ok, %{provider: "mistral"}} = lease(ctx, "never-registered")
    assert {:ok, %{provider: "mistral"}} = lease(ctx, nil)

    # Pinned to Numes, by provider or by label: still not past the fleet.
    for pin <- ["numes", "NUMES"] do
      assert {:error, :no_key} = lease(ctx, "vm-mgmt-1", "deepseek-v4.1-flash", pin)
      assert {:error, :no_key} = lease(ctx, "never-registered", "deepseek-v4.1-flash", pin)
    end

    # Control: the same pin from its own fleet is honoured.
    assert {:ok, %{provider: "numes"}} = lease(ctx, "stadia-v1-t3872", "deepseek-v4.1-flash", "numes")

    # other_than / other_provider / spent keep to the fleet as lease does.
    m = Repo.one!(from k in Zai.Key, where: k.provider == "mistral")
    assert {:error, :no_key} = ZaiKeys.other_than(ctx.user.id, m.id, "deepseek-v4.1-flash", nil, nil, "vm-mgmt-1")
    assert {:ok, %{provider: "numes"}} = ZaiKeys.other_than(ctx.user.id, m.id, "deepseek-v4.1-flash", nil, nil, "stadia-v1-t3872")
    assert {:error, :no_key} = ZaiKeys.other_provider(ctx.user.id, "mistral", "deepseek-v4.1-flash", nil, nil, "vm-mgmt-1")
  end

  # --- the fleet exclude list (operator 2026-12-13) ------------------------------

  test "exclude_fleets keeps one fleet off a shared credential; every other seat keeps it, fleet-less ones included", ctx do
    m = mistral!(ctx)

    # Control: before any exclusion the shared credential serves stadia too.
    assert {:ok, %{provider: "mistral"}} = lease(ctx, "stadia-v1-t3872")

    {:ok, m} = Zai.update(m, %{"exclude_fleets" => ["stadia-fw"]})
    assert m.exclude_fleets == ["stadia-fw"]
    ZaiKeys.reset()

    # No credential has `fleets` here, so this also proves the seat's fleet is
    # still looked up when a credential has only an exclude list.
    assert {:error, :no_key} = lease(ctx, "stadia-v1-t3872")
    assert {:error, :no_key} = lease(ctx, "stadia-v1-t3872", "deepseek-v4.1-flash", "mistral")
    assert {:error, :no_key} = ZaiKeys.other_provider(ctx.user.id, "numes", "deepseek-v4.1-flash", nil, nil, "stadia-v1-t3872")

    # Everyone else: another fleet, a seat of no known fleet, no seat at all.
    assert {:ok, %{provider: "mistral"}} = lease(ctx, "vm-mgmt-1")
    assert {:ok, %{provider: "mistral"}} = lease(ctx, "never-registered")
    assert {:ok, %{provider: "mistral"}} = lease(ctx, nil)

    # The excluded fleet falls to its own credential where it has one.
    numes!(ctx)
    assert {:ok, %{provider: "numes"}} = lease(ctx, "stadia-v1-t3872")
    assert {:ok, %{provider: "mistral"}} = lease(ctx, "vm-mgmt-1")

    # Lifted: null (or []) excludes no one again.
    {:ok, m} = Zai.update(Repo.get!(Zai.Key, m.id), %{"exclude_fleets" => []})
    assert m.exclude_fleets == nil
    ZaiKeys.reset()
    assert {:ok, %{provider: "mistral"}} = lease(ctx, "stadia-v1-t3872", "deepseek-v4.1-flash", "mistral")
  end

  test "exclude_fleets takes only fleet names, null or a list", ctx do
    m = mistral!(ctx)

    for bad <- ["stadia-fw", ["bad fleet"], [1], %{"a" => 1}] do
      assert {:error, {"exclude_fleets", _}} = Zai.update(m, %{"exclude_fleets" => bad}), inspect(bad)
    end

    assert {:ok, %{exclude_fleets: ["stadia-fw", "META"]}} = Zai.update(m, %{"exclude_fleets" => ["stadia-fw", " META", "stadia-fw"]})
    assert {:ok, %{exclude_fleets: nil}} = Zai.update(m, %{"exclude_fleets" => nil})
  end

  test "a fleet-limited model (muse-) is leased only to its fleet, even on a credential that serves every fleet", ctx do
    cred = %{"type" => "oauth", "server" => "https://opencode.ai/console", "access" => "st_TESTACCESS0123456789",
             "refresh" => "rt_TESTREFRESH0123456789", "expires" => 1_797_589_489_000, "accountID" => "acc_1",
             "email" => "someone@example.com", "orgID" => "org_1", "orgName" => "Org"}
    {:ok, go} = ClaudiverseServer.OpencodeGo.add(ctx.user.id, "go", cred)
    {:ok, go} = Zai.update(go, %{"models" => ["glm-5.3", "muse-ember-1.1-free"]})
    assert go.fleets == nil
    ZaiKeys.reset()

    assert {:ok, %{provider: "opencode-go"}} = lease(ctx, "stadia-v1-t3872", "muse-ember-1.1-free")
    assert {:error, :no_key} = lease(ctx, "vm-mgmt-1", "muse-ember-1.1-free")
    assert {:error, :no_key} = lease(ctx, "never-registered", "muse-ember-1.1-free")
    assert {:error, :no_key} = lease(ctx, nil, "muse-ember-1.1-free")
    assert {:error, :no_key} = lease(ctx, "vm-mgmt-1", "muse-ember-1.1-free", "opencode-go")
    # Control: the same credential still serves GLM to every fleet.
    assert {:ok, %{provider: "opencode-go"}} = lease(ctx, "vm-mgmt-1", "glm-5.3")
  end

  test "the seat's fleet comes from its newest row that names one: a fresh fleet-less row does not lose it", ctx do
    numes!(ctx)
    # The observer registers a seat's row before its runner stamps the fleet.
    seat!(ctx.user, "stadia-v1-t3872", nil)
    assert {:ok, %{provider: "numes"}} = lease(ctx, "stadia-v1-t3872")
    # Another user's seat of the same title and fleet is not this user's.
    {other, _} = user_with_token()
    seat!(other, "only-theirs", "stadia-fw")
    assert {:error, :no_key} = lease(ctx, "only-theirs")
  end

  test "a worker whose fleet is stamped after its first request gets Numes soon, not after a minute", ctx do
    numes!(ctx)
    Application.put_env(:claudiverse_server, :zai_fleet_unknown_ttl_ms, 50)
    on_exit(fn -> Application.delete_env(:claudiverse_server, :zai_fleet_unknown_ttl_ms) end)
    # Registered by the observer, fleet not stamped yet: no Numes.
    row = seat!(ctx.user, "stadia-v1-t9999", nil)
    assert {:error, :no_key} = lease(ctx, "stadia-v1-t9999")
    # The runner stamps the fleet: once the short "unknown" entry lapses, Numes.
    Repo.update!(Ecto.Changeset.change(row, fleet: "stadia-fw"))
    Process.sleep(80)
    assert {:ok, %{provider: "numes"}} = lease(ctx, "stadia-v1-t9999")
    # Control: a KNOWN fleet keeps its full-minute entry (a change is not seen at once).
    Repo.update!(Ecto.Changeset.change(row, fleet: "META"))
    Process.sleep(80)
    assert {:ok, %{provider: "numes"}} = lease(ctx, "stadia-v1-t9999")
  end

  test "a fleet the seat says (X-Claudiverse-Fleet, note_fleet/3) counts from its first request", ctx do
    numes!(ctx)
    # Not registered yet (the runner stamps it after the first requests): no Numes...
    assert {:error, :no_key} = lease(ctx, "stadia-v1-t7001")
    # ...unless the seat said its fleet with the request.
    ZaiKeys.note_fleet(ctx.user.id, "stadia-v1-t7001", "stadia-fw")
    assert {:ok, %{provider: "numes"}} = lease(ctx, "stadia-v1-t7001")
    # Another fleet said: still no Numes. An empty one: ignored.
    ZaiKeys.note_fleet(ctx.user.id, "vm-t1", "META")
    assert {:error, :no_key} = lease(ctx, "vm-t1")
    assert :ok = ZaiKeys.note_fleet(ctx.user.id, "vm-t2", "")
  end

  test "a pin may name several providers: numes,freebuff serves from either and never spills to mistral", ctx do
    numes!(ctx)
    mistral!(ctx)
    seat!(ctx.user, "stadia-v1-t7002", "stadia-fw")
    # Control, unpinned: Numes first, and Mistral is a fallback.
    assert {:ok, %{provider: "numes"} = n} = lease(ctx, "stadia-v1-t7002")
    # Pinned to both free lanes: Numes; spaces and case do not matter.
    assert {:ok, %{provider: "numes"}} = lease(ctx, "stadia-v1-t7002", "deepseek-v4.1-flash", "numes,freebuff")
    assert {:ok, %{provider: "numes"}} = lease(ctx, "stadia-v1-t7002", "deepseek-v4.1-flash", " Freebuff , NUMES ")
    # Numes spent: the pinned seat is refused, never moved to Mistral...
    until = DateTime.add(DateTime.utc_now(), 60, :second)
    assert {:error, _} = ZaiKeys.spent(ctx.user.id, n.id, "rate", until, "deepseek-v4.1-flash", "numes,freebuff", nil, "stadia-v1-t7002")
    assert {:error, _} = lease(ctx, "stadia-v1-t7002", "deepseek-v4.1-flash", "numes,freebuff")
    # ...while the unpinned control falls through to it.
    assert {:ok, %{provider: "mistral"}} = lease(ctx, "stadia-v1-t7002")
  end

  test "existing credentials (fleets null) still serve every seat; a list on one restricts it too", ctx do
    m = mistral!(ctx)
    assert m.fleets == nil

    for seat <- ["stadia-v1-t3872", "vm-mgmt-1", "never-registered", nil],
        do: assert({:ok, %{provider: "mistral"}} = lease(ctx, seat))

    {:ok, m} = Zai.update(m, %{"fleets" => ["META"]})
    ZaiKeys.reset()
    assert {:ok, %{provider: "mistral"}} = lease(ctx, "vm-mgmt-1")
    assert {:error, :no_key} = lease(ctx, "stadia-v1-t3872")

    {:ok, _} = Zai.update(m, %{"fleets" => nil})
    ZaiKeys.reset()
    assert {:ok, %{provider: "mistral"}} = lease(ctx, "stadia-v1-t3872")
  end

  test "through the proxy: a stadia-fw seat is answered by Numes; a META seat pinned to Numes is refused", ctx do
    numes!(ctx)

    resp = call(ctx, "stadia-v1-t3872")
    assert resp.status == 200
    assert resp.body =~ "numes-marker answer"
    assert [_] = drain(:numes_saw)

    resp = call(ctx, "vm-mgmt-1", "deepseek-v4.1-flash", [{"x-claudiverse-glm-provider", "numes"}])
    assert resp.status == 403
    assert resp.body =~ "pinned"
    assert drain(:numes_saw) == []

    resp = call(ctx, "never-registered")
    assert resp.status == 403
    assert drain(:numes_saw) == []
  end

  # --- transient 429s -----------------------------------------------------------

  test "provider_overloaded: the request goes on to the next credential, and Numes is asked first again next time", ctx do
    numes!(ctx)
    mistral!(ctx)
    :persistent_term.put({Upstream, :numes}, :overloaded)

    resp = call(ctx, "stadia-v1-t3872")
    assert resp.status == 200
    assert resp.body =~ "mistral-marker answer"
    assert [_] = drain(:numes_saw)
    assert [_] = drain(:mistral_saw)

    # Not benched: the very next request is Numes's again, and it answers.
    :persistent_term.put({Upstream, :numes}, :ok)
    resp = call(ctx, "stadia-v1-t3872")
    assert resp.status == 200
    assert resp.body =~ "numes-marker answer"
    assert [_] = drain(:numes_saw)
    assert drain(:mistral_saw) == []
    assert {:ok, %{provider: "numes"}} = lease(ctx, "stadia-v1-t3872")
  end

  test "rate_limited with a Retry-After: passed on, not benched; with nothing after it the seat gets a retryable 429", ctx do
    numes!(ctx)
    :persistent_term.put({Upstream, :numes}, :rate_limited)

    resp = call(ctx, "stadia-v1-t3872")
    assert resp.status == 429
    assert resp.body =~ "free pool is busy"
    # Numes's Retry-After (7 s), as the seconds left when the answer is sent.
    assert List.keyfind(resp.headers, "retry-after", 0) in [{"retry-after", "6"}, {"retry-after", "7"}]
    refute {"x-should-retry", "false"} in resp.headers
    assert [_] = drain(:numes_saw)

    # Still leasable at once: no mark.
    assert {:ok, %{provider: "numes"}} = lease(ctx, "stadia-v1-t3872")
    :persistent_term.put({Upstream, :numes}, :ok)
    assert call(ctx, "stadia-v1-t3872").status == 200
  end

  test "control: a refused key (403 verified_email_required) IS benched; the next request skips Numes", ctx do
    numes!(ctx)
    mistral!(ctx)
    :persistent_term.put({Upstream, :numes}, :unverified)

    assert call(ctx, "stadia-v1-t3872").status == 200
    assert [_] = drain(:numes_saw)
    assert [_] = drain(:mistral_saw)

    assert call(ctx, "stadia-v1-t3872").status == 200
    assert drain(:numes_saw) == [], "benched after a refusal of the key"
    assert [_] = drain(:mistral_saw)
  end

  test "busy/3 reads the free pool's overload and a rate limit with Retry-After, nothing else" do
    overloaded = ~s({"error":{"code":429,"message":"provider capacity is exhausted","metadata":{"error_type":"provider_overloaded"}}})
    limited = ~s({"error":{"code":429,"message":"x","metadata":{"error_type":"rate_limited"}}})

    assert {:busy, "provider_overloaded"} = Numes.busy(429, %{}, overloaded)
    assert {:busy, "rate_limited"} = Numes.busy(429, %{"retry-after" => "3"}, limited)
    assert Numes.busy(429, %{}, limited) == nil
    assert Numes.busy(429, %{}, ~s({"error":{"message":"daily limit"}})) == nil
    assert Numes.busy(503, %{}, overloaded) == nil
  end

  # --- availability instead of usage % ------------------------------------------

  test "the check: served while listed free; priced or missing, it stops serving that model until found again", ctx do
    k = numes!(ctx)
    assert_received {:numes_models_asked, ["Bearer " <> @numes_key]}
    assert %{status: "ok", last_error: nil} = k
    assert Zai.view(k).windows == [], "no usage windows, so no percent in the Pool"
    refute Jason.encode!(Zai.view(k)) =~ "TESTKEY"
    assert {:ok, %{provider: "numes"}} = lease(ctx, "stadia-v1-t3872")

    # Priced now.
    :persistent_term.put({Upstream, :models}, [
      %{"id" => "deepseek/deepseek-v4.1-flash:free", "pricing" => %{"prompt" => "0.0000001", "completion" => "0"}}
    ])

    {:ok, k} = Zai.check(k)
    assert %{status: "error"} = k
    assert k.last_error =~ "deepseek/deepseek-v4.1-flash:free is not free"
    assert k.windows["unavailable"] == ["deepseek-v4.1-flash"]
    ZaiKeys.reset()
    assert {:error, :no_key} = lease(ctx, "stadia-v1-t3872")

    # Not listed at all.
    :persistent_term.put({Upstream, :models}, [])
    {:ok, k} = Zai.check(k)
    assert k.last_error =~ "is not listed"
    ZaiKeys.reset()
    assert {:error, :no_key} = lease(ctx, "stadia-v1-t3872")

    # Free again: served again.
    :persistent_term.put({Upstream, :models}, @free_listing)
    {:ok, k} = Zai.check(k)
    assert %{status: "ok", last_error: nil} = k
    ZaiKeys.reset()
    assert {:ok, %{provider: "numes"}} = lease(ctx, "stadia-v1-t3872")
  end

  test "a failed check keeps what was last found and says why", ctx do
    k = numes!(ctx)
    Application.put_env(:claudiverse_server, :numes_api_url, "http://127.0.0.1:1")
    {:ok, k} = Zai.check(k)
    assert %{status: "error", last_error: "Numes could not be reached" <> _} = k
    ZaiKeys.reset()
    # Still free as far as anyone knows, and the :free guard holds regardless.
    assert {:ok, %{provider: "numes"}} = lease(ctx, "stadia-v1-t3872")
  end

  # --- usage records --------------------------------------------------------------

  test "a Numes call is recorded: provider numes, the credential's label, the seat model", ctx do
    numes!(ctx, label: "numes-free")
    assert call(ctx, "stadia-v1-t3872", "deepseek-v4.1-flash[1m]").status == 200
    ClaudiverseServer.UsageStats.flush()

    assert [%{provider: "numes", account: "numes-free", model: "deepseek-v4.1-flash", seat: "stadia-v1-t3872", status: 200, input_tokens: 10, cache_read_tokens: 2, output_tokens: 3}] =
             Repo.all(from r in UsageRecord)
  end
end
