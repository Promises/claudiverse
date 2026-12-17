defmodule ClaudiverseServer.AnthropicAuthPacingTest do
  @moduledoc """
  AnthropicAuths.Pacing (operator 2026-12-02): work stays the failover most of
  its week and is promoted only late, just early enough to spend its weekly
  limit down to the target by its reset; it learns its USD per 1% and the
  fleet's demand from the week so far.
  """
  # Not async: SQLite has one writer (see anthropic_auth_last_resort_test).
  use ClaudiverseServer.DataCase, async: false

  alias ClaudiverseServer.AnthropicAuths
  alias ClaudiverseServer.AnthropicAuths.{AnthropicAuth, Pacing, UsagePoller, UsageSample}
  alias ClaudiverseServer.UsageStats.Record

  @now ~U[2026-12-03 12:00:00Z]

  defp hours(h), do: DateTime.add(@now, round(h * 3600), :second)

  defp snapshot(pct, resets_at),
    do: %{
      "seven_day" => %{
        "utilization_precise" => pct,
        "utilization" => Float.round(pct / 1),
        "resets_at" => DateTime.to_iso8601(resets_at)
      }
    }

  defp work(attrs \\ %{}),
    do:
      struct(
        %AnthropicAuth{id: 9, label: "work", priority: 30, pace_target: 97, status: "available"},
        attrs
      )

  # demand $70/h, $28 per 1%: promoted it climbs 70 × 0.75 ÷ 28 = 1.875 %/h.
  defp inputs(pct, hours_left, k \\ 28.0, demand \\ 70.0),
    do: %{pct: pct, resets_at: hours(hours_left), usd_per_pct: k, demand_usd_h: demand}

  describe "decide/3" do
    test "early in the week it stays the failover" do
      # 60 points to go ≈ 32 h promoted, + 8 h margin = 40 h, with 84 h left.
      assert %{action: :hold, note: "failover: " <> _} =
               Pacing.decide(work(), inputs(37.0, 84), @now)
    end

    test "late in the week, when the hours left barely suffice, it is promoted" do
      # 37 points to go ≈ 19.7 h promoted, + 4.9 h margin = 24.6 h ≥ 20 h left.
      assert %{action: :promote, note: "promoted: " <> note} =
               Pacing.decide(work(), inputs(60.0, 20), @now)

      assert note =~ "60.0% of 97.0%"
    end

    test "the margin is the larger of 2 h and a quarter of the hours needed" do
      # 3 points ≈ 1.6 h promoted + 2 h margin = 3.6 h: promoted at 3.5 h left, not at 4 h.
      assert %{action: :promote} = Pacing.decide(work(), inputs(94.0, 3.5), @now)
      assert %{action: :hold} = Pacing.decide(work(), inputs(94.0, 4), @now)
    end

    test "once promoted it stays promoted, inside the 6 h hysteresis" do
      promoted = work(%{pace_promoted_at: hours(-1)})

      assert %{action: :hold, note: "promoted: " <> _} =
               Pacing.decide(promoted, inputs(60.0, 20), @now)

      # 24.6 h needed + 6 h hysteresis = 30.6 h: still promoted at 30 h left…
      assert %{action: :hold} = Pacing.decide(promoted, inputs(60.0, 30), @now)
      # …and demoted at 31 h (a load spike put it well ahead).
      assert %{action: :demote, note: "demoted (well ahead): " <> _} =
               Pacing.decide(promoted, inputs(60.0, 31), @now)
    end

    test "at its target it is demoted, and an unpromoted one stays put" do
      assert %{action: :demote, note: "demoted: reached its target" <> _} =
               Pacing.decide(work(%{pace_promoted_at: hours(-1)}), inputs(97.2, 5), @now)

      assert %{action: :hold} = Pacing.decide(work(), inputs(97.2, 5), @now)
    end

    test "after its weekly reset it is demoted" do
      assert %{action: :demote} =
               Pacing.decide(work(%{pace_promoted_at: hours(-1)}), inputs(98.0, -0.1), @now)
    end

    test "without a learned USD per 1% or any demand it holds, and keeps its promotion state" do
      promoted = work(%{pace_promoted_at: hours(-1)})

      assert %{action: :hold, note: "held: learning" <> _} =
               Pacing.decide(promoted, inputs(60.0, 20, nil), @now)

      assert %{action: :hold, note: "held: no Claude demand" <> _} =
               Pacing.decide(work(), inputs(60.0, 20, 28.0, nil), @now)

      assert %{action: :hold, note: "held: no weekly usage" <> _} =
               Pacing.decide(work(), %{inputs(60.0, 20) | pct: nil}, @now)
    end

    test "well ahead of an even pace it warns (once per week), and never acts on it" do
      # Half the week gone: an even pace is 48.5%; at 80% it is 31.5 points ahead.
      %{action: :hold, warn: warn} = Pacing.decide(work(), inputs(80.0, 84), @now)
      assert warn =~ "work is 31.5 points ahead of an even pace"
      assert warn =~ "runs dry before the reset"

      warned = work(%{pace_warned_for: hours(84)})
      assert %{warn: nil} = Pacing.decide(warned, inputs(80.0, 84), @now)
      # 10 points ahead is inside the band.
      assert %{warn: nil} = Pacing.decide(work(), inputs(58.5, 84), @now)
    end
  end

  describe "learning from the week so far" do
    setup do
      resets = DateTime.utc_now() |> DateTime.add(3 * 86_400) |> DateTime.truncate(:second)
      t0 = DateTime.utc_now() |> DateTime.add(-6 * 3600) |> DateTime.truncate(:second)

      auth =
        Repo.insert!(%AnthropicAuth{
          label: "work",
          priority: 30,
          status: "available",
          pace_target: 97,
          usage_snapshot: snapshot(40.0, resets)
        })

      %{auth: auth, resets: resets, t0: t0}
    end

    defp sample!(auth, at, pct, resets),
      do:
        Repo.insert!(%UsageSample{
          anthropic_auth_id: auth.id,
          at: at,
          weekly_pct: pct,
          weekly_resets_at: resets
        })

    defp record!(account, at, usd),
      do:
        Repo.insert!(%Record{
          at: at,
          provider: "anthropic",
          account: account,
          model: "claude-opus-5-5",
          status: 200,
          cost_usd: usd
        })

    test "USD per 1% is the weight on the account over its percent's rise; demand is the fleet's last 24 h",
         ctx do
      # UsageStats was already recording before the sample (it is live).
      record!("temporary", DateTime.add(ctx.t0, -3600), 20.0)
      sample!(ctx.auth, ctx.t0, 30.0, ctx.resets)
      record!("work", DateTime.add(ctx.t0, 60), 180.0)
      record!("work", DateTime.add(ctx.t0, 3600), 100.0)
      # Another account's weight counts toward demand, not toward work's USD per 1%.
      record!("temporary", DateTime.add(ctx.t0, 3600), 200.0)

      i = Pacing.inputs(ctx.auth, DateTime.utc_now())
      assert_in_delta i.usd_per_pct, 280.0 / 10.0, 1.0e-9
      assert_in_delta i.demand_usd_h, 500.0 / 24, 1.0e-9
      assert_in_delta i.pct, 40.0, 1.0e-9
    end

    test "a rise under 3 points teaches nothing: the stored figure stands", ctx do
      record!("temporary", DateTime.add(ctx.t0, -3600), 20.0)
      sample!(ctx.auth, ctx.t0, 38.0, ctx.resets)
      record!("work", DateTime.add(ctx.t0, 60), 50.0)
      stored = ctx.auth |> Ecto.Changeset.change(pace_usd_per_pct: 25.0) |> Repo.update!()
      assert Pacing.inputs(stored, DateTime.utc_now()).usd_per_pct == 25.0
    end

    test "a sample from the previous week is not this week's start", ctx do
      record!("temporary", DateTime.add(ctx.t0, -3600), 20.0)
      sample!(ctx.auth, ctx.t0, 10.0, DateTime.add(ctx.resets, -7 * 86_400))
      record!("work", DateTime.add(ctx.t0, 60), 280.0)
      assert Pacing.inputs(ctx.auth, DateTime.utc_now()).usd_per_pct == nil
    end
  end

  describe "learning needs both records" do
    test "a sample from before UsageStats recorded anything is not this week's start" do
      resets = DateTime.utc_now() |> DateTime.add(3 * 86_400) |> DateTime.truncate(:second)
      t0 = DateTime.utc_now() |> DateTime.add(-6 * 3600) |> DateTime.truncate(:second)

      auth =
        Repo.insert!(%AnthropicAuth{
          label: "work",
          priority: 30,
          status: "available",
          pace_target: 97,
          usage_snapshot: snapshot(40.0, resets)
        })

      # The week's first sample predates every record: weight before the records
      # began is unknown, so learning from it would read USD per 1% low.
      Repo.insert!(%UsageSample{
        anthropic_auth_id: auth.id,
        at: t0,
        weekly_pct: 30.0,
        weekly_resets_at: resets
      })

      Repo.insert!(%Record{
        at: DateTime.add(t0, 3600),
        provider: "anthropic",
        account: "work",
        model: "claude-opus-5-5",
        status: 200,
        cost_usd: 280.0
      })

      assert Pacing.inputs(auth, DateTime.utc_now()).usd_per_pct == nil
      # A later sample, inside the recorded span, is a start: only the weight
      # after it counts ($280 over 40 − 30 points).
      Repo.insert!(%UsageSample{
        anthropic_auth_id: auth.id,
        at: DateTime.add(t0, 3700),
        weekly_pct: 30.0,
        weekly_resets_at: resets
      })

      Repo.insert!(%Record{
        at: DateTime.add(t0, 4000),
        provider: "anthropic",
        account: "work",
        model: "claude-opus-5-5",
        status: 200,
        cost_usd: 280.0
      })

      assert_in_delta Pacing.inputs(auth, DateTime.utc_now()).usd_per_pct, 28.0, 1.0e-9
    end
  end

  describe "the lease order and the pool" do
    setup do
      temporary =
        Repo.insert!(%AnthropicAuth{label: "temporary", priority: 10, status: "available"})

      work =
        Repo.insert!(%AnthropicAuth{
          label: "work",
          priority: 30,
          status: "available",
          pace_target: 97
        })

      Phoenix.PubSub.subscribe(ClaudiverseServer.PubSub, AnthropicAuths.pool_topic())
      %{temporary: temporary, work: work}
    end

    test "a promoted account leases before a better priority; demoted, the priority order is back",
         ctx do
      assert AnthropicAuths.pick().id == ctx.temporary.id

      promoted =
        ctx.work
        |> Ecto.Changeset.change(pace_promoted_at: DateTime.truncate(DateTime.utc_now(), :second))
        |> Repo.update!()

      assert AnthropicAuths.pick().id == ctx.work.id
      assert AnthropicAuth.rank(promoted) < AnthropicAuth.rank(ctx.temporary)
      promoted |> Ecto.Changeset.change(pace_promoted_at: nil) |> Repo.update!()
      assert AnthropicAuths.pick().id == ctx.temporary.id
    end

    test "a promoted account that is cooling is skipped like any other", ctx do
      until = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)

      ctx.work
      |> Ecto.Changeset.change(
        pace_promoted_at: DateTime.truncate(DateTime.utc_now(), :second),
        status: "cooling_down",
        cooldown_until: until
      )
      |> Repo.update!()

      assert AnthropicAuths.pick().id == ctx.temporary.id
    end

    test "run/1 promotes late in the week, the poller moves seats with cause \"pace\", and the note says why",
         ctx do
      resets = DateTime.utc_now() |> DateTime.add(20 * 3600) |> DateTime.truncate(:second)
      t0 = DateTime.utc_now() |> DateTime.add(-6 * 3600) |> DateTime.truncate(:second)

      work =
        ctx.work
        |> Ecto.Changeset.change(usage_snapshot: snapshot(60.0, resets))
        |> Repo.update!()

      Repo.insert!(%Record{
        at: DateTime.add(t0, -3600),
        provider: "anthropic",
        account: "temporary",
        model: "claude-opus-5-5",
        status: 200,
        cost_usd: 0.0
      })

      Repo.insert!(%UsageSample{
        anthropic_auth_id: work.id,
        at: t0,
        weekly_pct: 50.0,
        weekly_resets_at: resets
      })

      # $280 over 10 points = $28 per 1%; $1,680 in 24 h = $70/h of demand.
      Repo.insert!(%Record{
        at: DateTime.add(t0, 60),
        provider: "anthropic",
        account: "work",
        model: "claude-opus-5-5",
        status: 200,
        cost_usd: 280.0
      })

      Repo.insert!(%Record{
        at: DateTime.add(t0, 120),
        provider: "anthropic",
        account: "temporary",
        model: "claude-opus-5-5",
        status: 200,
        cost_usd: 1400.0
      })

      state = UsagePoller.maybe_announce_upgrade(%{best_id: nil})
      assert state.best_id == ctx.temporary.id

      assert {:ok, [%{action: :promote, label: "work"}]} = Pacing.run()
      work = Repo.reload!(work)
      assert work.pace_promoted_at
      assert work.pace_note =~ "promoted: 60.0% of 97.0%"
      assert_in_delta work.pace_usd_per_pct, 28.0, 1.0e-9
      assert AnthropicAuths.pick().id == work.id

      assert UsagePoller.maybe_announce_upgrade(state, "pace").best_id == work.id
      assert_receive {"pool", %{"change" => "pace", "current_id" => id}} when id == work.id
    end

    test "a run-dry warning goes out as a pool event, once per week", ctx do
      resets = DateTime.utc_now() |> DateTime.add(84 * 3600) |> DateTime.truncate(:second)

      work =
        ctx.work
        |> Ecto.Changeset.change(usage_snapshot: snapshot(80.0, resets), pace_usd_per_pct: 28.0)
        |> Repo.update!()

      # $1,680 in 24 h = $70/h: 17 points to go ≈ 9 h promoted, far from 84 h left, so it holds.
      Repo.insert!(%Record{
        at: DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second),
        provider: "anthropic",
        account: "work",
        model: "claude-opus-5-5",
        status: 200,
        cost_usd: 1680.0
      })

      assert {:ok, [%{action: :hold}]} = Pacing.run()

      assert_receive {"pool",
                      %{
                        "change" => "pace_warning",
                        "label" => "work",
                        "text" => "POOL PACE: work is " <> _
                      }}

      assert Repo.reload!(work).pace_warned_for == resets

      assert {:ok, _} = Pacing.run()
      refute_receive {"pool", %{"change" => "pace_warning"}}, 100
    end
  end

  describe "set_target/2" do
    test "an API key is never paced; a target is 10-99; nil stops pacing and demotes" do
      key =
        Repo.insert!(%AnthropicAuth{
          label: "api-key-1",
          kind: "api_key",
          priority: 11,
          status: "available"
        })

      assert {:error, :api_key_is_never_paced} = Pacing.set_target(key, 97)

      work = Repo.insert!(%AnthropicAuth{label: "work", priority: 30, status: "available"})
      assert {:error, :bad_target} = Pacing.set_target(work, 100)
      assert {:error, :bad_target} = Pacing.set_target(work, "97")
      assert {:ok, %{pace_target: 97}} = Pacing.set_target(work, 97)

      promoted =
        Repo.reload!(work)
        |> Ecto.Changeset.change(pace_promoted_at: DateTime.truncate(DateTime.utc_now(), :second))
        |> Repo.update!()

      assert {:ok, %{pace_target: nil, pace_promoted_at: nil}} = Pacing.set_target(promoted, nil)
    end
  end
end
