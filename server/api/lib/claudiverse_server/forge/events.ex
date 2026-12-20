defmodule ClaudiverseServer.Forge.Events do
  @moduledoc """
  What happened in a Forgejo/Gitea repository between two moments, read from
  the forge's own timestamps, and how it is told. Pure: Forge.Poller does the
  asking. The window rule is GitHub's (GitHub.Events): an event is in it when
  its time is after `from` and at or before `to`.

  🔴 FORGE CONTENT IS UNTRUSTED, as GitHub's is. A ping carries metadata only
  (PingText): what happened, `owner/repo#n`, the title cleaned and cut short,
  a login checked here, and a link built here from the base URL. Never a
  comment's, a review's or an issue's text.

  `ctx` is %{base_url, host, repo}: where the repository is read, the host as
  the watch title spells it, and `owner/repo`.
  """

  alias ClaudiverseServer.Notifications.PingText

  # Gitea's own rule for a user name: letters, digits, - _ and . (at most 40).
  @login ~r/\A[A-Za-z0-9](?:[A-Za-z0-9_.-]{0,39})\z/
  @repo_title ~r/\Afj:([A-Za-z0-9.-]{1,253}(?::\d{1,5})?)\/([A-Za-z0-9_.-]{1,100}\/[A-Za-z0-9_.-]{1,100})(?::(?:prs|issues)|#\d{1,10})?\z/
  @queue "queue"

  @doc """
  The repository a forge watch title is about: `fj:<host>/<owner>/<repo>`,
  with `:prs`, `:issues` or `#<n>`, `<host>` with a port if it has one.
  {host, "owner/repo"}, or nil for any other title.
  """
  def repo_watch(title) when is_binary(title) do
    case Regex.run(@repo_title, title, capture: :all_but_first) do
      [host, repo] -> {host, repo}
      _ -> nil
    end
  end

  def repo_watch(_), do: nil

  @doc "The cursor key and title stem of a repository: `host/owner/repo`."
  def key(host, repo), do: host <> "/" <> repo

  @doc "The watch titles an event pings, most specific first."
  def titles(%{key: key, number: n, pr?: pr?}) do
    ["fj:#{key}##{n}", "fj:#{key}:#{if pr?, do: "prs", else: "issues"}", "fj:#{key}"]
  end

  @doc ~S|One line: `FJ PR merged: owner/repo#123 "title…" by someone — https://forge.example.com/owner/repo/pulls/123`.|
  def text(event), do: PingText.line("FJ", event)

  @doc """
  The events in an issues listing (`GET /repos/:repo/issues?state=all&since=`;
  pull requests are in it): opened (`created_at`), closed (`closed_at`, not
  merged) and merged (`merged_at`). Whether a pull request merged comes from
  the listing's `pull_request` (`merged`, `merged_at`), or, where a forge
  leaves that out, from `pulls` (number => `GET /repos/:repo/pulls/:n`).
  """
  def from_issues(ctx, items, pulls, from, to) do
    Enum.flat_map(items, fn item ->
      pr? = is_map(item["pull_request"])
      n = item["number"]
      base = base(ctx, n, pr?, item["title"])

      opened = if PingText.within?(item["created_at"], from, to), do: [Map.merge(base, %{action: "opened", by: login(item["user"])})], else: []

      {merged?, merged_at, merged_by} =
        cond do
          pr? and is_map(pulls[n]) -> merge_facts(pulls[n], login(pulls[n]["merged_by"]))
          pr? -> merge_facts(item["pull_request"], nil)
          true -> {false, nil, nil}
        end

      closed =
        cond do
          merged? and PingText.within?(merged_at || item["closed_at"], from, to) -> [Map.merge(base, %{action: "merged", by: merged_by})]
          not merged? and PingText.within?(item["closed_at"], from, to) -> [Map.merge(base, %{action: "closed", by: nil})]
          true -> []
        end

      opened ++ closed
    end)
  end

  defp merge_facts(pr, by), do: {pr["merged"] == true or is_binary(pr["merged_at"]), pr["merged_at"], by}

  @doc """
  Whether a pull request in an issues listing closed in the window and the
  listing does not say whether it merged (no `pull_request.merged`): then
  `GET /repos/:repo/pulls/:n` says.
  """
  def needs_merge_lookup?(item, from, to) do
    is_map(item["pull_request"]) and not Map.has_key?(item["pull_request"], "merged") and
      not Map.has_key?(item["pull_request"], "merged_at") and PingText.within?(item["closed_at"], from, to)
  end

  @doc """
  The comments in a comments listing (`GET /repos/:repo/issues/comments?since=`)
  made in the window, by `created_at` (an edit to an older one is not new).
  A comment names its thread by `issue_url` (an issue) or `pull_request_url`
  (a pull request), MEASURED on Forgejo 17 (2026-12-20). `titles` maps a
  number to its title and kind, from the issues listing of the same window.
  """
  def from_comments(ctx, comments, titles, from, to) do
    for c <- comments, PingText.within?(c["created_at"], from, to), {n, kind_pr?} <- thread(c) do
      {title, pr?} = Map.get(titles, n, {nil, kind_pr?})
      pr? = if pr? == nil, do: kind_pr?, else: pr?
      e = base(ctx, n, pr?, title)
      anchor = if is_integer(c["id"]), do: "#issuecomment-#{c["id"]}", else: ""
      Map.merge(e, %{action: "commented", by: login(c["user"]), url: e.url <> anchor})
    end
  end

  # The thread a comment is on, as a generator's list: [{number, pr?}] or [].
  defp thread(c) do
    cond do
      n = number_in(c["pull_request_url"], "pulls") -> [{n, true}]
      n = number_in(c["issue_url"], "issues") -> [{n, false}]
      true -> []
    end
  end

  defp number_in(url, kind) when is_binary(url) and url != "" do
    case Regex.run(~r{/#{kind}/(\d+)\z}, url) do
      [_, n] -> String.to_integer(n)
      _ -> nil
    end
  end

  defp number_in(_, _), do: nil

  @doc """
  A pull request's reviews (`GET /repos/:repo/pulls/:n/reviews`) submitted in
  the window: approved, changes requested, or reviewed (a review that only
  comments). Pending and dismissed reviews are not told.
  """
  def from_reviews(ctx, number, title, reviews, from, to) do
    for r <- reviews, r["dismissed"] != true, PingText.within?(r["submitted_at"], from, to), action = review_action(r["state"]), action != nil do
      Map.merge(base(ctx, number, true, title), %{action: action, by: login(r["user"])})
    end
  end

  defp review_action("APPROVED"), do: "approved"
  defp review_action("REQUEST_CHANGES"), do: "changes requested"
  defp review_action("COMMENT"), do: "reviewed"
  defp review_action(_), do: nil

  @doc """
  A head commit's checks, from its statuses (`GET /repos/:repo/statuses/:sha`;
  the forge's CI is statuses only, there is no Actions runs listing). Each
  context counts by its latest status (highest `id`, then `updated_at`).
  Returns {state, queue}: `state` over every context but the merge queue's
  (`"queue"`): "failed" if any latest is failure or error, "pending" if any is
  pending, "passed" otherwise (warning and skipped count as passed), "none"
  with no statuses; `queue` is the `"queue"` context's latest state, or nil.
  """
  def ci_state(statuses) when is_list(statuses) do
    latest =
      statuses
      |> Enum.filter(&(is_map(&1) and is_binary(&1["context"])))
      |> Enum.group_by(& &1["context"])
      |> Enum.map(fn {_, ss} -> Enum.max_by(ss, &{if(is_integer(&1["id"]), do: &1["id"], else: 0), &1["updated_at"] || ""}) end)

    {queue, rest} = Enum.split_with(latest, &(&1["context"] == @queue))
    states = Enum.map(rest, &status_of/1)

    state =
      cond do
        rest == [] -> "none"
        Enum.any?(states, &(&1 in ["failure", "error"])) -> "failed"
        "pending" in states -> "pending"
        true -> "passed"
      end

    {state, Enum.find_value(queue, &status_of/1)}
  end

  def ci_state(_), do: {"none", nil}

  # Gitea's field is `status`; `state` as GitHub names it, in case a forge does.
  defp status_of(s), do: s["status"] || s["state"]

  @doc "A pull request's checks settling on its head: passed or failed."
  def ci_event(ctx, number, title, state) when state in ["passed", "failed"] do
    Map.merge(base(ctx, number, true, title), %{action: "checks #{state}", by: nil})
  end

  @doc "The merge queue's own status settling: passed (success) or failed (failure, error)."
  def queue_event(ctx, number, title, queue) when queue in ["success", "failure", "error"] do
    Map.merge(base(ctx, number, true, title), %{action: if(queue == "success", do: "merge queue passed", else: "merge queue failed"), by: nil})
  end

  @doc "Whether a queue state is settled (told once)."
  def queue_settled?(q), do: q in ["success", "failure", "error"]

  @doc "A known open pull request whose head changed: new commits were pushed."
  def new_commits_event(ctx, number, title), do: Map.merge(base(ctx, number, true, title), %{action: "new commits", by: nil})

  defp base(%{base_url: base_url, host: host, repo: repo}, n, pr?, title) do
    %{repo: repo, key: key(host, repo), number: n, pr?: pr?, title: title,
      url: "#{base_url}/#{repo}/#{if pr? == false, do: "issues", else: "pulls"}/#{n}"}
  end

  # A login the forge would issue, or nil: it goes into a ping.
  defp login(%{"login" => l}) when is_binary(l), do: if(Regex.match?(@login, l), do: l, else: nil)
  defp login(_), do: nil
end
