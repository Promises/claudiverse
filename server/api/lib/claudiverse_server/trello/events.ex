defmodule ClaudiverseServer.Trello.Events do
  @moduledoc """
  What happened on a board between two moments, read from Trello's actions
  by their own dates, and how it is told. Pure: Trello.Poller does the asking.

  An action happened in the window when its date is after `from` and at or
  before `to` (`to` is Trello's own clock, as its Date header gave it, less a
  margin), exactly as GitHub.Events reads GitHub. The next window starts where
  this one ended, so nothing fires twice and nothing in between is missed.

  🔴 TRELLO CONTENT IS UNTRUSTED. Anyone on a board names its cards and lists
  and writes its comments, and a seat reads its pings. A ping therefore
  carries metadata only: what happened, the board, the list(s), the card's
  name cut short and stripped of anything but printable text on one line
  (GitHub.Events.quote_title: one sanitiser for both), who (a Trello
  username, checked), and a link built here from a checked shortLink. Never a
  comment's text and never a description: an action carries both
  (`data.text`, `data.old.desc`), and nothing here reads either.
  """

  alias ClaudiverseServer.GitHub.Events, as: Text

  @short ~r/\A[A-Za-z0-9]{8}\z/
  @id ~r/\A[0-9a-f]{24}\z/
  # Trello usernames: lowercase letters, digits, underscores.
  @username ~r/\A[a-z0-9_]{1,100}\z/

  @doc "The action types `from_actions/4` tells of: the `filter` of a board's actions read."
  def action_types, do: ~w(createCard copyCard convertToCardFromCheckItem updateCard commentCard addMemberToCard removeMemberFromCard)

  @doc "The notification types `from_notifications/3` tells of."
  def notification_types, do: ~w(addedToCard mentionedOnCard)

  @doc """
  The events in a board's actions (`GET /1/boards/{id}/actions`, newest
  first), oldest first, of those dated in the window. `board` is the
  board's shortLink as the poller knows it; `board_name` its name.
  """
  def from_actions(board, board_name, actions, from, to) do
    actions
    |> Enum.filter(&Text.within?(&1["date"], from, to))
    |> Enum.reverse()
    |> Enum.flat_map(fn a ->
      case describe(a["type"], a["data"] || %{}) do
        nil -> []
        {action, detail, lists} -> [event(board, board_name, a, action, detail, lists)]
      end
    end)
  end

  # {what happened, what follows the card's name, the ids of the lists it touches}, or nil.
  defp describe(type, d) when type in ["createCard", "copyCard", "convertToCardFromCheckItem"],
    do: {"created", in_list(d["list"]), list_ids([d["list"]])}

  defp describe("commentCard", d), do: {"commented", in_list(d["list"]), list_ids([d["list"]])}
  defp describe("addMemberToCard", d), do: {"member added", member(d["member"]), []}
  defp describe("removeMemberFromCard", d), do: {"member removed", member(d["member"]), []}

  defp describe("updateCard", %{"old" => old} = d) when is_map(old) do
    card = d["card"] || %{}
    lists = list_ids([d["list"]])

    cond do
      Map.has_key?(old, "idList") ->
        {"moved", " from" <> name(d["listBefore"]) <> " to" <> name(d["listAfter"]), list_ids([d["listBefore"], d["listAfter"]])}

      Map.has_key?(old, "closed") ->
        {if(card["closed"] == true, do: "archived", else: "unarchived"), in_list(d["list"]), lists}

      Map.has_key?(old, "due") ->
        cond do
          card["due"] == nil -> {"due date removed", in_list(d["list"]), lists}
          old["due"] == nil -> {"due date set", in_list(d["list"]) <> due(card["due"]), lists}
          true -> {"due date changed", in_list(d["list"]) <> due(card["due"]), lists}
        end

      Map.has_key?(old, "dueComplete") ->
        {if(card["dueComplete"] == true, do: "due date completed", else: "due date marked incomplete"), in_list(d["list"]), lists}

      Map.has_key?(old, "name") ->
        {"renamed", " (was" <> Text.quote_title(old["name"]) <> ")", lists}

      # A position, a description, a cover, a label: not told.
      true ->
        nil
    end
  end

  defp describe(_type, _data), do: nil

  defp event(board, board_name, a, action, detail, lists) do
    card = d_card(a["data"])

    # The board's name as the action recorded it, so a renamed board reads as it is now.
    board_name = get_in(a, ["data", "board", "name"]) || board_name

    %{board: board, board_name: board_name, card: card, card_name: get_in(a, ["data", "card", "name"]), lists: lists,
      action: action, detail: detail, by: username(a["memberCreator"]), url: url(board, card)}
  end

  defp d_card(%{"card" => %{"shortLink" => s}}) when is_binary(s), do: if(Regex.match?(@short, s), do: s)
  defp d_card(_), do: nil

  @doc """
  The notifications (`GET /1/members/me/notifications`) dated in the window
  that say a token's member was added to a card or mentioned, oldest first.
  A mention's notification carries the comment: it is not read.
  """
  def from_notifications(notes, from, to) do
    notes
    |> Enum.filter(&Text.within?(&1["date"], from, to))
    |> Enum.reverse()
    |> Enum.flat_map(fn n ->
      action = %{"addedToCard" => "you were added to a card", "mentionedOnCard" => "you were mentioned on a card"}[n["type"]]
      board = get_in(n, ["data", "board", "shortLink"])
      board = if is_binary(board) and Regex.match?(@short, board), do: board
      card = d_card(n["data"])

      if action && board do
        [%{me: true, board: board, board_name: get_in(n, ["data", "board", "name"]), card: card,
           card_name: get_in(n, ["data", "card", "name"]), lists: [], action: action, detail: "",
           by: username(n["memberCreator"]), url: url(board, card)}]
      else
        []
      end
    end)
  end

  @doc "The watch titles an event pings, most specific first."
  def titles(%{me: true}), do: ["trello:@me"]

  def titles(%{board: board, card: card, lists: lists}) do
    if(card, do: ["trello:card/#{card}"], else: []) ++ Enum.map(lists, &"trello:#{board}:#{&1}") ++ ["trello:#{board}"]
  end

  @doc ~S|One line: `Trello card moved: "name…" on "board" from "a" to "b" by someone — https://trello.com/c/…`.|
  def text(%{me: true} = e) do
    "Trello: #{e.action}:#{Text.quote_title(e.card_name)} on#{board_label(e)}#{by(e.by)} — #{e.url}"
  end

  def text(e) do
    "Trello card #{e.action}:#{Text.quote_title(e.card_name)} on#{board_label(e)}#{e.detail}#{by(e.by)} — #{e.url}"
  end

  defp board_label(%{board_name: name, board: board}) do
    case Text.quote_title(name) do
      "" -> " board " <> board
      quoted -> quoted
    end
  end

  defp by(nil), do: ""
  defp by(user), do: " by " <> user

  defp in_list(list) do
    case name(list) do
      "" -> ""
      quoted -> " in" <> quoted
    end
  end

  defp name(%{"name" => n}), do: Text.quote_title(n)
  defp name(_), do: ""

  defp member(%{"name" => n}) when is_binary(n) and n != "" do
    case Text.quote_title(n) do
      "" -> ""
      quoted -> " (" <> String.trim_leading(quoted) <> ")"
    end
  end

  defp member(_), do: ""

  defp list_ids(lists) do
    for %{"id" => id} <- lists, is_binary(id), Regex.match?(@id, id), uniq: true, do: id
  end

  # ", due 2026-11-12 10:00 UTC", or nothing for a date that does not parse.
  defp due(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, t, _} -> ", due " <> Calendar.strftime(t, "%Y-%m-%d %H:%M UTC")
      _ -> ""
    end
  end

  defp due(_), do: ""

  # A username Trello would issue, or nil: it goes into a ping.
  defp username(%{"username" => u}) when is_binary(u), do: if(Regex.match?(@username, u), do: u)
  defp username(_), do: nil

  defp url(_board, card) when is_binary(card), do: "https://trello.com/c/" <> card
  defp url(board, _), do: "https://trello.com/b/" <> board
end
