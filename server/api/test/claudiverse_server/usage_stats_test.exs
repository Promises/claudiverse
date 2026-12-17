defmodule ClaudiverseServer.UsageStatsTest do
  @moduledoc "UsageStats: the price weight, and summaries per seat, fleet and account."
  use ClaudiverseServer.DataCase, async: false

  alias ClaudiverseServer.UsageStats
  alias ClaudiverseServer.UsageStats.{Prices, Record}

  defp t(i, cr, cw, o), do: %{input: i, cache_read: cr, cache_write: cw, output: o}

  test "list-price weight: Opus 5.5, Sonnet 5.5, Haiku 5.5's step above 100K, none for GLM" do
    # 1M input + 1M output on Opus 5.5 = $4 + $20.
    assert_in_delta Prices.cost("claude-opus-5-5[1m]", t(1_000_000, 0, 0, 1_000_000)),
                    24.0,
                    1.0e-9

    # Cache reads are cheap: 10M read on Opus 5.5 = $2.
    assert_in_delta Prices.cost("claude-opus-5-5", t(0, 10_000_000, 0, 0)), 2.0, 1.0e-9
    assert_in_delta Prices.cost("claude-sonnet-5-5", t(1_000_000, 0, 0, 0)), 2.0, 1.0e-9
    # Haiku 5.5: $0.10/MTok at a 100K prompt, $0.50 above.
    assert_in_delta Prices.cost("claude-haiku-5-5", t(100_000, 0, 0, 0)), 0.01, 1.0e-9
    assert_in_delta Prices.cost("claude-haiku-5-5", t(100_001, 0, 0, 0)), 0.0500005, 1.0e-9
    # Opus 4.8 (the dated id too): $5 + $25 for 1M in + 1M out; 1M cache read $0.50.
    assert_in_delta Prices.cost("claude-opus-4-8", t(1_000_000, 0, 0, 1_000_000)), 30.0, 1.0e-9
    assert_in_delta Prices.cost("claude-opus-4-8-20260101", t(0, 1_000_000, 0, 0)), 0.5, 1.0e-9
    assert Prices.cost("glm-5.3", t(1_000, 0, 0, 1_000)) == nil
    assert Prices.cost("claude-unknown-9", t(1_000, 0, 0, 1_000)) == nil
  end

  test "a safeguard refusal is a 200 whose stop_reason is kept, and summaries count it" do
    {user, _} = ClaudiverseServer.Fixtures.user_with_token()
    u = %{"input_tokens" => 10, "output_tokens" => 5}

    for {model, stop} <- [
          {"claude-sonnet-5-5", "refusal"},
          {"claude-sonnet-5-5", "end_turn"},
          {"claude-opus-5-5", "tool_use"},
          {"claude-sonnet-5-5", "refusal"}
        ] do
      UsageStats.record(%{
        user_id: user.id,
        seat: "stadia-g1-t1",
        provider: "anthropic",
        account: "work",
        model: model,
        usage: u,
        status: 200,
        stop_reason: stop
      })
    end

    UsageStats.flush()

    assert Repo.all(from r in Record, select: r.stop_reason, order_by: r.id) == [
             "refusal",
             "end_turn",
             "tool_use",
             "refusal"
           ]

    rows =
      UsageStats.summary(
        user.id,
        "model",
        ~U[2026-01-01 00:00:00Z],
        DateTime.add(DateTime.utc_now(), 60)
      )

    assert %{requests: 3, refusals: 2, errors: 0} =
             Enum.find(rows, &(&1.key == "claude-sonnet-5-5"))

    assert %{requests: 1, refusals: 0} = Enum.find(rows, &(&1.key == "claude-opus-5-5"))
  end

  test "a recorded call gets the seat's fleet from its session, its tokens, and a weight only when answered" do
    {user, _} = ClaudiverseServer.Fixtures.user_with_token()
    ClaudiverseServer.Fixtures.session_fixture(user, %{title: "ipsum-w3", fleet: "ipsum-fleet"})

    usage = %{
      "input_tokens" => 1_000,
      "cache_read_input_tokens" => 50_000,
      "cache_creation_input_tokens" => 2_000,
      "output_tokens" => 500
    }

    UsageStats.record(%{
      user_id: user.id,
      seat: "ipsum-w3",
      provider: "anthropic",
      account: "work",
      model: "claude-opus-5-5",
      usage: usage,
      status: 200
    })

    UsageStats.record(%{
      user_id: user.id,
      seat: "ipsum-w3",
      provider: "anthropic",
      account: "work",
      model: "claude-opus-5-5",
      usage: nil,
      status: 429,
      error: "rate limited"
    })

    UsageStats.flush()

    [ok, refused] = Repo.all(from r in Record, order_by: r.id)

    assert {ok.fleet, ok.input_tokens, ok.cache_read_tokens, ok.cache_write_tokens,
            ok.output_tokens} == {"ipsum-fleet", 1_000, 50_000, 2_000, 500}

    assert_in_delta ok.cost_usd,
                    (1_000 * 4 + 50_000 * 0.2 + 2_000 * 5 + 500 * 20) / 1_000_000,
                    1.0e-9

    assert {refused.status, refused.cost_usd, refused.error} == {429, nil, "rate limited"}
  end

  test "summary by seat, fleet and account: counts, errors, tokens, weight and share, highest weight first" do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    row = fn seat, fleet, account, cost, status ->
      Repo.insert!(%Record{
        at: now,
        seat: seat,
        fleet: fleet,
        provider: "anthropic",
        account: account,
        model: "claude-opus-5-5",
        input_tokens: 10,
        output_tokens: 5,
        status: status,
        cost_usd: cost
      })
    end

    row.("a1", "ipsum-fleet", "work", 3.0, 200)
    row.("a1", "ipsum-fleet", "work", 1.0, 200)
    row.("b1", "lorem-fleet", "personal", 1.0, 200)
    row.("b1", "lorem-fleet", "personal", nil, 429)

    since = DateTime.add(now, -60, :second)
    until = DateTime.add(now, 60, :second)

    assert [
             %{key: "a1", requests: 2, errors: 0, cost_usd: 4.0, share: 0.8, input_tokens: 20},
             %{key: "b1", requests: 2, errors: 1, cost_usd: 1.0, share: 0.2}
           ] = UsageStats.summary(nil, "seat", since, until)

    assert [%{key: "ipsum-fleet", cost_usd: 4.0}, %{key: "lorem-fleet", cost_usd: 1.0}] =
             UsageStats.summary(nil, "fleet", since, until)

    assert [%{key: "work"}, %{key: "personal"}] = UsageStats.summary(nil, "account", since, until)

    assert [%{bucket: _, key: "a1"}, %{key: "b1"}] =
             UsageStats.summary(nil, "seat", since, until, "hour")

    # Outside the period: nothing.
    assert UsageStats.summary(
             nil,
             "seat",
             DateTime.add(now, 120, :second),
             DateTime.add(now, 180, :second)
           ) == []
  end
end
