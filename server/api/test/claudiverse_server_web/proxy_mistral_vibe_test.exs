defmodule ClaudiverseServer.Proxy.MistralVibeTest.Issuer do
  @moduledoc false
  # Stands in for the OIDC issuer: discovery, and a refresh-token grant that
  # ROTATES (rt-old -> rt-new; anything else is invalid_grant, as a reused
  # refresh token is). Each grant is reported to the test.
  import Plug.Conn

  def init(opts), do: opts

  def call(%{request_path: "/.well-known/openid-configuration"} = conn, _) do
    base = "http://127.0.0.1:#{conn.port}"
    send_json(conn, 200, %{"issuer" => base, "token_endpoint" => base <> "/oauth2/token"})
  end

  def call(%{request_path: "/oauth2/token"} = conn, _) do
    {:ok, body, conn} = read_body(conn)
    params = URI.decode_query(body)
    send(:persistent_term.get({__MODULE__, :owner}), {:grant, params})

    case params do
      %{"grant_type" => "refresh_token", "refresh_token" => "rt-old"} ->
        exp = System.os_time(:second) + 900

        jwt =
          Enum.map_join([%{"alg" => "none"}, %{"exp" => exp}, "sig"], ".", fn
            m when is_map(m) -> Base.url_encode64(Jason.encode!(m), padding: false)
            sig -> sig
          end)

        send_json(conn, 200, %{
          "id_token" => jwt,
          "access_token" => "at-SECRET-new",
          "refresh_token" => "rt-new",
          "expires_in" => 3600
        })

      _ ->
        send_json(conn, 400, %{
          "error" => "invalid_grant",
          "error_description" => "The refresh token is invalid, expired or revoked"
        })
    end
  end

  defp send_json(conn, status, map),
    do: conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(map))
end

defmodule ClaudiverseServer.Proxy.MistralVibeTest.Mistral do
  @moduledoc false
  # Stands in for api.mistral.ai: answers a completion whose text is what the
  # request looked like, so the test reads back exactly what went upstream.
  import Plug.Conn

  def init(opts), do: opts

  def call(%{request_path: "/v1/users/me/workspaces"} = conn, _opts) do
    send(
      :persistent_term.get({__MODULE__, :owner}, self()),
      {:workspaces_asked, get_req_header(conn, "authorization")}
    )

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(
      200,
      Jason.encode!(%{"workspaces" => [%{"id" => "ws-found", "organization_id" => "org-found"}]})
    )
  end

  def call(conn, _opts) do
    {:ok, body, conn} = read_body(conn)

    seen = %{
      "path" => conn.request_path,
      "headers" => Map.new(conn.req_headers),
      "body" => Jason.decode!(body)
    }

    answer = %{
      "id" => "cmpl-1",
      "choices" => [
        %{"finish_reason" => "stop", "message" => %{"content" => Jason.encode!(seen)}}
      ],
      "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 2}
    }

    conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(answer))
  end
end

defmodule ClaudiverseServer.Proxy.MistralVibeTest do
  @moduledoc """
  The Vibe credential's measured behaviours, unit-level: the call_source
  switch on every outgoing body (THE billing switch), the tenant headers,
  and the non-streaming answer translation.
  """

  use ClaudiverseServer.DataCase, async: false

  alias ClaudiverseServer.Proxy.MistralVibe
  alias ClaudiverseServer.Proxy.ZaiKeys
  alias ClaudiverseServer.Repo
  alias ClaudiverseServer.Zai.Key

  test "a spent Mistral credential's message names the allowance its window is" do
    # Until 2026-11-27 the API allowance ("month") was called "the Vibe plan's".
    assert ClaudiverseServer.Proxy.Mistral.spent_message("k", "month", nil) =~ "$30 API allowance"
    assert ClaudiverseServer.Proxy.Mistral.spent_message("k", "vibe", nil) =~ "$300 Vibe allowance"
  end

  test "only Mistral's short rate limit (rate_limited / 1300) reads as one" do
    # MEASURED 2026-12-07.
    assert MistralVibe.rate_limited?(~s({"object":"error","message":"Rate limit exceeded","type":"rate_limited","param":null,"code":"1300"}))
    assert MistralVibe.rate_limited?(~s({"error":{"type":"rate_limited"}}))
    refute MistralVibe.rate_limited?(~s({"message":"Requests rate limit exceeded"}))
    refute MistralVibe.rate_limited?(~s({"object":"error","type":"payment_required","code":"3505"}))
    refute MistralVibe.rate_limited?("not json")
    # Its message is never read as a spent allowance (agent/tools/cv-quota.mjs).
    refute ClaudiverseServer.Proxy.Mistral.spent_message("k", "rate", nil, 45.0) =~ "usage limit reached"
  end

  describe "body/2" do
    test "carries metadata.call_source: vibe_code on every body" do
      b = MistralVibe.body(%{"messages" => []}, "glm-5.3")
      assert b["metadata"]["call_source"] == "vibe_code"
    end

    test "keeps a session_id the caller sent, mints one otherwise" do
      with_sid = MistralVibe.body(%{"metadata" => %{"session_id" => "s-1"}}, "glm-5.3")
      assert with_sid["metadata"]["session_id"] == "s-1"

      fresh = MistralVibe.body(%{}, "glm-5.3")
      assert is_binary(fresh["metadata"]["session_id"]) and fresh["metadata"]["session_id"] != ""
    end

    # Until 2026-11-26 every Claude Code request got a fresh UUID: Mistral's
    # x-affinity (its prompt cache's routing) changed on every turn.
    test "a conversation's turns carry ONE affinity id; another conversation another" do
      uid = Jason.encode!(%{"device_id" => "d", "account_uuid" => "acct", "session_id" => "cc-sess-1"})
      cc = fn msgs -> MistralVibe.body(%{"metadata" => %{"user_id" => uid}, "messages" => msgs}, "glm-5.3") end
      assert cc.([%{"role" => "user", "content" => "a"}])["metadata"]["session_id"] == "cc-sess-1"

      # No session id anywhere: the opening decides, so turn 1 and turn 3 agree.
      turn = fn msgs -> MistralVibe.body(%{"system" => "sys", "messages" => msgs}, "glm-5.3")["metadata"]["session_id"] end
      first = [%{"role" => "user", "content" => "hello"}]
      t1 = turn.(first)
      t3 = turn.(first ++ [%{"role" => "assistant", "content" => "hi"}, %{"role" => "user", "content" => "more"}])
      assert t1 == t3
      assert t1 =~ ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
      refute turn.([%{"role" => "user", "content" => "another chat"}]) == t1
    end

    test "Mistral gets only the routing metadata, never Claude Code's account or device id" do
      uid = Jason.encode!(%{"device_id" => "dev-x", "account_uuid" => "acct-x"})
      b = MistralVibe.body(%{"metadata" => %{"user_id" => uid}, "messages" => []}, "glm-5.3")
      assert Map.keys(b["metadata"]) |> Enum.sort() == ["call_source", "session_id"]
      refute Jason.encode!(b) =~ "acct-x"
      refute Jason.encode!(b) =~ "dev-x"
    end

    test "strips the [1m] suffix and maps to Mistral's hosted id" do
      b = MistralVibe.body(%{}, "glm-5.3[1m]")
      assert b["model"] == "zai-glm-5-3"

      assert MistralVibe.body(%{}, "glm-5.3-flash")["model"] == "zai-glm-5-3-flash"
      assert MistralVibe.body(%{}, "glm-5.4[1m]")["model"] == "zai-glm-5-4"
      assert MistralVibe.body(%{}, "deepseek-v4.1-flash")["model"] == "deepseek-v4-1-flash-1017"

      assert MistralVibe.body(%{}, "mistral-vibe-cli-latest")["model"] ==
               "mistral-vibe-cli-latest"
    end
  end

  describe "body/2 with Claude Code's real request shape" do
    # MEASURED live 2026-11-26 (Claude Code 2.1.329): `system` is an array with
    # cache_control, AND messages carries a role:"system" message whose content
    # is blocks with cache_control. Mistral answered 422 ("Input should be a
    # valid string") and the credential was benched for an hour.
    test "every system text folds into one leading string system message" do
      req = %{
        "system" => [
          %{"type" => "text", "text" => "billing"},
          %{
            "type" => "text",
            "text" => "You are Claude Code.",
            "cache_control" => %{"type" => "ephemeral"}
          }
        ],
        "messages" => [
          %{
            "role" => "user",
            "content" => [
              %{"type" => "text", "text" => "reminder"},
              %{"type" => "text", "text" => "read note.txt"}
            ]
          },
          %{
            "role" => "system",
            "content" => [
              %{
                "type" => "text",
                "text" => "# Environment: cwd /x",
                "cache_control" => %{"type" => "ephemeral"}
              }
            ]
          }
        ],
        "max_tokens" => 64,
        "context_management" => %{"edits" => []},
        "output_config" => %{},
        "thinking" => %{"type" => "disabled"}
      }

      b = MistralVibe.body(req, "glm-5.3-flash")

      assert [%{"role" => "system", "content" => sys}, %{"role" => "user"}] = b["messages"]
      assert is_binary(sys)
      assert sys =~ "billing" and sys =~ "You are Claude Code." and sys =~ "# Environment: cwd /x"
      refute Jason.encode!(b) =~ "cache_control"
      for k <- ~w(context_management output_config), do: refute(Map.has_key?(b, k))
    end

    # MEASURED 2026-11-26, a real Claude Code 2.1.329 turn through a local
    # server: tools and no tool_choice became "tool_choice": null, and Mistral
    # answered 422 (enum: 'auto', 'none', 'any' or 'required').
    test "tools without a tool_choice send none; each Anthropic choice maps to Mistral's" do
      tools = [%{"name" => "Read", "description" => "read", "input_schema" => %{"type" => "object"}}]
      b = MistralVibe.body(%{"tools" => tools, "messages" => []}, "glm-5.3-flash")
      assert [%{"type" => "function", "function" => %{"name" => "Read"}}] = b["tools"]
      refute Map.has_key?(b, "tool_choice")
      refute Jason.encode!(b) =~ ~s("tool_choice":null)

      choice = fn c -> MistralVibe.body(%{"tools" => tools, "tool_choice" => c}, "glm-5.3")["tool_choice"] end
      assert choice.(%{"type" => "auto"}) == "auto"
      assert choice.(%{"type" => "any"}) == "required"
      assert choice.(%{"type" => "none"}) == "none"
      assert choice.(%{"type" => "tool", "name" => "Read"}) == %{"type" => "function", "function" => %{"name" => "Read"}}
    end

    test "a request with only a system message in messages still leads with it" do
      b =
        MistralVibe.body(
          %{
            "messages" => [
              %{"role" => "system", "content" => "only"},
              %{"role" => "user", "content" => "hi"}
            ]
          },
          "glm-5.3"
        )

      assert [%{"role" => "system", "content" => "only"}, %{"role" => "user", "content" => "hi"}] =
               b["messages"]
    end
  end

  describe "a multi-turn tool conversation, as a seat sends it" do
    # MEASURED live 2026-11-26 (oneplus-6-ghost-glm answered 500): the user-
    # block translation ran on assistant turns too and raised "unsupported
    # content block: thinking". The probes and the first Claude Code run had no
    # assistant history, so none of them met it.
    @convo %{
      "messages" => [
        %{"role" => "user", "content" => [%{"type" => "text", "text" => "read note.txt"}]},
        %{
          "role" => "assistant",
          "content" => [
            %{"type" => "thinking", "thinking" => "I should read it", "signature" => "sig"},
            %{"type" => "redacted_thinking", "data" => "xx"},
            %{"type" => "text", "text" => "Reading."},
            %{
              "type" => "tool_use",
              "id" => "tu1",
              "name" => "Read",
              "input" => %{"file_path" => "note.txt"}
            }
          ]
        },
        %{
          "role" => "user",
          "content" => [
            %{"type" => "tool_result", "tool_use_id" => "tu1", "content" => "vibe-test-4711"},
            %{"type" => "text", "text" => "now say it"}
          ]
        },
        %{
          "role" => "assistant",
          "content" => [%{"type" => "thinking", "thinking" => "only thought", "signature" => "s"}]
        }
      ]
    }

    test "thinking is dropped, tool_use becomes tool_calls, tool_result becomes a tool message" do
      b = MistralVibe.body(@convo, "glm-5.3-flash")

      assert [
               %{"role" => "user", "content" => [%{"type" => "text", "text" => "read note.txt"}]},
               %{"role" => "assistant", "content" => "Reading.", "tool_calls" => [call]},
               %{"role" => "tool", "tool_call_id" => "tu1", "content" => "vibe-test-4711"},
               %{"role" => "user", "content" => [%{"type" => "text", "text" => "now say it"}]},
               %{"role" => "assistant", "content" => ""}
             ] = b["messages"]

      assert %{
               "id" => "tu1",
               "type" => "function",
               "function" => %{"name" => "Read", "arguments" => args}
             } = call

      assert Jason.decode!(args) == %{"file_path" => "note.txt"}
      refute Jason.encode!(b) =~ "thinking"
    end

    test "an assistant turn that is only tool calls has empty content and the calls" do
      req = %{
        "messages" => [
          %{
            "role" => "assistant",
            "content" => [%{"type" => "tool_use", "id" => "t", "name" => "Bash", "input" => %{}}]
          }
        ]
      }

      assert [%{"role" => "assistant", "content" => "", "tool_calls" => [%{"id" => "t"}]}] =
               MistralVibe.body(req, "glm-5.3")["messages"]
    end
  end

  describe "tool_result shapes" do
    # A tool_result's content is a string, a list of blocks, or absent; it may
    # be an error. The string shape (the commonest) raised in the image check.
    defp tool_msg(tr),
      do:
        MistralVibe.body(
          %{
            "messages" => [
              %{
                "role" => "user",
                "content" => [Map.merge(%{"type" => "tool_result", "tool_use_id" => "t"}, tr)]
              }
            ]
          },
          "glm-5.3"
        )["messages"]

    test "string, blocks, image, error and absent content" do
      assert [%{"role" => "tool", "content" => "plain"}] = tool_msg(%{"content" => "plain"})

      assert [%{"content" => "a\n\nb"}] =
               tool_msg(%{
                 "content" => [
                   %{"type" => "text", "text" => "a"},
                   %{"type" => "text", "text" => "b"}
                 ]
               })

      assert [%{"content" => "see\n\n[non-text]\n\n[Image]"}] =
               tool_msg(%{
                 "content" => [%{"type" => "text", "text" => "see"}, %{"type" => "image"}]
               })

      assert [%{"content" => "[ERROR] boom"}] =
               tool_msg(%{"content" => "boom", "is_error" => true})

      assert [%{"content" => ""}] = tool_msg(%{})
    end
  end

  describe "a request Vibe cannot translate" do
    test "is an error for the proxy to answer elsewhere, never a raise" do
      {user, _} = ClaudiverseServer.Fixtures.user_with_token()

      bundle = %{
        "issuer" => "http://127.0.0.1:1",
        "client_id" => "c",
        "refresh_token" => "rt",
        "id_token" => "x.y.z",
        "id_token_expires_at" => System.os_time(:second) + 600,
        "tenant" => %{"organization_id" => "o"}
      }

      {:ok, k} = ClaudiverseServer.Zai.add_vibe(user.id, "untranslatable", bundle)

      raw =
        Jason.encode!(%{
          "messages" => [
            %{"role" => "user", "content" => [%{"type" => "document", "source" => %{}}]}
          ]
        })

      assert {:error, "this request cannot be translated: " <> _} =
               MistralVibe.ask(%{id: k.id, provider: "vibe"}, raw, "glm-5.3")
    end
  end

  describe "headers/1" do
    test "refuses a bundle with no organization id" do
      assert {:error, _} = MistralVibe.headers(%{"tenant" => %{"workspace_id" => "w"}})
      assert {:error, _} = MistralVibe.headers(%{})
    end

    test "bearer id token plus tenant headers, workspace only when present" do
      org = %{"tenant" => %{"organization_id" => "org-1", "id_token" => "x"}, "id_token" => "t"}
      assert {:ok, hs} = MistralVibe.headers(org)
      assert {"authorization", "Bearer t"} in hs
      assert {"x-external-organization-id", "org-1"} in hs
      refute Enum.any?(hs, &match?({"x-external-workspace-id", _}, &1))

      ws = %{
        "tenant" => %{"organization_id" => "org-1", "workspace_id" => "w-1"},
        "id_token" => "t"
      }

      assert {:ok, hs} = MistralVibe.headers(ws)
      assert {"x-external-workspace-id", "w-1"} in hs
    end
  end

  describe "answer/2" do
    test "cached prompt tokens are reported apart, as Anthropic counts them" do
      body = %{
        "choices" => [%{"finish_reason" => "stop", "message" => %{"content" => "ok"}}],
        "usage" => %{"prompt_tokens" => 11_535, "completion_tokens" => 9, "prompt_tokens_details" => %{"cached_tokens" => 11_008}}
      }

      assert %{"input_tokens" => 527, "cache_read_input_tokens" => 11_008, "cache_creation_input_tokens" => 0, "output_tokens" => 9} =
               MistralVibe.answer(body, "glm-5.3")["usage"]

      # No details: nothing cached; no usage at all: zeros, never a crash.
      assert %{"input_tokens" => 20, "cache_read_input_tokens" => 0} =
               MistralVibe.answer(put_in(body, ["usage"], %{"prompt_tokens" => 20, "completion_tokens" => 1}), "glm-5.3")["usage"]

      assert %{"input_tokens" => 0, "output_tokens" => 0} = MistralVibe.answer(Map.delete(body, "usage"), "glm-5.3")["usage"]
    end

    test "a tool-call choice becomes tool_use blocks after the text" do
      body = %{
        "choices" => [
          %{
            "finish_reason" => "stop",
            "message" => %{
              "content" => "running it",
              "tool_calls" => [
                %{
                  "id" => "call_1",
                  "function" => %{"name" => "read_file", "arguments" => ~s({"path":"README"})}
                }
              ]
            }
          }
        ]
      }

      a = MistralVibe.answer(body, "glm-5.3")
      assert a["model"] == "glm-5.3"
      assert [%{"type" => "text", "text" => "running it"}, %{"type" => "tool_use"}] = a["content"]

      assert [%{"input" => %{"path" => "README"}, "name" => "read_file"}] =
               Enum.drop(a["content"], 1)

      # A tool call makes the stop reason tool_use whatever the finish said.
      assert a["stop_reason"] == "tool_use"
    end

    test "a length finish is max_tokens, and an empty answer is an empty text block" do
      assert MistralVibe.answer(
               %{"choices" => [%{"finish_reason" => "length", "message" => %{"content" => "x"}}]},
               "m"
             )["stop_reason"] == "max_tokens"

      empty =
        MistralVibe.answer(%{"choices" => [%{"finish_reason" => "stop", "message" => %{}}]}, "m")

      assert empty["content"] == [%{"type" => "text", "text" => ""}]
    end

    test "unparseable tool arguments survive as _raw" do
      body = %{
        "choices" => [
          %{
            "finish_reason" => "tool_calls",
            "message" => %{
              "tool_calls" => [
                %{"id" => "c", "function" => %{"name" => "f", "arguments" => "{oops"}}
              ]
            }
          }
        ]
      }

      a = MistralVibe.answer(body, "m")

      assert [%{"type" => "tool_use", "input" => %{"_raw" => "{oops"}}] = a["content"]
    end
  end

  describe "the pick: which window blocks which credential" do
    # MEASURED live 2026-11-26: the API allowance ("month") read 100% while
    # the Vibe one sat at 1%, and the proxy billed OpenCode Go because the
    # vibe credential was blocked by a window it never draws on.
    setup do
      {user, _token} = ClaudiverseServer.Fixtures.user_with_token()

      # A reset always ahead of the test run: a fixed date (2026-12-01) went
      # stale on that day, so the spent window stopped blocking and the test
      # failed on every run after.
      later = DateTime.utc_now() |> DateTime.add(30 * 86_400, :second) |> DateTime.to_iso8601()

      windows = %{
        "windows" => [
          %{"window" => "month", "percent" => 100, "resets_at" => later},
          %{"window" => "vibe", "percent" => 1, "resets_at" => later}
        ]
      }

      ZaiKeys.reset()

      on_exit(fn -> ZaiKeys.reset() end)
      %{user: user, windows: windows}
    end

    test "a full month window does not stop the vibe credential", %{user: user, windows: windows} do
      Repo.insert!(%Key{
        user_id: user.id,
        label: "vibe",
        provider: "vibe",
        key: "x",
        oidc: "x",
        windows: windows
      })

      assert {:ok, %{label: "vibe"}} = ZaiKeys.lease(user.id, "glm-5.3")
    end

    test "it does stop the mistral credential, whose draw is the month one", %{
      user: user,
      windows: windows
    } do
      # Zai.secret/1 on a mistral row reads the (unused here) LiteLLM env.
      Application.put_env(:claudiverse_server, :litellm_url, "http://127.0.0.1:1")
      Application.put_env(:claudiverse_server, :litellm_key, "test")
      on_exit(fn -> Application.delete_env(:claudiverse_server, :litellm_url) end)

      Repo.insert!(%Key{
        user_id: user.id,
        label: "mistral",
        provider: "mistral",
        key: "x",
        windows: windows
      })

      assert {:error, {:spent, %{label: "mistral", window: "month"}}} =
               ZaiKeys.lease(user.id, "glm-5.3")
    end
  end

  describe "bundle/1 round-trip" do
    # The stored oidc is a JSON STRING after decrypt; bundle/1 must decode it.
    # MEASURED live 2026-11-26: without the decode, bundle/1 read nil and the
    # refresh crashed discover/1 two functions later (nil["issuer"] is nil —
    # Access on nil does not raise).
    test "a stored bundle decrypts and decodes" do
      {user, _} = ClaudiverseServer.Fixtures.user_with_token()

      bundle = %{
        "issuer" => "https://auth.mistral.ai",
        "client_id" => "c",
        "refresh_token" => "rt",
        "id_token" => "abc.def.ghi",
        "id_token_expires_at" => 1_900_000_000,
        "tenant" => %{"organization_id" => "org"}
      }

      {:ok, k} = ClaudiverseServer.Zai.add_vibe(user.id, "vibe-test", bundle)
      stored = Repo.reload!(k)
      # Mistral refuses zai-glm-5-4 to the Vibe scope (403, code 1912), so no glm-5.4 here.
      assert stored.models == ["glm-5.3", "glm-5.3-flash", "deepseek-v4.1-flash"]
      assert MistralVibe.bundle(stored)["issuer"] == "https://auth.mistral.ai"
      assert {:ok, s} = MistralVibe.fresh_for(stored)
      assert is_integer(s) and s > 300
    end
  end

  describe "ask/3 end to end against a local Mistral" do
    # MEASURED live 2026-11-26: the proxy handed ask/3 the lease map and the
    # RAW body binary; it raised FunctionClauseError on every vibe attempt and
    # fell through to OpenCode Go, each time dumping the whole conversation
    # into the log.
    setup do
      {:ok, mistral} =
        Bandit.start_link(
          plug: ClaudiverseServer.Proxy.MistralVibeTest.Mistral,
          port: 0,
          ip: :loopback,
          startup_log: false
        )

      {:ok, {_, port}} = ThousandIsland.listener_info(mistral)
      prev = Application.get_env(:claudiverse_server, :mistral_api_url)
      Application.put_env(:claudiverse_server, :mistral_api_url, "http://127.0.0.1:#{port}")

      on_exit(fn ->
        if prev,
          do: Application.put_env(:claudiverse_server, :mistral_api_url, prev),
          else: Application.delete_env(:claudiverse_server, :mistral_api_url)
      end)

      {user, _} = ClaudiverseServer.Fixtures.user_with_token()

      bundle = %{
        "issuer" => "http://127.0.0.1:1",
        "client_id" => "c",
        "refresh_token" => "rt",
        "id_token" => "the.id.token",
        "id_token_expires_at" => System.os_time(:second) + 600,
        "tenant" => %{"organization_id" => "org-9", "workspace_id" => "ws-9"}
      }

      {:ok, k} = ClaudiverseServer.Zai.add_vibe(user.id, "vibe-e2e", bundle)
      %{lease: %{id: k.id, label: k.label, provider: "vibe", secret: nil, expires_at: nil}}
    end

    defp upstream_saw(answer),
      do:
        answer
        |> MistralVibe.answer("glm-5.3-flash")
        |> get_in(["content", Access.at(0), "text"])
        |> Jason.decode!()

    test "a lease map and a raw body go upstream mapped, switched and authenticated", %{
      lease: lease
    } do
      raw =
        Jason.encode!(%{
          "model" => "glm-5.3-flash",
          "stream" => true,
          "max_tokens" => 16,
          "messages" => [%{"role" => "user", "content" => "say ok"}]
        })

      assert {:ok, %{status: 200, body: resp}} = MistralVibe.ask(lease, raw, "glm-5.3-flash[1m]")
      saw = resp |> Jason.decode!() |> upstream_saw()

      assert saw["path"] == "/v1/chat/completions"
      assert saw["headers"]["authorization"] == "Bearer the.id.token"
      assert saw["headers"]["x-external-organization-id"] == "org-9"
      assert saw["headers"]["x-external-workspace-id"] == "ws-9"
      assert is_binary(saw["headers"]["x-affinity"]) and saw["headers"]["x-affinity"] != ""
      assert saw["body"]["model"] == "zai-glm-5-3-flash"
      assert saw["body"]["metadata"]["call_source"] == "vibe_code"
      # Mistral is always asked without streaming; the proxy streams to the seat.
      assert saw["body"]["stream"] == false
      assert saw["body"]["messages"] == [%{"role" => "user", "content" => "say ok"}]
      assert MistralVibe.wants_stream?(raw)
    end

    test "a body that is not JSON is an error, not a crash", %{lease: lease} do
      assert {:error, "the request body is not a JSON object"} =
               MistralVibe.ask(lease, "not json", "glm-5.3")
    end
  end

  describe "sse/1" do
    test "a text answer is the events a streaming seat reads" do
      a =
        MistralVibe.answer(
          %{
            "choices" => [%{"finish_reason" => "stop", "message" => %{"content" => "ok"}}],
            "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 2}
          },
          "glm-5.3"
        )

      out = a |> MistralVibe.sse() |> IO.iodata_to_binary()

      events = for [_, name] <- Regex.scan(~r/^event: (.+)$/m, out), do: name

      assert events ==
               ~w(message_start content_block_start content_block_delta content_block_stop message_delta message_stop)

      assert out =~ ~s("text":"ok")
      assert out =~ ~s("stop_reason":"end_turn")
    end

    test "a tool call is a tool_use block whose input arrives as one json delta" do
      a =
        MistralVibe.answer(
          %{
            "choices" => [
              %{
                "finish_reason" => "tool_calls",
                "message" => %{
                  "tool_calls" => [
                    %{
                      "id" => "c1",
                      "function" => %{"name" => "Read", "arguments" => ~s({"path":"x"})}
                    }
                  ]
                }
              }
            ]
          },
          "glm-5.3"
        )

      out = a |> MistralVibe.sse() |> IO.iodata_to_binary()

      assert out =~ ~s("type":"tool_use")
      assert out =~ ~s("partial_json":"{\\"path\\":\\"x\\"}")
      assert out =~ ~s("stop_reason":"tool_use")
      # No empty text block ahead of a tool call.
      refute out =~ ~s("text":"")
    end
  end

  describe "refresh against a rotating issuer" do
    # MEASURED live 2026-11-26: the issuer answered a refresh 200 with fresh
    # tokens, the POST helper returned the body undecoded, the match failed,
    # the new refresh token was dropped and the session was lost for good
    # (invalid_grant on the next try). The error also carried the access
    # token into the server log.
    setup do
      :persistent_term.put({ClaudiverseServer.Proxy.MistralVibeTest.Issuer, :owner}, self())

      {:ok, issuer} =
        Bandit.start_link(
          plug: ClaudiverseServer.Proxy.MistralVibeTest.Issuer,
          port: 0,
          ip: :loopback,
          startup_log: false
        )

      {:ok, {_, port}} = ThousandIsland.listener_info(issuer)
      {user, _} = ClaudiverseServer.Fixtures.user_with_token()
      %{user: user, issuer: "http://127.0.0.1:#{port}"}
    end

    defp expired_bundle(issuer, refresh_token) do
      %{
        "issuer" => issuer,
        "client_id" => "cid",
        "refresh_token" => refresh_token,
        "id_token" => "a.b.c",
        "id_token_expires_at" => System.os_time(:second) - 10,
        "tenant" => %{"organization_id" => "org"}
      }
    end

    test "the rotated refresh token is persisted and the new id token served", %{
      user: user,
      issuer: issuer
    } do
      {:ok, k} = ClaudiverseServer.Zai.add_vibe(user.id, "rot", expired_bundle(issuer, "rt-old"))

      assert {:ok, id_token} = MistralVibe.id_token(k)
      assert_receive {:grant, %{"refresh_token" => "rt-old", "client_id" => "cid"}}

      stored = Repo.reload!(k)
      b = MistralVibe.bundle(stored)
      assert b["refresh_token"] == "rt-new"
      assert b["id_token"] == id_token
      assert b["id_token_expires_at"] > System.os_time(:second) + 800
      assert stored.status == "ok"

      # Fresh now: a second call is served from the row, no second grant.
      assert {:ok, ^id_token} = MistralVibe.id_token(stored)
      refute_receive {:grant, _}, 100
    end

    test "a refused grant marks the credential unauthorized and leaks no token", %{
      user: user,
      issuer: issuer
    } do
      {:ok, k} =
        ClaudiverseServer.Zai.add_vibe(
          user.id,
          "dead",
          expired_bundle(issuer, "rt-already-rotated")
        )

      assert {:error, why} = MistralVibe.id_token(k)
      assert why =~ "invalid_grant"
      stored = Repo.reload!(k)
      assert stored.status == "unauthorized"
      assert stored.last_error =~ "invalid_grant"
    end

    test "concurrent callers share ONE grant (the second would be a reuse)", %{
      user: user,
      issuer: issuer
    } do
      {:ok, k} = ClaudiverseServer.Zai.add_vibe(user.id, "race", expired_bundle(issuer, "rt-old"))

      results =
        1..4
        |> Enum.map(fn _ -> Task.async(fn -> MistralVibe.id_token(k) end) end)
        |> Task.await_many(10_000)

      # Everyone is served: the losers wait, then read the leader's fresh row.
      assert [{:ok, token}] = results |> Enum.uniq()
      assert is_binary(token)
      assert_receive {:grant, _}
      refute_receive {:grant, _}, 200
    end
  end

  describe "a fresh sign-in has no tenant" do
    # MEASURED live 2026-11-26: a bundle straight from `vibe --setup` carries
    # tenant {} (the CLI finds it on first use). Every request then failed
    # with "no organization id: tenant not discovered".
    setup do
      :persistent_term.put({ClaudiverseServer.Proxy.MistralVibeTest.Mistral, :owner}, self())
      :persistent_term.put({ClaudiverseServer.Proxy.MistralVibeTest.Issuer, :owner}, self())

      {:ok, mistral} =
        Bandit.start_link(
          plug: ClaudiverseServer.Proxy.MistralVibeTest.Mistral,
          port: 0,
          ip: :loopback,
          startup_log: false
        )

      {:ok, {_, mport}} = ThousandIsland.listener_info(mistral)

      {:ok, issuer} =
        Bandit.start_link(
          plug: ClaudiverseServer.Proxy.MistralVibeTest.Issuer,
          port: 0,
          ip: :loopback,
          startup_log: false
        )

      {:ok, {_, iport}} = ThousandIsland.listener_info(issuer)
      prev = Application.get_env(:claudiverse_server, :mistral_api_url)
      Application.put_env(:claudiverse_server, :mistral_api_url, "http://127.0.0.1:#{mport}")

      on_exit(fn ->
        if prev,
          do: Application.put_env(:claudiverse_server, :mistral_api_url, prev),
          else: Application.delete_env(:claudiverse_server, :mistral_api_url)
      end)

      {user, _} = ClaudiverseServer.Fixtures.user_with_token()
      %{user: user, issuer: "http://127.0.0.1:#{iport}"}
    end

    test "the tenant is discovered, used and kept", %{user: user} do
      bundle = %{
        "issuer" => "http://127.0.0.1:1",
        "client_id" => "c",
        "refresh_token" => "rt",
        "id_token" => "x.y.z",
        "id_token_expires_at" => System.os_time(:second) + 600,
        "tenant" => %{}
      }

      {:ok, k} = ClaudiverseServer.Zai.add_vibe(user.id, "fresh", bundle)
      lease = %{id: k.id, provider: "vibe"}
      raw = Jason.encode!(%{"messages" => [%{"role" => "user", "content" => "hi"}]})

      assert {:ok, %{status: 200, body: resp}} = MistralVibe.ask(lease, raw, "glm-5.3")
      assert_receive {:workspaces_asked, ["Bearer x.y.z"]}
      saw = resp |> Jason.decode!() |> upstream_saw()
      assert saw["headers"]["x-external-organization-id"] == "org-found"
      assert saw["headers"]["x-external-workspace-id"] == "ws-found"

      assert MistralVibe.bundle(Repo.reload!(k))["tenant"]["organization_id"] == "org-found"

      # Kept: the second request does not ask again.
      assert {:ok, %{status: 200}} = MistralVibe.ask(lease, raw, "glm-5.3")
      refute_receive {:workspaces_asked, _}, 100
    end

    test "discovery never writes back a refresh token the issuer has retired", %{
      user: user,
      issuer: issuer
    } do
      # The caller's struct predates the refresh: its bundle holds rt-old and an
      # expired id token, the row holds whatever the refresh stored. The tenant
      # write must go onto the ROW, not the struct.
      bundle = %{
        "issuer" => issuer,
        "client_id" => "c",
        "refresh_token" => "rt-old",
        "id_token" => "a.b.c",
        "id_token_expires_at" => System.os_time(:second) - 10,
        "tenant" => %{}
      }

      {:ok, k} = ClaudiverseServer.Zai.add_vibe(user.id, "stale-struct", bundle)
      lease = %{id: k.id, provider: "vibe"}
      raw = Jason.encode!(%{"messages" => [%{"role" => "user", "content" => "hi"}]})

      assert {:ok, %{status: 200}} = MistralVibe.ask(lease, raw, "glm-5.3")

      b = MistralVibe.bundle(Repo.reload!(k))
      assert b["refresh_token"] == "rt-new"
      assert b["tenant"]["organization_id"] == "org-found"
    end

    test "a failed discovery says why and names no body", %{user: user} do
      prev = Application.get_env(:claudiverse_server, :mistral_api_url)
      Application.put_env(:claudiverse_server, :mistral_api_url, "http://127.0.0.1:1")
      on_exit(fn -> Application.put_env(:claudiverse_server, :mistral_api_url, prev) end)

      bundle = %{
        "issuer" => "http://127.0.0.1:1",
        "client_id" => "c",
        "refresh_token" => "rt",
        "id_token" => "x.y.z",
        "id_token_expires_at" => System.os_time(:second) + 600,
        "tenant" => %{}
      }

      {:ok, k} = ClaudiverseServer.Zai.add_vibe(user.id, "nodisc", bundle)

      assert {:error, why} = MistralVibe.ask(%{id: k.id, provider: "vibe"}, "{}", "glm-5.3")
      assert why =~ "none could be discovered"
    end
  end
end
