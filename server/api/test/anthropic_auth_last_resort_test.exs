defmodule ClaudiverseServer.AnthropicAuthLastResortTest do
  @moduledoc """
  With every account cooling, a lease still gets an account cooled ONLY by the
  usage poll's 95% margin whose limits are all under 100%.

  🔴 Operator 2026-10-03: Work sat at weekly 96% (poll margin) while Personal
  was out of its 5-hour session — and the fleet had no account at all.
  """
  # Not async: SQLite has one writer, and parallel sandbox transactions on
  # anthropic_auths timed out with "Database busy" (measured 2026-10-04).
  use ClaudiverseServer.DataCase, async: false

  alias ClaudiverseServer.AnthropicAuths
  alias ClaudiverseServer.AnthropicAuths.{AnthropicAuth, UsagePoller}

  defp in_seconds(s), do: DateTime.utc_now() |> DateTime.add(s, :second) |> DateTime.truncate(:second)

  defp limits(pairs), do: %{"limits" => for({k, p} <- pairs, do: %{"kind" => k, "percent" => p})}

  defp auth!(label, priority, attrs) do
    Repo.insert!(struct(%AnthropicAuth{label: label, priority: priority, status: "cooling_down"}, attrs))
  end

  defp personal_out_of_session!,
    do: auth!("Personal", 10, %{cooldown_until: in_seconds(600), cooldown_reason: "session at 100% >= 95% (usage poll)",
                                 usage_snapshot: limits(session: 100, weekly_all: 14)})

  test "every account cooling: the one inside its margin is leased", _ do
    personal_out_of_session!()
    work = auth!("Work", 100, %{cooldown_until: in_seconds(86_400), cooldown_reason: "weekly_all at 96% >= 95% (usage poll)",
                                usage_snapshot: limits(session: 0, weekly_all: 96)})
    assert AnthropicAuths.pick().id == work.id
  end

  test "a 429-derived cooldown is never a last resort", _ do
    personal_out_of_session!()
    auth!("Work", 100, %{cooldown_until: in_seconds(900), cooldown_reason: "rate limited (429)",
                         usage_snapshot: limits(weekly_all: 90)})
    assert AnthropicAuths.pick() == nil
  end

  test "a limit actually at 100% is never a last resort", _ do
    personal_out_of_session!()
    auth!("Work", 100, %{cooldown_until: in_seconds(86_400), cooldown_reason: "weekly_all at 100% >= 95% (usage poll)",
                         usage_snapshot: limits(weekly_all: 100)})
    assert AnthropicAuths.pick() == nil
  end

  test "an available account always wins over a last resort", _ do
    auth!("Work", 100, %{cooldown_until: in_seconds(86_400), cooldown_reason: "weekly_all at 96% >= 95% (usage poll)",
                         usage_snapshot: limits(weekly_all: 96)})
    personal = Repo.insert!(%AnthropicAuth{label: "Personal", priority: 10, status: "available"})
    assert AnthropicAuths.pick().id == personal.id
  end

  test "when an account comes back after a last-resort period, seats are told to move back" do
    # The poll found nothing leasable (seats on a last resort)...
    assert UsagePoller.maybe_announce_upgrade(%{best_id: nil}) |> Map.get(:best_id) == :none
    # ...then Personal is available again: that is an improvement to announce.
    personal = Repo.insert!(%AnthropicAuth{label: "Personal", priority: 10, status: "available"})
    assert UsagePoller.maybe_announce_upgrade(%{best_id: :none}).best_id == personal.id

    # The announcement's pool event is handled by Notifications.Router, which
    # reads the account's label on this test's connection: let it finish here.
    # Ended under it, the next test's first insert met "Database busy"
    # (measured 2026-11-27, 4 runs in 6 once pick/1 grew a query).
    :sys.get_state(ClaudiverseServer.Notifications.Router)
  end

  test "the usage poll never overrides or lifts an operator-set cooldown", _ do
    until = in_seconds(15 * 3600)
    reason = "operator 2026-11-27: use only the API keys (not a poll reason)"

    # The limit carries a resets_at, so without the guard the poll WOULD write
    # its own cooldown (positive control on the mutation).
    snap = %{"limits" => [%{"kind" => "session", "percent" => 0},
                          %{"kind" => "weekly_all", "percent" => 100,
                            "resets_at" => "2026-11-30T00:00:00Z"}]}
    auth!("Personal", 10, %{cooldown_until: until, cooldown_reason: reason, usage_snapshot: snap})

    # The poll would cool it for weekly 100% and would lift it at 0%: with an
    # operator reason, neither happens.
    assert UsagePoller.apply_threshold(Repo.get_by!(AnthropicAuth, label: "Personal")) == :ok
    row = Repo.get_by!(AnthropicAuth, label: "Personal")
    assert row.cooldown_reason == reason
    assert row.cooldown_until == until
    assert AnthropicAuths.pick() == nil, "not margin-eligible: the reason is not the poll's"
  end

  test "extra usage left keeps an account at 100% usable; spent, it is cooled again", _ do
    resets = DateTime.utc_now() |> DateTime.add(86_400, :second) |> DateTime.truncate(:second)
    limits = [%{"kind" => "weekly_all", "percent" => 100, "resets_at" => DateTime.to_iso8601(resets)}]
    # As measured on work 2026-11-28 19:18Z: $29.79 of $45 used.
    extra = %{"is_enabled" => true, "spend_limit_reached" => false, "utilization" => 66.2, "monthly_limit" => 4500, "used_credits" => 2979}

    work = Repo.insert!(%AnthropicAuth{label: "Work", priority: 50, status: "cooling_down", cooldown_until: resets,
                                       cooldown_reason: "weekly_all at 100% >= 99% (usage poll)",
                                       usage_snapshot: %{"limits" => limits, "extra_usage" => extra}})

    # The poll's own cooldown is lifted: the account can still be billed.
    assert {:ok, _} = UsagePoller.apply_threshold(work)
    assert Repo.get!(AnthropicAuth, work.id).status == "available"
    assert AnthropicAuths.pick().id == work.id

    # Spent (or switched off): cooled until the limit resets, as before.
    for spent <- [%{extra | "spend_limit_reached" => true}, %{extra | "utilization" => 100.0}, %{extra | "is_enabled" => false}] do
      row = Repo.get!(AnthropicAuth, work.id)
      {:ok, row} = row |> Ecto.Changeset.change(status: "available", cooldown_until: nil, cooldown_reason: nil,
                                                usage_snapshot: %{"limits" => limits, "extra_usage" => spent}) |> Repo.update()
      assert {:ok, _} = UsagePoller.apply_threshold(row)
      assert Repo.get!(AnthropicAuth, work.id).cooldown_until == resets, inspect(spent)
    end
  end

  test "an operator cooldown that has expired no longer exempts the account from the poll", _ do
    # As measured 2026-11-28: work's forced cooldown had ended, its reason still
    # read "operator ...", and it sat available at weekly 100%.
    reason = "operator 2026-11-27: use only the API keys for now"
    resets = DateTime.utc_now() |> DateTime.add(86_400, :second) |> DateTime.truncate(:second)
    snap = %{"limits" => [%{"kind" => "weekly_all", "percent" => 100, "resets_at" => DateTime.to_iso8601(resets)}]}

    Repo.insert!(%AnthropicAuth{label: "Work", priority: 50, status: "available", cooldown_until: nil,
                                cooldown_reason: reason, usage_snapshot: snap})

    assert {:ok, _} = UsagePoller.apply_threshold(Repo.get_by!(AnthropicAuth, label: "Work"))
    row = Repo.get_by!(AnthropicAuth, label: "Work")
    assert row.status == "cooling_down"
    assert row.cooldown_until == resets
    assert row.cooldown_reason =~ "(usage poll)"

    # The same reason with a cooldown still in the future is left alone (control).
    until = in_seconds(3600)
    auth!("Personal", 10, %{cooldown_until: until, cooldown_reason: reason, usage_snapshot: snap})
    assert UsagePoller.apply_threshold(Repo.get_by!(AnthropicAuth, label: "Personal")) == :ok
    assert Repo.get_by!(AnthropicAuth, label: "Personal").cooldown_reason == reason
  end
end
