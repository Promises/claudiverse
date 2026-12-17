defmodule ClaudiverseServerWeb.ProxyOmnirouteTest.Upstream do
  @moduledoc false
  # Stands in for omniroute-free under /omni (GET /models, POST
  # /chat/completions) and for Mistral's API under /mistral (an own-key
  # Mistral credential, the one a spent omniroute passes a request on to).
  # Every request is reported to the test as {:omni_saw, _} or
  # {:mistral_saw, _}. omniroute answers as {__MODULE__, :omni} says, :ok by
  # default; /models lists {__MODULE__, :models}.
  import Plug.Conn

  @key "om-TESTKEY-0123456789"
  def key, do: @key

  def init(opts), do: opts

  def call(%{request_path: "/omni/models"} = conn, _opts) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> @key] ->
        ids = :persistent_term.get({__MODULE__, :models}, [])
        json(conn, 200, %{"object" => "list", "data" => Enum.map(ids, &%{"id" => &1, "object" => "model", "available" => true})})

      _ ->
        json(conn, 401, %{"error" => %{"type" => "authentication_error", "message" => "bad key"}})
    end
  end

  def call(%{request_path: "/omni" <> _} = conn, _opts) do
    {:ok, body, conn} = read_body(conn, length: 100_000_000)
    send(owner(), {:omni_saw, %{path: conn.request_path, headers: conn.req_headers, body: Jason.decode!(body)}})

    case :persistent_term.get({__MODULE__, :omni}, :ok) do
      :ok ->
        conn
        |> put_resp_header("x-omniroute-provider", "stub-provider-a")
        |> put_resp_header("x-omniroute-upstream-model", "stub/deepseek-flash")
        |> completion("omni-marker answer")

      {:spent, retry_after} ->
        conn
        |> put_resp_header("retry-after", Integer.to_string(retry_after))
        |> json(429, %{
          "error" => %{
            "type" => "rate_limit_error",
            "code" => "all_providers_spent",
            "message" => "every provider for deepseek-v4.1-flash is spent",
            "providers" => [%{"name" => "stub-provider-a", "state" => "spent"}]
          }
        })

      status when is_integer(status) ->
        json(conn, status, %{"error" => %{"message" => "stub #{status}"}})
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
        "usage" => %{"prompt_tokens" => 120, "completion_tokens" => 7, "prompt_tokens_details" => %{"cached_tokens" => 20}}
      })

  defp owner, do: :persistent_term.get({__MODULE__, :owner})

  defp json(conn, status, map),
    do: conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(map))
end

defmodule ClaudiverseServerWeb.ProxyOmnirouteTest.Front do
  @moduledoc false
  # The proxy plug alone, as the endpoint mounts it.
  def init(opts), do: opts

  def call(conn, _opts) do
    conn = ClaudiverseServerWeb.ProxyPlug.call(conn, [])
    if conn.halted, do: conn, else: Plug.Conn.send_resp(conn, 404, "not proxied")
  end
end

defmodule ClaudiverseServerWeb.ProxyOmnirouteTest do
  @moduledoc """
  The omniroute-free credential (Proxy.Omniroute): models read from the
  service at add and on check; leased only for a listed model, to its
  fleets' RUNNER workers; a 429 marks it until its Retry-After ("rate" under
  an hour, else "day") and the request goes on; a 5xx skips it for one
  request only.
  """
  use ClaudiverseServer.DataCase, async: false

  import ClaudiverseServer.Fixtures
  import Ecto.Query
  import ExUnit.CaptureLog

  require Logger

  alias ClaudiverseServer.{Repo, Zai}
  alias ClaudiverseServer.Proxy.{Omniroute, ZaiKeys}
  alias ClaudiverseServer.Sessions.Session
  alias ClaudiverseServer.UsageStats.Record, as: UsageRecord
  alias ClaudiverseServerWeb.ProxyOmnirouteTest.Upstream

  @mistral_key "sk-mistral-OWNKEY-0123456789"
  @runner "stadia-v1-t3872"

  setup do
    :persistent_term.put({Upstream, :owner}, self())
    :persistent_term.put({Upstream, :models}, ["deepseek-v4.1-flash"])
    :persistent_term.put({Upstream, :omni}, :ok)

    {:ok, up} = Bandit.start_link(plug: Upstream, port: 0, ip: :loopback, startup_log: false)
    {:ok, {_, up_port}} = ThousandIsland.listener_info(up)
    {:ok, front} = Bandit.start_link(plug: ClaudiverseServerWeb.ProxyOmnirouteTest.Front, port: 0, ip: :loopback, startup_log: false)
    {:ok, {_, port}} = ThousandIsland.listener_info(front)

    keys = [:omniroute_free_url, :mistral_api_url, :proxy_idle_ms]
    prev = for k <- keys, do: {k, Application.get_env(:claudiverse_server, k)}
    Application.put_env(:claudiverse_server, :omniroute_free_url, "http://127.0.0.1:#{up_port}/omni")
    Application.put_env(:claudiverse_server, :mistral_api_url, "http://127.0.0.1:#{up_port}/mistral")
    Application.put_env(:claudiverse_server, :proxy_idle_ms, 60)

    on_exit(fn ->
      for {k, v} <- prev,
          do: if(v, do: Application.put_env(:claudiverse_server, k, v), else: Application.delete_env(:claudiverse_server, k))

      :persistent_term.erase({Upstream, :omni})
      :persistent_term.erase({Upstream, :models})
    end)

    ZaiKeys.reset()
    ClaudiverseServer.Proxy.GlmRoutes.reset()

    if routes = Process.whereis(ClaudiverseServer.Proxy.GlmRoutes) do
      Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), routes)
      on_exit(fn -> ClaudiverseServer.Proxy.GlmRoutes.flush() end)
    end

    {user, token} = user_with_token()

    # A Stadia runner worker; Stadia's interactive lead (same fleet, not a
    # runner); a runner-shaped worker of another fleet.
    seat!(user, @runner, "stadia-fw")
    seat!(user, "stadia-orch", "stadia-fw")
    seat!(user, "vm-mgmt-1-t5", "META")

    %{base: "http://127.0.0.1:#{port}", user: user, token: token}
  end

  # --- helpers ---------------------------------------------------------------

  defp seat!(user, title, fleet),
    do: Repo.insert!(%Session{title: title, fleet: fleet, user_id: user.id, type: :sidecar, status: :running})

  defp omni!(ctx, opts \\ []) do
    {:ok, k} = Zai.add_omniroute(ctx.user.id, Keyword.get(opts, :label, "omni"), Upstream.key(), opts)
    ZaiKeys.reset()
    k
  end

  # An own-key Mistral credential: no fleet list, serves DeepSeek V4.1 Flash too.
  defp mistral!(ctx) do
    {:ok, k} = Zai.add_mistral(ctx.user.id, "mistral", @mistral_key)
    ZaiKeys.reset()
    k
  end

  defp lease(ctx, seat, model \\ "deepseek-v4.1-flash", only \\ nil),
    do: ZaiKeys.lease(ctx.user.id, model, only, nil, seat)

  defp call(ctx, seat, model \\ "deepseek-v4.1-flash") do
    body =
      Jason.encode!(%{
        model: model,
        max_tokens: 100,
        stream: false,
        messages: [%{role: "user", content: [%{type: "text", text: "omni-marker prompt"}]}]
      })

    hs = [
      {"content-type", "application/json"},
      {"anthropic-version", "2023-06-01"},
      {"authorization", "Bearer sk-ant-oat01-SEAT-OWN"},
      {"x-claude-code-session-id", "s-omni-#{seat}"},
      {"x-claudiverse-token", ctx.token}
    ]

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

  # The spent mark ZaiKeys holds for credential `id` (nil: none).
  defp mark(id), do: :sys.get_state(ZaiKeys).marks[id]

  # --- add ---------------------------------------------------------------------

  test "add reads the models from the service; defaults [stadia-fw], priority 14; never null fleets", ctx do
    k = omni!(ctx)
    assert k.provider == "omniroute"
    assert k.models == ["deepseek-v4.1-flash"]
    assert k.fleets == ["stadia-fw"]
    assert Zai.priority(k) == 14
    assert %{status: "ok", last_error: nil} = k
    assert Zai.view(k).windows == [], "no usage windows, so no percent in the Pool"
    refute Jason.encode!(Zai.view(k)) =~ "TESTKEY"
    assert Zai.secret(k) == Upstream.key()
    assert {:error, {"fleets", _}} = Zai.update(k, %{"fleets" => nil})

    other = omni!(ctx, label: "omni-2", fleets: ["a", "b"], priority: 5)
    assert other.fleets == ["a", "b"]
    assert Zai.priority(other) == 5
  end

  test "add refuses a key the service refuses, and a service that cannot be reached; nothing is stored", ctx do
    assert {:error, "omniroute-free refused the key (401)"} = Zai.add_omniroute(ctx.user.id, "bad", "om-WRONG-0123456789")

    Application.put_env(:claudiverse_server, :omniroute_free_url, "http://127.0.0.1:1")
    assert {:error, "omniroute-free could not be reached" <> _} = Zai.add_omniroute(ctx.user.id, "down", Upstream.key())

    assert Repo.all(from k in Zai.Key, where: k.provider == "omniroute") == []
  end

  # --- lease -------------------------------------------------------------------

  test "the lease: a stadia runner gets it ([1m] too); the stadia lead, another fleet, no seat never do", ctx do
    omni!(ctx)

    assert {:ok, %{provider: "omniroute", label: "omni"}} = lease(ctx, @runner)
    assert {:ok, %{provider: "omniroute"}} = lease(ctx, @runner, "deepseek-v4.1-flash[1m]")

    # The interactive seat of the same fleet: not a runner worker.
    assert {:error, :no_key} = lease(ctx, "stadia-orch")
    assert {:error, :no_key} = lease(ctx, "stadia-orch", "deepseek-v4.1-flash", "omniroute")
    # A runner of another fleet, an unknown seat, no seat.
    assert {:error, :no_key} = lease(ctx, "vm-mgmt-1-t5")
    assert {:error, :no_key} = lease(ctx, "never-registered-t1")
    assert {:error, :no_key} = lease(ctx, nil)
  end

  test "the lease: a model the service did not list is not served, nor is no model at all", ctx do
    omni!(ctx)
    assert {:error, :no_key} = lease(ctx, @runner, "glm-5.3")
    assert {:error, :no_key} = lease(ctx, @runner, "deepseek-v4.1-pro")
    assert {:error, :no_key} = lease(ctx, @runner, nil)
    # Control: the listed one is.
    assert {:ok, %{provider: "omniroute"}} = lease(ctx, @runner)
  end

  test "the runner-only rule still holds for freebuff, through the same predicate" do
    assert ClaudiverseServer.Proxy.Freebuff.runner?(@runner)
    refute ClaudiverseServer.Proxy.Freebuff.runner?("stadia-orch")
    assert ZaiKeys.runner_worker?("vm-mgmt-1-t5")
    refute ZaiKeys.runner_worker?(nil)
  end

  # --- through the proxy ---------------------------------------------------------

  test "a 200 is the seat's answer, our model name goes out unchanged, and the call is recorded", ctx do
    omni!(ctx, label: "omni-free")
    # The served line (which names the routed provider) is info; tests log warnings only.
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)

    log =
      capture_log(fn ->
        resp = call(ctx, @runner, "deepseek-v4.1-flash[1m]")
        assert resp.status == 200
        assert resp.body =~ "omni-marker answer"
      end)

    assert log =~ "via stub-provider-a"

    assert [seen] = drain(:omni_saw)
    assert seen.path == "/omni/chat/completions"
    assert seen.body["model"] == "deepseek-v4.1-flash"
    assert seen.body["stream"] == false
    assert {"authorization", "Bearer " <> Upstream.key()} in seen.headers

    ClaudiverseServer.UsageStats.flush()

    assert [%{provider: "omniroute", account: "omni-free", model: "deepseek-v4.1-flash", seat: @runner, status: 200, input_tokens: 100, cache_read_tokens: 20, output_tokens: 7}] =
             Repo.all(from r in UsageRecord)
  end

  test "429 all_providers_spent, Retry-After 7200: marked \"day\" for ~2 h, and the request goes to the next credential", ctx do
    o = omni!(ctx)
    mistral!(ctx)
    :persistent_term.put({Upstream, :omni}, {:spent, 7200})

    resp = call(ctx, @runner)
    assert resp.status == 200
    assert resp.body =~ "mistral-marker answer"
    assert [_] = drain(:omni_saw)
    assert [_] = drain(:mistral_saw)

    assert %{"window" => "day", "resets_at" => until} = mark(o.id)
    assert_in_delta DateTime.diff(until, DateTime.utc_now()), 7200, 10, "not capped at an hour"

    # Benched: the next request does not ask omniroute.
    :persistent_term.put({Upstream, :omni}, :ok)
    assert call(ctx, @runner).body =~ "mistral-marker answer"
    assert drain(:omni_saw) == []
  end

  test "control: Retry-After 30 is a \"rate\" mark of ~30 s", ctx do
    o = omni!(ctx)
    mistral!(ctx)
    :persistent_term.put({Upstream, :omni}, {:spent, 30})

    assert call(ctx, @runner).body =~ "mistral-marker answer"
    assert %{"window" => "rate", "resets_at" => until} = mark(o.id)
    assert_in_delta DateTime.diff(until, DateTime.utc_now()), 30, 5
  end

  test "with nothing after it, the seat hears omniroute-free and the reset, never Z.ai", ctx do
    omni!(ctx)
    :persistent_term.put({Upstream, :omni}, {:spent, 7200})

    resp = call(ctx, @runner)
    assert resp.status == 429
    assert resp.body =~ "omniroute-free"
    refute resp.body =~ "Z.ai"
    assert {"x-should-retry", "false"} in resp.headers

    # A short one is Claude Code's to wait out.
    ZaiKeys.reset()
    :persistent_term.put({Upstream, :omni}, {:spent, 30})
    resp = call(ctx, @runner)
    assert resp.status == 429
    assert resp.body =~ "omniroute-free"
    assert {"retry-after", s} = List.keyfind(resp.headers, "retry-after", 0)
    assert String.to_integer(s) in 28..30
  end

  test "a 503 or a 404 skips it for that request only: not marked, asked first again next time", ctx do
    o = omni!(ctx)
    mistral!(ctx)

    for status <- [503, 404] do
      :persistent_term.put({Upstream, :omni}, status)
      assert call(ctx, @runner).body =~ "mistral-marker answer"
      assert [_] = drain(:omni_saw)
      assert [_] = drain(:mistral_saw)
      assert mark(o.id) == nil, "#{status} must not mark it"
    end

    :persistent_term.put({Upstream, :omni}, :ok)
    assert call(ctx, @runner).body =~ "omni-marker answer"
    assert drain(:mistral_saw) == []
  end

  test "a 401 benches it as a key problem", ctx do
    o = omni!(ctx)
    mistral!(ctx)
    :persistent_term.put({Upstream, :omni}, 401)

    assert call(ctx, @runner).body =~ "mistral-marker answer"
    assert %{"window" => "key"} = mark(o.id)
  end

  # --- check ---------------------------------------------------------------------

  test "the check refreshes the models; a failed one keeps them and says why", ctx do
    k = omni!(ctx)
    assert {:error, :no_key} = lease(ctx, @runner, "glm-5.3")

    :persistent_term.put({Upstream, :models}, ["deepseek-v4.1-flash", "glm-5.3"])
    {:ok, k} = Zai.check(k)
    assert %{status: "ok", last_error: nil, models: ["deepseek-v4.1-flash", "glm-5.3"]} = k
    ZaiKeys.reset()
    assert {:ok, %{provider: "omniroute"}} = lease(ctx, @runner, "glm-5.3")

    Application.put_env(:claudiverse_server, :omniroute_free_url, "http://127.0.0.1:1")
    {:ok, k} = Zai.check(k)
    assert %{status: "error", last_error: "omniroute-free could not be reached" <> _} = k
    assert k.models == ["deepseek-v4.1-flash", "glm-5.3"]
  end

  test "retry_after_s/2 and window/1" do
    assert Omniroute.retry_after_s(%{"retry-after" => "7200"}, 60) == 7200
    assert Omniroute.retry_after_s(%{"retry-after" => "0"}, 60) == 60
    assert Omniroute.retry_after_s(%{"retry-after" => "Wed, 21 Oct 2026 07:28:00 GMT"}, 60) == 60
    assert Omniroute.retry_after_s(%{}, 60) == 60
    assert Omniroute.window(3599) == "rate"
    assert Omniroute.window(3600) == "day"
  end
end
