defmodule ClaudiverseServerWeb.ProxyFreebuffTest do
  @moduledoc """
  Proxy.Freebuff's server-side contract: the bundle check, the strike
  condition, the fb- matcher (the GLM plane), the spent wording. The shim
  itself is Python (deploy/fbshim5.py, live-proven 2026-12-07 with both
  accounts: gates, admission, tool translation, streaming, strikes); these
  tests pin what the SERVER does with the shim's measured answers.
  """
  use ExUnit.Case, async: true
  alias ClaudiverseServer.Proxy.{Freebuff, Glm}

  test "bundle?/1 accepts the account JSON and refuses anything else" do
    assert Freebuff.bundle?(~s({"token":"t","device_key":{"privateKey":"k"}}))
    refute Freebuff.bundle?(~s({"token":"t"}))
    refute Freebuff.bundle?(~s({"device_key":{"privateKey":"k"}}))
    refute Freebuff.bundle?("not json at all")
    refute Freebuff.bundle?("")
  end

  test "strike?/1 reads the shim's 403 policy refusal" do
    assert Freebuff.strike?(403, ~s({"error":"prompt_policy_refused","strike":1,"ceiling":2}))
    refute Freebuff.strike?(403, ~s({"error":"other"}))
    refute Freebuff.strike?(429, ~s({"error":"prompt_policy_refused"}))
    refute Freebuff.strike?(403, "not json")
  end

  test "fb- models are GLM-plane (the lease routes them, never the pool)" do
    assert Glm.glm?("fb-deepseek-v41-flash-fast")
    assert Glm.glm?("fb-glm-55")
    assert Glm.model("/v1/messages", ~s({"model":"fb-deepseek-v41-flash-fast"})) ==
             "fb-deepseek-v41-flash-fast"
    refute Glm.glm?("claude-opus-5-5")
    # Muse Ember (OpenCode Go) takes the same non-Claude path; Zai.serves?/2
    # sends it only to a credential that lists it, never to a bare Z.ai key.
    assert Glm.glm?("muse-ember-1.1-free")
    assert ClaudiverseServer.Zai.serves?(["glm-5.3", "muse-ember-1.1-free"], "muse-ember-1.1-free")
    refute ClaudiverseServer.Zai.serves?([], "muse-ember-1.1-free")
    refute ClaudiverseServer.Zai.serves?(["glm-5.3"], "muse-ember-1.1-free")
  end

  test "a body that is not model-first still routes by search" do
    assert Glm.model("/v1/messages", ~s({"messages":[],"model":"fb-glm-55"})) == "fb-glm-55"
  end

  test "shim_model/1 passes the seat's alias through" do
    assert Freebuff.shim_model("fb-deepseek-v41-flash-fast") == "fb-deepseek-v41-flash-fast"
  end

  test "usage/2 reads a JSON answer and a streamed one (message_start + message_delta)" do
    json = ~s({"type":"message","usage":{"input_tokens":120,"cache_read_input_tokens":30,"output_tokens":7},"stop_reason":"end_turn"})
    assert Freebuff.usage(json, "application/json") ==
             {%{"input_tokens" => 120, "cache_read_input_tokens" => 30, "output_tokens" => 7}, "end_turn"}

    sse =
      Enum.join([
        ~s(event: message_start),
        ~s(data: {"type":"message_start","message":{"usage":{"input_tokens":200,"output_tokens":1}}}),
        ~s(event: content_block_delta),
        ~s(data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"ok"}}),
        ~s(event: message_delta),
        ~s(data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":42}}),
        ""
      ], "\n")

    assert Freebuff.usage(sse, "text/event-stream") == {%{"input_tokens" => 200, "output_tokens" => 42}, "tool_use"}
    # Unreadable: recorded anyway, with nothing to count.
    assert Freebuff.usage("not json", "application/json") == {%{}, nil}
  end

  test "spent_message/3 names the account, the day window, midnight" do
    msg = Freebuff.spent_message("freebuff-1", "day", nil)
    assert msg =~ "freebuff"
    assert msg =~ "strike ceiling"
    assert msg =~ "midnight"

    assert Freebuff.spent_message("freebuff-2", "day", ~U[2026-12-08 00:00:00Z]) =~
             "2026-12-08T00:00:00Z"
  end
end
