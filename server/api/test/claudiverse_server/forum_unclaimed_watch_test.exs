defmodule ClaudiverseServer.ForumUnclaimedWatchTest do
  @moduledoc """
  Forum.UnclaimedWatch: a forum task no runner claims for 30 min is reported
  once, in its fleet's -general channel, with why its lane is not taking it.
  Shaped on 2026-11-03: #36619/#36622 sat in ipsum-tasks-sonnet for 7 hours.
  """
  use ClaudiverseServer.DataCase, async: false

  import ClaudiverseServer.Fixtures
  import Ecto.Query

  alias ClaudiverseServer.{Forum, Repo, Runners}
  alias ClaudiverseServer.Forum.{Post, UnclaimedWatch}

  setup do
    user = user_fixture()
    {:ok, lane} = Forum.create_channel(%{slug: "ipsum-tasks-sonnet", title: "Sonnet tasks"})
    {:ok, general} = Forum.create_channel(%{slug: "ipsum-general", title: "ipsum-fleet general"})
    {:ok, other} = Forum.create_channel(%{slug: "ipsum-notes", title: "not a lane"})
    on_exit(fn -> :ok end)
    %{user: user, lane: lane, general: general, other: other}
  end

  defp beat(user, slot, extra \\ %{}) do
    :ok = Runners.heartbeat(user.id, Map.merge(%{slot: slot, fleet: "ipsum-fleet", state: "idle", channel: "ipsum-tasks-sonnet", task_source: "forum", host: "m5", task: nil}, extra))
  end

  defp post!(channel, attrs) do
    {:ok, p} = Forum.create_post(Map.merge(%{channel_id: channel.id, author: "ipsum-admin", body: "do it"}, attrs))
    p
  end

  defp age!(post, minutes) do
    t = NaiveDateTime.utc_now() |> NaiveDateTime.add(-minutes * 60) |> NaiveDateTime.truncate(:second)
    Repo.update_all(from(p in Post, where: p.id == ^post.id), set: [updated_at: t, inserted_at: t])
  end

  defp alerts(general), do: Post |> where(channel_id: ^general.id) |> Repo.all()

  test "a task unclaimed 30+ min is reported once in ipsum-general with its lane's slots; owned, fresh, replies and other channels are not", ctx do
    beat(ctx.user, "ipsum-w7", %{state: "busy", seat: "ipsum-w7-t36490", task: "36490"})
    beat(ctx.user, "ipsum-w9")

    stale = post!(ctx.lane, %{title: "OPUS REVIEW #1471", status: "incoming"})
    age!(stale, 45)
    parked = post!(ctx.lane, %{title: "parked", status: "incoming", owner: "ipsum-admin"})
    age!(parked, 600)
    fresh = post!(ctx.lane, %{title: "just posted", status: "incoming"})
    reply = post!(ctx.lane, %{parent_id: stale.id, body: "a reply"})
    age!(reply, 90)
    elsewhere = post!(ctx.other, %{title: "not a lane", status: "incoming"})
    age!(elsewhere, 90)

    assert [alert] = UnclaimedWatch.sweep()
    assert alert.channel_id == ctx.general.id
    assert alert.author == "claudiverse"
    assert alert.title == "Unclaimed 30+ min: ##{stale.id} (ipsum-tasks-sonnet)"
    assert alert.body =~ "##{stale.id}** in #ipsum-tasks-sonnet, 45 min unclaimed: OPUS REVIEW #1471"
    assert alert.body =~ "ipsum-w7 on m5: busy on task 36490; holds seat ipsum-w7-t36490: no running seat of that name"
    assert alert.body =~ "ipsum-w9 on m5: idle"
    for p <- [parked, fresh, elsewhere], do: refute(alert.body =~ "##{p.id}")

    # Once per post: the next sweep says nothing more.
    assert UnclaimedWatch.sweep() == []
    assert length(alerts(ctx.general)) == 1
  end

  test "a lane whose runners all stopped is still watched, and says when it last had one", ctx do
    beat(ctx.user, "ipsum-w7")
    :ok = Runners.heartbeat(ctx.user.id, %{slot: "ipsum-w7", fleet: "ipsum-fleet", state: "stopped", channel: "ipsum-tasks-sonnet", task_source: "forum", host: "m5", task: nil})

    stale = post!(ctx.lane, %{title: "nobody home", status: "incoming"})
    age!(stale, 31)

    assert [alert] = UnclaimedWatch.sweep()
    assert alert.body =~ "no runner is listening: the last, ipsum-w7 on m5, beat 0 min ago"
  end

  test "29 minutes is not yet stale; a fleet without a -general channel is not reported (and not marked)", ctx do
    beat(ctx.user, "ipsum-w9")
    early = post!(ctx.lane, %{title: "early", status: "incoming"})
    age!(early, 29)
    assert UnclaimedWatch.sweep() == []

    :ok = Runners.heartbeat(ctx.user.id, %{slot: "x-w1", fleet: "xfleet", state: "idle", channel: "ipsum-notes", task_source: "forum", host: "m5", task: nil})
    orphan = post!(ctx.other, %{title: "no general", status: "incoming"})
    age!(orphan, 60)
    assert UnclaimedWatch.sweep() == []
    assert Repo.all(UnclaimedWatch.Alert) == []
  end
end
