defmodule ClaudiverseServer.UsageStatsWeeklyTest do
  @moduledoc """
  UsageStats.Weekly: what a week's Anthropic usage went to (work or not), who
  paid for it, the subscriptions' capacity, and the cache.
  """
  use ClaudiverseServer.DataCase, async: false

  import ClaudiverseServer.Fixtures

  alias ClaudiverseServer.AnthropicAuths.{AnthropicAuth, UsageSample}
  alias ClaudiverseServer.UsageStats.{Record, Settings, Weekly}

  @oslo "Europe/Oslo"
  # Thursday of the week of Monday 2026-12-14 (Oslo), 85 of its 168 hours gone.
  @now ~U[2026-12-17 12:00:00Z]

  setup do
    {user, _} = user_with_token()
    %{user: user}
  end

  defp session(user, title, fleet, dir),
    do: session_fixture(user, %{title: title, fleet: fleet, working_directory: dir})

  defp rec(user, at, seat, fleet, account, cost, attrs \\ %{}) do
    Repo.insert!(
      struct(
        %Record{
          user_id: user.id,
          at: at,
          seat: seat,
          fleet: fleet,
          provider: "anthropic",
          account: account,
          model: "claude-opus-5-5",
          status: 200,
          cost_usd: cost
        },
        attrs
      )
    )
  end

  defp auth(label, kind, priority, pct, resets_at) do
    Repo.insert!(%AnthropicAuth{
      label: label,
      kind: kind,
      priority: priority,
      status: "available",
      usage_snapshot: pct && %{"seven_day" => %{"utilization" => pct, "resets_at" => resets_at}},
      usage_checked_at: pct && @now
    })
  end

  defp by(list, key, value), do: Enum.find(list, &(Map.get(&1, key) == value))

  describe "week bounds" do
    test "Monday to Monday at Oslo midnight, in UTC; December is UTC+1" do
      w = Weekly.bounds(~D[2026-12-16], @oslo, @now)
      assert {w.start, w.end} == {~D[2026-12-14], ~D[2026-12-21]}
      assert {w.since, w.until} == {~U[2026-12-13 23:00:00Z], ~U[2026-12-20 23:00:00Z]}
      assert w.partial
      assert w.elapsed_fraction == Float.round(85 / 168, 4)

      # Any day of the week, Monday and Sunday included, is the same week.
      assert Weekly.bounds(~D[2026-12-14], @oslo, @now).since == w.since
      assert Weekly.bounds(~D[2026-12-20], @oslo, @now).since == w.since

      done = Weekly.bounds(~D[2026-12-08], @oslo, @now)
      assert {done.partial, done.elapsed_fraction} == {false, 1.0}

      future = Weekly.bounds(~D[2026-12-30], @oslo, @now)
      assert {future.partial, future.elapsed_fraction} == {true, 0.0}
    end

    test "summer time: UTC+2, and the week the clocks change is 167 hours" do
      summer = Weekly.bounds(~D[2026-06-17], @oslo, @now)
      assert summer.since == ~U[2026-06-14 22:00:00Z]

      # Clocks go forward on Sunday 2026-03-29.
      dst = Weekly.bounds(~D[2026-03-25], @oslo, @now)
      assert {dst.since, dst.until} == {~U[2026-03-22 23:00:00Z], ~U[2026-03-29 22:00:00Z]}
    end
  end

  describe "classification" do
    test "work fleets from the work path, their every seat, and a seat of no fleet that ran there", %{user: user} do
      session(user, "ipsum-w1", "ipsum-fleet", "/Users/me/Documents/Work/pe")
      session(user, "ipsum-w2", "ipsum-fleet", "/Users/me/src/elsewhere")
      session(user, "Work", nil, "/Users/me/Documents/Work")
      session(user, "lorem-w1", "lorem-fleet", "/Users/me/Documents/projects/lorem-fleet")

      work = Weekly.work_set(user.id, "/Work")
      assert work.fleets == MapSet.new(["ipsum-fleet"])
      assert work.titles == MapSet.new(["ipsum-w1", "ipsum-w2", "Work"])

      # The path is matched as text: LIKE's _ and % in it are literal.
      session(user, "axb", "x", "/Users/me/axb")
      session(user, "a_b", "y", "/Users/me/a_b")
      assert Weekly.work_set(user.id, "/a_b").fleets == MapSet.new(["y"])
    end

    test "a call is work by its fleet, or by its seat when it had no fleet", %{user: user} do
      session(user, "ipsum-w1", "ipsum-fleet", "/Users/me/Documents/Work/pe")
      session(user, "Work", nil, "/Users/me/Documents/Work")
      session(user, "lorem-w1", "lorem-fleet", "/Users/me/Documents/projects/lorem-fleet")

      at = ~U[2026-12-15 10:00:00Z]
      rec(user, at, "ipsum-w9", "ipsum-fleet", "work", 1.0)
      rec(user, at, "Work", nil, "work", 2.0)
      rec(user, at, "lorem-w1", "lorem-fleet", "work", 4.0)
      rec(user, at, "stranger", nil, "work", 8.0)

      r = Weekly.report(user.id, ~D[2026-12-15], @now)
      assert r.work_fleets == ["ipsum-fleet"]
      assert r.summary.this.work_usd == 3.0
      assert r.summary.this.other_usd == 12.0
      assert %{work: true} = by(r.seats, :seat, "ipsum-w9")
      assert %{work: true} = by(r.seats, :seat, "Work")
      assert %{work: false} = by(r.seats, :seat, "lorem-w1")
      assert %{work: false} = by(r.seats, :seat, "stranger")
      # No fleet is not a work fleet, but its work seat shows in it.
      assert %{work: false, this_usd: 10.0, this_work_usd: 2.0, seats: 2} = by(r.fleets, :fleet, nil)
    end
  end

  describe "fleets and slots" do
    test "a call recorded without a fleet takes its seat's, from the newest session that has one", %{user: user} do
      session(user, "norgips-v2-t65416", "old-fleet", "/Users/me/x")
      session(user, "norgips-v2-t65416", "norgips", "/Users/me/x")
      session(user, "norgips-v2-t65416", nil, "/Users/me/x")
      session(user, "ipsum-w1", "ipsum-fleet", "/Users/me/Documents/Work/pe")

      at = ~U[2026-12-15 10:00:00Z]
      rec(user, at, "norgips-v2-t65416", nil, "work", 3.0)
      rec(user, at, "norgips-v2-t65416", "norgips", "work", 4.0)
      # ipsum-fleet is a work fleet: the call is work once its fleet is known.
      rec(user, at, "ipsum-w5-t55405", nil, "work", 5.0)
      session(user, "ipsum-w5-t55405", "ipsum-fleet", "/Users/me/runner")

      r = Weekly.report(user.id, nil, @now)
      assert %{this_usd: 7.0, this_requests: 2, work: false} = by(r.fleets, :fleet, "norgips")
      assert %{this_usd: 5.0, work: true} = by(r.fleets, :fleet, "ipsum-fleet")
      assert by(r.fleets, :fleet, nil) == nil
      assert [%{seat: "norgips-v2-t65416", fleet: "norgips", this_usd: 7.0}] = Enum.filter(r.seats, &(&1.seat == "norgips-v2-t65416"))
      assert r.summary.this.work_usd == 5.0
    end

    test "a runner worker's seat carries its slot; slots sum their workers", %{user: user} do
      session(user, "norgips-ceo", "norgips", "/Users/me/x")
      at = ~U[2026-12-15 10:00:00Z]
      rec(user, at, "norgips-v2-t65416", "norgips", "work", 3.0)
      rec(user, at, "norgips-v2-t65417", "norgips", "work", 4.0)
      rec(user, ~U[2026-12-09 10:00:00Z], "norgips-v2-t65001", "norgips", "work", 2.0)
      rec(user, at, "stadia-g2-t3997", "stadia-fw", "work", 1.0)
      rec(user, at, "norgips-ceo", "norgips", "work", 9.0)
      rec(user, at, "release-t12", nil, "work", 1.0)

      r = Weekly.report(user.id, nil, @now)

      assert r.slots == [
               %{slot: "norgips-v2", fleet: "norgips", work: false, workers: 3, this_usd: 7.0, previous_usd: 2.0,
                 this_requests: 2, previous_requests: 1},
               %{slot: "stadia-g2", fleet: "stadia-fw", work: false, workers: 1, this_usd: 1.0, previous_usd: 0.0,
                 this_requests: 1, previous_requests: 0}
             ]

      assert %{slot: "norgips-v2"} = by(r.seats, :seat, "norgips-v2-t65417")
      assert %{slot: nil} = by(r.seats, :seat, "norgips-ceo")
      # Two digits is not a task number.
      assert %{slot: nil} = by(r.seats, :seat, "release-t12")
      assert length(r.seats) == 6
    end
  end

  describe "a week and the one before" do
    setup %{user: user} do
      session(user, "ipsum-w1", "ipsum-fleet", "/Users/me/Documents/Work/pe")
      session(user, "ipsum-w2", "ipsum-fleet", "/Users/me/src/elsewhere")
      session(user, "Work", nil, "/Users/me/Documents/Work")
      session(user, "lorem-w1", "lorem-fleet", "/Users/me/Documents/projects/lorem-fleet")

      t = ~U[2026-12-15 10:00:00Z]
      rec(user, t, "ipsum-w1", "ipsum-fleet", "work", 60.0)
      rec(user, t, "ipsum-w1", "ipsum-fleet", "work", 40.0)
      rec(user, t, "ipsum-w2", "ipsum-fleet", "personal", 35.0)
      rec(user, t, "Work", nil, "work-2", 20.0)
      rec(user, t, "lorem-w1", "lorem-fleet", "work", 200.0)
      rec(user, t, "lorem-w1", "lorem-fleet", "personal", 50.0)
      # A failed call has no weight and is not a request served.
      rec(user, t, "lorem-w1", "lorem-fleet", "work", nil, %{status: 429})
      # Other providers: requests only, never money, never work.
      rec(user, t, "ipsum-w1", "ipsum-fleet", "zai-1", nil, %{provider: "zai", model: "glm-5.3"})
      # Monday 00:30 in Oslo is Sunday 23:30 UTC: this week.
      rec(user, ~U[2026-12-13 23:30:00Z], "Work", nil, "work-2", 10.0)
      # Sunday 23:30 in Oslo: last week.
      rec(user, ~U[2026-12-13 22:30:00Z], "lorem-w1", "lorem-fleet", "personal", 70.0)
      rec(user, ~U[2026-12-09 10:00:00Z], "ipsum-w1", "ipsum-fleet", "personal", 40.0)
      :ok
    end

    test "summary, who pays, and the projection of a partial week", %{user: user} do
      r = Weekly.report(user.id, nil, @now)

      assert %{start: ~D[2026-12-14], partial: true} = r.week
      assert %{start: ~D[2026-12-07], partial: false} = r.previous_week

      this = r.summary.this
      assert {this.work_usd, this.other_usd, this.requests} == {165.0, 250.0, 7}
      assert this.work_share == Float.round(165 / 415, 4)
      assert this.projected_work_usd == Float.round(165 / Float.round(85 / 168, 4), 4)

      prev = r.summary.previous
      assert {prev.work_usd, prev.other_usd, prev.requests, prev.projected_work_usd} == {40.0, 70.0, 2, nil}

      # work-paid: work, work-2 (and the API keys of those organisations).
      assert r.who_pays.this == %{
               work_on_work_paid_usd: 130.0,
               work_on_operator_paid_usd: 35.0,
               other_on_work_paid_usd: 200.0,
               other_on_operator_paid_usd: 50.0,
               work_paid_usd: 330.0,
               net_usd: 165.0
             }

      assert %{work_on_operator_paid_usd: 40.0, other_on_operator_paid_usd: 70.0, net_usd: -40.0} =
               r.who_pays.previous
    end

    test "fleets, seats and accounts sorted by this week, with last week beside", %{user: user} do
      r = Weekly.report(user.id, ~D[2026-12-20], @now)

      assert Enum.map(r.fleets, & &1.fleet) == ["lorem-fleet", "ipsum-fleet", nil]

      assert %{work: true, this_usd: 135.0, previous_usd: 40.0, this_requests: 3, previous_requests: 1, seats: 2} =
               by(r.fleets, :fleet, "ipsum-fleet")

      assert %{work: false, this_usd: 250.0, previous_usd: 70.0} = by(r.fleets, :fleet, "lorem-fleet")

      assert Enum.map(r.seats, & &1.seat) == ["lorem-w1", "ipsum-w1", "ipsum-w2", "Work"]
      assert %{this_usd: 100.0, previous_usd: 40.0, this_requests: 2, work: true} = by(r.seats, :seat, "ipsum-w1")

      assert Enum.map(r.accounts, &{&1.account, &1.work_paid, &1.this_usd, &1.previous_usd}) == [
               {"work", true, 300.0, 0.0},
               {"personal", false, 85.0, 110.0},
               {"work-2", true, 30.0, 0.0}
             ]

      assert r.other_providers == [%{provider: "zai", this_requests: 1, previous_requests: 0}]
    end

    test "the previous week is the week before the one asked for", %{user: user} do
      r = Weekly.report(user.id, ~D[2026-12-10], @now)
      assert {r.week.start, r.previous_week.start} == {~D[2026-12-07], ~D[2026-11-30]}
      assert {r.summary.this.work_usd, r.summary.this.other_usd} == {40.0, 70.0}
      assert r.summary.previous.requests == 0
    end

    test "a completed week is kept until restart; the current week for five minutes", %{user: user} do
      before = Weekly.report(user.id, ~D[2026-12-08], @now)
      rec(user, ~U[2026-12-10 10:00:00Z], "lorem-w1", "lorem-fleet", "personal", 1000.0)

      assert Weekly.report(user.id, ~D[2026-12-08], DateTime.add(@now, 86_400)).summary.this ==
               before.summary.this

      current = Weekly.report(user.id, nil, @now)
      rec(user, ~U[2026-12-16 10:00:00Z], "lorem-w1", "lorem-fleet", "personal", 5.0)

      assert Weekly.report(user.id, nil, DateTime.add(@now, 60)).summary.this.other_usd ==
               current.summary.this.other_usd

      assert Weekly.report(user.id, nil, DateTime.add(@now, 301)).summary.this.other_usd == 255.0
    end
  end

  describe "capacity" do
    # work's window began 2026-12-13 08:00 UTC.
    @resets "2026-12-20T08:00:00+00:00"

    setup %{user: user} do
      # The first record must reach back to a window's start for it to be measured.
      rec(user, ~U[2026-12-13 07:00:00Z], "s", nil, "zai-1", nil, %{provider: "zai"})
      :ok
    end

    test "measured at 20% or more; by plan below it; unknown without a plan", %{user: user} do
      Settings.put(user.id, %{usage_plans: %{"work" => "ultra", "work-2" => "ultra", "personal" => "max"}})
      auth("temporary", "oauth", 10, 5.0, @resets)
      auth("personal", "oauth", 20, 15.0, @resets)
      auth("work-2", "oauth", 30, 10.0, @resets)
      auth("work", "oauth", 40, 50.0, @resets)
      auth("api-key-2", "api_key", 12, nil, nil)

      # 500 USD over 50% = 10 USD per 1%: 1,000 a week, 100 per Pro unit.
      rec(user, ~U[2026-12-14 10:00:00Z], "s", nil, "work", 300.0)
      rec(user, ~U[2026-12-15 10:00:00Z], "s", nil, "work", 200.0)
      # Before its window began: not this window's use.
      rec(user, ~U[2026-12-13 07:30:00Z], "s", nil, "work", 999.0)
      rec(user, ~U[2026-12-15 10:00:00Z], "s", nil, "api-key-2", 5.0)

      r = Weekly.report(user.id, nil, @now)
      cap = r.capacity.this

      # Work's in work_accounts order, then the operator's by priority, highest first.
      assert Enum.map(cap.accounts, &{&1.label, &1.paid_by, &1.method, &1.capacity_usd}) == [
               {"work", "work", "measured", 1000.0},
               {"work-2", "work", "plan", 1000.0},
               {"personal", "operator", "plan", 500.0},
               {"temporary", "operator", "unknown", nil}
             ]

      assert {cap.work_usd, cap.operator_usd, cap.total_usd} == {2000.0, 500.0, 2500.0}
      assert r.capacity_usd == 2000.0
      assert %{utilization: 50.0, plan: "ultra", plan_units: 10, current_estimate: false} = hd(cap.accounts)
      # API keys have no week: not a segment, their use shown on its own.
      assert r.summary.this.api_keys_usd == 5.0
      assert r.summary.this.work_of_capacity == 0.0
    end

    test "nothing measurable: every account unknown", %{user: user} do
      auth("work", "oauth", 40, 10.0, @resets)
      r = Weekly.report(user.id, nil, @now)
      assert [%{label: "work", method: "unknown", capacity_usd: nil}] = r.capacity.this.accounts
      assert {r.capacity_usd, r.summary.this.work_of_capacity} == {nil, nil}
    end

    test "a past week measures from its own last sample, else takes the current value, so marked", %{user: user} do
      work = auth("work", "oauth", 40, 50.0, @resets)
      auth("personal", "oauth", 20, 50.0, @resets)
      rec(user, ~U[2026-12-14 10:00:00Z], "s", nil, "work", 500.0)
      rec(user, ~U[2026-12-14 10:00:00Z], "s", nil, "personal", 250.0)

      # work's window from 2026-12-06 08:00: 400 USD by a 20% reading on the 12th.
      rec(user, ~U[2026-12-06 07:00:00Z], "s", nil, "zai-1", nil, %{provider: "zai"})
      rec(user, ~U[2026-12-08 10:00:00Z], "s", nil, "work", 400.0)
      rec(user, ~U[2026-12-13 01:00:00Z], "s", nil, "work", 77.0)

      Repo.insert!(%UsageSample{
        anthropic_auth_id: work.id,
        at: ~U[2026-12-12 09:00:00Z],
        weekly_pct: 20.0,
        weekly_resets_at: ~U[2026-12-13 08:00:00Z]
      })

      r = Weekly.report(user.id, nil, @now)
      assert %{method: "measured", capacity_usd: 1000.0} = by(r.capacity.this.accounts, :label, "work")

      prev = r.capacity.previous.accounts
      assert %{method: "measured", capacity_usd: 2000.0, current_estimate: false} = by(prev, :label, "work")
      assert %{method: "measured", capacity_usd: 500.0, current_estimate: true} = by(prev, :label, "personal")
    end
  end
end
