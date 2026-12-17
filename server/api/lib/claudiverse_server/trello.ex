defmodule ClaudiverseServer.Trello do
  @moduledoc """
  The operator's Trello credentials: an API key and a user token per account
  (Trello's own "API key + token" authorisation, not OAuth 2). A token is
  made read-only (`scope=read`) for watching boards; a second one with
  `scope=read,write` is what Trello.Writes needs, and nothing else uses it
  while a read-only one reaches the board.

  A credential is checked against Trello when it is added, and on request:
  its member (`GET /1/members/me`), its permissions and expiry (`GET
  /1/tokens/{token}`), and the open boards it reaches (`GET
  /1/members/me/boards`, with their workspaces' names from `GET
  /1/members/me/organizations`).

  Stored encrypted (Vault, "trello_tokens.v1"), the key as well as the token:
  the key alone is public by Trello's design, but a key with its token is the
  account. Never logged, never returned by any API.

  ## Watch titles (Notifications.Router; read by Trello.Poller)

  A board is named by its shortLink, the 8 characters in its URL
  (trello.com/b/<shortLink>/…); a card by its own (trello.com/c/<shortLink>).
  A list by its id: list names are edited freely and may hold any character,
  an id never changes (`GET /api/trello/boards/:board/lists` lists them).

  | Title | Pings on |
  |---|---|
  | `trello:<board>` | its cards: created, moved between lists, commented, archived or unarchived, due date set, changed, removed or completed, a member added or removed, renamed |
  | `trello:<board>:<list id>` | the same, for cards in (or moving into or out of) one list |
  | `trello:card/<card>` | one card |
  | `trello:@me` | what newly involves a token's member: added to a card, mentioned in a comment |
  | `@trello` | a token Trello refused (401), once |
  """
  import Ecto.Query

  alias ClaudiverseServer.AnthropicAuths.Vault
  alias ClaudiverseServer.Notifications.Router
  alias ClaudiverseServer.Repo
  alias ClaudiverseServer.Sessions
  alias ClaudiverseServer.Trello.{Client, Cursor, Token}

  @aad "trello_tokens.v1"
  @label ~r/\A[A-Za-z0-9._ -]{1,64}\z/
  # MEASURED 2026-11-10: a key is 32 hex characters; a token 76 ("ATTA…"),
  # older ones 64 hex. Room either side for a format change.
  @key ~r/\A[0-9a-f]{32}\z/
  @secret ~r/\A[A-Za-z0-9]{32,255}\z/
  @short ~r/\A[A-Za-z0-9]{8}\z/
  @list_id ~r/\A[0-9a-f]{24}\z/

  def list(user_id), do: Repo.all(from t in Token, where: t.user_id == ^user_id, order_by: t.label)

  def get(user_id, id), do: Repo.one(from t in Token, where: t.user_id == ^user_id and t.id == ^id)

  @doc "The plaintext `{key, token}`, for a call to Trello, or nil. Never for a response or a log."
  def secret(%Token{key: k, token: t}) do
    with key when is_binary(key) <- Vault.decrypt(k, @aad),
         token when is_binary(token) <- Vault.decrypt(t, @aad) do
      {key, token}
    else
      _ -> nil
    end
  end

  @doc """
  Check `key` and `token` against Trello and store them as `label`. {:ok,
  token}, {:error, :vault} (no key: never stored in the clear), {:error,
  :bad_label}, {:error, :bad_key}, {:error, :bad_token} (not the shape of
  either), {:error, :taken}, or {:error, {:trello, sentence}} (Trello
  refused them, or could not be reached).
  """
  def add(user_id, label, key, secret) do
    label = trimmed(label)
    key = trimmed(key)
    secret = trimmed(secret)

    cond do
      not Vault.configured?() -> {:error, :vault}
      not Regex.match?(@label, label) -> {:error, :bad_label}
      not Regex.match?(@key, key) -> {:error, :bad_key}
      not Regex.match?(@secret, secret) -> {:error, :bad_token}
      Repo.exists?(from t in Token, where: t.user_id == ^user_id and t.label == ^label) -> {:error, :taken}
      true ->
        case inspect_token({key, secret}) do
          {:ok, facts} ->
            now = DateTime.utc_now() |> DateTime.truncate(:second)

            %Token{user_id: user_id, label: label, key: Vault.encrypt(key, @aad), token: Vault.encrypt(secret, @aad)}
            |> Ecto.Changeset.change(Map.merge(facts, %{status: "ok", last_error: nil, checked_at: now}))
            |> Repo.insert()

          {:error, {:trello, why, _status}} ->
            {:error, {:trello, why}}
        end
    end
  end

  defp trimmed(s) when is_binary(s), do: String.trim(s)
  defp trimmed(_), do: ""

  @doc "Check a stored credential again: its member, permissions, expiry and boards, or why Trello refused it."
  def check(%Token{} = t) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    changes =
      case secret(t) do
        nil -> %{status: "error", last_error: "it cannot be decrypted with this server's CV_VAULT_KEY; add it again"}
        creds ->
          case inspect_token(creds) do
            {:ok, facts} -> Map.merge(facts, %{status: "ok", last_error: nil})
            {:error, {:trello, why, status}} -> %{status: status, last_error: why}
          end
      end

    t |> Ecto.Changeset.change(Map.put(changes, :checked_at, now)) |> Repo.update()
  end

  def delete(%Token{} = t), do: Repo.delete(t)

  @doc "Record what a read found about `t`: its status and why."
  def mark(%Token{} = t, status, why) do
    t |> Ecto.Changeset.change(status: status, last_error: why, checked_at: DateTime.utc_now() |> DateTime.truncate(:second)) |> Repo.update()
  end

  @doc """
  Trello refused `token` (401): mark it, and tell `@trello` the first time
  (a token already marked is not told of again).
  """
  def refused(user_id, %Token{} = token) do
    {:ok, _} = mark(token, "unauthorized", "Trello refused the key and token (401): one is wrong, or the token expired or was revoked")

    if token.status != "unauthorized" do
      Router.trello(user_id, ["@trello"],
        "Trello token #{ClaudiverseServer.GitHub.Events.quote_title(token.label) |> String.trim()} was refused (401): it is wrong, expired or revoked; replace it on the panel's Trello page")
    end

    :ok
  end

  @doc "The users that have a Trello credential."
  def users_with_tokens, do: Repo.all(from t in Token, distinct: true, select: t.user_id)

  @doc "The tokens Trello has not refused."
  def usable(tokens), do: Enum.reject(tokens, &(&1.status == "unauthorized"))

  @doc """
  The token of `tokens` that reaches `board` (a shortLink) for `purpose`, or
  nil. `:read` (the poller, the lists): one that cannot write if any reaches
  it, else one that can, which is then only read with. `:write`
  (Trello.Writes): only one that can write.
  """
  def route(tokens, board, purpose \\ :read) do
    reaching = Enum.filter(tokens, fn t -> Enum.any?(t.boards || [], &(&1["short_link"] == board)) end)

    case purpose do
      :read -> Enum.min_by(reaching, &if(&1.can_write, do: 1, else: 0), fn -> nil end)
      :write -> Enum.find(reaching, & &1.can_write)
    end
  end

  # --- titles -----------------------------------------------------------------------

  @doc """
  What a watch title is about: {:board, shortLink}, {:list, shortLink, list
  id}, {:card, shortLink}, :me (`trello:@me`), :alert (`@trello`), or nil for
  any other title, a malformed Trello one included.
  """
  def parse_title("@trello"), do: :alert
  def parse_title("trello:@me"), do: :me

  def parse_title("trello:card/" <> card), do: if(Regex.match?(@short, card), do: {:card, card})

  def parse_title("trello:" <> rest) do
    case String.split(rest, ":") do
      [board] -> if Regex.match?(@short, board), do: {:board, board}
      [board, list] -> if Regex.match?(@short, board) and Regex.match?(@list_id, list), do: {:list, board, list}
      _ -> nil
    end
  end

  def parse_title(_), do: nil

  @doc "Whether `title` is one of Trello's, well formed."
  def title?(title), do: is_binary(title) and parse_title(title) != nil

  @doc "The board a title names directly (a board or a list title), or nil."
  def board_of(title) do
    case parse_title(title) do
      {:board, b} -> b
      {:list, b, _} -> b
      _ -> nil
    end
  end

  @doc "A board's shortLink from itself or a board URL (https://trello.com/b/<shortLink>/…), or nil."
  def board_ref(ref), do: short_ref(ref, "b")

  @doc "A card's shortLink from itself or a card URL (https://trello.com/c/<shortLink>/…), or nil."
  def card_ref(ref), do: short_ref(ref, "c")

  defp short_ref(ref, kind) when is_binary(ref) do
    ref = String.trim(ref)

    cond do
      Regex.match?(@short, ref) -> ref
      match = Regex.run(~r"\A(?:https?://)?(?:www\.)?trello\.com/#{kind}/([A-Za-z0-9]{8})(?:[/?#].*)?\z", ref, capture: :all_but_first) -> hd(match)
      true -> nil
    end
  end

  defp short_ref(_, _), do: nil

  # --- what the seats watch -------------------------------------------------------------

  @doc """
  What `user_id`'s seats watch of Trello, and how each is read: one entry per
  title (`trello:…`, `@trello`), with the seats watching it; for a board, a
  list or a card, the board (a card's once Trello.Poller has looked it up),
  its name, the token that reads it or nil if none does, and when it was
  last read.
  """
  def subscriptions(user_id) do
    usable = user_id |> list() |> usable()
    names = board_names(usable)

    by_title =
      for {seat, titles} <- Router.watchers(user_id), t <- titles, title?(t), reduce: %{} do
        acc -> Map.update(acc, t, [seat], &[seat | &1])
      end

    for {title, seats} <- Enum.sort(by_title) do
      parsed = parse_title(title)
      board = board_of(title) || card_board(user_id, parsed)
      token = board && route(usable, board)
      about_board? = match?({k, _} when k in [:board, :card], parsed) or match?({:list, _, _}, parsed)

      %{
        title: title,
        seats: Enum.sort(seats),
        board: board,
        board_name: board && names[board],
        token: token && %{id: token.id, label: token.label, can_write: token.can_write},
        reached: if(about_board?, do: token != nil, else: usable != []),
        # Why a board is not read: no token reaches it, a token's list of
        # boards was never loaded, or a watched card's board is not known yet
        # (the poller loads both on its next tick).
        unreached: cond do
          not about_board? or token != nil -> nil
          board == nil -> "card_not_resolved"
          Enum.any?(usable, &(&1.boards == nil)) -> "boards_not_loaded"
          true -> "no_token"
        end,
        last_read_at: board && Cursor.read_at(user_id, "board:" <> board)
      }
    end
  end

  # A watched card's board, as Trello.Poller looked it up (nil before that).
  defp card_board(user_id, {:card, card}), do: (Cursor.get(user_id, "card:" <> card) || %{})["board"]
  defp card_board(_user_id, _), do: nil

  defp board_names(tokens) do
    for t <- tokens, b <- t.boards || [], into: %{}, do: {b["short_link"], b["name"]}
  end

  @doc "Each token's id => the watched boards it reads (from `subscriptions/1`)."
  def serving(subscriptions) do
    for %{board: board, token: %{id: id}} <- subscriptions, reduce: %{} do
      acc -> Map.update(acc, id, [board], &Enum.uniq([board | &1]))
    end
    |> Map.new(fn {id, boards} -> {id, Enum.sort(boards)} end)
  end

  @doc """
  Every open board `user_id`'s tokens reach, with the token that would read
  it and whether a token that can write reaches it:
  [%{short_link, name, workspace, last_activity, url, token, writable}].
  With a seat's title, each also says what that seat may write there
  (`write`: "granted", "requested", "denied" or nil; Trello.WriteAccess).
  """
  def boards(user_id, seat \\ nil) do
    usable = user_id |> list() |> usable()
    access = if is_binary(seat), do: ClaudiverseServer.Trello.WriteAccess.seat_status(user_id, seat)

    usable
    |> Enum.flat_map(&(&1.boards || []))
    |> Enum.uniq_by(& &1["short_link"])
    |> Enum.sort_by(&String.downcase(&1["name"] || ""))
    |> Enum.map(fn b ->
      t = route(usable, b["short_link"])

      %{short_link: b["short_link"], name: b["name"], workspace: b["workspace"], last_activity: b["last_activity"],
        url: b["url"], token: %{id: t.id, label: t.label, can_write: t.can_write},
        writable: route(usable, b["short_link"], :write) != nil}
      |> then(&if(access, do: Map.put(&1, :write, access[b["short_link"]]), else: &1))
    end)
  end

  @doc """
  A board's open lists, for a list-scoped title: {:ok, [%{id, name}]},
  {:error, :unreached} (no token reaches it) or {:error, {:trello, sentence}}.
  """
  def lists(user_id, board) do
    usable = user_id |> list() |> usable()

    with %Token{} = t <- route(usable, board) || {:error, :unreached},
         creds when creds != nil <- secret(t) || {:error, {:trello, "token #{t.label} cannot be decrypted"}},
         {:ok, %{status: 200, body: lists}} when is_list(lists) <- Client.get(creds, "/1/boards/#{board}/lists?filter=open&fields=name") do
      {:ok, for(l <- lists, do: %{id: l["id"], name: l["name"]})}
    else
      {:error, :unreached} = e -> e
      {:error, {:trello, _}} = e -> e
      {:ok, %{status: s}} -> {:error, {:trello, "Trello answered #{s}"}}
      {:error, why} -> {:error, {:trello, "Trello could not be reached: #{why}"}}
    end
  end

  # --- the operator gives a board to a seat ---------------------------------------

  @doc """
  Add (`:add`) or remove (`:remove`) Trello titles on the watch list of the
  seat titled `seat` (one of `user_id`'s), leaving its other titles as they
  are. Only well-formed Trello titles: {:error, {:bad_titles, [title]}}
  otherwise, and {:error, :no_seat} for a title with no session. {:ok,
  %{watch, previous}}.

  `POST /api/notify/subscribe` with `mode: add` can do this too, for any
  title and with any token; this is the app's way, validated and limited to
  Trello's titles, and atomic in the Router (Router.change_watch/4): a seat's
  own cv_subscribe at the same moment is not lost. `titles` is a list, even of one.
  """
  def assign(user_id, seat, titles, op) when op in [:add, :remove] do
    with true <- is_list(titles) || [titles],
         [] <- Enum.reject(titles, &title?/1),
         [_ | _] <- titles,
         %{} = session <- seat_session(user_id, seat) || {:error, :no_seat} do
      {add, remove} = if op == :add, do: {titles, []}, else: {[], titles}
      Router.change_watch(seat, session.id, add, remove)
    else
      [] -> {:error, {:bad_titles, []}}
      {:error, _} = e -> e
      bad when is_list(bad) -> {:error, {:bad_titles, bad}}
    end
  end

  # As NotifyController resolves a listener: its running session, else its latest.
  defp seat_session(_user_id, seat) when not is_binary(seat), do: nil

  defp seat_session(user_id, seat) do
    sessions = Sessions.list_sessions_by_title(user_id, seat)
    Enum.find(sessions, &(&1.status == :running)) || List.first(sessions)
  end

  # --- asking Trello ------------------------------------------------------------------

  defp inspect_token(creds) do
    case Client.get(creds, "/1/members/me?fields=username,fullName") do
      {:ok, %{status: 200, body: %{"id" => id} = me}} ->
        {can_write, permissions, expires_at} = permissions(creds)
        boards = list_boards(creds)

        {:ok, %{member_id: id, username: me["username"], full_name: me["fullName"], can_write: can_write,
                permissions: permissions, expires_at: expires_at, boards: boards, boards_count: boards && length(boards)}}

      {:ok, %{status: 401}} ->
        {:error, {:trello, "Trello refused the key and token (401): one is wrong, or the token expired or was revoked", "unauthorized"}}

      {:ok, %{status: status, body: body}} ->
        {:error, {:trello, "Trello answered #{status}#{message(body)}", "error"}}

      {:error, why} ->
        {:error, {:trello, "Trello could not be reached: #{why}", "error"}}
    end
  end

  # Trello's errors are a line of plain text ("invalid key"); JSON ones carry "message".
  defp message(b) when is_binary(b) and b != "", do: ": " <> String.slice(b, 0, 200)
  defp message(%{"message" => m}) when is_binary(m), do: ": " <> String.slice(m, 0, 200)
  defp message(_), do: ""

  @doc """
  What a token's permissions say: {can_write, "read" | "read, write" | nil,
  expires_at}. MEASURED 2026-11-10: a `scope=read` token reports
  `[{"modelType":"Board","read":true,"write":false}, {"modelType":"Organization",…}]`
  and `"dateExpires": null` for `expiration=never`. Unknown (Trello would
  not say) reads as not writing: Trello.Writes then never uses it.
  """
  def permissions(creds) do
    case Client.token_info(creds) do
      {:ok, %{status: 200, body: %{"permissions" => perms} = info}} when is_list(perms) ->
        write? = Enum.any?(perms, &(&1["write"] == true))
        read? = Enum.any?(perms, &(&1["read"] == true))
        summary = [read? && "read", write? && "write"] |> Enum.filter(& &1) |> Enum.join(", ")
        {write?, summary, expiry(info["dateExpires"])}

      _ ->
        {false, nil, nil}
    end
  end

  defp expiry(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, t, _} -> DateTime.truncate(t, :second)
      _ -> nil
    end
  end

  defp expiry(_), do: nil

  # Each open board the token reaches, or nil if Trello would not say.
  defp list_boards(creds) do
    case Client.get(creds, "/1/members/me/boards?filter=open&fields=name,shortLink,idOrganization,dateLastActivity,url") do
      {:ok, %{status: 200, body: boards}} when is_list(boards) ->
        workspaces = workspaces(creds)

        for b <- boards, is_binary(b["shortLink"]) and Regex.match?(@short, b["shortLink"]) do
          %{"id" => b["id"], "short_link" => b["shortLink"], "name" => b["name"], "workspace" => workspaces[b["idOrganization"]],
            "last_activity" => b["dateLastActivity"], "url" => "https://trello.com/b/" <> b["shortLink"]}
        end

      _ ->
        nil
    end
  end

  # A board can sit in a workspace the member is not in (MEASURED: 1 of 6
  # boards): its workspace has no name here.
  defp workspaces(creds) do
    case Client.get(creds, "/1/members/me/organizations?fields=displayName") do
      {:ok, %{status: 200, body: orgs}} when is_list(orgs) -> Map.new(orgs, &{&1["id"], &1["displayName"]})
      _ -> %{}
    end
  end
end
