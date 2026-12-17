defmodule ClaudiverseServerWeb.ProxyGlmTest.Upstream do
  @moduledoc false
  # Stands in for EVERY upstream on one port, told apart by path the way the
  # proxy addresses them: Z.ai under /api/anthropic (its Anthropic-compatible
  # endpoint) and /api/monitor (the quota read Zai.add/3 makes), OpenCode Go
  # under /inference/anthropic, OpenCode's console under /console (the token
  # refresh), Anthropic at the root. Each request is reported to the test as
  # {:zai_saw, _}, {:go_saw, _}, {:console_saw, _} or {:anthropic_saw, _};
  # Z.ai and OpenCode Go answer by `x-test-scenario` and by credential.
  #
  # OpenCode Go accepts only the access tokens in {__MODULE__, :go_valid};
  # the console issues st_NEW<n>…/rt_NEW<n>… (adding the access token to that
  # list) or answers as {__MODULE__, :console} says: :ok, {:slow, ms} or
  # :invalid_grant.
  import Plug.Conn

  @key_b "0123456789abcdef0123456789abcdef.SeededZaiKeyB"

  def init(opts), do: opts

  def call(%Plug.Conn{request_path: "/api/monitor/usage/quota/limit"} = conn, _opts) do
    # Zai.add/3 checks a key here before storing it; a plan with room.
    send_resp(
      conn,
      200,
      ~s({"code":200,"data":{"level":"pro","limits":[
      {"type":"CREDIT_LIMIT","unit":3,"number":5,"usage":12000,"currentValue":840,"remaining":11160,"percentage":7,"nextResetTime":#{future_ms()}},
      {"type":"CREDIT_LIMIT","unit":6,"number":1,"usage":60000,"currentValue":5250,"remaining":54750,"percentage":9,"nextResetTime":#{future_ms()}}]},"success":true})
    )
  end

  def call(conn, _opts) do
    {:ok, body, conn} = read_body(conn, length: 100_000_000)
    owner = :persistent_term.get({__MODULE__, :owner})

    seen = %{
      path: conn.request_path,
      query: conn.query_string,
      headers: conn.req_headers,
      body: body
    }

    cond do
      String.starts_with?(conn.request_path, "/api/anthropic/") ->
        send(owner, {:zai_saw, seen})

        zai(
          conn,
          get_req_header(conn, "x-test-scenario") |> List.first(),
          get_req_header(conn, "authorization")
        )

      String.starts_with?(conn.request_path, "/litellm/") ->
        send(owner, {:litellm_saw, seen})

        if get_req_header(conn, "x-test-scenario") == ["mistral-spent"],
          do:
            send_resp(
              conn,
              429,
              ~s({"type":"error","error":{"type":"rate_limit_error","message":"Rate limit exceeded. Please try again later."}})
            ),
          else: stream(conn, owner, [])

      String.ends_with?(conn.request_path, "/v1/billing/budget") ->
        # Answers by WHO asks: the test session's id token ("x.y.z") sees its
        # own account (vibe 42%); anything else (an API key) another one (7%).
        mine? = get_req_header(conn, "authorization") == ["Bearer x.y.z"]
        send(owner, {:budget_asked_with, get_req_header(conn, "authorization")})

        send_resp(
          conn,
          200,
          Jason.encode!(%{
            "api_budget" => %{"usage_percentage" => if(mine?, do: 3.0, else: 55.0), "reset_at" => "2026-12-01T00:00:00Z"},
            "vibe_budget" => %{"usage_percentage" => if(mine?, do: 42.0, else: 7.0), "reset_at" => "2026-12-01T00:00:00Z"}
          })
        )

      String.starts_with?(conn.request_path, "/mistral-vibe/") ->
        send(owner, {:vibe_saw, Map.put(seen, :at, System.monotonic_time(:millisecond))})

        case :persistent_term.get({:proxy_glm_test, :vibe_answers}, false) do
          # A script, one answer per request, its last repeated: :ok, {:short,
          # retry_after} (Mistral's short rate limit, MEASURED 2026-12-07),
          # {:plain, retry_after} (the 429 above) or :spent (a 402).
          {:seq, script} ->
            case Agent.get_and_update(script, fn [a] -> {a, [a]}; [a | rest] -> {a, rest} end) do
              :ok ->
                send_resp(
                  conn,
                  200,
                  ~s({"id":"cmpl-1","object":"chat.completion","model":"zai-glm-5-3","choices":[{"index":0,"message":{"role":"assistant","content":"vibe-marker answer"},"finish_reason":"stop"}],"usage":{"prompt_tokens":12,"completion_tokens":3,"total_tokens":15}})
                )

              {:short, retry} ->
                conn
                |> then(&if(retry, do: put_resp_header(&1, "retry-after", retry), else: &1))
                |> send_resp(429, ~s({"object":"error","message":"Rate limit exceeded","type":"rate_limited","param":null,"code":"1300"}))

              {:plain, retry} ->
                conn
                |> then(&if(retry, do: put_resp_header(&1, "retry-after", retry), else: &1))
                |> send_resp(429, ~s({"message":"Requests rate limit exceeded"}))

              :spent ->
                send_resp(conn, 402, ~s({"object":"error","message":"Budget exhausted","type":"payment_required"}))
            end

          {429, retry} ->
            conn
            |> then(&if(retry, do: put_resp_header(&1, "retry-after", retry), else: &1))
            |> send_resp(429, ~s({"message":"Requests rate limit exceeded"}))

          answers ->
            if answers,
              do:
                send_resp(
                  conn,
                  200,
                  ~s({"id":"cmpl-1","object":"chat.completion","model":"zai-glm-5-3","choices":[{"index":0,"message":{"role":"assistant","content":"vibe-marker answer"},"finish_reason":"stop"}],"usage":{"prompt_tokens":12,"completion_tokens":3,"total_tokens":15}})
                ),
              else:
                send_resp(
                  conn,
                  422,
                  ~s({"detail":[{"type":"string_type","loc":["body","messages",1,"system","content","str"],"msg":"Input should be a valid string"}]})
                )
        end

      String.starts_with?(conn.request_path, "/inference/anthropic/") ->
        send(owner, {:go_saw, seen})

        go(
          conn,
          get_req_header(conn, "x-test-scenario") |> List.first(),
          get_req_header(conn, "authorization")
        )

      conn.request_path == "/console/auth/device/token" ->
        send(owner, {:console_saw, %{seen | body: Jason.decode!(body)}})
        console(conn, :persistent_term.get({__MODULE__, :console}, :ok))

      true ->
        send(owner, {:anthropic_saw, seen})

        # Anthropic refusing a converted keep-online request (the open question
        # of 2026-11-30: thinking left on, no signed thinking block before a
        # tool use).
        if get_req_header(conn, "x-test-scenario") == ["sonnet-400"],
          do:
            send_resp(
              conn,
              400,
              ~s({"type":"error","error":{"type":"invalid_request_error","message":"messages.1.content.0.type: Expected `thinking` or `redacted_thinking`, but found `tool_use`."}})
            ),
          else: stream(conn, owner, [{"anthropic-ratelimit-unified-5h-utilization", "0.42"}])
    end
  end

  # Billing mode on an account without OpenCode credits, as it answered 2026-11-22.
  defp go(conn, "go-poor", ["Bearer st_TESTACCESS_poor"]),
    do:
      send_resp(
        conn,
        402,
        ~s({"error":{"message":"Insufficient balance. This request is pay-as-you-go, billed to OpenCode Models credits. Top up at https://opencode.ai/console/org_1/billing?credits=1.","type":"invalid_request_error"},"type":"error"})
      )

  defp go(conn, scenario, ["Bearer " <> access]) do
    if access in :persistent_term.get({__MODULE__, :go_valid}),
      do: go_answer(conn, scenario),
      else:
        send_resp(
          conn,
          401,
          ~s({"type":"error","error":{"type":"authentication_error","message":"Invalid API key."}})
        )
  end

  defp go(conn, _, _),
    do:
      send_resp(
        conn,
        401,
        ~s({"type":"error","error":{"type":"authentication_error","message":"Missing API key."}})
      )

  defp go_answer(
         %Plug.Conn{request_path: "/inference/anthropic/v1/messages/count_tokens"} = conn,
         _
       ),
       do:
         conn
         |> put_resp_content_type("application/json")
         |> send_resp(200, ~s({"input_tokens":7}))

  # Unseen in the wild: what OpenCode Go might say when the allowance is used up.
  defp go_answer(conn, "go-spent"),
    do:
      send_resp(
        conn,
        429,
        ~s({"type":"error","error":{"type":"rate_limit_error","message":"Monthly usage limit reached for your Go subscription."}})
      )

  defp go_answer(conn, "go-busy"),
    do:
      send_resp(
        conn,
        429,
        ~s({"type":"error","error":{"type":"rate_limit_error","message":"Too many requests, slow down."}})
      )

  # As OpenCode answered oneplus-6-ghost-glm's ~913k-token conversation, 2026-11-19.
  defp go_answer(conn, "go-invalid"),
    do:
      send_resp(
        conn,
        400,
        ~s|{"type":"error","error":{"type":"invalid_request_error","message":"Upstream request failed: [invalid_request] the request is invalid (request_id: gw-bf3a31f6a5f1-480a6)"}}|
      )

  # Route-dependent (anomalyco/opencode #50761): the request's own session's
  # route is too small; another session's (a "-r…" one) takes it.
  defp go_answer(conn, "go-invalid-route") do
    if conn |> get_req_header("x-opencode-session") |> List.first("") |> String.contains?("-r"),
      do: go_answer(conn, "text"),
      else: go_answer(conn, "go-invalid")
  end

  # As OpenCode Go answered stadia-flasher-glm's 725k-token prompt, 2026-11-28:
  # nothing at all. Held long past the test's first-byte deadline.
  defp go_answer(conn, "go-hang") do
    Process.sleep(1_500)
    go_answer(conn, "text")
  end

  defp go_answer(conn, "go-403"),
    do:
      send_resp(
        conn,
        403,
        ~s({"type":"error","error":{"type":"permission_error","message":"Your subscription does not include this model."}})
      )

  defp go_answer(conn, _), do: stream(conn, :persistent_term.get({__MODULE__, :owner}), [])

  defp console(conn, {:slow, ms}) do
    Process.sleep(ms)
    console(conn, :ok)
  end

  defp console(conn, :invalid_grant), do: send_resp(conn, 400, ~s({"error":"invalid_grant"}))

  defp console(conn, :ok) do
    issued = :persistent_term.get({__MODULE__, :issued})
    :ok = :counters.add(issued, 1, 1)
    n = :counters.get(issued, 1)
    access = "st_NEW#{n}_rotated_access_token"

    :persistent_term.put({__MODULE__, :go_valid}, [
      access | :persistent_term.get({__MODULE__, :go_valid})
    ])

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(
      200,
      Jason.encode!(%{
        access_token: access,
        refresh_token: "rt_NEW#{n}_rotated_refresh_token",
        expires_in: 30 * 86_400
      })
    )
  end

  defp zai(%Plug.Conn{request_path: "/api/anthropic/v1/messages/count_tokens"} = conn, _, _),
    do:
      conn |> put_resp_content_type("application/json") |> send_resp(200, ~s({"input_tokens":42}))

  defp zai(conn, "spent", _), do: spent(conn)
  # Two keys: the first one's plan is spent, the second's is not.
  defp zai(conn, "spent-first", ["Bearer " <> @key_b]), do: zai(conn, nil, nil)
  defp zai(conn, "spent-first", _), do: spent(conn)

  defp zai(conn, "refused", _),
    do:
      send_resp(
        conn,
        401,
        ~s({"type":"error","error":{"type":"authentication_error","message":"invalid api key"}})
      )

  # A balance key whose prepaid money is used up (Z.ai's 1113).
  defp zai(conn, "broke", _),
    do:
      send_resp(
        conn,
        429,
        ~s({"type":"error","error":{"type":"1113","message":"Insufficient balance or no resource package. Please recharge."}})
      )

  # A passing rate limit: not a spent plan.
  defp zai(conn, "busy", _),
    do:
      send_resp(
        conn,
        429,
        ~s({"type":"error","error":{"type":"1302","message":"Rate limit reached for requests"}})
      )

  # A Z.ai answer that carries Anthropic's rate-limit headers: the observer
  # must not file them under the session's Anthropic account.
  defp zai(conn, _, _),
    do:
      stream(conn, :persistent_term.get({__MODULE__, :owner}), [
        {"anthropic-ratelimit-unified-5h-utilization", "0.99"}
      ])

  # As the Anthropic-compatible endpoint names a spent 5-hour window
  # (agent/tools/test/quota.test.mjs), its reset in Beijing time.
  defp spent(conn) do
    reset =
      DateTime.utc_now()
      |> DateTime.add(2 * 3600 + 8 * 3600, :second)
      |> Calendar.strftime("%Y-%m-%d %H:%M:%S")

    msg = "Usage limit reached for 5 hour. Your limit will reset at #{reset}"
    send(:persistent_term.get({__MODULE__, :owner}), {:zai_reset, reset})

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(429, Jason.encode!(%{type: "error", error: %{type: "1308", message: msg}}))
  end

  defp stream(conn, owner, extra) do
    b = text_turn()
    send(owner, {:upstream_sent, b})

    conn =
      conn
      |> merge_resp_headers([{"content-type", "text/event-stream"} | extra])
      |> send_chunked(200)

    {:ok, conn} = chunk(conn, binary_part(b, 0, 200))
    {:ok, conn} = chunk(conn, binary_part(b, 200, byte_size(b) - 200))
    conn
  end

  defp future_ms, do: System.os_time(:millisecond) + 3_600_000

  defp text_turn do
    [
      %{
        type: "message_start",
        message: %{
          id: "msg_1",
          type: "message",
          role: "assistant",
          model: "m",
          content: [],
          usage: %{input_tokens: 10}
        }
      },
      %{type: "content_block_start", index: 0, content_block: %{type: "text", text: ""}},
      %{
        type: "content_block_delta",
        index: 0,
        delta: %{type: "text_delta", text: "Hello from upstream"}
      },
      %{type: "content_block_stop", index: 0},
      %{type: "message_delta", delta: %{stop_reason: "end_turn"}, usage: %{output_tokens: 7}},
      %{type: "message_stop"}
    ]
    |> Enum.map_join("", &"event: #{&1.type}\ndata: #{Jason.encode!(&1)}\n\n")
  end
end

defmodule ClaudiverseServerWeb.ProxyGlmTest.Front do
  @moduledoc false
  # The proxy plug alone, as the endpoint mounts it.
  def init(opts), do: opts

  def call(conn, _opts) do
    conn = ClaudiverseServerWeb.ProxyPlug.call(conn, [])
    if conn.halted, do: conn, else: Plug.Conn.send_resp(conn, 404, "not proxied")
  end
end

defmodule ClaudiverseServerWeb.ProxyGlmTest do
  @moduledoc """
  GLM models through the API proxy (operator, 2026-11-12): a request whose
  top-level model is `glm-…` goes to Z.ai with the user's plan key; every
  other request takes the Anthropic path exactly as before.
  """
  use ClaudiverseServer.DataCase, async: false

  import ClaudiverseServer.Fixtures
  import Ecto.Query

  alias ClaudiverseServer.{AnthropicAuths, AutoResume, OpencodeGo, Repo, Zai}
  alias ClaudiverseServer.AnthropicAuths.{AnthropicAuth, Vault}
  alias ClaudiverseServer.Notifications.Router
  alias ClaudiverseServer.Proxy.{Glm, Observer, ZaiKeys}
  alias ClaudiverseServer.Proxy.OpencodeGo, as: GoRequest
  alias ClaudiverseServer.Sessions.{Message, Session}
  alias ClaudiverseServerWeb.ProxyGlmTest.Upstream

  @key_a "0123456789abcdef0123456789abcdef.SeededZaiKeyA"
  @key_b "0123456789abcdef0123456789abcdef.SeededZaiKeyB"
  @seat_secret "Bearer sk-ant-oat01-FAKE-never-to-zai"
  @go_access "st_TESTACCESS_original_token"
  @go_refresh "rt_TESTREFRESH_original_token"
  @tools for i <- 1..3, do: %{name: "T#{i}", input_schema: %{type: "object"}}

  setup do
    :persistent_term.put({Upstream, :owner}, self())
    {:ok, up} = Bandit.start_link(plug: Upstream, port: 0, ip: :loopback, startup_log: false)
    {:ok, {_, up_port}} = ThousandIsland.listener_info(up)

    {:ok, front} =
      Bandit.start_link(
        plug: ClaudiverseServerWeb.ProxyGlmTest.Front,
        port: 0,
        ip: :loopback,
        startup_log: false
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(front)

    keys = [:proxy_upstream, :zai_api_url, :opencode_go_url, :proxy_idle_ms]
    prev = for k <- keys, do: {k, Application.get_env(:claudiverse_server, k)}
    Application.put_env(:claudiverse_server, :proxy_upstream, "http://127.0.0.1:#{up_port}")
    Application.put_env(:claudiverse_server, :zai_api_url, "http://127.0.0.1:#{up_port}")
    Application.put_env(:claudiverse_server, :opencode_go_url, "http://127.0.0.1:#{up_port}")
    :persistent_term.put({Upstream, :go_valid}, [@go_access])
    :persistent_term.put({Upstream, :console}, :ok)
    :persistent_term.put({Upstream, :issued}, :counters.new(1, [:atomics]))
    Application.put_env(:claudiverse_server, :proxy_idle_ms, 60)
    ClaudiverseServer.Proxy.Credentials.reset()
    ZaiKeys.reset()
    ClaudiverseServer.Proxy.GlmRoutes.reset()

    # GlmRoutes writes each exchange's sample in its own process: let it into
    # this test's sandbox, and wait for it before the test ends.
    if routes = Process.whereis(ClaudiverseServer.Proxy.GlmRoutes) do
      Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), routes)
      on_exit(fn -> ClaudiverseServer.Proxy.GlmRoutes.flush() end)
    end

    on_exit(fn ->
      for {k, v} <- prev,
          do:
            if(v,
              do: Application.put_env(:claudiverse_server, k, v),
              else: Application.delete_env(:claudiverse_server, k)
            )
    end)

    {user, token} = user_with_token()

    %{
      base: "http://127.0.0.1:#{port}",
      up: "http://127.0.0.1:#{up_port}",
      user: user,
      token: token
    }
  end

  # --- helpers ---------------------------------------------------------------

  defp add_key!(ctx, label, secret) do
    {:ok, k} = Zai.add(ctx.user.id, label, secret)
    k
  end

  # A body as Claude Code writes it: the model first (2.1.316), unless
  # `model_first: false` (keys sorted, as Jason writes a map).
  defp body(model, opts) do
    fields = %{
      max_tokens: 1000,
      stream: true,
      tools: @tools,
      messages:
        Keyword.get(opts, :messages, [
          %{role: "user", content: [%{type: "text", text: "glm-marker prompt"}]}
        ]),
      metadata: %{user_id: Jason.encode!(%{device_id: "d", account_uuid: "acct-1"})}
    }

    if Keyword.get(opts, :model_first, true),
      do:
        ~s({"model":#{Jason.encode!(model)},) <>
          binary_part(Jason.encode!(fields), 1, byte_size(Jason.encode!(fields)) - 1),
      else: Jason.encode!(Map.put(fields, :model, model))
  end

  @sent_headers [
    {"content-type", "application/json"},
    {"anthropic-version", "2023-06-01"},
    {"anthropic-beta", "oauth-2025-04-20,claude-code-20250219,interleaved-thinking-2025-05-14"},
    {"x-app", "cli"},
    {"accept-encoding", "gzip, deflate, br, zstd"}
  ]

  defp call(ctx, model, opts \\ []) do
    headers =
      @sent_headers ++
        [
          {"authorization", Keyword.get(opts, :bearer, @seat_secret)},
          {"x-claude-code-session-id", Keyword.get(opts, :sid, "s-glm")},
          {"x-claudiverse-token", ctx.token},
          {"x-test-scenario", Keyword.get(opts, :scenario, "text")}
        ] ++ Keyword.get(opts, :headers, [])

    headers = Enum.reject(headers, &is_nil(elem(&1, 1)))

    b = Keyword.get_lazy(opts, :body, fn -> body(model, opts) end)
    url = "#{ctx.base}/proxy/seat/seat-a#{Keyword.get(opts, :path, "/v1/messages")}?beta=true"

    {:ok, resp} =
      Finch.build(:post, url, headers, b) |> Finch.request(ClaudiverseServer.Proxy.Finch)

    {resp, b}
  end

  defp header(headers, name), do: Enum.find_value(headers, fn {k, v} -> if k == name, do: v end)

  defp zai_requests, do: drain(:zai_saw)
  defp anthropic_requests, do: drain(:anthropic_saw)
  defp go_requests, do: drain(:go_saw)
  defp console_requests, do: drain(:console_saw)

  # An OpenCode Go credential as credential.json holds it, its access token
  # good for `expires_in_s` more.
  defp add_go!(ctx, label, opts \\ []) do
    {:ok, k} =
      OpencodeGo.add(ctx.user.id, label, %{
        "type" => "oauth",
        "server" => ctx.up <> "/console",
        "access" => Keyword.get(opts, :access, @go_access),
        "refresh" => @go_refresh,
        "expires" =>
          System.os_time(:millisecond) + Keyword.get(opts, :expires_in_s, 10 * 86_400) * 1000,
        "accountID" => "acc_1",
        "email" => "someone@example.com",
        "orgID" => "org_1",
        "orgName" => "Org"
      })

    ZaiKeys.reset()
    k
  end

  defp patch!(key, params) do
    {:ok, k} = Zai.update(key, params)
    ZaiKeys.reset()
    k
  end

  defp auths(seen), do: Enum.map(seen, &header(&1.headers, "authorization"))

  defp drain(tag) do
    receive do
      {^tag, seen} -> [seen | drain(tag)]
    after
      100 -> []
    end
  end

  defp set_windows!(key, windows),
    do: key |> Ecto.Changeset.change(windows: %{"windows" => windows}) |> Repo.update!()

  defp iso(at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp eventually(fun, tries \\ 80) do
    case fun.() do
      x when x in [nil, false] ->
        if tries == 0,
          do: flunk("condition never held"),
          else:
            (
              Process.sleep(25)
              eventually(fun, tries - 1)
            )

      x ->
        x
    end
  end

  # --- the matcher (pure) ----------------------------------------------------

  test "the matcher: a top-level glm- model on a /v1/ path, nothing else" do
    assert Glm.model("/v1/messages", ~s({"model":"glm-5.3","messages":[]})) == "glm-5.3"

    assert Glm.model("/v1/messages", ~s({"model":"glm-5.3-flash","messages":[]})) ==
             "glm-5.3-flash"

    assert Glm.model("/v1/messages", ~s({"model":"glm-5.3[1m]","messages":[]})) == "glm-5.3[1m]"

    assert Glm.model("/v1/messages/count_tokens", ~s({"messages":[],"model":"glm-5.3"})) ==
             "glm-5.3"

    refute Glm.model("/v1/messages", ~s({"model":"claude-opus-4-6","messages":[]}))
    refute Glm.model("/v1/messages", ~s({"model":"GLM-5.3"}))
    refute Glm.model("/v1/messages", ~s({"model":"my-glm-5.3"}))
    refute Glm.model("/api/hello", ~s({"model":"glm-5.3"}))
    refute Glm.model("/v1/messages", "")
    refute Glm.model("/v1/messages", "not json, mentions \"glm-5.3")
    # A GLM subagent's Agent call in a Claude conversation's history, with the
    # model first and with it last: still not GLM.
    nested =
      ~s("messages":[{"role":"assistant","content":[{"type":"tool_use","name":"Agent","input":{"model":"glm-5.3-flash"}}]}])

    refute Glm.model("/v1/messages", ~s({"model":"claude-opus-4-6",#{nested}}))
    refute Glm.model("/v1/messages", ~s({#{nested},"model":"claude-opus-4-6"}))
  end

  test "a spent plan is read from either code field or the message; its reset is Beijing time" do
    assert {:spent, "5h", at} =
             Glm.plan_spent(
               ~s({"type":"error","error":{"type":"1308","message":"Usage limit reached for 5 hour. Your limit will reset at 2026-10-26 09:12:34"}})
             )

    assert at == ~U[2026-10-26 01:12:34Z]

    assert {:spent, "week", ~U[2026-11-02 08:08:37Z]} =
             Glm.plan_spent(
               ~s({"code":"1310","message":"Weekly/Monthly Limit Exhausted. Your limit will reset at 2026-11-02 16:08:37"})
             )

    assert {:spent, nil, nil} = Glm.plan_spent(~s({"error":{"message":"limit exhausted"}}))

    refute Glm.plan_spent(
             ~s({"type":"error","error":{"type":"1302","message":"Rate limit reached for requests"}})
           )
  end

  test "a refusal reads as a spent plan to agent/tools/cv-quota.mjs: its phrases, Beijing time first" do
    msg = Glm.spent_message("plan", "5h", ~U[2026-11-12 10:00:00Z])
    assert msg =~ "usage limit reached"
    assert msg =~ "limit will reset at 2026-11-12 18:00:00 (UTC+8), 2026-11-12T10:00:00Z"
    assert Glm.plan_spent(msg) == {:spent, "5h", ~U[2026-11-12 10:00:00Z]}
  end

  test "the headers Z.ai gets: the plan key in, the seat's credentials and OAuth betas out" do
    out =
      Glm.upstream_headers(
        [
          {"authorization", "Bearer seat"},
          {"x-api-key", "sk-ant-api"},
          {"anthropic-beta", "oauth-2025-04-20, context-1m-2025-08-07"},
          {"anthropic-version", "2023-06-01"}
        ],
        "KEY"
      )

    assert out == [
             {"anthropic-beta", "context-1m-2025-08-07"},
             {"anthropic-version", "2023-06-01"},
             {"authorization", "Bearer KEY"}
           ]

    refute List.keyfind(
             Glm.upstream_headers([{"anthropic-beta", "oauth-2025-04-20"}], "K"),
             "anthropic-beta",
             0
           )
  end

  test "ZaiKeys keeps key values out of its crash reports" do
    state = %{
      users: %{1 => {0, [%{id: 1, label: "a", ok: true, windows: [], secret: @key_a}]}},
      marks: %{}
    }

    refute inspect(ZaiKeys.format_status(%{state: state, reason: :x})) =~ "SeededZaiKey"
  end

  # --- end to end ------------------------------------------------------------

  test "a GLM model goes to Z.ai with the plan key; the seat's credential and the pool stay out",
       ctx do
    add_key!(ctx, "plan", @key_a)
    {resp, sent} = call(ctx, "glm-5.3", headers: [{"x-api-key", "sk-ant-api03-SEAT-KEY"}])

    assert resp.status == 200
    assert_receive {:upstream_sent, streamed}
    assert resp.body == streamed, "the stream passes through untouched"
    assert [z] = zai_requests()
    assert anthropic_requests() == []

    assert z.path == "/api/anthropic/v1/messages" and z.query == "beta=true"
    # Only the model changes: glm-5.3 is sent to Z.ai as glm-5.4 (Glm @zai_aliases).
    assert z.body == String.replace(sent, ~s("model":"glm-5.3"), ~s("model":"glm-5.4")),
           "the body passes through byte for byte, model aside"
    assert header(z.headers, "authorization") == "Bearer " <> @key_a
    refute header(z.headers, "x-api-key")

    assert header(z.headers, "anthropic-beta") ==
             "claude-code-20250219,interleaved-thinking-2025-05-14"

    assert header(z.headers, "anthropic-version") == "2023-06-01"
    assert header(z.headers, "x-claude-code-session-id") == "s-glm"
    for h <- ~w(x-claudiverse-token accept-encoding), do: refute(header(z.headers, h), h)
  end

  test "a pooled seat's GLM request never leases, records or needs an Anthropic account", ctx do
    add_key!(ctx, "plan", @key_a)
    # Control first: with no pool account a pooled CLAUDE request is refused.
    {resp, _} = call(ctx, "claude-opus-4-6", bearer: "Bearer cv-pool", sid: "s-pool-ctl")
    assert resp.status == 429 and resp.body =~ "no pool account"

    {resp, _} = call(ctx, "glm-5.3-flash", bearer: "Bearer cv-pool", sid: "s-pool-glm")
    assert resp.status == 200
    assert [z] = zai_requests()
    assert header(z.headers, "authorization") == "Bearer " <> @key_a

    # And with an account in the pool, a GLM request leaves it unleased.
    acct =
      Repo.insert!(%AnthropicAuth{
        label: "Work",
        priority: 10,
        status: "available",
        scopes: "user:inference",
        access_token: Vault.encrypt("TOKEN-WORK"),
        expires_at:
          DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)
      })

    ClaudiverseServer.Proxy.Credentials.reset()
    {resp, _} = call(ctx, "glm-5.3", bearer: "Bearer cv-pool", sid: "s-pool-glm2")
    assert resp.status == 200
    assert Repo.get!(AnthropicAuth, acct.id).last_leased_at == nil
    assert Enum.filter(AnthropicAuths.list_assignments(), &(&1.title == "seat-a")) == []
  end

  test "a Claude model takes the Anthropic path as before, a GLM subagent in its history or not",
       ctx do
    add_key!(ctx, "plan", @key_a)

    history = [
      %{role: "user", content: [%{type: "text", text: "delegate it"}]},
      %{
        role: "assistant",
        content: [
          %{
            type: "tool_use",
            id: "toolu_1",
            name: "Agent",
            input: %{model: "glm-5.3-flash", prompt: "x"}
          }
        ]
      },
      %{role: "user", content: [%{type: "tool_result", tool_use_id: "toolu_1", content: "done"}]}
    ]

    for first <- [true, false] do
      {resp, sent} =
        call(ctx, "claude-opus-4-6",
          messages: history,
          model_first: first,
          sid: "s-claude-#{first}"
        )

      assert resp.status == 200
      assert zai_requests() == [], "model_first: #{first}"
      assert [a] = anthropic_requests()
      assert a.path == "/v1/messages" and a.query == "beta=true" and a.body == sent

      # Exactly the headers it sent, less the ones the proxy always kept back:
      # the seat's own credential and the OAuth beta included.
      expected =
        Enum.reject(@sent_headers, &(elem(&1, 0) == "accept-encoding")) ++
          [
            {"authorization", @seat_secret},
            {"x-claude-code-session-id", "s-claude-#{first}"},
            {"x-test-scenario", "text"}
          ]

      # (Less what the HTTP client itself adds: host, length, its own agent.)
      seen =
        Enum.reject(
          a.headers,
          &(elem(&1, 0) in ["host", "content-length"] or match?({"user-agent", "mint/" <> _}, &1))
        )

      assert Enum.sort(seen) == Enum.sort(expected)
    end
  end

  test "a [1m] suffix comes off the model before Z.ai; nothing else in the body changes", ctx do
    add_key!(ctx, "plan", @key_a)
    {resp, sent} = call(ctx, "glm-5.3-flash[1m]")
    assert resp.status == 200
    assert [z] = zai_requests()
    assert z.body == String.replace(sent, ~s("model":"glm-5.3-flash[1m]"), ~s("model":"glm-5.3-flash"))
    assert z.body != sent

    {_, sent} = call(ctx, "glm-5.3-flash[1m]", model_first: false)
    assert [z] = zai_requests()
    assert Jason.decode!(z.body) == Map.put(Jason.decode!(sent), "model", "glm-5.3-flash")
  end

  test "a model without an alias reaches Z.ai byte for byte", ctx do
    add_key!(ctx, "plan", @key_a)
    {resp, sent} = call(ctx, "glm-5.3-flash")
    assert resp.status == 200
    assert [z] = zai_requests()
    assert z.body == sent
  end

  test "glm-5.3 is sent to Z.ai as glm-5.4, [1m] or not, model first or not", ctx do
    add_key!(ctx, "plan", @key_a)

    for {model, first} <- [{"glm-5.3", true}, {"glm-5.3[1m]", true}, {"glm-5.3[1m]", false}] do
      {resp, sent} = call(ctx, model, model_first: first)
      assert resp.status == 200
      assert [z] = zai_requests()
      assert Jason.decode!(z.body) == Map.put(Jason.decode!(sent), "model", "glm-5.4"), model
    end

    assert Glm.zai_model("glm-5.3") == "glm-5.4"
    assert Glm.zai_model("glm-5.3[1m]") == "glm-5.4"
    assert Glm.zai_model("glm-5.3-flash[1m]") == "glm-5.3-flash"
  end

  test "an empty :zai_model_aliases turns the rename off: glm-5.3 reaches Z.ai byte for byte", ctx do
    Application.put_env(:claudiverse_server, :zai_model_aliases, %{})
    on_exit(fn -> Application.delete_env(:claudiverse_server, :zai_model_aliases) end)
    add_key!(ctx, "plan", @key_a)
    {resp, sent} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [z] = zai_requests()
    assert z.body == sent
  end

  test "count_tokens for a GLM model goes to Z.ai too", ctx do
    add_key!(ctx, "plan", @key_a)
    {resp, _} = call(ctx, "glm-5.3", path: "/v1/messages/count_tokens")
    assert resp.status == 200 and Jason.decode!(resp.body) == %{"input_tokens" => 42}
    assert [%{path: "/api/anthropic/v1/messages/count_tokens"}] = zai_requests()
    assert anthropic_requests() == []
  end

  test "a plan the poller saw spent is refused here, with its reset; a window past its reset is not",
       ctx do
    k = add_key!(ctx, "plan", @key_a)
    reset = DateTime.utc_now() |> DateTime.add(7200, :second) |> DateTime.truncate(:second)

    set_windows!(k, [
      %{"window" => "5h", "used" => 12000, "limit" => 12000, "resets_at" => iso(reset)},
      %{
        "window" => "week",
        "used" => 100,
        "limit" => 60000,
        "resets_at" => iso(DateTime.add(reset, 86_400 * 3, :second))
      }
    ])

    ZaiKeys.reset()

    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 429
    assert header(resp.headers, "x-should-retry") == "false"

    assert %{"type" => "error", "error" => %{"type" => "rate_limit_error", "message" => msg}} =
             Jason.decode!(resp.body)

    assert msg =~ "usage limit reached" and msg =~ ~s(key "plan") and msg =~ "5h window"
    assert msg =~ iso(reset)
    assert zai_requests() == [] and anthropic_requests() == []

    # Control: the same reading, its reset already past, is no longer spent.
    set_windows!(k, [
      %{
        "window" => "5h",
        "used" => 12000,
        "limit" => 12000,
        "resets_at" => iso(DateTime.add(DateTime.utc_now(), -60, :second))
      }
    ])

    ZaiKeys.reset()
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [_] = zai_requests()
  end

  test "Z.ai's own 1308 marks the key: the seat is told the reset, and the next request stays here",
       ctx do
    add_key!(ctx, "plan", @key_a)
    {resp, _} = call(ctx, "glm-5.3", scenario: "spent")
    assert_receive {:zai_reset, beijing}
    assert resp.status == 429 and header(resp.headers, "x-should-retry") == "false"

    assert %{"error" => %{"type" => "rate_limit_error", "message" => msg}} =
             Jason.decode!(resp.body)

    assert msg =~ "limit will reset at #{beijing} (UTC+8)"
    assert [_] = zai_requests()

    {resp, _} = call(ctx, "glm-5.3", scenario: "text")
    assert resp.status == 429
    assert zai_requests() == [], "a key Z.ai called spent is not asked again before its reset"
  end

  test "with two keys, the first one spent, the request is retried on the second", ctx do
    add_key!(ctx, "a", @key_a)
    add_key!(ctx, "b", @key_b)
    {resp, _} = call(ctx, "glm-5.3", scenario: "spent-first")
    assert resp.status == 200

    assert Enum.map(zai_requests(), &header(&1.headers, "authorization")) == [
             "Bearer " <> @key_a,
             "Bearer " <> @key_b
           ]
  end

  test "a balance key is not stopped by the plan's windows, and is used only after the plan's keys",
       ctx do
    spent = [
      %{
        "window" => "week",
        "used" => 139_988,
        "limit" => 140_000,
        "resets_at" => iso(DateTime.add(DateTime.utc_now(), 86_400, :second))
      }
    ]

    plan = add_key!(ctx, "coding plan", @key_a)
    # Labelled to sort first: billing, not the label, decides the order.
    {:ok, balance} = ctx |> add_key!("a balance", @key_b) |> Zai.set_billing("balance")

    # The plan has room: it is used, not the balance.
    ZaiKeys.reset()
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert Enum.map(zai_requests(), &header(&1.headers, "authorization")) == ["Bearer " <> @key_a]

    # The plan spent, and the poller read the same windows for the balance key
    # (Z.ai's usage endpoint answers the account's plan for any key).
    set_windows!(plan, spent)
    set_windows!(balance, spent)
    ZaiKeys.reset()
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert Enum.map(zai_requests(), &header(&1.headers, "authorization")) == ["Bearer " <> @key_b]
  end

  test "Z.ai's 1113 on a balance key: the seat is told to add funds, and the key is not asked again for now",
       ctx do
    {:ok, _} = ctx |> add_key!("pay-as-you-go", @key_a) |> Zai.set_billing("balance")
    ZaiKeys.reset()
    {resp, _} = call(ctx, "glm-5.3", scenario: "broke")
    assert resp.status == 429 and header(resp.headers, "x-should-retry") == "false"
    assert %{"error" => %{"message" => msg}} = Jason.decode!(resp.body)
    assert msg =~ "prepaid balance is used up" and msg =~ "add funds"
    assert [_] = zai_requests()

    {resp, _} = call(ctx, "glm-5.3", scenario: "text")
    assert resp.status == 429
    assert zai_requests() == []
  end

  test "billing is plan or balance; a key starts as plan", ctx do
    k = add_key!(ctx, "k", @key_a)
    assert k.billing == "plan"
    assert {:error, :bad_billing} = Zai.set_billing(k, "credit")
    assert {:ok, %{billing: "balance"}} = Zai.set_billing(k, "balance")
  end

  test "a Z.ai rate limit (1302) sends this one request to the next credential; the key is not marked", ctx do
    add_key!(ctx, "plan", @key_a)
    add_go!(ctx, "go")
    {resp, _} = call(ctx, "glm-5.3", scenario: "busy")
    assert resp.status == 200
    assert [_] = zai_requests()
    assert [g] = go_requests()
    assert %{"model" => "opencode-go/glm-5.3"} = Jason.decode!(g.body)

    # Not marked: the next request goes to Z.ai first again.
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [_] = zai_requests()
    assert go_requests() == []
  end

  test "rate_limited?/1: a 1302 is a passing rate limit; a spent plan or another error is not" do
    assert Glm.rate_limited?(~s({"type":"error","error":{"type":"1302","message":"Rate limit reached for requests"}}))
    assert Glm.rate_limited?(~s({"code":1302,"msg":"x"}))
    refute Glm.rate_limited?(~s({"type":"error","error":{"type":"1308","message":"Usage limit reached for 5 hour. Your limit will reset at 2026-10-26 09:12:34"}}))
    refute Glm.rate_limited?(~s({"type":"error","error":{"type":"1113","message":"Insufficient balance"}}))
    refute Glm.rate_limited?(~s({"type":"error","error":{"type":"rate_limit_error","message":"slow down"}}))
    refute Glm.rate_limited?(nil)
  end

    test "a passing Z.ai rate limit is relayed as it came, and marks nothing", ctx do
    add_key!(ctx, "plan", @key_a)
    {resp, _} = call(ctx, "glm-5.3", scenario: "busy")
    assert resp.status == 429 and resp.body =~ "1302"
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert length(zai_requests()) == 2
  end

  test "Z.ai refusing the key reaches the seat as a 403, never a 401", ctx do
    add_key!(ctx, "plan", @key_a)
    {resp, _} = call(ctx, "glm-5.3", scenario: "refused")
    assert resp.status == 403

    assert %{"error" => %{"type" => "permission_error", "message" => msg}} =
             Jason.decode!(resp.body)

    assert msg =~ ~s|Z.ai refused the request on Coding Plan key "plan" (401: invalid api key)|
  end

  test "without a stored key a GLM request is refused, and reaches neither upstream", ctx do
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 403

    assert %{
             "error" => %{
               "type" => "permission_error",
               "message" => "cv-proxy: GLM models go to Z.ai" <> _
             }
           } = Jason.decode!(resp.body)

    assert zai_requests() == [] and anthropic_requests() == []
  end

  test "a GLM turn is mirrored and settles idle; Z.ai's rate-limit headers are not filed under an Anthropic account",
       ctx do
    add_key!(ctx, "plan", @key_a)
    {resp, _} = call(ctx, "glm-5.3", sid: "s-glm-obs")

    assert header(resp.headers, "anthropic-ratelimit-unified-5h-utilization") == "0.99",
           "control: the seat got them"

    session =
      eventually(fn ->
        Repo.one(from s in Session, where: s.claude_session_id == "proxy:s-glm-obs")
      end)

    types = fn ->
      Repo.all(from m in Message, where: m.session_id == ^session.id, order_by: m.sequence)
      |> Enum.map(& &1.payload["type"])
    end

    eventually(fn -> "idle" in types.() end)
    assert types.() == ["user", "assistant", "turn_complete", "idle"]
    st = Enum.find(Observer.status(), &(&1.claude_session_id == "s-glm-obs"))
    assert st.model == "glm-5.3"
    assert st.ratelimit == nil

    # Control: a Claude turn's headers are filed.
    call(ctx, "claude-opus-4-6", sid: "s-claude-obs")

    assert eventually(fn ->
             Enum.find(
               Observer.status(),
               &(&1.claude_session_id == "s-claude-obs" and &1.ratelimit != nil)
             )
           end)
  end

  test "the plan key is in no response, log line or stored message (with positive controls)",
       ctx do
    add_key!(ctx, "plan", @key_a)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        responses =
          for s <- ["text", "refused", "busy", "spent", "text"] do
            {resp, _} = call(ctx, "glm-5.3", scenario: s, sid: "s-leak")
            resp
          end

        # The trail goes through every path: streamed, refused, relayed, spent.
        assert Enum.map(responses, & &1.status) == [200, 403, 429, 429, 429]
        refute inspect(responses) =~ "SeededZaiKey"
      end)

    assert log =~ "Z.ai refused key", "control: the log was captured"
    refute log =~ "SeededZaiKey"

    assert Enum.any?(
             zai_requests(),
             &(header(&1.headers, "authorization") == "Bearer " <> @key_a)
           ),
           "control: the key did go to Z.ai"

    stored =
      eventually(fn ->
        (s = Repo.all(from m in Message, select: m.payload) |> Jason.encode!()) =~ "glm-marker" &&
          s
      end)

    assert stored =~ "glm-marker", "control: the scan finds what IS stored"
    refute stored =~ "SeededZaiKey"
    refute inspect(Observer.status()) =~ "SeededZaiKey"
  end

  test "auto-resume hears a GLM stream start and end; a spent plan opens no pool incident", ctx do
    prev = Application.get_env(:claudiverse_server, AutoResume)
    Application.put_env(:claudiverse_server, AutoResume, enabled: false, track: true)
    on_exit(fn -> Application.put_env(:claudiverse_server, AutoResume, prev) end)
    add_key!(ctx, "plan", @key_a)

    call(ctx, "glm-5.3", sid: "s-resume")
    :sys.get_state(AutoResume.Server)

    assert %{in_flight: false, state: "clear", claude_session_id: "s-resume"} =
             AutoResume.get(ctx.user.id, "seat-a")

    call(ctx, "glm-5.3", scenario: "spent", sid: "s-resume")
    :sys.get_state(AutoResume.Server)
    assert %{state: "clear"} = AutoResume.get(ctx.user.id, "seat-a")

    # Control: a pooled Claude call the empty pool refuses does open one.
    call(ctx, "claude-opus-4-6", bearer: "Bearer cv-pool", sid: "s-resume")
    :sys.get_state(AutoResume.Server)

    assert %{state: "stalled", reason: "no_available_auth"} =
             AutoResume.get(ctx.user.id, "seat-a")
  end

  # --- order, priority, models -------------------------------------------------

  test "the default order: Z.ai plan, then OpenCode Go, then Z.ai balance", ctx do
    plan = add_key!(ctx, "z plan", @key_a)
    # Labelled to sort first: the provider and billing decide, not the label.
    {:ok, _} = ctx |> add_key!("a balance", @key_b) |> Zai.set_billing("balance")
    add_go!(ctx, "b go")

    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert auths(zai_requests()) == ["Bearer " <> @key_a]
    assert go_requests() == []

    # The plan's week spent (the poller's reading): OpenCode Go is next.
    set_windows!(plan, [
      %{
        "window" => "week",
        "used" => 60_000,
        "limit" => 60_000,
        "resets_at" => iso(DateTime.add(DateTime.utc_now(), 86_400, :second))
      }
    ])

    ZaiKeys.reset()
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert zai_requests() == []
    assert auths(go_requests()) == ["Bearer " <> @go_access]

    # OpenCode Go answers 429: the same request falls through to the balance.
    {resp, _} = call(ctx, "glm-5.3", scenario: "go-spent")
    assert resp.status == 200
    assert [_] = go_requests()
    assert auths(zai_requests()) == ["Bearer " <> @key_b]

    # And OpenCode Go is left alone for now.
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert go_requests() == []
    assert auths(zai_requests()) == ["Bearer " <> @key_b]
  end

  test "OpenCode Go's opaque 400: the request is tried once more on another route, and the answer from there is the seat's",
       ctx do
    add_go!(ctx, "b go")
    {resp, _} = call(ctx, "glm-5.3", scenario: "go-invalid-route", sid: "s1")
    assert resp.status == 200
    assert [first, second] = go_requests()
    assert header(first.headers, "x-opencode-session") == "s1"
    assert "s1-r" <> _ = header(second.headers, "x-opencode-session")
    assert second.body == first.body
    assert zai_requests() == []
  end

  test "OpenCode Go's opaque 400 goes once to the next credential, which is not marked; with none it reaches the seat as it came",
       ctx do
    plan = add_key!(ctx, "z plan", @key_a)
    add_go!(ctx, "b go")

    week = [
      %{
        "window" => "week",
        "used" => 60_000,
        "limit" => 60_000,
        "resets_at" => iso(DateTime.add(DateTime.utc_now(), 86_400, :second))
      }
    ]

    # Only OpenCode Go usable (the plan's week spent): its 400 reaches the seat unchanged.
    set_windows!(plan, week)
    ZaiKeys.reset()
    {resp, _} = call(ctx, "glm-5.3", scenario: "go-invalid")
    assert resp.status == 400
    assert resp.body =~ "[invalid_request] the request is invalid"
    assert [_, _] = go_requests(), "once on its own route, once on another"
    assert zai_requests() == []

    # The plan usable again: the same request is answered there.
    set_windows!(plan, [])
    {:ok, _} = Zai.update(Repo.reload!(plan), %{"priority" => 50})
    ZaiKeys.reset()
    {resp, _} = call(ctx, "glm-5.3", scenario: "go-invalid")
    assert resp.status == 200
    assert [_, _] = go_requests()
    assert auths(zai_requests()) == ["Bearer " <> @key_a]

    # OpenCode Go was not marked: the next request goes to it first again.
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert auths(go_requests()) == ["Bearer " <> @go_access]
    assert zai_requests() == []
  end

  test "OpenCode Go's polled month at 100% keeps its Go lane out of the lease until the reset; not its credits", ctx do
    go = add_go!(ctx, "b go")
    later = DateTime.add(DateTime.utc_now(), 20 * 86_400, :second) |> DateTime.truncate(:second)
    windows = fn pct ->
      %{"windows" => [%{"window" => "5h", "percent" => 0, "used" => nil, "limit" => nil, "resets_at" => DateTime.to_iso8601(later)},
                      %{"window" => "week", "percent" => 0, "used" => nil, "limit" => nil, "resets_at" => DateTime.to_iso8601(later)},
                      %{"window" => "month", "percent" => pct, "used" => nil, "limit" => nil, "resets_at" => DateTime.to_iso8601(later)}]}
    end

    # Control: a month with room is leased.
    Repo.update!(Ecto.Changeset.change(go, windows: windows.(60)))
    ZaiKeys.reset()
    assert {:ok, %{provider: "opencode-go"}} = ZaiKeys.lease(ctx.user.id, "glm-5.3")

    # Spent month (its week just reset): not leased, and the seat is told the month's reset.
    Repo.update!(Ecto.Changeset.change(go, windows: windows.(100)))
    ZaiKeys.reset()
    assert {:error, {:spent, %{label: "b go", provider: "opencode-go", window: "month", resets_at: ^later}}} =
             ZaiKeys.lease(ctx.user.id, "glm-5.3")

    # The billing lane (OpenCode credits) is not the Go subscription's month.
    prev = Application.get_env(:claudiverse_server, :opencode_billing_models)
    Application.put_env(:claudiverse_server, :opencode_billing_models, ["glm-5.3-billing"])
    on_exit(fn -> if prev, do: Application.put_env(:claudiverse_server, :opencode_billing_models, prev), else: Application.delete_env(:claudiverse_server, :opencode_billing_models) end)
    assert {:ok, %{provider: "opencode-go"}} = ZaiKeys.lease(ctx.user.id, "glm-5.3-billing")

    # Nor is a free model's lane (…-free, served at allowance 0): the spent month leaves it open.
    assert {:ok, %{provider: "opencode-go"}} = ZaiKeys.lease(ctx.user.id, "glm-9-free")

    # The two lanes' marks are their own: a refused free model leaves the Go lane open, and the reverse.
    Repo.update!(Ecto.Changeset.change(go, windows: windows.(60)))
    ZaiKeys.reset()
    ZaiKeys.spent(ctx.user.id, go.id, "allowance", later, "glm-9-free")
    assert {:ok, %{provider: "opencode-go"}} = ZaiKeys.lease(ctx.user.id, "glm-5.3")
    assert {:error, {:spent, _}} = ZaiKeys.lease(ctx.user.id, "glm-9-free")
    ZaiKeys.reset()
    ZaiKeys.spent(ctx.user.id, go.id, "allowance", later, "glm-5.3")
    assert {:ok, %{provider: "opencode-go"}} = ZaiKeys.lease(ctx.user.id, "glm-9-free")
  end

  test "an empty balance is never the credential back first while another names a real reset",
       ctx do
    {:ok, bal} = ctx |> add_key!("a balance", @key_b) |> Zai.set_billing("balance")
    go = add_go!(ctx, "b go")
    ZaiKeys.reset()
    tomorrow = DateTime.add(DateTime.utc_now(), 86_400, :second) |> DateTime.truncate(:second)
    ZaiKeys.spent(ctx.user.id, go.id, "allowance", tomorrow, "glm-5.3")
    # Z.ai's 1113 names no reset: the proxy marks the balance for an hour.
    assert {:error, {:spent, %{label: "b go", provider: "opencode-go", resets_at: ^tomorrow}}} =
             ZaiKeys.spent(ctx.user.id, bal.id, "balance", nil, "glm-5.3")
  end

  test "a spent Vibe credential's 429 names Mistral and its allowance, never the Z.ai Coding Plan", ctx do
    # As a seat saw it 2026-11-28: "usage limit reached on the Z.ai Coding Plan (key "vibe")".
    vibe =
      Repo.insert!(%ClaudiverseServer.Zai.Key{user_id: ctx.user.id, label: "vibe", provider: "vibe", status: "ok",
                                              key: ClaudiverseServer.AnthropicAuths.Vault.encrypt("vibe-session"),
                                              priority: 5, models: ["glm-5.3"]})

    ZaiKeys.reset()
    tomorrow = DateTime.add(DateTime.utc_now(), 86_400, :second) |> DateTime.truncate(:second)
    ZaiKeys.spent(ctx.user.id, vibe.id, "vibe", tomorrow, "glm-5.3")

    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 429
    msg = Jason.decode!(resp.body)["error"]["message"]
    assert msg =~ "Mistral" and msg =~ "$300 Vibe allowance"
    refute msg =~ "Z.ai"
  end

  test "deepseek-v4.1-flash goes to the Go subscription like GLM: prefixed id, only a credential that lists it",
       ctx do
    add_key!(ctx, "z plan", @key_a)
    glm_only = add_go!(ctx, "a glm only", access: "st_TESTACCESS_glmonly")
    {:ok, _} = Zai.update(Repo.reload!(glm_only), %{"models" => ["glm-5.3"]})
    plus = add_go!(ctx, "b go plus")
    {:ok, _} = Zai.update(Repo.reload!(plus), %{"models" => ["glm-5.3", "deepseek-v4.1-flash"]})
    ZaiKeys.reset()

    {resp, _} = call(ctx, "deepseek-v4.1-flash")
    assert resp.status == 200
    assert zai_requests() == []
    assert [g] = go_requests()
    assert auths([g]) == ["Bearer " <> @go_access], "the credential without DeepSeek in its list is passed over"
    assert %{"model" => "opencode-go/deepseek-v4.1-flash"} = Jason.decode!(g.body)
  end

  describe "billing mode (:opencode_billing_models set)" do
    setup do
      Application.put_env(:claudiverse_server, :opencode_billing_models, ["deepseek-v4.1-flash"])
      on_exit(fn -> Application.delete_env(:claudiverse_server, :opencode_billing_models) end)
    end

  test "a billing-mode model goes to OpenCode bare, to any OpenCode credential, never Z.ai",
       ctx do
    add_key!(ctx, "z plan", @key_a)
    go = add_go!(ctx, "go")
    {:ok, _} = Zai.update(Repo.reload!(go), %{"models" => ["glm-5.3"]})
    ZaiKeys.reset()
    {resp, _} = call(ctx, "deepseek-v4.1-flash")
    assert resp.status == 200
    assert zai_requests() == []
    assert [g] = go_requests()
    assert %{"model" => "deepseek-v4.1-flash"} = Jason.decode!(g.body)
  end

  test "billing mode: a credential without credits (402) falls through, and its Go lane is not marked",
       ctx do
    :persistent_term.put({__MODULE__.Upstream, :go_valid}, [
      "st_TESTACCESS_poor" | :persistent_term.get({__MODULE__.Upstream, :go_valid})
    ])

    add_go!(ctx, "a poor", access: "st_TESTACCESS_poor")
    add_go!(ctx, "b rich")
    {resp, _} = call(ctx, "deepseek-v4.1-flash", scenario: "go-poor")
    assert resp.status == 200
    assert auths(go_requests()) == ["Bearer st_TESTACCESS_poor", "Bearer " <> @go_access]

    # Its credits stay marked: the next billing request goes straight to the other.
    {resp, _} = call(ctx, "deepseek-v4.1-flash", scenario: "go-poor")
    assert resp.status == 200
    assert auths(go_requests()) == ["Bearer " <> @go_access]

    # Its Go subscription is a separate lane: a GLM request still takes it first.
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert auths(go_requests()) == ["Bearer st_TESTACCESS_poor"]
  end
  end

  test "a Mistral model goes to the LiteLLM gateway with its key, [1m] off; never Z.ai or OpenCode",
       ctx do
    add_key!(ctx, "z plan", @key_a)
    add_go!(ctx, "go")
    Application.put_env(:claudiverse_server, :litellm_url, ctx.up <> "/litellm")
    Application.put_env(:claudiverse_server, :litellm_key, "sk-litellm-TEST")

    on_exit(fn ->
      Application.delete_env(:claudiverse_server, :litellm_url)
      Application.delete_env(:claudiverse_server, :litellm_key)
    end)

    {resp, _} = call(ctx, "mistral-medium-3.5[1m]")
    assert resp.status == 200
    assert [l] = drain(:litellm_saw)
    assert l.path == "/litellm/v1/messages"
    assert header(l.headers, "authorization") == "Bearer sk-litellm-TEST"
    assert %{"model" => "mistral-medium-3.5"} = Jason.decode!(l.body)
    refute Enum.any?(l.headers, fn {k, v} -> k == "x-claudiverse-token" or v =~ @seat_secret end)
    assert zai_requests() == [] and go_requests() == [] and anthropic_requests() == []
  end

  defp litellm!(_ctx) do
    up = :persistent_term.get({__MODULE__, :up})
    Application.put_env(:claudiverse_server, :litellm_url, up <> "/litellm")
    Application.put_env(:claudiverse_server, :litellm_key, "sk-litellm-TEST")

    on_exit(fn ->
      Application.delete_env(:claudiverse_server, :litellm_url)
      Application.delete_env(:claudiverse_server, :litellm_key)
    end)
  end

  test "the Mistral credential: after Go, before a balance; glm-5.3 and DeepSeek go to its hosted names",
       ctx do
    :persistent_term.put({__MODULE__, :up}, ctx.up)
    litellm!(ctx)
    {:ok, _} = Zai.add_mistral(ctx.user.id, "mistral")
    ZaiKeys.reset()

    assert [
             %{provider: "mistral", models: ["glm-5.3", "glm-5.3-flash", "deepseek-v4.1-flash"]} =
               m
           ] = Zai.list(ctx.user.id)

    assert Zai.priority(m) == 25

    {resp, _} = call(ctx, "glm-5.3[1m]")
    assert resp.status == 200
    assert [l] = drain(:litellm_saw)
    assert %{"model" => "mistral-glm-5.3"} = Jason.decode!(l.body)
    assert header(l.headers, "authorization") == "Bearer sk-litellm-TEST"

    {resp, _} = call(ctx, "deepseek-v4.1-flash")
    assert resp.status == 200
    assert [l] = drain(:litellm_saw)
    assert %{"model" => "mistral-deepseek-v4.1-flash"} = Jason.decode!(l.body)

    # glm-5.4 is not one it serves.
    {resp, _} = call(ctx, "glm-5.4")
    assert resp.status == 403
    assert drain(:litellm_saw) == []
  end

  test "a Mistral credential whose API allowance (\"month\") reads 100% is skipped until its reset; a full Vibe allowance does not stop it",
       ctx do
    :persistent_term.put({__MODULE__, :up}, ctx.up)
    litellm!(ctx)
    {:ok, m} = Zai.add_mistral(ctx.user.id, "mistral")
    {:ok, _} = ctx |> add_key!("z balance", @key_b) |> Zai.set_billing("balance")

    set_windows!(m, [
      %{
        "window" => "month",
        "percent" => 100,
        "used" => nil,
        "limit" => nil,
        "resets_at" => iso(DateTime.add(DateTime.utc_now(), 86_400, :second))
      }
    ])

    ZaiKeys.reset()

    {resp, _} = call(ctx, "glm-5.3-flash")
    assert resp.status == 200
    assert drain(:litellm_saw) == []
    assert auths(zai_requests()) == ["Bearer " <> @key_b]

    # Under 100%: it is used, even with the Vibe allowance spent (GLM and
    # DeepSeek on Mistral draw on the API allowance only; MEASURED 2026-11-25).
    later = iso(DateTime.add(DateTime.utc_now(), 86_400, :second))

    set_windows!(m, [
      %{
        "window" => "month",
        "percent" => 99,
        "used" => nil,
        "limit" => nil,
        "resets_at" => later
      },
      %{"window" => "vibe", "percent" => 100, "used" => nil, "limit" => nil, "resets_at" => later}
    ])

    ZaiKeys.reset()
    {resp, _} = call(ctx, "glm-5.3-flash")
    assert resp.status == 200
    assert [_] = drain(:litellm_saw)
  end

  test "the Vibe credential with its own allowance (\"vibe\") at 100% is skipped; the API one (\"month\") does not stop it",
       ctx do
    prev = Application.get_env(:claudiverse_server, :mistral_api_url)
    Application.put_env(:claudiverse_server, :mistral_api_url, ctx.up <> "/mistral-vibe")

    on_exit(fn ->
      if prev,
        do: Application.put_env(:claudiverse_server, :mistral_api_url, prev),
        else: Application.delete_env(:claudiverse_server, :mistral_api_url)
    end)

    {:ok, vibe} = Zai.add_vibe(ctx.user.id, "vibe", fresh_vibe_bundle())
    {:ok, vibe} = Zai.update(vibe, %{"priority" => 1})
    add_key!(ctx, "plan", @key_a)
    later = iso(DateTime.add(DateTime.utc_now(), 86_400, :second))

    window = fn name, pct ->
      %{"window" => name, "percent" => pct, "used" => nil, "limit" => nil, "resets_at" => later}
    end

    # Its $300 allowance spent: not leased, the plan key answers, Mistral is not asked.
    set_windows!(vibe, [window.("vibe", 100), window.("month", 10)])
    ZaiKeys.reset()
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert drain(:vibe_saw) == []
    assert auths(zai_requests()) == ["Bearer " <> @key_a]

    # Control: the API allowance spent and the Vibe one not: Vibe is leased
    # (the mock refuses it with a 422, and the plan key answers).
    set_windows!(vibe, [window.("vibe", 99), window.("month", 100)])
    ZaiKeys.reset()
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [_] = drain(:vibe_saw)
  end

  test "OpenCode Go's opaque 400 skips every Go account: the request goes to the next provider, not Go again",
       ctx do
    :persistent_term.put({__MODULE__, :up}, ctx.up)
    litellm!(ctx)
    add_go!(ctx, "a go")
    add_go!(ctx, "b go")
    {:ok, _} = Zai.add_mistral(ctx.user.id, "mistral")
    ZaiKeys.reset()

    {resp, _} = call(ctx, "glm-5.3", scenario: "go-invalid")
    assert resp.status == 200
    # One Go account, once on its own route and once on another; then Mistral.
    assert length(go_requests()) == 2
    assert [l] = drain(:litellm_saw)
    assert %{"model" => "mistral-glm-5.3"} = Jason.decode!(l.body)
  end

  test "the Mistral credential's 429 passes the request on to the next credential", ctx do
    :persistent_term.put({__MODULE__, :up}, ctx.up)
    litellm!(ctx)
    {:ok, _} = Zai.add_mistral(ctx.user.id, "mistral")
    {:ok, _} = ctx |> add_key!("z balance", @key_b) |> Zai.set_billing("balance")
    ZaiKeys.reset()

    {resp, _} = call(ctx, "glm-5.3", scenario: "mistral-spent")
    assert resp.status == 200
    assert [_] = drain(:litellm_saw)
    assert auths(zai_requests()) == ["Bearer " <> @key_b]
  end

  test "a broken Vibe credential in front never reaches the seat: the next credential answers",
       ctx do
    # MEASURED live 2026-11-26: a vibe credential at priority 2 failed (a fresh
    # sign-in has no tenant) and the seat was refused with a 403 "run /login".
    prev = Application.get_env(:claudiverse_server, :mistral_api_url)
    Application.put_env(:claudiverse_server, :mistral_api_url, "http://127.0.0.1:1")

    on_exit(fn ->
      if prev,
        do: Application.put_env(:claudiverse_server, :mistral_api_url, prev),
        else: Application.delete_env(:claudiverse_server, :mistral_api_url)
    end)

    bundle = %{
      "issuer" => "http://127.0.0.1:1",
      "client_id" => "c",
      "refresh_token" => "rt",
      "id_token" => "x.y.z",
      "id_token_expires_at" => System.os_time(:second) + 600,
      "tenant" => %{}
    }

    {:ok, vibe} = Zai.add_vibe(ctx.user.id, "vibe", bundle)
    {:ok, _} = Zai.update(vibe, %{"priority" => 1})
    add_key!(ctx, "plan", @key_a)
    ZaiKeys.reset()

    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert auths(zai_requests()) == ["Bearer " <> @key_a]

    # Left alone afterwards: the next request does not try it again.
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
  end

  test "a Vibe request Mistral rejects (422) is answered elsewhere and does not bench the credential",
       ctx do
    # MEASURED live 2026-11-26: one 422 about a request's shape benched the
    # credential for an hour, for every seat.
    prev = Application.get_env(:claudiverse_server, :mistral_api_url)
    Application.put_env(:claudiverse_server, :mistral_api_url, ctx.up <> "/mistral-vibe")

    on_exit(fn ->
      if prev,
        do: Application.put_env(:claudiverse_server, :mistral_api_url, prev),
        else: Application.delete_env(:claudiverse_server, :mistral_api_url)
    end)

    bundle = %{
      "issuer" => "http://127.0.0.1:1",
      "client_id" => "c",
      "refresh_token" => "rt",
      "id_token" => "x.y.z",
      "id_token_expires_at" => System.os_time(:second) + 600,
      "tenant" => %{"organization_id" => "org", "workspace_id" => "ws"}
    }

    {:ok, vibe} = Zai.add_vibe(ctx.user.id, "vibe", bundle)
    {:ok, _} = Zai.update(vibe, %{"priority" => 1})
    add_key!(ctx, "plan", @key_a)
    ZaiKeys.reset()

    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [_] = drain(:vibe_saw)
    assert auths(zai_requests()) == ["Bearer " <> @key_a]

    # Not benched: the next request asks Vibe again.
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [_] = drain(:vibe_saw)
  end

  test "a turn Vibe answers is mirrored and settles idle, streaming or not", ctx do
    # Until 2026-11-26 the Vibe success path never told the observer the
    # request ended: the seat counted it in flight and read busy for good.
    prev = Application.get_env(:claudiverse_server, :mistral_api_url)
    Application.put_env(:claudiverse_server, :mistral_api_url, ctx.up <> "/mistral-vibe")
    :persistent_term.put({:proxy_glm_test, :vibe_answers}, true)

    on_exit(fn ->
      :persistent_term.erase({:proxy_glm_test, :vibe_answers})

      if prev,
        do: Application.put_env(:claudiverse_server, :mistral_api_url, prev),
        else: Application.delete_env(:claudiverse_server, :mistral_api_url)
    end)

    {:ok, vibe} = Zai.add_vibe(ctx.user.id, "vibe", fresh_vibe_bundle())
    {:ok, _} = Zai.update(vibe, %{"priority" => 1})
    ZaiKeys.reset()

    {resp, _} = call(ctx, "glm-5.3", sid: "s-vibe-obs")
    assert resp.status == 200
    # Bandit compresses a send_resp answer for a client that accepts it
    # (Claude Code sends gzip, deflate, br, zstd): zstd on OTP 28, else gzip.
    body =
      case header(resp.headers, "content-encoding") do
        "zstd" -> resp.body |> :zstd.decompress() |> IO.iodata_to_binary()
        "gzip" -> :zlib.gunzip(resp.body)
        _ -> resp.body
      end

    assert body =~ "vibe-marker answer", "control: Vibe answered it, nothing else"
    assert [_] = drain(:vibe_saw)
    assert zai_requests() == []

    session =
      eventually(fn ->
        Repo.one(from s in Session, where: s.claude_session_id == "proxy:s-vibe-obs")
      end)

    types = fn ->
      Repo.all(from m in Message, where: m.session_id == ^session.id, order_by: m.sequence)
      |> Enum.map(& &1.payload["type"])
    end

    assert eventually(fn -> "idle" in types.() end), "the seat settles idle: #{inspect(types.())}"
    st = Enum.find(Observer.status(), &(&1.claude_session_id == "s-vibe-obs"))
    assert st.model == "glm-5.3"
  end

  test "a Vibe 429 benches it only as long as Mistral's retry-after, not an hour", ctx do
    prev = Application.get_env(:claudiverse_server, :mistral_api_url)
    Application.put_env(:claudiverse_server, :mistral_api_url, ctx.up <> "/mistral-vibe")

    on_exit(fn ->
      :persistent_term.erase({:proxy_glm_test, :vibe_answers})

      if prev,
        do: Application.put_env(:claudiverse_server, :mistral_api_url, prev),
        else: Application.delete_env(:claudiverse_server, :mistral_api_url)
    end)

    {:ok, vibe} = Zai.add_vibe(ctx.user.id, "vibe", fresh_vibe_bundle())
    {:ok, _} = Zai.update(vibe, %{"priority" => 1})
    add_key!(ctx, "plan", @key_a)
    ZaiKeys.reset()

    # retry-after: 1 — the plan key answers this one; a second later Vibe is asked again.
    :persistent_term.put({:proxy_glm_test, :vibe_answers}, {429, "1"})
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [_] = drain(:vibe_saw)
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert drain(:vibe_saw) == [], "benched within its retry-after"
    Process.sleep(1_200)
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [_] = drain(:vibe_saw), "asked again once the retry-after passed"

    # Control: no retry-after — still benched after the same wait (a minute by default).
    :persistent_term.put({:proxy_glm_test, :vibe_answers}, {429, nil})
    ZaiKeys.reset()
    {_, _} = call(ctx, "glm-5.3")
    assert [_] = drain(:vibe_saw)
    Process.sleep(1_200)
    {_, _} = call(ctx, "glm-5.3")
    assert drain(:vibe_saw) == []
  end

  # Mistral's short rate limit (429 rate_limited, code 1300; MEASURED
  # 2026-12-07) is held and retried (ProxyPlug.ask_holding/6). The script is
  # the Upstream's {:seq, _}; the hold and the backoff are set short.
  defp vibe_script!(ctx, answers, hold_ms) do
    keys = [:mistral_api_url, :mistral_rate_hold_ms, :mistral_rate_backoff_ms]
    prev = for k <- keys, do: {k, Application.get_env(:claudiverse_server, k)}
    Application.put_env(:claudiverse_server, :mistral_api_url, ctx.up <> "/mistral-vibe")
    Application.put_env(:claudiverse_server, :mistral_rate_hold_ms, hold_ms)
    Application.put_env(:claudiverse_server, :mistral_rate_backoff_ms, 50)
    {:ok, script} = Agent.start_link(fn -> answers end)
    :persistent_term.put({:proxy_glm_test, :vibe_answers}, {:seq, script})

    on_exit(fn ->
      :persistent_term.erase({:proxy_glm_test, :vibe_answers})

      for {k, v} <- prev,
          do: if(v, do: Application.put_env(:claudiverse_server, k, v), else: Application.delete_env(:claudiverse_server, k))
    end)

    {:ok, vibe} = Zai.add_vibe(ctx.user.id, "vibe", fresh_vibe_bundle())
    {:ok, _} = Zai.update(vibe, %{"priority" => 1})
    ZaiKeys.reset()
    script
  end

  defp rescript!(script, answers), do: Agent.update(script, fn _ -> answers end)

  defp seconds_until(%DateTime{} = at), do: DateTime.diff(at, DateTime.utc_now(), :millisecond) / 1000

  test "Mistral's short rate limit (1300) is held and retried on the SAME credential, which other requests keep using",
       ctx do
    vibe_script!(ctx, [{:short, "1"}, {:short, nil}, :ok], 5_000)
    add_key!(ctx, "plan", @key_a)
    ZaiKeys.reset()

    seat = Task.async(fn -> call(ctx, "glm-5.3") end)
    assert_receive {:vibe_saw, first}, 5_000
    # Held, not marked: another request's lease still gets Vibe meanwhile.
    assert {:ok, %{label: "vibe"}} = ZaiKeys.lease(ctx.user.id, "glm-5.3")

    {resp, _} = Task.await(seat, 10_000)
    assert resp.status == 200
    assert [second, third] = drain(:vibe_saw)
    # The first wait is Mistral's Retry-After (1 s); the next, without one, the backoff (2 x 50 ms here).
    assert second.at - first.at >= 1_000
    assert third.at - second.at >= 100 and third.at - second.at < 1_000
    assert zai_requests() == [], "never moved to the next credential"
    assert {:ok, %{label: "vibe"}} = ZaiKeys.lease(ctx.user.id, "glm-5.3")

    # One row per upstream answer, as for any other 429: the two held, then the answer.
    assert [
             %{account: "vibe", status: 429, error: "short rate limit, held " <> _},
             %{account: "vibe", status: 429, error: "short rate limit, held " <> _},
             %{account: "vibe", status: 200, error: nil}
           ] = usage_rows()
  end

  test "a short rate limit that outlasts the hold falls back, marking the credential seconds, not a minute", ctx do
    script = vibe_script!(ctx, [{:short, nil}], 300)

    # Nothing after Vibe: held 50 + 100 + the 150 ms left, then refused as a
    # rate limit Claude Code waits out, not as a spent allowance.
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 429
    assert length(drain(:vibe_saw)) == 4
    assert %{"error" => %{"type" => "rate_limit_error", "message" => msg}} = Jason.decode!(resp.body)
    assert msg =~ "Mistral's short rate limit on credential \"vibe\""
    assert msg =~ ~r"held this request 0\.3 s and retried"
    refute msg =~ "usage limit reached"
    retry = resp.headers |> header("retry-after") |> String.to_integer()
    assert retry in 1..10
    assert header(resp.headers, "x-should-retry") == nil

    # Marked at most ten seconds (Mistral gave no Retry-After), window "rate".
    assert {:error, {:spent, %{label: "vibe", window: "rate", resets_at: until}}} = ZaiKeys.lease(ctx.user.id, "glm-5.3")
    assert seconds_until(until) > 5 and seconds_until(until) <= 10

    # A Retry-After longer than what is left of the hold: not held at all, the
    # request goes on to the next credential as before, Vibe marked as long
    # as Mistral said (1 s) and leased again after it.
    ZaiKeys.reset()
    add_key!(ctx, "plan", @key_a)
    ZaiKeys.reset()
    rescript!(script, [{:short, "1"}, :ok])
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [_] = drain(:vibe_saw)
    assert auths(zai_requests()) == ["Bearer " <> @key_a]
    assert {:ok, %{label: "plan"}} = ZaiKeys.lease(ctx.user.id, "glm-5.3")
    Process.sleep(1_100)
    assert {:ok, %{label: "vibe"}} = ZaiKeys.lease(ctx.user.id, "glm-5.3")
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [_] = drain(:vibe_saw)
    assert zai_requests() == []
  end

  test "control: a spent allowance (402) and any other 429 are not held, and are marked as before", ctx do
    script = vibe_script!(ctx, [{:plain, nil}], 5_000)

    # Any 429 that is not the short rate limit: one ask, marked a minute, worded as before.
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 429
    assert [_] = drain(:vibe_saw)
    assert %{"error" => %{"message" => msg}} = Jason.decode!(resp.body)
    assert msg =~ ~s[usage limit reached on Mistral (credential "vibe", window ?)]
    assert {:error, {:spent, %{label: "vibe", window: nil, resets_at: until}}} = ZaiKeys.lease(ctx.user.id, "glm-5.3")
    assert seconds_until(until) > 55

    # The Vibe allowance spent (402): one ask, window "vibe", the default hour.
    ZaiKeys.reset()
    rescript!(script, [:spent])
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 429
    assert [_] = drain(:vibe_saw)
    assert %{"error" => %{"message" => msg}} = Jason.decode!(resp.body)
    assert msg =~ "$300 Vibe allowance"
    assert header(resp.headers, "x-should-retry") == "false"
    assert {:error, {:spent, %{window: "vibe", resets_at: until}}} = ZaiKeys.lease(ctx.user.id, "glm-5.3")
    assert seconds_until(until) > 3_500

    # Positive control, same setup: the short rate limit IS held (more than one ask).
    ZaiKeys.reset()
    rescript!(script, [{:short, nil}, :ok])
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [_, _] = drain(:vibe_saw)
  end

  test "an expired Vibe session whose issuer cannot be reached falls through, never a 500", ctx do
    # Until 2026-11-26 discovery raised, so a refresh during an issuer outage
    # gave the seat a 500 and nothing after Vibe was tried.
    bundle =
      Map.merge(fresh_vibe_bundle(), %{
        "id_token_expires_at" => System.os_time(:second) - 60,
        "expires_at" => System.os_time(:second) - 60
      })

    {:ok, vibe} = Zai.add_vibe(ctx.user.id, "vibe", bundle)
    {:ok, _} = Zai.update(vibe, %{"priority" => 1})
    add_key!(ctx, "plan", @key_a)
    ZaiKeys.reset()

    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert auths(zai_requests()) == ["Bearer " <> @key_a]

    assert %{status: "error", last_error: "the issuer could not be reached" <> _} =
             Repo.reload!(vibe)
  end

  test "a Vibe credential's allowances are read with ITS OWN session, not the server's API key", ctx do
    # Until 2026-11-27 Zai.check read every Vibe credential's windows with the
    # server's CV_MISTRAL_API_KEY: one account's spend for all of them.
    prev = Application.get_env(:claudiverse_server, :mistral_api_url)
    prev_key = Application.get_env(:claudiverse_server, :mistral_api_key)
    Application.put_env(:claudiverse_server, :mistral_api_url, ctx.up <> "/mistral-vibe")
    Application.put_env(:claudiverse_server, :mistral_api_key, "sk-server-api-key")

    on_exit(fn ->
      if prev, do: Application.put_env(:claudiverse_server, :mistral_api_url, prev), else: Application.delete_env(:claudiverse_server, :mistral_api_url)
      if prev_key, do: Application.put_env(:claudiverse_server, :mistral_api_key, prev_key), else: Application.delete_env(:claudiverse_server, :mistral_api_key)
    end)

    {:ok, vibe} = Zai.add_vibe(ctx.user.id, "vibe-2", fresh_vibe_bundle())
    assert {:ok, row} = Zai.check(vibe)
    assert_received {:budget_asked_with, ["Bearer x.y.z"]}
    refute_received {:budget_asked_with, ["Bearer sk-server-api-key"]}
    windows = Map.new(row.windows["windows"], &{&1["window"], &1["percent"]})
    assert windows == %{"month" => 3, "vibe" => 42}

    # Control: the API key's own read (the Mistral credential) still sees ITS account.
    assert {:ok, [%{"window" => "month", "percent" => 55}, %{"window" => "vibe", "percent" => 7}]} =
             ClaudiverseServer.Proxy.Mistral.budget()
  end

  test "a mistral credential with its OWN API key goes straight to Mistral with that key, and reads its own allowance",
       ctx do
    # 2026-11-27: a second Mistral account's $30 API allowance, beside the
    # server's LiteLLM key. Not LiteLLM; the key it carries, the Vibe translator.
    :persistent_term.put({__MODULE__, :up}, ctx.up)
    litellm!(ctx)
    prev = Application.get_env(:claudiverse_server, :mistral_api_url)
    Application.put_env(:claudiverse_server, :mistral_api_url, ctx.up <> "/mistral-vibe")
    :persistent_term.put({:proxy_glm_test, :vibe_answers}, true)

    on_exit(fn ->
      :persistent_term.erase({:proxy_glm_test, :vibe_answers})
      if prev, do: Application.put_env(:claudiverse_server, :mistral_api_url, prev), else: Application.delete_env(:claudiverse_server, :mistral_api_url)
    end)

    {:ok, m} = Zai.add_mistral(ctx.user.id, "mistral-2", "sk-acct2-OWNKEY")
    # Its own key reaches Mistral's API-key scope, which serves zai-glm-5-4.
    assert "glm-5.4" in m.models
    {:ok, _} = Zai.update(m, %{"priority" => 1})
    ZaiKeys.reset()

    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [seen] = drain(:vibe_saw)
    assert header(seen.headers, "authorization") == "Bearer sk-acct2-OWNKEY"
    sent = Jason.decode!(seen.body)
    assert sent["model"] == "zai-glm-5-3"
    refute Map.has_key?(sent, "metadata"), "no vibe_code routing switch on an API key"
    assert drain(:litellm_saw) == [], "not through LiteLLM"
    refute Jason.encode!(Zai.view(m)) =~ "OWNKEY", "the key is never shown"

    assert {:ok, row} = Zai.check(m)
    assert_received {:budget_asked_with, ["Bearer sk-acct2-OWNKEY"]}
    assert %{"month" => 55} = Map.new(row.windows["windows"], &{&1["window"], &1["percent"]})

    # Control: a mistral credential WITHOUT a key still goes through LiteLLM.
    {:ok, _} = Zai.update(m, %{"priority" => 900})
    {:ok, l} = Zai.add_mistral(ctx.user.id, "mistral-litellm")
    # LiteLLM has no glm-5.4 entry.
    refute "glm-5.4" in l.models
    {:ok, _} = Zai.update(l, %{"priority" => 1})
    ZaiKeys.reset()
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [_] = drain(:litellm_saw)
    assert drain(:vibe_saw) == []
  end

  defp fresh_vibe_bundle do
    %{
      "issuer" => "http://127.0.0.1:1",
      "client_id" => "c",
      "refresh_token" => "rt",
      "id_token" => "x.y.z",
      "id_token_expires_at" => System.os_time(:second) + 600,
      "tenant" => %{"organization_id" => "org", "workspace_id" => "ws"}
    }
  end

  test "a Mistral model with no LiteLLM configured is refused, saying so", ctx do
    {resp, _} = call(ctx, "codestral-latest")
    assert resp.status == 403
    assert resp.body =~ "LiteLLM"
    assert drain(:litellm_saw) == []
  end

  test "a priority overrides the default order until its priority_until", ctx do
    add_key!(ctx, "plan", @key_a)
    go = add_go!(ctx, "go")

    assert Zai.priority(go) == 20 and
             Zai.priority(Repo.one!(from k in Zai.Key, where: k.label == "plan")) == 10

    go =
      patch!(go, %{
        "priority" => 5,
        "priority_until" => iso(DateTime.add(DateTime.utc_now(), 3600, :second))
      })

    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [_] = go_requests()
    assert zai_requests() == []

    # Past its priority_until, the default applies again.
    patch!(go, %{"priority_until" => iso(DateTime.add(DateTime.utc_now(), -60, :second))})
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert go_requests() == []
    assert [_] = zai_requests()

    # null puts it back to the default for good.
    assert %{priority: nil} =
             patch!(Repo.reload!(go), %{"priority" => nil, "priority_until" => nil})
  end

  test "a credential limited to some models serves only those, [1m] matched on the base id",
       ctx do
    add_key!(ctx, "plan", @key_a)
    ctx |> add_go!("go") |> patch!(%{"priority" => 5, "models" => ["glm-5.3"]})

    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [%{body: b}] = go_requests()
    assert Jason.decode!(b)["model"] == "opencode-go/glm-5.3"

    {resp, _} = call(ctx, "glm-5.3[1m]")
    assert resp.status == 200
    assert [%{body: b}] = go_requests()
    assert Jason.decode!(b)["model"] == "opencode-go/glm-5.3"
    assert zai_requests() == []

    {resp, sent} = call(ctx, "glm-5.3-flash")
    assert resp.status == 200
    assert go_requests() == [], "glm-5.3-flash is not one of its models"
    assert [z] = zai_requests()
    assert z.body == sent

    assert Zai.serves?(["glm-5.3"], "glm-5.3[1m]") and Zai.serves?(nil, "glm-4.6") and
             Zai.serves?([], "glm-4.6")

    refute Zai.serves?(["glm-5.3"], "glm-5.3-flash")
  end

  test "a seat pinned to one provider or credential uses only that one, and is never moved to another",
       ctx do
    add_key!(ctx, "a", @key_a)
    add_key!(ctx, "b", @key_b)
    pin = fn v -> [headers: [{"x-claudiverse-glm-provider", v}]] end

    # Pinned to "b" (a label): "a" has the better priority but is never asked.
    {resp, _} = call(ctx, "glm-5.3", pin.("b"))
    assert resp.status == 200
    assert [req] = zai_requests()
    assert header(req.headers, "authorization") == "Bearer " <> @key_b
    # The pin is the proxy's, not Z.ai's.
    assert header(req.headers, "x-claudiverse-glm-provider") == nil

    # Pinned to "a" and "a" is spent: the seat hears so, and "b" is not tried.
    {resp, _} = call(ctx, "glm-5.3", pin.("a") ++ [scenario: "spent"])
    assert resp.status == 429

    assert Enum.map(zai_requests(), &header(&1.headers, "authorization")) -- ["Bearer " <> @key_b] ==
             ["Bearer " <> @key_a]

    # Pinned to a provider this account has no credential of: refused, saying so, nothing asked.
    before = length(zai_requests())
    {resp, _} = call(ctx, "glm-5.3-flash", pin.("vibe"))
    assert resp.status == 403

    assert %{
             "error" => %{
               "message" => "cv-proxy: this seat is pinned to GLM provider \"vibe\"" <> _
             }
           } = Jason.decode!(resp.body)

    assert length(zai_requests()) == before and go_requests() == []
  end

  test "with only credentials that do not serve the model, the request is refused as with none",
       ctx do
    ctx |> add_go!("go") |> patch!(%{"models" => ["glm-5.3"]})
    {resp, _} = call(ctx, "glm-5.3-flash")
    assert resp.status == 403

    assert %{
             "error" => %{
               "message" =>
                 "cv-proxy: GLM models go to Z.ai or OpenCode Go, and no usable credential that serves this model" <>
                   _
             }
           } = Jason.decode!(resp.body)

    assert go_requests() == [] and zai_requests() == []
  end

  # --- what OpenCode Go receives -------------------------------------------------

  test "OpenCode Go gets its model id, the access token twice, its plugin and session headers; the seat's credential stays out",
       ctx do
    add_go!(ctx, "go")
    ua = {"user-agent", "claude-cli/2.1.316 (external, cli)"}
    {resp, sent} = call(ctx, "glm-5.3[1m]", headers: [ua, {"x-api-key", "sk-ant-api03-SEAT-KEY"}])

    assert resp.status == 200
    assert_receive {:upstream_sent, streamed}
    assert resp.body == streamed
    assert [g] = go_requests()
    assert zai_requests() == [] and anthropic_requests() == []

    assert g.path == "/inference/anthropic/v1/messages" and g.query == "beta=true"

    assert g.body ==
             String.replace(sent, ~s("model":"glm-5.3[1m]"), ~s("model":"opencode-go/glm-5.3"))

    assert header(g.headers, "authorization") == "Bearer " <> @go_access
    assert header(g.headers, "x-api-key") == @go_access
    assert header(g.headers, "x-opencode-plugin") == "claudiverse/1.0"
    assert header(g.headers, "x-opencode-session") == "s-glm"
    assert header(g.headers, "user-agent") == elem(ua, 1)

    assert header(g.headers, "anthropic-beta") ==
             "claude-code-20250219,interleaved-thinking-2025-05-14"

    assert header(g.headers, "x-claude-code-session-id") == "s-glm"
    for h <- ~w(x-claudiverse-token accept-encoding), do: refute(header(g.headers, h), h)

    # A session header the seat sent is kept; without Claude Code's session id
    # one is derived from the seat, its title not in it.
    call(ctx, "glm-5.3", headers: [{"x-opencode-session", "seat-own"}])
    assert [g] = go_requests()
    assert header(g.headers, "x-opencode-session") == "seat-own"

    call(ctx, "glm-5.3", sid: nil)
    assert [g] = go_requests()
    assert "cv-" <> derived = header(g.headers, "x-opencode-session")
    assert byte_size(derived) == 32
    refute derived =~ "seat-a"
    call(ctx, "glm-5.3", sid: nil)
    assert [g2] = go_requests()
    assert header(g2.headers, "x-opencode-session") == "cv-" <> derived, "stable for the seat"
  end

  test "count_tokens for a GLM model goes to OpenCode Go when it is first", ctx do
    add_go!(ctx, "go")
    {resp, _} = call(ctx, "glm-5.3", path: "/v1/messages/count_tokens")
    assert resp.status == 200 and Jason.decode!(resp.body) == %{"input_tokens" => 7}
    assert [%{path: "/inference/anthropic/v1/messages/count_tokens"}] = go_requests()
  end

  test "a Claude model takes the Anthropic path with an OpenCode Go credential stored", ctx do
    add_go!(ctx, "go")
    {resp, sent} = call(ctx, "claude-opus-4-6")
    assert resp.status == 200
    assert [a] = anthropic_requests()
    assert a.body == sent and header(a.headers, "authorization") == @seat_secret
    assert go_requests() == [] and console_requests() == []
  end

  # --- refresh -------------------------------------------------------------------

  test "a token within 24 h of its expiry is refreshed first; the rotation is stored and used",
       ctx do
    k = add_go!(ctx, "go", expires_in_s: 3600)
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200

    assert [c] = console_requests()

    assert c.body == %{
             "grant_type" => "refresh_token",
             "refresh_token" => @go_refresh,
             "client_id" => "opencode-console-cli"
           }

    assert header(c.headers, "content-type") == "application/json"
    assert auths(go_requests()) == ["Bearer st_NEW1_rotated_access_token"]

    row = Repo.reload!(k)
    cred = OpencodeGo.credential(row)

    assert cred["access"] == "st_NEW1_rotated_access_token" and
             cred["refresh"] == "rt_NEW1_rotated_refresh_token"

    assert cred["server"] == ctx.up <> "/console" and cred["org_id"] == "org_1"
    assert DateTime.diff(row.expires_at, DateTime.utc_now()) in (30 * 86_400 - 60)..(30 * 86_400)
    assert row.status == "ok"

    # Fresh now: the next request refreshes nothing.
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert console_requests() == []
    assert auths(go_requests()) == ["Bearer st_NEW1_rotated_access_token"]
  end

  test "a token with more than 24 h left is not refreshed, by a request or by the poller's check",
       ctx do
    k = add_go!(ctx, "go", expires_in_s: 2 * 86_400)
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert {:ok, %{status: "ok"}} = Zai.check(k)
    assert console_requests() == []
    assert OpencodeGo.credential(Repo.reload!(k))["refresh"] == @go_refresh
  end

  test "the poller's check refreshes an idle credential that is due", ctx do
    k = add_go!(ctx, "go", expires_in_s: 3600)
    assert {:ok, %{status: "ok"} = row} = Zai.check(k)
    assert [_] = console_requests()
    assert OpencodeGo.credential(row)["refresh"] == "rt_NEW1_rotated_refresh_token"
    assert go_requests() == []
  end

  test "concurrent requests on a due token make ONE refresh, and all use its result", ctx do
    :persistent_term.put({Upstream, :console}, {:slow, 300})
    k = add_go!(ctx, "go", expires_in_s: 3600)

    statuses =
      1..6
      |> Enum.map(fn i ->
        Task.async(fn -> elem(call(ctx, "glm-5.3", sid: "s-par-#{i}"), 0).status end)
      end)
      |> Enum.map(&Task.await(&1, 15_000))

    assert statuses == List.duplicate(200, 6)
    assert [_] = console_requests()
    assert auths(go_requests()) == List.duplicate("Bearer st_NEW1_rotated_access_token", 6)
    assert OpencodeGo.credential(Repo.reload!(k))["refresh"] == "rt_NEW1_rotated_refresh_token"
  end

  test "invalid_grant: the credential is unauthorized, @glm hears once, its access token is used while it lasts",
       ctx do
    s = session_fixture(ctx.user, %{title: "glm-watcher", status: :running})
    {:ok, _} = Router.subscribe("glm-watcher", s.id, ["@glm"])
    :persistent_term.put({Upstream, :console}, :invalid_grant)
    k = add_go!(ctx, "go", expires_in_s: 3600)

    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [_] = console_requests()
    assert auths(go_requests()) == ["Bearer " <> @go_access]
    row = Repo.reload!(k)
    assert row.status == "unauthorized" and row.last_error =~ "invalid_grant"

    assert [%{title: "@glm", text: text}] =
             eventually(fn -> Router.peek("glm-watcher") |> then(&(&1 != [] && &1)) end)

    assert text =~ ~s(OpenCode Go credential "go" can no longer be refreshed)

    # The dead refresh token is not tried again, and nobody hears twice.
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert auths(go_requests()) == ["Bearer " <> @go_access]
    assert {:ok, _} = Zai.check(row)
    assert console_requests() == []
    :sys.get_state(Router)
    assert length(Router.peek("glm-watcher")) == 1

    # Once its access token has expired too, it cannot be used.
    row
    |> Ecto.Changeset.change(
      expires_at: DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)
    )
    |> Repo.update!()

    ZaiKeys.reset()
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 403

    assert %{"error" => %{"type" => "permission_error", "message" => msg}} =
             Jason.decode!(resp.body)

    assert msg =~ ~s(OpenCode Go credential "go" cannot be used) and msg =~ "sign in again"
    assert go_requests() == []
  end

  test "an unauthorized credential sorts after every ok one", ctx do
    add_key!(ctx, "balance", @key_b) |> Zai.set_billing("balance")
    ctx |> add_go!("go") |> Ecto.Changeset.change(status: "unauthorized") |> Repo.update!()
    ZaiKeys.reset()
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert go_requests() == []
    assert auths(zai_requests()) == ["Bearer " <> @key_b]
  end

  test "a 401 from OpenCode Go refreshes once and retries the request", ctx do
    k = add_go!(ctx, "go")
    # The stored access token was revoked: OpenCode refuses it.
    :persistent_term.put({Upstream, :go_valid}, [])
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [_] = console_requests()

    assert auths(go_requests()) == [
             "Bearer " <> @go_access,
             "Bearer st_NEW1_rotated_access_token"
           ]

    assert OpencodeGo.credential(Repo.reload!(k))["access"] == "st_NEW1_rotated_access_token"
  end

  test "an OpenCode Go refusal that a refresh does not cure reaches the seat as a 403, after one refresh",
       ctx do
    add_go!(ctx, "go")
    {resp, _} = call(ctx, "glm-5.3", scenario: "go-403")
    assert resp.status == 403

    assert %{"error" => %{"type" => "permission_error", "message" => msg}} =
             Jason.decode!(resp.body)

    assert msg =~
             ~s|OpenCode Go refused the request on credential "go" (403: Your subscription does not include this model.)|

    assert [_] = console_requests()
    assert length(go_requests()) == 2
  end

  # --- spent ----------------------------------------------------------------------

  test "OpenCode Go's 429: a used-up allowance an hour, a rate limit a minute, a named reset wins" do
    now = ~U[2026-11-18 12:00:00Z]

    assert GoRequest.spent([], ~s({"error":{"message":"Monthly usage limit reached"}}), now) ==
             {"allowance", ~U[2026-11-18 13:00:00Z]}

    assert GoRequest.spent([], ~s({"error":{"message":"Too many requests"}}), now) ==
             {"rate", ~U[2026-11-18 12:01:00Z]}

    # The two answers OpenCode Go has actually sent (2026-11-19, 2026-11-20).
    assert GoRequest.spent(
             [],
             ~s({"type":"error","error":{"type":"GoUsageLimitError","message":"OpenCode Go usage limit reached"}}),
             now
           ) == {"allowance", ~U[2026-11-18 13:00:00Z]}

    assert GoRequest.spent(
             [],
             ~s({"type":"error","error":{"type":"rate_limit_error","message":"Rate limit exceeded. Please try again later."}}),
             now
           ) == {"rate", ~U[2026-11-18 12:01:00Z]}

    assert GoRequest.spent([{"retry-after", "600"}], "{}", now) ==
             {"rate", ~U[2026-11-18 12:10:00Z]}

    assert GoRequest.spent(
             [],
             ~s({"error":{"message":"quota exceeded, resets 2026-11-20T00:00:00Z"}}),
             now
           ) == {"allowance", ~U[2026-11-20 00:00:00Z]}

    assert GoRequest.spent([{"retry-after", "1"}], "{}", now) ==
             {"rate", ~U[2026-11-18 12:01:00Z]},
           "never under a minute"
  end

  test "with every credential spent, OpenCode Go's rate limit reaches the seat as retryable, after a minute's pause",
       ctx do
    add_go!(ctx, "go")
    {resp, _} = call(ctx, "glm-5.3", scenario: "go-busy")
    assert resp.status == 429

    assert header(resp.headers, "x-should-retry") == nil,
           "Claude Code waits and retries a rate limit by itself"

    assert {s, ""} = Integer.parse(header(resp.headers, "retry-after"))
    assert s in 55..60

    assert %{"error" => %{"type" => "rate_limit_error", "message" => msg}} =
             Jason.decode!(resp.body)

    assert msg =~ ~s|OpenCode Go is rate-limiting requests on credential "go"|
    refute msg =~ "usage limit reached"
    assert [_] = go_requests()

    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 429 and header(resp.headers, "retry-after") != nil
    assert go_requests() == [], "left alone for that minute"
  end

  test "with every credential spent, OpenCode Go's used-up allowance reaches the seat as spent: no retry",
       ctx do
    add_go!(ctx, "go")
    {resp, _} = call(ctx, "glm-5.3", scenario: "go-spent")
    assert resp.status == 429 and header(resp.headers, "x-should-retry") == "false"
    assert %{"error" => %{"message" => msg}} = Jason.decode!(resp.body)

    assert msg =~ ~s|usage limit reached on OpenCode Go (credential "go")| and
             msg =~ "limit will reset at"
  end

  test "no OpenCode Go token is in a response, a log line, a stored message or an app's view (with positive controls)",
       ctx do
    s = session_fixture(ctx.user, %{title: "glm-leak-watcher", status: :running})
    {:ok, _} = Router.subscribe("glm-leak-watcher", s.id, ["@glm"])
    k = add_go!(ctx, "go", expires_in_s: 3600)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        responses =
          for sc <- ["text", "go-403", "go-spent", "text"] do
            {resp, _} = call(ctx, "glm-5.3", scenario: sc, sid: "s-go-leak")
            resp
          end

        assert Enum.map(responses, & &1.status) == [200, 403, 429, 429]
        :persistent_term.put({Upstream, :console}, :invalid_grant)

        Repo.reload!(k)
        |> Ecto.Changeset.change(
          expires_at:
            DateTime.utc_now() |> DateTime.add(60, :second) |> DateTime.truncate(:second)
        )
        |> Repo.update!()

        assert {:ok, %{status: "unauthorized"}} = Zai.check(Repo.reload!(k))
        refute inspect(responses) =~ ~r/st_TEST|rt_TEST|st_NEW|rt_NEW/
      end)

    assert log =~ "OpenCode Go refused credential" and log =~ "invalid_grant",
           "control: the log was captured"

    refute log =~ ~r/st_TEST|rt_TEST|st_NEW|rt_NEW/

    assert Enum.any?(go_requests(), &(header(&1.headers, "x-api-key") =~ "st_NEW")),
           "control: the tokens did go to OpenCode"

    stored =
      eventually(fn ->
        (s = Repo.all(from m in Message, select: m.payload) |> Jason.encode!()) =~ "glm-marker" &&
          s
      end)

    refute stored =~ ~r/st_TEST|rt_TEST|st_NEW|rt_NEW/
    view = Jason.encode!(Enum.map(Zai.list(ctx.user.id), &Zai.view/1))
    assert view =~ ~s("provider":"opencode-go"), "control: the view was rendered"
    refute view =~ ~r/st_TEST|rt_TEST|st_NEW|rt_NEW/
    refute inspect(Router.peek("glm-leak-watcher")) =~ ~r/st_|rt_/
    refute inspect(Repo.reload!(k)) =~ ~r/st_TEST|rt_TEST|st_NEW|rt_NEW/
  end

  # --- size-aware routing and the hang guard (Proxy.GlmRoutes, 2026-11-29) -----

  alias ClaudiverseServer.Proxy.GlmRoutes
  alias ClaudiverseServer.Proxy.GlmRoutes.Sample

  defp samples, do: (GlmRoutes.flush(); Repo.all(from s in Sample, order_by: s.id)) |> Enum.map(&Map.take(&1, [:provider, :label, :model, :outcome, :prompt_tokens]))

  defp with_env(key, value) do
    prev = Application.get_env(:claudiverse_server, key)
    Application.put_env(:claudiverse_server, key, value)
    on_exit(fn -> if prev, do: Application.put_env(:claudiverse_server, key, prev), else: Application.delete_env(:claudiverse_server, key) end)
  end

  test "an exchange is recorded: provider, credential, model without [1m], outcome and the answer's prompt size", ctx do
    add_key!(ctx, "plan", @key_a)
    {resp, _} = call(ctx, "glm-5.3[1m]")
    assert resp.status == 200
    assert [%{provider: "zai", label: "plan", model: "glm-5.3", outcome: "ok", prompt_tokens: 10}] = samples()
  end

  test "hang guard: a provider that sends nothing by the first-byte deadline is passed over, not marked spent", ctx do
    with_env(:glm_first_byte_ms, 300)
    plan = add_key!(ctx, "plan", @key_a)
    {:ok, _} = Zai.update(Repo.reload!(plan), %{"priority" => 50})
    add_go!(ctx, "go")
    ZaiKeys.reset()

    started = System.monotonic_time(:millisecond)
    {resp, _} = call(ctx, "glm-5.3", scenario: "go-hang")
    took = System.monotonic_time(:millisecond) - started

    assert resp.status == 200
    assert took < 1_400, "answered after the deadline, not after OpenCode's #{took} ms"
    assert [_] = go_requests()
    assert [_] = zai_requests()
    assert [%{provider: "opencode-go", outcome: "no_first_byte"}, %{provider: "zai", outcome: "ok"}] = samples()

    # Not marked: a prompt it does answer goes to it again first.
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [_] = go_requests()
  end

  test "hang guard with nothing else to try: a 503 overload the seat can retry, naming the provider and the size", ctx do
    with_env(:glm_first_byte_ms, 300)
    add_go!(ctx, "go")
    {resp, _} = call(ctx, "glm-5.3", scenario: "go-hang")
    assert resp.status == 503
    assert %{"error" => %{"type" => "overloaded_error", "message" => msg}} = Jason.decode!(resp.body)
    assert msg =~ "opencode-go" and msg =~ "/compact"
  end

  defp go_first!(ctx) do
    plan = add_key!(ctx, "plan", @key_a)
    {:ok, _} = Zai.update(Repo.reload!(plan), %{"priority" => 50})
    add_go!(ctx, "go")
    ZaiKeys.reset()
  end

  test "size-aware: a provider whose limit is below the prompt's estimate is passed over", ctx do
    go_first!(ctx)
    with_env(:glm_route_seeds, %{{"opencode-go", "glm-5.3"} => 1})
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert go_requests() == []
    assert [_] = zai_requests()
  end

  test "size-aware is an order, not a filter: with every credential that fits spent, one over its limit is tried", ctx do
    # As 2026-11-29 17:09Z: OpenCode Go over its limit, the only other one spent.
    plan = add_key!(ctx, "plan", @key_a)
    {:ok, _} = Zai.update(Repo.reload!(plan), %{"priority" => 50})
    add_go!(ctx, "go")
    ZaiKeys.reset()
    with_env(:glm_route_seeds, %{{"opencode-go", "glm-5.3"} => 1})
    tomorrow = DateTime.add(DateTime.utc_now(), 86_400, :second) |> DateTime.truncate(:second)
    ZaiKeys.spent(ctx.user.id, plan.id, "5h", tomorrow, "glm-5.3")

    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [_] = go_requests()
    assert zai_requests() == []
  end

  test "size-aware control: with no limit known, the priority order stands", ctx do
    go_first!(ctx)
    with_env(:glm_route_seeds, %{})
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [_] = go_requests()
    assert zai_requests() == []
  end

  test "size-aware: a success above a seeded limit shows the seed wrong, and it no longer applies", ctx do
    go_first!(ctx)
    # Served once with nothing in the way (the seed comes after)...
    with_env(:glm_route_seeds, %{})
    assert {%{status: 200}, _} = call(ctx, "glm-5.3")
    assert [_] = go_requests()
    # ...so a seed below that success is ignored.
    with_env(:glm_route_seeds, %{{"opencode-go", "glm-5.3"} => 1})
    GlmRoutes.invalidate()
    assert {%{status: 200}, _} = call(ctx, "glm-5.3")
    assert [_] = go_requests()
  end

  test "size-aware with no credential under the limit: the highest limit is tried rather than refusing", ctx do
    add_go!(ctx, "go")
    with_env(:glm_route_seeds, %{{"opencode-go", "glm-5.3"} => 1})
    GlmRoutes.reset()
    {resp, _} = call(ctx, "glm-5.3")
    assert resp.status == 200
    assert [_] = go_requests()
  end


  # --- keep online, semi cheap (SeatSettings keep_online, Proxy.KeepOnline) -----

  alias ClaudiverseServer.SeatSettings

  @compaction_text "Your task is to create a detailed summary of the conversation so far, paying close attention to the user's explicit requests."

  defp keep_online!(ctx), do: {:ok, _} = SeatSettings.put(ctx.user.id, "seat-a", %{"keep_online" => true})

  # An OpenCode Go credential that serves GLM and DeepSeek, with GLM's limit
  # below any real prompt: GLM is available, but too small for this seat.
  defp go_too_small_for_glm!(ctx) do
    go = add_go!(ctx, "go")
    {:ok, _} = Zai.update(Repo.reload!(go), %{"models" => ["glm-5.3", "deepseek-v4.1-flash"]})
    ZaiKeys.reset()
    with_env(:glm_route_seeds, %{{"opencode-go", "glm-5.3"} => 1})
  end

  test "keep online, too big for GLM: a turn is told 'prompt is too long' in the exact words Claude Code compacts on", ctx do
    keep_online!(ctx)
    go_too_small_for_glm!(ctx)

    {resp, _} = call(ctx, "glm-5.3[1m]")
    assert resp.status == 400
    assert %{"error" => %{"type" => "invalid_request_error", "message" => msg}} = Jason.decode!(resp.body)
    assert msg =~ ~r/^prompt is too long: \d+ tokens > \d+ maximum$/
    assert go_requests() == [] and zai_requests() == [] and anthropic_requests() == []
  end

  test "keep online, too big for GLM: the compaction itself is answered by DeepSeek", ctx do
    keep_online!(ctx)
    go_too_small_for_glm!(ctx)

    {resp, _} = call(ctx, "glm-5.3[1m]", messages: [%{role: "user", content: [%{type: "text", text: @compaction_text}]}])
    assert resp.status == 200
    assert [g] = go_requests()
    assert %{"model" => "opencode-go/deepseek-v4.1-flash"} = Jason.decode!(g.body)
  end

  test "keep online: the same oversized turn again (no compaction came) is answered by DeepSeek", ctx do
    keep_online!(ctx)
    go_too_small_for_glm!(ctx)

    assert {%{status: 400}, _} = call(ctx, "glm-5.3[1m]")
    {resp, _} = call(ctx, "glm-5.3[1m]")
    assert resp.status == 200
    assert [g] = go_requests()
    assert %{"model" => "opencode-go/deepseek-v4.1-flash"} = Jason.decode!(g.body)
  end

  test "keep online, no GLM left: Sonnet 5 on the pool, GLM thinking stripped; GLM again once it is back", ctx do
    keep_online!(ctx)
    plan = add_key!(ctx, "plan", @key_a)
    Repo.insert!(%ClaudiverseServer.AnthropicAuths.AnthropicAuth{
      label: "Work", priority: 10, status: "available", scopes: "user:inference",
      access_token: ClaudiverseServer.AnthropicAuths.Vault.encrypt("TOKEN-POOL"),
      expires_at: DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)
    })
    ClaudiverseServer.Proxy.Credentials.reset()
    tomorrow = DateTime.add(DateTime.utc_now(), 86_400, :second) |> DateTime.truncate(:second)
    ZaiKeys.spent(ctx.user.id, plan.id, "5h", tomorrow, "glm-5.3")

    messages = [
      %{role: "user", content: [%{type: "text", text: "hi"}]},
      %{role: "assistant", content: [%{type: "thinking", thinking: "glm reasoning", signature: "glm-sig"}, %{type: "text", text: "hello"}]},
      %{role: "user", content: [%{type: "text", text: "go on"}]}
    ]

    {resp, _} = call(ctx, "glm-5.3[1m]", messages: messages)
    assert resp.status == 200
    assert zai_requests() == []
    assert [a] = anthropic_requests()
    sent = Jason.decode!(a.body)
    assert sent["model"] == "claude-sonnet-5"
    refute Map.has_key?(sent, "thinking")
    refute a.body =~ "glm reasoning"
    assert header(a.headers, "authorization") == "Bearer TOKEN-POOL"

    # GLM back (the mark gone): the next request is GLM's again.
    ZaiKeys.reset()
    {resp, _} = call(ctx, "glm-5.3[1m]")
    assert resp.status == 200
    assert [_] = zai_requests()
    assert anthropic_requests() == []
  end

  test "keep online off (control): a seat with no GLM left is refused as before, nothing goes to Anthropic", ctx do
    plan = add_key!(ctx, "plan", @key_a)
    tomorrow = DateTime.add(DateTime.utc_now(), 86_400, :second) |> DateTime.truncate(:second)
    ZaiKeys.spent(ctx.user.id, plan.id, "5h", tomorrow, "glm-5.3")
    {resp, _} = call(ctx, "glm-5.3[1m]")
    assert resp.status == 429
    assert anthropic_requests() == []
  end


  # --- usage statistics (UsageStats) -----------------------------------------------

  alias ClaudiverseServer.UsageStats.Record, as: UsageRecord

  defp usage_rows do
    ClaudiverseServer.UsageStats.flush()
    Repo.all(from r in UsageRecord, order_by: r.id)
    |> Enum.map(&Map.take(&1, [:seat, :provider, :account, :model, :input_tokens, :output_tokens, :status, :error]))
  end

  test "a GLM call is recorded for the seat: provider, credential, the model that answered, tokens", ctx do
    add_key!(ctx, "plan", @key_a)
    assert {%{status: 200}, _} = call(ctx, "glm-5.3-flash[1m]")
    assert {%{status: 200}, _} = call(ctx, "glm-5.3[1m]")

    assert [
             %{seat: "seat-a", provider: "zai", account: "plan", model: "glm-5.3-flash", input_tokens: 10, status: 200},
             # Z.ai was sent glm-5.4 for glm-5.3, and that is what answered.
             %{seat: "seat-a", provider: "zai", account: "plan", model: "glm-5.4", status: 200}
           ] = usage_rows()

    # The streamed answer's stop_reason (its message_delta) is kept on the row.
    assert ClaudiverseServer.Repo.all(from r in UsageRecord, select: r.stop_reason) == ["end_turn", "end_turn"]
  end

  test "keep online: Sonnet refusing the converted request hands it to DeepSeek, and the refusal is recorded", ctx do
    keep_online!(ctx)
    plan = add_key!(ctx, "plan", @key_a)
    go = add_go!(ctx, "go")
    {:ok, _} = Zai.update(Repo.reload!(go), %{"models" => ["deepseek-v4.1-flash"]})
    Repo.insert!(%ClaudiverseServer.AnthropicAuths.AnthropicAuth{
      label: "Work", priority: 10, status: "available", scopes: "user:inference",
      access_token: ClaudiverseServer.AnthropicAuths.Vault.encrypt("TOKEN-POOL"),
      expires_at: DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)
    })
    ClaudiverseServer.Proxy.Credentials.reset()
    ZaiKeys.reset()
    tomorrow = DateTime.add(DateTime.utc_now(), 86_400, :second) |> DateTime.truncate(:second)
    ZaiKeys.spent(ctx.user.id, plan.id, "5h", tomorrow, "glm-5.3")

    {resp, _} = call(ctx, "glm-5.3[1m]", scenario: "sonnet-400")
    assert resp.status == 200
    assert [a] = anthropic_requests()
    assert %{"model" => "claude-sonnet-5"} = Jason.decode!(a.body)
    assert [g] = go_requests()
    assert %{"model" => "opencode-go/deepseek-v4.1-flash"} = Jason.decode!(g.body)

    rows = usage_rows()
    assert %{provider: "anthropic", account: "Work", status: 400, error: "messages.1.content.0.type: Expected" <> _} =
             Enum.find(rows, &(&1.provider == "anthropic"))
    assert %{provider: "opencode-go", model: "deepseek-v4.1-flash", status: 200} = Enum.find(rows, &(&1.provider == "opencode-go"))
  end

end
