defmodule ClaudiverseServer.Forge.Poller do
  @moduledoc """
  Reads Forgejo and Gitea servers for the `fj:` titles seats watch, and pings
  them (Router.forge/4). The GitHub poller's rules, for a forge's API:

  Only repositories some seat of the user watches are read, each every
  `poll_interval_s` (#{120} s by default; `config :claudiverse_server,
  ClaudiverseServer.Forge.Poller, poll_interval_s: …`), with the user's token
  for its host if there is a usable one, else without (a public repository):

  - `GET /repos/:repo/issues?state=all&since=` (pull requests are in it,
    pages of 50): opened, closed and merged, by their own times;
  - `GET /repos/:repo/issues/comments?since=`, only when the issues listing
    had something in it: comments on either;
  - for each pull request that changed, `GET /repos/:repo/pulls/:n/reviews`;
  - `GET /repos/:repo/pulls?state=open`, kept compact in the cursor (number,
    title, head sha): a known pull request whose head changed has new commits;
  - for each open pull request whose head has not settled,
    `GET /repos/:repo/statuses/:sha`: a head settling on passed or failed is
    sent once, and so is the merge queue's own status (context `queue`).

  A repository's window runs from its cursor (`forge_cursors`) to the forge's
  own clock (its Date header) less #{2} s. The cursor moves only when every
  request of a read succeeded, and only then is anything sent, so a failure
  reads the window again. A repository read for the first time sends nothing.

  A host that answers 429 or 5xx, or cannot be reached, is left alone for
  twice the interval, then twice that, up to #{div(1800, 60)} min; a read that
  succeeds resets it. A token the forge refuses (401) is marked and `@forge`
  hears of it once; it is asked again every #{div(900, 60)} min, and `@forge`
  hears when it works again. Disabled in tests, which call `poll_repo/5`.
  """
  use GenServer
  import Ecto.Query, only: [from: 2]
  require Logger

  alias ClaudiverseServer.Forge
  alias ClaudiverseServer.Forge.{Client, Cursor, Events, Token}
  alias ClaudiverseServer.Notifications.{PingText, Router}
  alias ClaudiverseServer.Repo

  @tick_ms 15_000
  @default_every_s 120
  @margin_s 2
  @page 50
  @max_pages 10
  @backoff_max_s 1800
  @refused_recheck_s 900
  # A head with no statuses yet is asked again until this old: CI posts its
  # first status a little after a push (MEASURED: an empty state for such a head).
  @none_settles_s 600
  # A pull request that left the open list while its merge queue status was
  # pending is asked again this long: the queue's success was posted 2 s after
  # the merge (MEASURED on OpenRAC's forge, 2026-12-17).
  @left_track_s 3600

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    if enabled?(), do: Process.send_after(self(), :tick, @tick_ms)
    # next: {user, key} => when it is due (monotonic s). backoff: host => %{until, delay}.
    {:ok, %{next: %{}, backoff: %{}, running: false, tick_ref: nil}}
  end

  defp config, do: Application.get_env(:claudiverse_server, __MODULE__, [])
  defp enabled?, do: Keyword.get(config(), :enabled, true)

  @doc "Seconds between reads of a repository: `poll_interval_s`, #{@default_every_s} by default."
  def every_s, do: Keyword.get(config(), :poll_interval_s, @default_every_s)

  @impl true
  def handle_info(:tick, %{running: true} = state) do
    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, state}
  end

  # As GitHub.Poller: the tick runs in a monitored task, so one that dies
  # still clears `running`.
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, @tick_ms)
    task = Task.Supervisor.async_nolink(ClaudiverseServer.Tasks, fn -> tick(state) end)
    {:noreply, %{state | running: true, tick_ref: task.ref}}
  end

  def handle_info({ref, %{next: next, backoff: backoff}}, %{tick_ref: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{state | next: next, backoff: backoff, running: false, tick_ref: nil}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{tick_ref: ref} = state) do
    Logger.warning("forge poller: a tick died (#{inspect(reason, limit: 5) |> String.slice(0, 300)}); the next tick runs as usual")
    {:noreply, %{state | running: false, tick_ref: nil}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp tick(state) do
    now = System.monotonic_time(:second)
    every = every_s()

    Enum.reduce(users(), state, fn user_id, st ->
      repos = watched(user_id)
      tokens = fresh_tokens(user_id)

      Enum.reduce(repos, st, fn {host, repo}, acc ->
        key = {user_id, Events.key(host, repo)}

        if due?(acc, key, now) and not backing_off?(acc, host, now) do
          result = poll_repo(user_id, host, repo, Forge.base_url_for(tokens, host), Forge.reader(tokens, host))
          after_poll(acc, key, host, result, now, every)
        else
          acc
        end
      end)
    end)
  rescue
    e ->
      Logger.warning("[forge] poll failed: #{Exception.message(e)}")
      state
  end

  # Every user with a forge token or a seat watching a forge.
  defp users do
    Repo.all(from u in ClaudiverseServer.Accounts.User, select: u.id)
  end

  # (Monotonic time is often negative: "never scheduled" must not read as 0.)
  defp due?(st, key, now), do: not (Map.has_key?(st.next, key) and st.next[key] > now)

  @doc "Whether `host` is being left alone after a 429, a 5xx or a timeout."
  def backing_off?(st, host, now), do: match?(%{until: until} when until > now, st.backoff[host])

  @doc """
  The schedule after a read of `key` on `host` at `now`: due again in `every`
  seconds; a {:backoff, _} result leaves the host alone for twice the last
  delay (twice `every` the first time, at most #{div(@backoff_max_s, 60)} min),
  and a read that succeeded ends a backoff.
  """
  def after_poll(st, key, host, result, now, every) do
    st = %{st | next: Map.put(st.next, key, now + every)}

    case result do
      {:ok, _} ->
        %{st | backoff: Map.delete(st.backoff, host)}

      {:backoff, why} ->
        delay = next_delay(st.backoff[host], every)
        Logger.info("forge: #{host} #{why}; leaving it alone #{delay} s")
        %{st | backoff: Map.put(st.backoff, host, %{until: now + delay, delay: delay})}

      _ ->
        st
    end
  end

  @doc "The next backoff: twice the last (or twice `every`), at most #{@backoff_max_s} s."
  def next_delay(nil, every), do: min(every * 2, @backoff_max_s)
  def next_delay(%{delay: d}, _every), do: min(d * 2, @backoff_max_s)

  @doc "The repositories `user_id`'s seats watch on forges: [{host, owner/repo}], as the titles spell them."
  def watched(user_id) do
    user_id |> Router.watched() |> Enum.flat_map(&List.wrap(Events.repo_watch(&1))) |> Enum.uniq()
  end

  @doc """
  `user_id`'s tokens, a refused one checked again when its last check is over
  #{div(@refused_recheck_s, 60)} min old (`@forge` hears when it works again).
  """
  def fresh_tokens(user_id) do
    now = DateTime.utc_now()

    for t <- Forge.list(user_id) do
      age = if t.checked_at, do: DateTime.diff(now, t.checked_at), else: :infinity

      with "unauthorized" <- t.status, true <- age > @refused_recheck_s, {:ok, fresh} <- Forge.check(t) do
        if fresh.status == "ok" do
          Router.forge(user_id, Forge.host_of(t.base_url), ["@forge"],
            "Forge token #{label(t)} for #{Forge.host_of(t.base_url)} works again (it was refused with 401 earlier); watches read with it")
        end

        fresh
      else
        _ -> t
      end
    end
  end

  # --- a repository -------------------------------------------------------------------

  @doc """
  Read `repo` on `host` (at `base_url`) since its cursor, with `token` (nil:
  without one), and ping what happened. {:ok, events sent (or :started)},
  {:backoff, why} (429, 5xx, unreachable), {:unauthorized, why} or {:error, why}.
  """
  def poll_repo(user_id, host, repo, base_url, token) do
    key = Events.key(host, repo)
    cursor = Cursor.get(user_id, key) || %{}
    secret = token && Forge.secret(token)
    ctx = %{user_id: user_id, host: host, repo: repo, base_url: base_url, token: token, secret: secret}

    case {token != nil and secret == nil, parse(cursor["since"])} do
      {true, _} ->
        {:error, "token #{token.label} cannot be decrypted"}

      {false, nil} ->
        # The first read only starts the window (and asks for one item).
        with {:ok, r} <- ask(ctx, "/repos/#{repo}/issues?state=all&limit=1") do
          :ok = Cursor.put(user_id, key, %{"since" => iso(window_end(r))})
          {:ok, :started}
        end

      {false, from} ->
        read(ctx, key, cursor, from)
    end
  end

  defp read(ctx, key, cursor, from) do
    repo = ctx.repo
    issues = fn page -> "/repos/#{repo}/issues?state=all&since=#{URI.encode_www_form(iso(from))}&limit=#{@page}&page=#{page}" end

    with {:ok, first} <- ask(ctx, issues.(1)),
         # A forge clock behind the cursor (skew) is an empty window, never one that moves back.
         to = Enum.max([window_end(first), from], DateTime),
         {:ok, items} <- pages(ctx, first, issues),
         {:ok, pulls} <- merge_lookups(ctx, items, from, to),
         {:ok, comments} <- comments(ctx, items, from),
         {:ok, reviews} <- reviews(ctx, items, from),
         {:ok, open} <- open_pulls(ctx),
         {:ok, ci, ci_events} <- checks(ctx, open, cursor, items, to) do
      ev = Map.take(ctx, [:base_url, :host, :repo])
      titles = Map.new(items, &{&1["number"], {&1["title"], is_map(&1["pull_request"])}})

      events =
        Events.from_issues(ev, items, pulls, from, to) ++
          Events.from_comments(ev, comments, titles, from, to) ++
          Enum.flat_map(reviews, fn {n, title, rs} -> Events.from_reviews(ev, n, title, rs, from, to) end) ++
          new_commits(ev, cursor["open"], open) ++
          ci_events

      :ok = Cursor.put(ctx.user_id, key, %{"since" => iso(to), "open" => open, "ci" => ci})
      for e <- events, do: Router.forge(ctx.user_id, ctx.host, Events.titles(e), Events.text(e))
      {:ok, length(events)}
    end
  end

  # Pull requests that closed in the window where the listing does not say whether they merged.
  defp merge_lookups(ctx, items, from, to) do
    Enum.reduce_while(items, {:ok, %{}}, fn item, {:ok, acc} ->
      if Events.needs_merge_lookup?(item, from, to) do
        case ask(ctx, "/repos/#{ctx.repo}/pulls/#{item["number"]}") do
          {:ok, %{body: %{} = pr}} -> {:cont, {:ok, Map.put(acc, item["number"], pr)}}
          {:ok, _} -> {:halt, {:error, "#{ctx.host} answered pull #{item["number"]} with no object"}}
          other -> {:halt, other}
        end
      else
        {:cont, {:ok, acc}}
      end
    end)
  end

  # A new comment changes its issue's updated_at, so an empty listing has none.
  defp comments(_ctx, [], _from), do: {:ok, []}

  defp comments(ctx, _items, from) do
    get_all(ctx, fn page -> "/repos/#{ctx.repo}/issues/comments?since=#{URI.encode_www_form(iso(from))}&limit=#{@page}&page=#{page}" end)
  end

  # The reviews of each pull request in `items` that changed since `from`.
  defp reviews(ctx, items, from) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      if is_map(item["pull_request"]) and PingText.within?(item["updated_at"], from, DateTime.add(DateTime.utc_now(), 3600)) do
        case get_all(ctx, fn page -> "/repos/#{ctx.repo}/pulls/#{item["number"]}/reviews?limit=#{@page}&page=#{page}" end) do
          {:ok, rs} -> {:cont, {:ok, [{item["number"], item["title"], rs} | acc]}}
          other -> {:halt, other}
        end
      else
        {:cont, {:ok, acc}}
      end
    end)
  end

  # The open pull requests, compact: number, title, head sha.
  defp open_pulls(ctx) do
    with {:ok, all} <- get_all(ctx, fn page -> "/repos/#{ctx.repo}/pulls?state=open&limit=#{@page}&page=#{page}" end) do
      {:ok, for(pr <- all, is_integer(pr["number"]), do: %{"number" => pr["number"], "title" => pr["title"], "head" => get_in(pr, ["head", "sha"])})}
    end
  end

  # A known open pull request (in the last read's open list) whose head moved.
  defp new_commits(_ev, before, _open) when not is_list(before), do: []

  defp new_commits(ev, before, open) do
    heads = Map.new(before, &{&1["number"], &1["head"]})

    for pr <- open, was = heads[pr["number"]], is_binary(was), is_binary(pr["head"]), was != pr["head"],
        do: Events.new_commits_event(ev, pr["number"], pr["title"])
  end

  # The checks of each tracked head ("number" => %{"sha", "title", "state",
  # "queue", "seen_at", "left_at"}) and the events of those that settled.
  # Tracked: every open pull request, and one that left the open list (asked
  # once as it leaves, then while its merge queue status is pending, for
  # @left_track_s). A head is asked again unless its checks settled, its queue
  # is not pending and its pull request did not change in this window. With
  # no earlier checks (`ci` nil: the repository's first read of them), nothing
  # is sent.
  defp checks(ctx, open, cursor, items, to) do
    known = cursor["ci"]
    changed = MapSet.new(for i <- items, is_map(i["pull_request"]), do: i["number"])
    open_ns = MapSet.new(open, &Integer.to_string(&1["number"]))
    to_iso = iso(to)

    tracked =
      Enum.map(open, &{Integer.to_string(&1["number"]), &1["head"], &1["title"], nil}) ++
        for {n, was} <- known || %{}, not MapSet.member?(open_ns, n), is_binary(was["sha"]),
            was["left_at"] == nil or (was["queue"] == "pending" and age(was["left_at"], to) < @left_track_s),
            do: {n, was["sha"], was["title"], was["left_at"] || to_iso}

    Enum.reduce_while(tracked, {:ok, %{}, []}, fn {n, sha, title, left_at}, {:ok, acc, events} ->
      was = known && known[n]
      same? = is_map(was) and was["sha"] == sha
      number = String.to_integer(n)

      cond do
        not is_binary(sha) ->
          {:cont, {:ok, acc, events}}

        same? and left_at == nil and settled?(was, to) and was["queue"] != "pending" and not MapSet.member?(changed, number) ->
          {:cont, {:ok, Map.put(acc, n, Map.put(was, "title", title)), events}}

        true ->
          case ask(ctx, "/repos/#{ctx.repo}/statuses/#{sha}?limit=50") do
            {:ok, r} ->
              {state, queue} = Events.ci_state(r.body)
              ev = Map.take(ctx, [:base_url, :host, :repo])

              # Nothing is told about a pull request that already left the
              # open list: its "merged"/"closed" ping said it. OpenRAC's merge
              # queue posts success ~2 s AFTER the merge, which arrived as a
              # separate "merge queue passed" after "merged" (operator
              # feedback 2026-12-20, #1390); it is still read, to stop tracking.
              new =
                if known == nil or left_at != nil,
                  do: [],
                  else:
                    (if state in ["passed", "failed"] and not (same? and was["state"] == state), do: [Events.ci_event(ev, number, title, state)], else: []) ++
                      (if Events.queue_settled?(queue) and not (same? and was["queue"] == queue), do: [Events.queue_event(ev, number, title, queue)], else: [])

              entry = %{"sha" => sha, "title" => title, "state" => state, "queue" => queue,
                        "seen_at" => (same? && was["seen_at"]) || to_iso, "left_at" => left_at}

              # A pull request that left is kept only while its queue is pending.
              acc = if left_at == nil or queue == "pending", do: Map.put(acc, n, entry), else: acc
              {:cont, {:ok, acc, events ++ new}}

            other ->
              {:halt, other}
          end
      end
    end)
  end

  defp settled?(was, to) do
    was["state"] in ["passed", "failed"] or (was["state"] == "none" and age(was["seen_at"], to) >= @none_settles_s)
  end

  defp age(iso, to) do
    case parse(iso) do
      nil -> :infinity
      t -> DateTime.diff(to, t)
    end
  end

  # --- asking -------------------------------------------------------------------------

  # A GET, read for what the poller must do about it.
  defp ask(ctx, path) do
    case Client.get(ctx.base_url, ctx.secret, path) do
      {:ok, %{status: 200} = r} ->
        {:ok, r}

      {:ok, %{status: 401}} when ctx.token != nil ->
        refused(ctx)
        {:unauthorized, "#{ctx.host} refused token #{ctx.token.label} (401)"}

      {:ok, %{status: 401}} ->
        {:error, "#{ctx.host} answered 401 for #{path}: it needs a token"}

      {:ok, %{status: s}} when s == 429 or s >= 500 ->
        {:backoff, "answered #{s} for #{path}"}

      {:ok, %{status: s}} ->
        {:error, "#{ctx.host} answered #{s} for #{path}"}

      {:error, why} ->
        {:backoff, "could not be reached (#{why})"}
    end
  end

  # Marks the token refused, and tells @forge the first time. Read from the
  # database: another repository on the same host may have marked it already.
  defp refused(ctx) do
    t = Repo.get(Token, ctx.token.id) || ctx.token
    {:ok, _} = Forge.mark(t, "unauthorized", "the forge refused the token (401): it is wrong, expired or revoked")

    if t.status != "unauthorized" do
      Router.forge(ctx.user_id, ctx.host, ["@forge"],
        "Forge token #{label(t)} for #{ctx.host} was refused (401): it is wrong, expired or revoked; replace it on the panel's GitHub page")
    end
  end

  defp label(t), do: t.label |> PingText.quote_title() |> String.trim()

  # The first page's items, then the pages after it while each is full.
  defp pages(ctx, first, path_of), do: more(ctx, path_of, list(first.body), 1)

  defp get_all(ctx, path_of) do
    with {:ok, r} <- ask(ctx, path_of.(1)), do: more(ctx, path_of, list(r.body), 1)
  end

  defp more(ctx, path_of, acc, page) do
    if length(acc) == page * @page and page < @max_pages do
      with {:ok, r} <- ask(ctx, path_of.(page + 1)), do: more(ctx, path_of, acc ++ list(r.body), page + 1)
    else
      {:ok, acc}
    end
  end

  defp list(body) when is_list(body), do: body
  defp list(_), do: []

  # The forge's clock (its Date header), less the margin.
  defp window_end(r), do: DateTime.add(r.date || DateTime.utc_now() |> DateTime.truncate(:second), -@margin_s)

  defp iso(t), do: DateTime.to_iso8601(t)

  defp parse(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, t, _} -> t
      _ -> nil
    end
  end

  defp parse(_), do: nil
end
