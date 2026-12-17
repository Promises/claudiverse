defmodule ClaudiverseServer.Trello.Writes do
  @moduledoc """
  What a seat may write to Trello: create a card, move a card to another
  list on its board, edit a card (its name, description, due date and
  whether it is done, which of the board's labels it carries, and which of
  the board's members are on it), comment on a card. Nothing else: no
  archive, no delete, no change to a label, list, board or membership of
  the board itself (Trello.Client cannot even express one).

  Members (operator, 2026-12-09, for norgips-ceo): only people already on
  the card's board, by exact username (with or without "@") or exact full
  name. An edit ADDS or REMOVES named members and keeps everyone else: a
  seat never replaces the whole set, so it cannot unassign a person it did
  not know was on the card.

  Each write, in this order:

  1. its input is checked (a name 1-#{512} characters, a description up to
     #{16_384}, a due date in ISO 8601, a comment 1-#{4000}, a position
     `top` or `bottom`), before Trello is asked anything;
  2. the board: for a new card, the one the seat names; for a move or a
     comment, the board Trello says the card is on (`GET /1/cards/{card}`
     with a token that can see it). Never a board the caller asserts for a
     card it names: a grant on one board does not reach a card on another;
  3. the seat's grant for that board (Trello.WriteAccess), or a refusal
     that tells it to ask with cv_trello_request_write;
  4. a token that can write and reaches the board (Trello.route/3 :write),
     or a refusal: the operator must add one;
  5. the list, by id or exact name, among THAT board's open lists, so a
     move never leaves the card's board; labels by exact name among the
     board's, members among the board's members;
  6. the write, with the write token, and a record of it: a log line and a
     `trello_write` event on the seat's session (Sessions.record_event):
     who, what, which board, card and list, which token by label. Never a
     key, a token, a description or a comment's text.

  Returns {:ok, %{card, url, board, list}} or {:error, kind, sentence}, kind
  one of :bad_input, :no_grant, :no_write_token, :not_found, :trello.
  """
  require Logger

  alias ClaudiverseServer.{Sessions, Trello}
  alias ClaudiverseServer.Sessions.Session
  alias ClaudiverseServer.GitHub.Events, as: Text
  alias ClaudiverseServer.Trello.{Client, Token, WriteAccess}

  @name_max 512
  @desc_max 16_384
  @comment_max 4000
  @labels_max 10
  @members_max 10
  @list_id ~r/\A[0-9a-f]{24}\z/

  @doc "Create a card on a board the seat may write to. `params`: board, list, name, desc, due, labels, members, position."
  def create_card(%Session{} = seat, params) do
    with {:ok, input} <- create_input(params),
         {:ok, board} <- board_ref(params["board"]),
         :ok <- granted(seat, board, "create_card"),
         {:ok, token, creds} <- write_token(seat, board),
         {:ok, list} <- find_list(creds, board, params["list"]),
         {:ok, labels} <- find_labels(creds, board, input.labels),
         {:ok, members} <- find_members(creds, board, input.members) do
      body =
        %{"idList" => list["id"], "name" => input.name, "desc" => input.desc, "due" => input.due,
          "idLabels" => labels != [] && Enum.join(labels, ","), "idMembers" => members != [] && Enum.join(members, ","),
          "pos" => input.position}
        |> Map.reject(fn {_k, v} -> v in [nil, false] end)

      with {:ok, card} <- write(seat, token, creds, :post, "/1/cards", body) do
        done(seat, "create_card", token, board, card["shortLink"], list)
      end
    end
  end

  @doc "Move a card to another list on its own board. `params`: list, position."
  def move_card(%Session{} = seat, card_ref, params) do
    with {:ok, position} <- position(params["position"]),
         {:ok, card} <- find_card(seat.user_id, card_ref),
         :ok <- granted(seat, card.board, "move_card"),
         {:ok, token, creds} <- write_token(seat, card.board),
         {:ok, list} <- find_list(creds, card.board, params["list"]),
         body = Map.reject(%{"idList" => list["id"], "pos" => position}, fn {_k, v} -> v == nil end),
         {:ok, _} <- write(seat, token, creds, :put, "/1/cards/#{card.id}", body) do
      done(seat, "move_card", token, card.board, card.short_link, list)
    end
  end

  @doc """
  Edit a card on its own board: `params` names what changes, any of name,
  desc, due (ISO 8601, or "" to clear it), due_complete (true or false),
  labels (the board's label names it carries from now on; [] clears them),
  add_members / remove_members (the board's members to put on or take off
  the card; everyone else on it stays). At least one. What is not named is
  left as it is.
  """
  def update_card(%Session{} = seat, card_ref, params) do
    with {:ok, input} <- update_input(params),
         {:ok, card} <- find_card(seat.user_id, card_ref),
         :ok <- granted(seat, card.board, "update_card"),
         {:ok, token, creds} <- write_token(seat, card.board),
         {:ok, labels} <- labels_change(creds, card.board, input.labels),
         {:ok, members} <- members_change(creds, card, input.add_members, input.remove_members),
         body = input.fields |> Map.merge(labels) |> Map.merge(members),
         {:ok, _} <- write(seat, token, creds, :put, "/1/cards/#{card.id}", body) do
      done(seat, "update_card", token, card.board, card.short_link, nil)
    end
  end

  @doc "Comment on a card. `text`: plain, 1-#{4000} characters."
  def comment(%Session{} = seat, card_ref, text) do
    with {:ok, text} <- comment_text(text),
         {:ok, card} <- find_card(seat.user_id, card_ref),
         :ok <- granted(seat, card.board, "comment"),
         {:ok, token, creds} <- write_token(seat, card.board),
         {:ok, _} <- write(seat, token, creds, :post, "/1/cards/#{card.id}/actions/comments", %{"text" => text}) do
      done(seat, "comment", token, card.board, card.short_link, nil)
    end
  end

  # --- input --------------------------------------------------------------------------

  defp create_input(params) do
    name = if is_binary(params["name"]), do: String.trim(params["name"]), else: ""
    desc = params["desc"]
    labels = params["labels"] || []
    members = params["members"] || []

    with :ok <- check(name != "" and String.length(name) <= @name_max, "name is required, at most #{@name_max} characters"),
         :ok <- check(desc == nil or (is_binary(desc) and String.length(desc) <= @desc_max), "desc is text, at most #{@desc_max} characters"),
         :ok <- check(is_list(labels) and length(labels) <= @labels_max and Enum.all?(labels, &(is_binary(&1) and &1 != "")),
                      "labels is a list of at most #{@labels_max} label names"),
         :ok <- check(member_names?(members), "members is a list of at most #{@members_max} board members, by username or full name"),
         {:ok, due} <- due(params["due"]),
         {:ok, position} <- position(params["position"]) do
      {:ok, %{name: name, desc: desc, labels: labels, members: members, due: due, position: position}}
    end
  end

  # Each named field, checked as create checks it; Trello's own names in
  # `fields`, only the ones named (a field's value may be null: a due of ""
  # or null is sent as null, which clears it). Labels are resolved against
  # the board apart, in labels_change/3.
  defp update_input(params) do
    named = Map.take(params, ~w(name desc due due_complete labels add_members remove_members))

    with :ok <- check(named != %{}, "name what changes: name, desc, due, due_complete, labels, add_members or remove_members"),
         {:ok, name} <- update_name(named),
         :ok <- check(not Map.has_key?(named, "desc") or (is_binary(named["desc"]) and String.length(named["desc"]) <= @desc_max),
                      "desc is text, at most #{@desc_max} characters (\"\" clears it)"),
         {:ok, due} <- update_due(named),
         :ok <- check(not Map.has_key?(named, "due_complete") or is_boolean(named["due_complete"]), "due_complete is true or false"),
         labels = named["labels"],
         :ok <- check(labels == nil or (is_list(labels) and length(labels) <= @labels_max and Enum.all?(labels, &(is_binary(&1) and &1 != ""))),
                      "labels is a list of at most #{@labels_max} label names ([] clears them)"),
         add = named["add_members"],
         remove = named["remove_members"],
         :ok <- check(add == nil or member_names?(add), "add_members is a list of at most #{@members_max} board members, by username or full name"),
         :ok <- check(remove == nil or member_names?(remove), "remove_members is a list of at most #{@members_max} board members, by username or full name"),
         :ok <- check(not (Map.has_key?(named, "add_members") or Map.has_key?(named, "remove_members")) or (add || []) ++ (remove || []) != [],
                      "add_members or remove_members names at least one member") do
      fields =
        %{"name" => name, "desc" => named["desc"], "due" => due, "dueComplete" => named["due_complete"]}
        |> Map.filter(fn {k, _v} -> Map.has_key?(named, field_param(k)) end)

      {:ok, %{fields: fields, labels: labels, add_members: add, remove_members: remove}}
    end
  end

  defp field_param("dueComplete"), do: "due_complete"
  defp field_param(k), do: k

  defp update_name(%{"name" => name}) when is_binary(name) do
    name = String.trim(name)
    if name != "" and String.length(name) <= @name_max, do: {:ok, name}, else: {:error, :bad_input, "name is 1-#{@name_max} characters"}
  end

  defp update_name(%{"name" => _}), do: {:error, :bad_input, "name is 1-#{@name_max} characters"}
  defp update_name(_), do: {:ok, nil}

  defp update_due(%{"due" => d}) when d in [nil, ""], do: {:ok, nil}
  defp update_due(%{"due" => d}), do: due(d)
  defp update_due(_), do: {:ok, nil}

  # Labels named: the card carries exactly those of its board's ("" for none).
  defp labels_change(_creds, _board, nil), do: {:ok, %{}}

  defp labels_change(creds, board, names) do
    with {:ok, ids} <- find_labels(creds, board, names), do: {:ok, %{"idLabels" => Enum.join(ids, ",")}}
  end

  defp member_names?(names),
    do: is_list(names) and length(names) <= @members_max and Enum.all?(names, &(is_binary(&1) and String.trim(&1) != ""))

  # Members named: the card's own members, plus those added, less those
  # removed. Everyone else on the card stays.
  defp members_change(_creds, _card, nil, nil), do: {:ok, %{}}

  defp members_change(creds, card, add, remove) do
    with {:ok, add_ids} <- find_members(creds, card.board, add || []),
         {:ok, remove_ids} <- find_members(creds, card.board, remove || []) do
      ids = Enum.uniq(card.members ++ add_ids) -- remove_ids
      {:ok, %{"idMembers" => Enum.join(ids, ",")}}
    end
  end

  defp comment_text(text) when is_binary(text) do
    text = String.trim(text)
    with :ok <- check(text != "" and String.length(text) <= @comment_max, "text is required, at most #{@comment_max} characters"), do: {:ok, text}
  end

  defp comment_text(_), do: {:error, :bad_input, "text is required, at most #{@comment_max} characters"}

  defp due(nil), do: {:ok, nil}

  defp due(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, t, _} -> {:ok, DateTime.to_iso8601(t)}
      _ -> {:error, :bad_input, "due is a date and time in ISO 8601, such as 2026-11-12T10:00:00Z"}
    end
  end

  defp due(_), do: {:error, :bad_input, "due is a date and time in ISO 8601, such as 2026-11-12T10:00:00Z"}

  defp position(nil), do: {:ok, nil}
  defp position(p) when p in ["top", "bottom"], do: {:ok, p}
  defp position(_), do: {:error, :bad_input, "position is top or bottom"}

  defp check(true, _why), do: :ok
  defp check(_, why), do: {:error, :bad_input, why}

  defp board_ref(ref) do
    case Trello.board_ref(ref) do
      nil -> {:error, :bad_input, "board is a board's shortLink or URL (https://trello.com/b/<shortLink>/…)"}
      board -> {:ok, board}
    end
  end

  # --- the board, the grant, the token ------------------------------------------------

  # The card, from Trello: its id and the board it is on, asked with the
  # tokens that can see it, one that cannot write first.
  defp find_card(user_id, ref) do
    case Trello.card_ref(ref) do
      nil ->
        {:error, :bad_input, "card is a card's shortLink or URL (https://trello.com/c/<shortLink>/…)"}

      card ->
        user_id
        |> Trello.list()
        |> Trello.usable()
        |> Enum.sort_by(&if(&1.can_write, do: 1, else: 0))
        |> Enum.find_value({:error, :not_found, "no Trello token of the operator's can see card #{card}"}, fn t ->
          with creds when creds != nil <- Trello.secret(t),
               {:ok, %{status: 200, body: %{"id" => id, "board" => %{"shortLink" => board}} = c}} when is_binary(id) and is_binary(board) <-
                 Client.get(creds, "/1/cards/#{card}?fields=id,idBoard,shortLink,idMembers&board=true&board_fields=shortLink,name") do
            members = Enum.filter(List.wrap(c["idMembers"]), &is_binary/1)
            {:ok, %{id: id, short_link: c["shortLink"] || card, board: board, members: members}}
          else
            _ -> nil
          end
        end)
    end
  end

  defp granted(seat, board, op) do
    if WriteAccess.granted?(seat.user_id, seat.title, board) do
      :ok
    else
      Logger.info("[trello] refused #{op} by #{seat.title} on board #{board}: no write access")
      Sessions.record_event(%{session_id: seat.id, kind: "trello_write", trigger: op, detail: %{"board" => board, "outcome" => "no_grant"}})

      {:error, :no_grant,
       "this seat has no write access to Trello board #{board}: ask for it with cv_trello_request_write board=#{board} (the operator approves or denies it in the apps)"}
    end
  end

  defp write_token(seat, board) do
    with %Token{} = t <- seat.user_id |> Trello.list() |> Trello.usable() |> Trello.route(board, :write),
         creds when creds != nil <- Trello.secret(t) do
      {:ok, t, creds}
    else
      _ -> {:error, :no_write_token, "no Trello token that can write reaches board #{board}: the operator must add one made with scope=read,write"}
    end
  end

  # A list of `board`'s open lists, by its id or its exact name.
  defp find_list(creds, board, ref) when is_binary(ref) and ref != "" do
    with {:ok, lists} <- read(creds, "/1/boards/#{board}/lists?filter=open&fields=name") do
      case Enum.filter(lists, &(&1["id"] == ref or (not Regex.match?(@list_id, ref) and &1["name"] == ref))) do
        [list] -> {:ok, list}
        [] -> {:error, :not_found, "no open list #{inspect(ref)} on board #{board}; its lists:#{names(lists)}"}
        _ -> {:error, :bad_input, "more than one open list on board #{board} is named #{inspect(ref)}: pass its id (cv_trello_boards board=#{board})"}
      end
    end
  end

  defp find_list(_creds, _board, _ref), do: {:error, :bad_input, "list is required: a list's id or exact name on the board"}

  defp find_labels(_creds, _board, []), do: {:ok, []}

  defp find_labels(creds, board, wanted) do
    with {:ok, labels} <- read(creds, "/1/boards/#{board}/labels?fields=name,color&limit=1000") do
      Enum.reduce_while(wanted, {:ok, []}, fn name, {:ok, acc} ->
        case Enum.filter(labels, &(&1["name"] == name)) do
          [label] -> {:cont, {:ok, acc ++ [label["id"]]}}
          [] -> {:halt, {:error, :not_found, "no label named #{inspect(name)} on board #{board}; its labels:#{names(Enum.reject(labels, &(&1["name"] in [nil, ""])))}"}}
          _ -> {:halt, {:error, :bad_input, "more than one label on board #{board} is named #{inspect(name)}"}}
        end
      end)
    end
  end

  # People on `board`, by exact username (case ignored, "@" optional) or
  # exact full name (case ignored). Never anyone who is not on the board.
  defp find_members(_creds, _board, []), do: {:ok, []}

  defp find_members(creds, board, wanted) do
    with {:ok, people} <- read(creds, "/1/boards/#{board}/members?fields=username,fullName") do
      Enum.reduce_while(wanted, {:ok, []}, fn name, {:ok, acc} ->
        want = name |> String.trim() |> String.trim_leading("@") |> String.downcase()
        by_user = Enum.filter(people, &(is_binary(&1["username"]) and String.downcase(&1["username"]) == want))
        by_name = Enum.filter(people, &(is_binary(&1["fullName"]) and String.downcase(&1["fullName"]) == want))

        case if(by_user != [], do: by_user, else: by_name) do
          [person] -> {:cont, {:ok, Enum.uniq(acc ++ [person["id"]])}}
          [] -> {:halt, {:error, :not_found, "no member #{inspect(name)} on board #{board}; its members:#{usernames(people)}"}}
          _ -> {:halt, {:error, :bad_input, "more than one member of board #{board} is named #{inspect(name)}: use the username"}}
        end
      end)
    end
  end

  defp usernames([]), do: " none"
  defp usernames(people), do: Enum.map_join(people, ",", &Text.quote_title("@" <> (&1["username"] || "?")))

  # Names from the board, as a ping would carry them: they are its users' text.
  defp names([]), do: " none"
  defp names(items), do: Enum.map_join(items, ",", &Text.quote_title(&1["name"]))

  defp read(creds, path) do
    case Client.get(creds, path) do
      {:ok, %{status: 200, body: items}} when is_list(items) -> {:ok, items}
      {:ok, %{status: s, body: b}} -> {:error, :trello, "Trello answered #{s}#{message(b)}"}
      {:error, why} -> {:error, :trello, "Trello could not be reached: #{why}"}
    end
  end

  # --- the write ----------------------------------------------------------------------

  defp write(seat, token, creds, method, path, body) do
    case Client.write(method, creds, path, body) do
      {:ok, %{status: 200, body: answer}} ->
        {:ok, answer}

      {:ok, %{status: 401}} ->
        Trello.refused(seat.user_id, token)
        {:error, :trello, "Trello refused the write token #{token.label} (401); the operator must replace it"}

      {:ok, %{status: 429, headers: h}} ->
        {:error, :trello, "Trello is rate-limiting the write token: try again in #{h["retry-after"] || "a minute"}#{if h["retry-after"], do: " s", else: ""}"}

      {:ok, %{status: s, body: b}} ->
        {:error, :trello, "Trello answered #{s}#{message(b)}"}

      {:error, :not_allowed} ->
        {:error, :bad_input, "that write is not one claudiverse makes"}

      {:error, why} ->
        {:error, :trello, "Trello could not be reached: #{why}"}
    end
  end

  defp message(b) when is_binary(b) and b != "", do: ": " <> String.slice(b, 0, 200)
  defp message(%{"message" => m}) when is_binary(m), do: ": " <> String.slice(m, 0, 200)
  defp message(_), do: ""

  defp done(seat, op, token, board, card, list) do
    list_id = list && list["id"]
    Logger.info("[trello] #{seat.title} #{op} on board #{board}: card #{card}#{if list_id, do: ", list #{list_id}", else: ""} (token #{token.label})")

    Sessions.record_event(%{session_id: seat.id, kind: "trello_write", trigger: op,
                            detail: %{"board" => board, "card" => card, "list" => list_id, "token" => token.label, "outcome" => "done"}})

    url = if is_binary(card) and Regex.match?(~r/\A[A-Za-z0-9]{8}\z/, card), do: "https://trello.com/c/" <> card
    {:ok, %{card: card, url: url, board: board, list: list_id}}
  end
end
