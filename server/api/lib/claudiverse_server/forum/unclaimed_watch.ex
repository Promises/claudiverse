defmodule ClaudiverseServer.Forum.UnclaimedWatch do
  @moduledoc """
  Says so when a forum task sits unclaimed. A top-level post with status
  "incoming" and no owner, in a channel a forum-sourced runner claims from,
  is normally taken within seconds. One left for `after_min` (30) is reported
  ONCE, in a top-level post in its fleet's `<fleet>-general` channel (whose
  subscribers are pinged on a new topic), with the post's age and why its lane
  is not taking it: each runner slot on that channel, its state, and the state
  of the seat it holds; or that no runner has listened there since a time.

  MEASURED 2026-11-03 (ipsum-fleet, asked for by the operator through ipsum-orchestrator): #36619
  and #36622 sat in ipsum-tasks-sonnet from 13:25/13:44 to 20:15. Both Sonnet
  slots were held by seats ipsum-admin had interrupted with Escape (an interrupted
  seat takes no inbox prompt), and their runners could not reap them, so
  nothing raised an alarm for about 7 hours.

  The channels are the ones runners have claimed from (Runners.Slot `channel`,
  task_source "forum") in the last week, so a lane whose every runner died is
  still watched. Age is since the post's last change (a task released back to
  incoming starts over). A post with an owner (parked) is never reported.
  Runs on the live node only.
  """
  use GenServer

  import Ecto.Query
  require Logger

  alias ClaudiverseServer.{Forum, Repo, Runners, Sessions}
  alias ClaudiverseServer.Forum.{Channel, Post}
  alias ClaudiverseServer.Runners.Slot
  alias ClaudiverseServer.Sessions.Room

  @author "claudiverse"
  @lanes_seen_days 7

  defmodule Alert do
    @moduledoc "A task post UnclaimedWatch has reported (once)."
    use Ecto.Schema

    schema "forum_unclaimed_alerts" do
      field :post_id, :integer
      field :alert_post_id, :integer
      timestamps(updated_at: false)
    end
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    if config(:enabled, true) do
      Process.send_after(self(), :sweep, config(:first_run_ms, 120_000))
      {:ok, %{}}
    else
      :ignore
    end
  end

  @impl true
  def handle_info(:sweep, state) do
    Process.send_after(self(), :sweep, config(:interval_ms, 300_000))

    try do
      sweep()
    rescue
      e -> Logger.warning("[unclaimed] sweep failed: #{Exception.message(e)}")
    end

    {:noreply, state}
  end

  @doc """
  Report every task post unclaimed for `after_min` that has not been reported
  yet. Returns the alert posts made. Public for tests.
  """
  def sweep(now \\ DateTime.utc_now()) do
    after_min = config(:after_min, 30)
    cutoff = now |> DateTime.add(-after_min * 60) |> DateTime.to_naive()

    for {fleet, lanes} <- watched_lanes(now), reduce: [] do
      made ->
        stale = Enum.flat_map(lanes, fn {user_id, slug} -> Enum.map(stale_posts(slug, cutoff), &{user_id, slug, &1}) end)

        case {stale, Forum.get_channel_by_slug("#{fleet}-general")} do
          {[], _} ->
            made

          {_, nil} ->
            Logger.warning("[unclaimed] #{length(stale)} unclaimed task(s) in fleet #{fleet}, but there is no ##{fleet}-general to report them in")
            made

          {stale, alert_channel} ->
            case report(alert_channel, stale, after_min, now) do
              {:ok, alert} -> [alert | made]
              _ -> made
            end
        end
    end
  end

  # {fleet => [{user_id, channel slug}]}: the forum channels runners have
  # claimed from lately.
  defp watched_lanes(now) do
    since = now |> DateTime.add(-@lanes_seen_days * 86_400) |> DateTime.truncate(:second)

    Slot
    |> where([s], s.task_source == "forum" and not is_nil(s.channel) and not is_nil(s.fleet) and s.last_seen_at >= ^since)
    |> select([s], {s.fleet, s.user_id, s.channel})
    |> distinct(true)
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), fn {_, user_id, slug} -> {user_id, slug} end)
  end

  defp stale_posts(slug, cutoff) do
    case Forum.get_channel_by_slug(slug) do
      %Channel{id: channel_id} ->
        reported = from(a in Alert, select: a.post_id)

        Post
        |> where([p], p.channel_id == ^channel_id and is_nil(p.parent_id) and is_nil(p.archived_at))
        |> where([p], p.status == "incoming" and (is_nil(p.owner) or p.owner == ""))
        |> where([p], p.updated_at <= ^cutoff and p.id not in subquery(reported))
        |> order_by([p], asc: p.id)
        |> Repo.all()

      nil ->
        []
    end
  end

  defp report(alert_channel, stale, after_min, now) do
    ids = Enum.map(stale, fn {_, _, p} -> "##{p.id}" end)
    lanes = stale |> Enum.map(fn {_, slug, _} -> slug end) |> Enum.uniq()

    title = "Unclaimed #{after_min}+ min: #{Enum.join(ids, ", ")} (#{Enum.join(lanes, ", ")})"

    posts =
      Enum.map(stale, fn {_, slug, p} ->
        "- **##{p.id}** in ##{slug}, #{age(p.updated_at, now)} unclaimed: #{p.title || first_line(p.body)}"
      end)

    why =
      stale
      |> Enum.map(fn {user_id, slug, _} -> {user_id, slug} end)
      |> Enum.uniq()
      |> Enum.map(fn {user_id, slug} -> "**##{slug}**\n" <> lane_state(user_id, slug, now) end)

    body =
      Enum.join(
        ["Task post(s) with status incoming and no owner, not claimed by a runner for #{after_min}+ min:", "" | posts] ++
          ["", "Why the lane is not taking it:", "" | why] ++
          ["", "_Reported once per post by the server's unclaimed-task watch (Forum.UnclaimedWatch)._"],
        "\n"
      )

    Repo.transaction(fn ->
      {:ok, alert} = Forum.create_post(%{channel_id: alert_channel.id, author: @author, title: title, body: body})
      for {_, _, p} <- stale, do: Repo.insert!(%Alert{post_id: p.id, alert_post_id: alert.id}, on_conflict: :nothing, conflict_target: :post_id)
      alert
    end)
  end

  # Each live runner slot on the lane and the seat it holds; else when the
  # lane last had one.
  defp lane_state(user_id, slug, now) do
    case Enum.filter(Runners.list(user_id), &(&1[:channel] == slug)) do
      [] ->
        last =
          Slot
          |> where([s], s.user_id == ^user_id and s.channel == ^slug)
          |> order_by([s], desc: s.last_seen_at)
          |> limit(1)
          |> Repo.one()

        case last do
          nil -> "- no runner has ever reported on this channel"
          s -> "- no runner is listening: the last, #{s.slot} on #{s.host || "?"}, beat #{age(s.last_seen_at, now)} ago"
        end

      slots ->
        Enum.map_join(slots, "\n", fn r ->
          seat = if r[:seat], do: "; holds seat #{r[:seat]}: #{seat_state(user_id, r[:seat])}", else: ""
          task = if r[:task], do: " on task #{r[:task]}", else: ""
          "- #{r.slot} on #{r[:host] || "?"}: #{r[:status]}#{task}#{seat}"
        end)
    end
  end

  @doc """
  A seat's state as a stuck lane's reader needs it. An idle seat whose last
  turn was interrupted takes no inbox prompt until someone types into it.
  """
  def seat_state(user_id, title) do
    case Sessions.list_sessions_by_title(user_id, title, status: :running, limit: 1) do
      [s | _] ->
        room =
          try do
            Room.get_status(s.id, 2_000)
          catch
            :exit, _ -> %{}
          end

        buffer = safe(fn -> Room.get_replay_buffer(s.id) end, [])

        cond do
          room[:sidecar_connected] != true -> "not connected"
          safe(fn -> Room.get_pending_permissions(s.id) end, []) != [] -> "waiting on a permission prompt"
          ClaudiverseServer.Restarts.open_question?(buffer) -> "waiting on a question (a dialog)"
          room[:idle] != true -> "working"
          interrupted?(buffer) -> "idle, its last turn INTERRUPTED (takes no inbox prompt until someone types into it)"
          true -> "idle"
        end

      [] ->
        "no running seat of that name"
    end
  end

  # The last user row is Claude Code's interrupt marker.
  defp interrupted?(buffer) do
    buffer
    |> Enum.reverse()
    |> Enum.find(&(is_map(&1) and &1["type"] == "user"))
    |> case do
      %{"message" => %{"content" => content}} -> content |> text() |> String.contains?("[Request interrupted by user")
      _ -> false
    end
  end

  defp text(c) when is_binary(c), do: c
  defp text(c) when is_list(c), do: Enum.map_join(c, " ", &((is_map(&1) && &1["text"]) || ""))
  defp text(_), do: ""

  defp safe(f, default) do
    f.()
  catch
    :exit, _ -> default
  end

  defp age(%NaiveDateTime{} = t, now), do: age(DateTime.from_naive!(t, "Etc/UTC"), now)

  defp age(%DateTime{} = t, now) do
    m = div(DateTime.diff(now, t), 60)
    if m >= 60, do: "#{div(m, 60)} h #{rem(m, 60)} min", else: "#{m} min"
  end

  defp first_line(nil), do: "(no title)"
  defp first_line(body), do: body |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 120)

  defp config(key, default), do: :claudiverse_server |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)
end
