defmodule ClaudiverseServer.Notifications.PingText do
  @moduledoc """
  How a ping about a pull request or an issue on a code host is written,
  shared by GitHub.Events and Forge.Events. Pure.

  🔴 THE HOST'S CONTENT IS UNTRUSTED. Anyone who can open an issue writes its
  title, and a seat reads its pings. A ping therefore carries metadata only:
  what happened, where, the title cut short and stripped of anything but
  printable text on one line, who (a login the caller has checked), and a link
  the server built. Never a comment's, a review's or an issue's text.
  """

  @title_max 80

  @doc "The most characters of a title a ping carries."
  def title_max, do: @title_max

  @doc ~S"""
  One line: `<prefix> PR merged: owner/repo#123 "title…" by someone — <url>`.
  `pr?` false is an issue, nil (not known) "PR/issue".
  """
  def line(prefix, %{repo: repo, number: n, pr?: pr?, title: title, action: action, by: by, url: url}) do
    kind = if pr?, do: "PR", else: if(pr? == false, do: "issue", else: "PR/issue")
    "#{prefix} #{kind} #{action}: #{repo}##{n}#{quote_title(title)}#{if by, do: " by #{by}", else: ""} — #{url}"
  end

  @doc "A title as a ping may carry it: one line, printable, at most #{@title_max} characters, quoted; or nothing."
  def quote_title(nil), do: ""

  def quote_title(title) when is_binary(title) do
    clean = clean(title)

    cond do
      clean == "" -> ""
      String.length(clean) > @title_max -> " \"" <> String.slice(clean, 0, @title_max - 1) <> "…\""
      true -> " \"" <> clean <> "\""
    end
  end

  def quote_title(_), do: ""

  @doc "Text a ping may carry: one line, printable, no quotes that could close its own."
  def clean(text) do
    text
    |> String.replace(~r/[\p{C}\p{Zl}\p{Zp}]+/u, " ")
    |> String.replace(~r/["`]/, "'")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  @doc "Whether ISO 8601 `at` is after `from` and at or before `to` (DateTimes)."
  def within?(at, from, to) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, t, _} -> DateTime.compare(t, from) == :gt and DateTime.compare(t, to) != :gt
      _ -> false
    end
  end

  def within?(_, _, _), do: false
end
