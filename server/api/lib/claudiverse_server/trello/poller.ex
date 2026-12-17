defmodule ClaudiverseServer.Trello.Poller do
  @moduledoc """
  Reads Trello for the `trello:` titles seats watch, and pings them (Router).

  The server has no public URL, so Trello cannot call it (a webhook needs
  one): it asks. Only boards some seat watches are read (a board or list
  title, or the board of a watched card), each with a token of its user
  that reaches it, preferring one that cannot write (Trello.route/3), every
  #{60} s: `GET /1/boards/{id}/actions?filter=<card actions>&since=` (newest
  first, #{1000} a page, paged back with `before=` up to #{5} pages).

  A board's window runs from its cursor (`trello_cursors`) to Trello's own
  clock (its Date header) less #{5} s, and an action is in it by its own
  date (Trello.Events), as GitHub.Poller reads GitHub. `since` is a date,
  not an action id: an action id orders by the second it was made and then
  by machine, so "after this id" can skip an action another machine wrote
  in the same second; a date window with a margin cannot. (`since` is
  exclusive, MEASURED 2026-11-10: 36 actions since t-1 ms, 35 since t; the
  window does not rely on it either way.)

  The cursor moves only when every request of a read succeeded, and only
  then is anything sent, so a failure reads the window again rather than
  losing or repeating it. A board read for the first time sends nothing: it
  only resolves the shortLink to the board's id and starts its cursor. A
  restart therefore fires nothing twice.

  An action that names no list (a member added) still reaches a list title
  watching its card's list: when the board has one, the card's list is
  asked for (`GET /1/cards/{shortLink}?fields=idList`).

  `trello:@me` is each member's notifications, every #{120} s: added to a
  card, mentioned. The same date window, per member.

  `@trello` hears of a token Trello refused (401), once.

  A token Trello rate-limits (429) is left alone for its Retry-After, else
  #{60} s. Disabled in tests, which call `poll_board/3`, `poll_me/2` and
  `resolve_card/3` themselves.

  🔴 THE POLLER NEVER WRITES. It calls Trello.Client.get/2 only, and reads
  with a token that cannot write wherever one reaches the board.
  """
  use GenServer
  require Logger

  alias ClaudiverseServer.Trello
  alias ClaudiverseServer.Trello.{Client, Cursor, Events, Token}
  alias ClaudiverseServer.Notifications.Router

  @tick_ms 15_000
  @board_every_s 60
  @me_every_s 120
  @margin_s 5
  @boards_max_age_s 6 * 3600
  @unreached_max_age_s 600
  @card_max_age_s 6 * 3600
  @page 1000
  @max_pages 5
  @rate_wait_s 60

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    if enabled?(), do: Process.send_after(self(), :tick, @tick_ms)
    # next: {user, source} => when it is due (monotonic s). paused: token id => until.
    {:ok, %{next: %{}, paused: %{}, running: false, tick_ref: nil}}
  end

  defp enabled?, do: Keyword.get(Application.get_env(:claudiverse_server, __MODULE__, []), :enabled, true)

  @impl true
  def handle_info(:tick, %{running: true} = state) do
    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, state}
  end

  # The tick runs in a task this process monitors (async_nolink), so a tick
  # that dies still clears `running`. MEASURED 2026-11-25 15:10Z: a tick
  # started with start_child crashed on a Router call that timed out (during
  # a deploy's DB snapshot), never sent its result, and left `running` set:
  # every later tick was skipped and nothing was read until a restart.
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, @tick_ms)
    task = Task.Supervisor.async_nolink(ClaudiverseServer.Tasks, fn -> tick(state) end)
    {:noreply, %{state | running: true, tick_ref: task.ref}}
  end

  def handle_info({ref, %{next: next, paused: paused}}, %{tick_ref: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{state | next: next, paused: paused, running: false, tick_ref: nil}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{tick_ref: ref} = state) do
    Logger.warning("trello poller: a tick died (#{inspect(reason, limit: 5) |> String.slice(0, 300)}); the schedule is kept and the next tick runs as usual")
    {:noreply, %{state | running: false, tick_ref: nil}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # One pass over every user with tokens. Returns the schedule it leaves.
  defp tick(state) do
    now = System.monotonic_time(:second)

    Enum.reduce(Trello.users_with_tokens(), state, fn user_id, st ->
      %{boards: direct, cards: cards, me: me?} = watched(user_id)
      tokens = fresh_tokens(user_id, direct)
      usable = tokens |> Trello.usable() |> Enum.reject(&paused?(st, &1, now))

      for card <- cards, stale_card?(user_id, card), do: resolve_card(user_id, card, usable)
      boards = Enum.uniq(direct ++ Enum.flat_map(cards, &List.wrap(card_board(user_id, &1))))

      st =
        Enum.reduce(boards, st, fn board, acc ->
          due(acc, {user_id, board}, now, fn ->
            case Trello.route(usable, board) do
              nil -> {:skip, @board_every_s}
              token -> outcome(token, poll_board(user_id, board, token), now)
            end
          end)
        end)

      if me? and usable != [],
        do: due(st, {user_id, :me}, now, fn -> outcome(hd(usable), poll_me(user_id, usable), now) end),
        else: st
    end)
  rescue
    e ->
      Logger.warning("[trello] poll failed: #{Exception.message(e)}")
      state
  end

  # (Monotonic time is often negative: "never scheduled" must not read as 0.)
  defp due(st, key, now, fun) do
    if Map.has_key?(st.next, key) and st.next[key] > now do
      st
    else
      case fun.() do
        {:paused, token_id, until, every} -> %{st | next: Map.put(st.next, key, now + every), paused: Map.put(st.paused, token_id, until)}
        {_, every} -> %{st | next: Map.put(st.next, key, now + every)}
      end
    end
  end

  defp outcome(token, result, now) do
    case result do
      {:ok, interval} -> {:ok, interval}
      {:rate_limited, wait_s} -> {:paused, token.id, now + wait_s, wait_s}
      {:unauthorized, _} -> {:skip, @board_every_s}
      {:error, _} -> {:skip, @board_every_s}
    end
  end

  defp paused?(st, token, now), do: Map.has_key?(st.paused, token.id) and st.paused[token.id] > now

  @doc """
  What `user_id`'s seats watch of Trello: the boards named by a board or
  list title, the cards named by a card title, and whether `trello:@me` is.
  """
  def watched(user_id) do
    parsed = user_id |> Router.watched() |> Enum.map(&Trello.parse_title/1)

    %{
      boards: parsed |> Enum.flat_map(fn {:board, b} -> [b]; {:list, b, _} -> [b]; _ -> [] end) |> Enum.uniq(),
      cards: parsed |> Enum.flat_map(fn {:card, c} -> [c]; _ -> [] end) |> Enum.uniq(),
      me: :me in parsed
    }
  end

  @doc """
  `user_id`'s tokens, each with a board list fresh enough to route by. A
  token is checked again (Trello.check: its member, permissions and boards)
  when its list was never loaded, when it is over #{div(6 * 3600, 3600)} h
  old (boards get created and shared), and, for a watched board no token
  reaches, when it is over #{div(600, 60)} min old: a token is refreshed
  before a board is said to be out of reach.
  """
  def fresh_tokens(user_id, boards) do
    now = DateTime.utc_now()
    tokens = user_id |> Trello.list() |> Enum.map(&refresh_if(&1, now, @boards_max_age_s))

    if Enum.any?(boards, &(Trello.route(Trello.usable(tokens), &1) == nil)),
      do: Enum.map(tokens, &refresh_if(&1, now, @unreached_max_age_s)),
      else: tokens
  end

  defp refresh_if(%Token{status: "unauthorized"} = t, _now, _age), do: t

  defp refresh_if(t, now, max_age) do
    age = if t.checked_at, do: DateTime.diff(now, t.checked_at), else: :infinity
    # A list Trello would not give is asked for again, but not every tick.
    stale? = age > max_age or (t.boards == nil and age > 60)

    with true <- stale?, {:ok, fresh} <- Trello.check(t) do
      fresh
    else
      _ -> t
    end
  end

  # --- a watched card's board ---------------------------------------------------------

  defp card_board(user_id, card), do: (Cursor.get(user_id, "card:" <> card) || %{})["board"]

  defp stale_card?(user_id, card) do
    case Cursor.read_at(user_id, "card:" <> card) do
      nil -> true
      at -> NaiveDateTime.diff(NaiveDateTime.utc_now(), at) > @card_max_age_s
    end
  end

  @doc """
  Look up which board `card` (a shortLink) is on, with the first of `tokens`
  that can see it, and remember it (a card moved to another board is looked
  up again within #{div(6 * 3600, 3600)} h). The board then is read like a
  watched one. {:ok, board} or :error.
  """
  def resolve_card(user_id, card, tokens) do
    tokens
    |> Enum.sort_by(&if(&1.can_write, do: 1, else: 0))
    |> Enum.find_value(:error, fn t ->
      with creds when creds != nil <- Trello.secret(t),
           {:ok, %{status: 200, body: %{"board" => %{"shortLink" => board}}}} when is_binary(board) <-
             Client.get(creds, "/1/cards/#{card}?fields=shortLink&board=true&board_fields=shortLink,name") do
        :ok = Cursor.put(user_id, "card:" <> card, %{"board" => board})
        {:ok, board}
      else
        _ -> nil
      end
    end)
  end

  # --- a board ------------------------------------------------------------------------

  @doc """
  Read `board` (a shortLink) since its cursor with `token` and ping what
  happened. {:ok, seconds until the next read}, {:rate_limited, seconds},
  {:unauthorized, why} or {:error, why}.
  """
  def poll_board(user_id, board, %Token{} = token) do
    source = "board:" <> board
    cursor = Cursor.get(user_id, source) || %{}
    creds = Trello.secret(token)

    case cursor["since"] && parse(cursor["since"]) do
      nil ->
        with {:ok, r} <- ask(user_id, token, creds, "/1/boards/#{board}?fields=id,name,shortLink"),
             %{"id" => id} when is_binary(id) <- r.body || {:error, "Trello's board answer has no id"} do
          to = DateTime.add(server_time(r), -@margin_s)
          :ok = Cursor.put(user_id, source, %{"id" => id, "name" => r.body["name"], "since" => DateTime.to_iso8601(to)})
          {:ok, @board_every_s}
        else
          {_, _} = failed -> failed
          _ -> {:error, "Trello's board answer has no id"}
        end

      from ->
        with {:ok, first, actions} <- actions(user_id, token, creds, cursor["id"], from),
             to = DateTime.add(server_time(first), -@margin_s),
             events = Events.from_actions(board, cursor["name"], actions, from, to),
             {:ok, events} <- with_lists(user_id, token, creds, board, events) do
          :ok = Cursor.put(user_id, source, Map.put(cursor, "since", DateTime.to_iso8601(to)))
          for e <- events, do: Router.trello(user_id, Events.titles(e), Events.text(e))
          {:ok, @board_every_s}
        end
    end
  end

  # The board's card actions since `from`, newest first: {:ok, first response, actions}.
  defp actions(user_id, token, creds, id, from) do
    base = "/1/boards/#{id}/actions?filter=#{Enum.join(Events.action_types(), ",")}&fields=type,date,data" <>
             "&memberCreator_fields=username&limit=#{@page}&since=#{URI.encode_www_form(DateTime.to_iso8601(from))}"

    with {:ok, first} <- ask(user_id, token, creds, base),
         page when is_list(page) <- first.body || {:error, "Trello's actions answer is not a list"},
         {:ok, rest} <- older(user_id, token, creds, base, page, 1) do
      {:ok, first, page ++ rest}
    else
      {_, _} = failed -> failed
      _ -> {:error, "Trello's actions answer is not a list"}
    end
  end

  # A full page means there may be more before its oldest action: page back.
  defp older(_user_id, _token, _creds, _base, page, _n) when length(page) < @page, do: {:ok, []}

  defp older(_user_id, token, _creds, _base, _page, n) when n >= @max_pages do
    # Over 5,000 card actions on one board in one window: the oldest are not
    # read. Said, never silent; the window still moves (a read that can never
    # finish would stop the board for good).
    Logger.warning("[trello] a board read with token #{token.label} had over #{@max_pages * @page} card actions in one window; the oldest were skipped")
    {:ok, []}
  end

  defp older(user_id, token, creds, base, page, n) do
    with {:ok, r} <- ask(user_id, token, creds, base <> "&before=" <> List.last(page)["id"]),
         next when is_list(next) <- r.body || {:error, "Trello's actions answer is not a list"},
         {:ok, rest} <- older(user_id, token, creds, base, next, n + 1) do
      {:ok, next ++ rest}
    else
      {_, _} = failed -> failed
      _ -> {:error, "Trello's actions answer is not a list"}
    end
  end

  # Events that name no list get their card's list, when a list title on this
  # board would want it. A card Trello no longer has (404) keeps none.
  defp with_lists(user_id, token, creds, board, events) do
    if Enum.any?(events, &(&1.lists == [] and &1.card != nil)) and list_watched?(user_id, board) do
      Enum.reduce_while(events, {:ok, []}, fn e, {:ok, acc} ->
        if e.lists == [] and e.card != nil do
          case ask(user_id, token, creds, "/1/cards/#{e.card}?fields=idList") do
            {:ok, %{body: %{"idList" => list}}} when is_binary(list) -> {:cont, {:ok, [%{e | lists: [list]} | acc]}}
            {:error, "Trello answered 404" <> _} -> {:cont, {:ok, [e | acc]}}
            {:ok, _} -> {:cont, {:ok, [e | acc]}}
            other -> {:halt, other}
          end
        else
          {:cont, {:ok, [e | acc]}}
        end
      end)
      |> case do
        {:ok, acc} -> {:ok, Enum.reverse(acc)}
        other -> other
      end
    else
      {:ok, events}
    end
  end

  defp list_watched?(user_id, board) do
    user_id |> Router.watched() |> Enum.any?(&match?({:list, ^board, _}, Trello.parse_title(&1)))
  end

  # --- what involves the tokens' members --------------------------------------------

  @doc "Each member's notifications since its cursor: added to a card, mentioned. Ping what is new."
  def poll_me(user_id, tokens) do
    tokens
    |> Enum.uniq_by(& &1.member_id)
    |> Enum.reduce_while({:ok, @me_every_s}, fn t, ok ->
      source = "me:#{t.member_id}"
      since = (Cursor.get(user_id, source) || %{})["since"]
      path = "/1/members/me/notifications?filter=#{Enum.join(Events.notification_types(), ",")}&limit=100" <>
               "&fields=type,date,data&memberCreator_fields=username"

      with {:ok, r} <- ask(user_id, t, Trello.secret(t), path),
           notes when is_list(notes) <- r.body || {:error, "Trello's notifications answer is not a list"} do
        to = DateTime.add(server_time(r), -@margin_s)

        # A member read for the first time only starts its cursor.
        case since && parse(since) do
          nil -> :ok
          from -> for e <- Events.from_notifications(notes, from, to), do: Router.trello(user_id, Events.titles(e), Events.text(e))
        end

        :ok = Cursor.put(user_id, source, %{"since" => DateTime.to_iso8601(to)})
        {:cont, ok}
      else
        {_, _} = failed -> {:halt, failed}
        _ -> {:halt, {:error, "Trello's notifications answer is not a list"}}
      end
    end)
  end

  # --- asking -----------------------------------------------------------------------

  # A GET, read for what the poller must do about it. A 401 marks the token
  # refused and tells @trello, the first time.
  defp ask(user_id, token, creds, path) do
    case creds && Client.get(creds, path) do
      nil ->
        {:error, "token #{token.label} cannot be decrypted"}

      {:ok, %{status: 200} = r} ->
        {:ok, r}

      {:ok, %{status: 401}} ->
        Trello.refused(user_id, token)
        {:unauthorized, "Trello refused token #{token.label} (401)"}

      {:ok, %{status: 429, headers: h}} ->
        {:rate_limited, rate_wait(h)}

      # The path, never the URL: no query (and no token is ever in either here).
      {:ok, %{status: s}} ->
        {:error, "Trello answered #{s} for #{path |> String.split("?") |> hd()}"}

      {:error, why} ->
        {:error, why}
    end
  end

  @doc "Seconds to wait after a 429: its Retry-After, else #{60}."
  def rate_wait(h) do
    with v when is_binary(v) <- h["retry-after"], {n, _} <- Integer.parse(v) do
      max(n, 1)
    else
      _ -> @rate_wait_s
    end
  end

  # Trello's clock, from its Date header ("Tue, 10 Nov 2026 11:16:21 GMT"), as GitHub.Poller reads GitHub's.
  defp server_time(%{headers: %{"date" => d}}) do
    with [_, day, mon, year, time] <- Regex.run(~r/\A\w{3}, (\d{2}) (\w{3}) (\d{4}) (\d{2}:\d{2}:\d{2}) GMT\z/, d),
         m when is_integer(m) <- Enum.find_index(~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec), &(&1 == mon)),
         {:ok, t, _} <- DateTime.from_iso8601("#{year}-#{String.pad_leading("#{m + 1}", 2, "0")}-#{day}T#{time}Z") do
      t
    else
      _ -> DateTime.utc_now() |> DateTime.truncate(:second)
    end
  end

  defp server_time(_), do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp parse(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, t, _} -> t
      _ -> nil
    end
  end
end
