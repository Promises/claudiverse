defmodule ClaudiverseServer.AnthropicAuths do
  @moduledoc """
  The shared pool of Anthropic subscription accounts.

  Seats lease a currently-valid access token from here. They never hold a
  refresh token and never call Anthropic's token endpoint themselves.

  ## 🔴 Why the server is the only refresher

  A refresh response MAY carry a replacement refresh token. If a client refreshes
  and gets one, the server's stored copy is dead and the server can no longer
  refresh for anyone else on that account — while the panel keeps showing it
  `available`. If the response does NOT carry one, a client refresh accomplished
  nothing the server could not do. One arm is catastrophic and the other is
  pointless, so the client has no business holding the refresh token.

  ## 🔴 Why refresh is serialised per auth

  Two seats leasing at the same expiry both see a stale token and both refresh.
  If the response rotates, the second refresh invalidates the first's result and
  one seat is left holding a token that was already replaced. Serialising
  per-auth turns that into one refresh whose result both seats receive.

  Design: docs/ANTHROPIC_AUTHS_DESIGN.md
  """

  import Ecto.Query

  alias ClaudiverseServer.Repo
  alias ClaudiverseServer.AnthropicAuths.{AnthropicAuth, Assignment, OAuth, PoolEvents, RefreshLock, Vault}

  require Logger

  # --- CRUD -----------------------------------------------------------------

  def list_auths do
    Repo.all(from a in AnthropicAuth, order_by: [asc: a.priority, asc: a.id])
  end

  def get_auth(id), do: Repo.get(AnthropicAuth, id)
  def get_auth_by_label(label), do: Repo.get_by(AnthropicAuth, label: label)

  def create_auth(attrs) do
    %AnthropicAuth{} |> AnthropicAuth.changeset(attrs) |> Repo.insert()
  end

  def update_auth(%AnthropicAuth{} = auth, attrs) do
    auth |> AnthropicAuth.changeset(attrs) |> Repo.update()
  end

  def delete_auth(%AnthropicAuth{} = auth), do: Repo.delete(auth)

  @doc "The PubSub topic of pool changes; every operator:events channel listens (one pool serves the server)."
  def pool_topic, do: "operator:pool"

  @doc """
  Tell the apps the pool changed, so they refetch at once instead of on their
  poll: `{"pool", %{"change", "by", "at", "current_id", "preferred_id"}}`.
  `change` is preferred | upgrade | degrade | cooling; `by` who made a manual
  change (nil for the server's own); `current_id` the account a lease gets now.
  """
  def notify_pool(change, by \\ nil) do
    auths = list_auths()

    Phoenix.PubSub.broadcast(ClaudiverseServer.PubSub, pool_topic(), {"pool", %{
      "change" => change,
      "by" => by,
      "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "current_id" => current_id(),
      "preferred_id" => auths |> List.first() |> then(&(&1 && &1.id))
    }})
  end

  @doc "The account a lease would get right now (the pool's choice), or nil."
  def current_id do
    case pick() do
      %AnthropicAuth{id: id} -> id
      _ -> nil
    end
  end

  @doc """
  Make `auth` the preferred account: it ranks first in every lease. The
  priorities are renumbered 10, 20, 30, … with `auth` first and the others in
  their current order. Preferred is first CHOICE: a cooling or needs-reauth
  account is still skipped, and returned to when it recovers.

  Takes effect at once: the proxy drops its cached lease (pooled seats use the
  new order on their next request), and the usage poller re-evaluates the
  best account, which nudges patched seats over when it improved.
  """
  # An API key is never preferred: it is leased only after every subscription
  # (pick/1), and renumbering leaves it where it is.
  def make_preferred(auth, by \\ nil)

  def make_preferred(%AnthropicAuth{kind: "api_key"}, _by), do: {:error, :api_key_is_never_preferred}

  def make_preferred(%AnthropicAuth{id: id}, by) do
    {first, rest} = list_auths() |> Enum.reject(&(&1.kind == "api_key")) |> Enum.split_with(&(&1.id == id))

    Repo.transaction(fn ->
      (first ++ rest)
      |> Enum.with_index(1)
      |> Enum.each(fn {a, i} -> a |> Ecto.Changeset.change(priority: i * 10) |> Repo.update!() end)
    end)

    ClaudiverseServer.Proxy.Credentials.reset()
    ClaudiverseServer.AnthropicAuths.UsagePoller.reconsider()
    Logger.info("[anthropic_auths] preferred account set: #{hd(first).label}#{if by, do: " (by #{by})"}")
    notify_pool("preferred", by)
    {:ok, list_auths()}
  end

  def vault_configured?, do: Vault.configured?()

  # --- API-key accounts ------------------------------------------------------

  @doc """
  Store a pay-per-token API key as a pool account (kind "api_key", 2026-11-27):
  extra Claude capacity behind the subscriptions. Checked first with a free
  `GET /v1/models`; stored encrypted, never shown. Default priority 1000, so
  it is leased only when every subscription account is out (pick/1). Its cap
  is the operator's Console spend limit: a refusal for it cools the account
  until the date the API names, else the key's next billing day
  (next_billing_reset/2), else, with no billing day set, the 1st of next month
  (ProxyPlug).

  The same label again replaces the key and clears the cooldown: that is how
  the account comes back after a top-up. A label held by a subscription
  account is refused. {:ok, auth} or {:error, reason}.
  """
  #
  # `opts`, each kept from the replaced key when left out:
  # - `priority` (default 1000 for a new key);
  # - `billing`: "free" (a monthly allowance, leased by priority among the
  #   subscriptions) or "credit" (prepaid, leased after them all; the default);
  # - `ahead_until` (a DateTime, or nil for none): lease the key by its
  #   priority, ahead of subscriptions, until then (pick/1);
  # - `billing_day` (1..31, or nil for unknown): the day of the month its
  #   Console spend limit or monthly allowance resets (next_billing_reset/2).
  #
  # `key` nil changes only those settings of an existing API key: no check, and
  # its cooldown is left alone, except a spend cooldown when the billing day
  # changes (below).
  def add_api_key(label, key, opts \\ [])

  def add_api_key(label, nil, opts) when is_binary(label) do
    case get_auth_by_label(String.trim(label)) do
      %AnthropicAuth{kind: "api_key"} = auth ->
        attrs =
          for k <- [:priority, :billing, :ahead_until, :billing_day],
              Keyword.has_key?(opts, k),
              opts[k] != nil or k in [:ahead_until, :billing_day],
              into: %{},
              do: {k, opts[k]}

        # A spend cooldown was computed from the reset day as it was then known
        # (the 1st, or the old billing day), so once the billing day changes it
        # is probably wrong: clear it. That is self-correcting, not a guess: a
        # key that is still spent is refused on its next request and cooled
        # again, until Anthropic's own date or the new billing day.
        attrs =
          if Map.has_key?(attrs, :billing_day) and attrs.billing_day != auth.billing_day and spend_cooled?(auth),
            do: Map.merge(attrs, %{status: "available", cooldown_until: nil, cooldown_reason: nil}),
            else: attrs

        stored = auth |> AnthropicAuth.changeset(attrs) |> Repo.update()
        with {:ok, _} <- stored, do: ClaudiverseServer.Proxy.Credentials.reset()
        stored

      %AnthropicAuth{} ->
        {:error, "#{label} is a subscription account; choose another label"}

      nil ->
        {:error, "no API key is labelled #{label}; send the key to add one"}
    end
  end

  def add_api_key(label, key, opts) when is_binary(label) and is_binary(key) do
    {label, key} = {String.trim(label), String.trim(key)}

    case get_auth_by_label(label) do
      %AnthropicAuth{kind: kind} when kind != "api_key" ->
        {:error, "#{label} is a subscription account; choose another label"}

      existing ->
        with :ok <- check_api_key(key) do
          stored =
            upsert_by_label(
              %{
                label: label,
                kind: "api_key",
                access_token: key,
                refresh_token: nil,
                expires_at: nil,
                status: "available",
                cooldown_until: nil,
                cooldown_reason: nil,
                priority: opts[:priority] || (existing && existing.priority) || 1000,
                ahead_until: Keyword.get(opts, :ahead_until, existing && existing.ahead_until),
                billing: opts[:billing] || (existing && existing.billing) || "credit",
                billing_day: Keyword.get(opts, :billing_day, existing && existing.billing_day),
                scopes: "api_key"
              },
              label
            )

          with {:ok, _} <- stored, do: ClaudiverseServer.Proxy.Credentials.reset()
          stored
        end
    end
  end

  def add_api_key(_, _, _), do: {:error, :bad_params}

  # Cooled by a spend refusal (ProxyPlug's reason "API key spend limit or
  # credit reached ..."), not by a rate limit.
  defp spend_cooled?(%AnthropicAuth{status: "cooling_down", cooldown_reason: reason}) when is_binary(reason),
    do: String.contains?(reason, "spend limit")

  defp spend_cooled?(_), do: false

  @doc """
  When a key with billing day `day` (1..31) next resets, strictly after `now`:
  this month's billing day if that is still ahead, else next month's, at 00:00
  UTC. A day past the month's end is its last day (31 in February is the 28th
  or 29th), as a monthly billing cycle anchored on the 31st has it.
  """
  def next_billing_reset(%DateTime{} = now, day) when is_integer(day) and day in 1..31 do
    now = DateTime.shift_zone!(now, "Etc/UTC")
    this_month = billing_reset_in(now.year, now.month, day)

    if DateTime.compare(this_month, now) == :gt do
      this_month
    else
      {y, m} = if now.month == 12, do: {now.year + 1, 1}, else: {now.year, now.month + 1}
      billing_reset_in(y, m, day)
    end
  end

  @spend_reset_grace_s 48 * 3600
  @spend_retry_s 3600

  @doc """
  When to try a spent key with billing day `day` again, refused at `now`.

  Inside the 48 hours after its billing day: in an hour. Anthropic does not
  refill an allowance at 00:00 UTC on the billing day but at some later hour
  of it (MEASURED 2026-12-20: api-key-2, billing day 20, was still "credit
  balance is too low" at 00:00:24Z), and next_billing_reset/2 from that
  moment is a whole month away, which parked a key for a month on the very
  day it was due. Otherwise: its next billing day (next_billing_reset/2).
  """
  def spend_retry_at(%DateTime{} = now, day) when is_integer(day) and day in 1..31 do
    now = DateTime.shift_zone!(now, "Etc/UTC")

    if DateTime.diff(now, last_billing_reset(now, day)) < @spend_reset_grace_s,
      do: DateTime.add(now, @spend_retry_s),
      else: next_billing_reset(now, day)
  end

  # The billing day at or before `now`: this month's if it has come, else last month's.
  defp last_billing_reset(now, day) do
    this_month = billing_reset_in(now.year, now.month, day)

    if DateTime.compare(this_month, now) != :gt do
      this_month
    else
      {y, m} = if now.month == 1, do: {now.year - 1, 12}, else: {now.year, now.month - 1}
      billing_reset_in(y, m, day)
    end
  end

  defp billing_reset_in(year, month, day) do
    day = min(day, Calendar.ISO.days_in_month(year, month))
    DateTime.new!(Date.new!(year, month, day), ~T[00:00:00], "Etc/UTC")
  end

  defp check_api_key(key) do
    base = Application.get_env(:claudiverse_server, :proxy_upstream, "https://api.anthropic.com")
    req = Finch.build(:get, base <> "/v1/models", [{"x-api-key", key}, {"anthropic-version", "2023-06-01"}])

    case Finch.request(req, ClaudiverseServer.Proxy.Finch, receive_timeout: 15_000) do
      {:ok, %Finch.Response{status: 200}} -> :ok
      {:ok, %Finch.Response{status: s}} -> {:error, "Anthropic answered #{s} to the key"}
      {:error, e} -> {:error, "Anthropic could not be reached: #{Exception.message(e)}"}
    end
  end

  # --- Leasing --------------------------------------------------------------

  @doc """
  Hand out a currently-valid access token, refreshing under lock if needed.

  Returns `{:ok, %{auth: auth, access_token: token, expires_at: dt}}` or
  `{:error, :no_available_auth | :needs_reauth | term}`.

  `exclude_ids` lets a seat that just took a 429 ask for "anything but that one"
  in a single round trip.
  """
  def lease(opts \\ []) do
    exclude = Keyword.get(opts, :exclude_ids, [])

    with %AnthropicAuth{} = auth <- pick(exclude) || {:error, :no_available_auth},
         {:ok, valid} <- valid_token(auth) do
      {:ok, lease_result(valid)}
    end
  end

  @doc """
  Lease ONE named account, for a request that must run on it (a pinned
  thread, Proxy.Threads), or say why it cannot: `{:error, :removed |
  :needs_reauth | :cooling}`. Leasable as `pick/1` would see it: outside any
  cooldown, or the account the pool itself would hand out now (a margin-only
  last resort, when every account is cooling). Without that second clause a
  thread created on the last resort could never be continued on it.
  """
  def lease_auth(id) do
    now = DateTime.utc_now()

    case get_auth(id) do
      nil ->
        {:error, :removed}

      %AnthropicAuth{status: "needs_reauth"} ->
        {:error, :needs_reauth}

      %AnthropicAuth{} = auth ->
        cool? = match?(%DateTime{}, auth.cooldown_until) and DateTime.compare(auth.cooldown_until, now) != :lt

        if cool? and not match?(%AnthropicAuth{id: ^id}, pick()) do
          {:error, :cooling}
        else
          with {:ok, valid} <- valid_token(auth), do: {:ok, lease_result(valid)}
        end
    end
  end

  @doc """
  A seat hit a 429 on this auth. Put it in cooldown and offer the next one.

  `resets_at` should come from the rate-limit reset the API reported. When it is
  missing we fall back to a conservative default rather than leaving the account
  hot — an account we keep leasing into a limit produces a failure per seat, not
  one failure.
  """
  @default_cooldown_seconds 15 * 60

  # A client's 429 report is TESTIMONY, not measurement. Cross-check it against
  # our own usage snapshot before taking an account out for hours.
  @suspect_cooldown_seconds 120
  @snapshot_fresh_seconds 180

  def report_rate_limited(%AnthropicAuth{} = auth, resets_at \\ nil, reason \\ nil) do
    requested = resets_at || DateTime.add(DateTime.utc_now(), @default_cooldown_seconds, :second)

    # 🔴 DO NOT LET A REPORT OVERRIDE A FRESH MEASUREMENT THAT CONTRADICTS IT.
    # MEASURED on the first live failover: a session on a rate-limited Personal
    # switched to Work correctly, then an IN-FLIGHT 429 from the old account
    # arrived and was attributed to Work — cooling a healthy account (session 3%,
    # weekly 0%) until PERSONAL's 12:40 reset. Both accounts unavailable; the
    # pool blocked the entire fleet. A failover that disables the account it just
    # rescued you with.
    # The client now has an in-flight guard, but the server must not depend on
    # every client being correct: it holds the usage data and should use it.
    # A fresh snapshot showing the account well under threshold makes the report
    # SUSPECT, not false — the snapshot can be stale, and limits exist that usage
    # does not report. So we still cool it, briefly, and let the next poll settle
    # it. Wrong-and-short self-heals in minutes; wrong-and-long blocks a fleet.
    {until, note} =
      case suspect_report?(auth) do
        {true, pct} ->
          short = DateTime.add(DateTime.utc_now(), @suspect_cooldown_seconds, :second)

          Logger.warning(
            "[anthropic_auths] #{auth.label} reported 429 but fresh usage says #{pct}% — " <>
              "capping cooldown at #{@suspect_cooldown_seconds}s instead of #{requested}"
          )

          {short, " (SUSPECT: fresh usage #{pct}%, cooldown capped)"}

        {false, _} ->
          {requested, ""}
      end

    # ⛔ A REPORT MAY EXTEND A COOLDOWN. IT MAY NEVER SHORTEN ONE.
    # MEASURED 2026-09-18: the usage poll had Personal at weekly_all 100% and
    # cooling until its weekly reset on the 20th. A seat's 429 report then
    # arrived with no usable resets_at, took the 15-minute default, and this
    # write REPLACED the poll's two-day cooldown with it. Fifteen minutes later
    # Personal was leasable again, lorem-w3 was handed it on relaunch, spent two
    # minutes booting, and 429'd on its first request — into an account the
    # server had already measured as empty for the week.
    # The poll re-derives the truth every five minutes, but "self-correcting"
    # only bounds the damage; inside the window the pool is handing out dead
    # accounts, and every client report re-opens it. The report knows one
    # thing — a 429 happened — and the existing cooldown may know more.
    # Applies to the SUSPECT cap too: that cap limits how far THIS report can
    # push a cooldown out, not how far it can pull one in.
    # DateTime.compare, never `>`: struct comparison is field-by-field, and the
    # compiler only warns about it under --warnings-as-errors.
    {until, note} =
      case auth.cooldown_until do
        %DateTime{} = existing ->
          if DateTime.compare(existing, until) == :gt,
            do: {existing, " (429 reported; kept the longer existing cooldown)"},
            else: {until, note}

        _ ->
          {until, note}
      end

    # When the existing cooldown wins, its reason still explains it — the poll's
    # "weekly_all at 100%" is the truth, and "rate limited (429)" would replace
    # a measurement with a symptom.
    reason_text =
      if String.contains?(note, "kept the longer"),
        do: "#{auth.cooldown_reason}#{note}",
        else: "#{reason}#{note}"

    {:ok, _} =
      update_auth(auth, %{
        status: "cooling_down",
        cooldown_until: DateTime.truncate(until, :second),
        cooldown_reason: reason_text
      })

    Logger.info("[anthropic_auths] #{auth.label} cooling down until #{until}#{note}")
    notify_pool("cooling")

    case lease(exclude_ids: [auth.id]) do
      {:ok, next} -> {:ok, next}
      {:error, _} = err -> err
    end
  end

  @doc """
  A seat got a 401. Force one refresh under lock and hand back the new token.

  This is distinct from `lease/1` because a 401 means the seat's token is dead
  NOW — the stored `expires_at` said otherwise, so the clock cannot be trusted
  for this one and we refresh regardless of it.
  """
  # An API key has nothing to refresh: a 401 means it was revoked or deleted
  # in the Console, and only a new key brings the account back.
  def report_unauthorized(%AnthropicAuth{kind: "api_key"} = auth) do
    mark_needs_reauth(auth, "API key rejected with HTTP 401 (revoked in the Console?)")
    lease()
  end

  # 🔴 RETURNS A LEASE, like every other path Credentials.relet/4 takes (lease/1,
  # report_rate_limited/3, the API-key branch above). It used to return
  # do_refresh/1's `{:ok, %AnthropicAuth{}}`, the stored ROW, whose access_token
  # is the ENCRYPTED value; relet kept it as the lease, and ProxyPlug sent
  # "Bearer <ciphertext>" for every request until the lease went stale.
  # MEASURED 2026-12-11/12: three incidents, each starting the second a 401
  # forced a refresh (work 23:14 and 07:09 CET, work-2 20:19), 4–5 min of
  # Finch :invalid_header_value 502s across every seat on the account.
  def report_unauthorized(%AnthropicAuth{} = auth) do
    refreshed =
      RefreshLock.with_lock(auth.id, fn ->
        auth = Repo.get(AnthropicAuth, auth.id)
        do_refresh(auth)
      end)

    case refreshed do
      {:ok, %AnthropicAuth{}} -> lease()
      other -> other
    end
  end

  # --- Usage polling --------------------------------------------------------

  @doc """
  Refresh the cached usage snapshot for one auth.

  ⚠️ Failure here is NOT evidence the account is healthy. It is recorded as
  "unknown" and the chooser must fall back to reactive 429 handling — treating
  a failed poll as "fine" would be a check that cannot fail.
  """
  # An API key has no subscription usage to read: the operator's Console spend
  # limit caps it, and a refusal for it cools the account (ProxyPlug).
  def refresh_usage(%AnthropicAuth{kind: "api_key"}), do: {:error, :api_key_has_no_usage}

  def refresh_usage(%AnthropicAuth{} = auth) do
    with {:ok, valid} <- valid_token(auth),
         {:ok, usage} <- OAuth.usage(AnthropicAuth.decrypt_access_token(valid)) do
      record_usage(valid, usage)
    else
      {:error, reason} ->
        Logger.warning("[anthropic_auths] usage poll failed for #{auth.label}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Store a usage reading and act on it at once: an account at or over the
  threshold cools down (UsagePoller.apply_threshold/1) in the same call. Every
  reading goes through here (the poll, the panel's Check usage), so none of
  them leaves a capped account leasable until the next poll.

  It also announces what changed since the stored reading (PoolEvents: a
  reset, 100%, a weekly step) on the pool topic, as `{"pool", event}` with
  `change` reset | capped | step; Notifications.Router pings the seats
  watching the matching `@pool:*` title.
  """
  def record_usage(%AnthropicAuth{} = auth, usage) do
    # The stored reading, read now rather than taken from `auth`, which may be
    # older (the poller lists every account before reading each one).
    previous = with %AnthropicAuth{usage_snapshot: s} <- get_auth(auth.id), do: s

    with {:ok, updated} <-
           update_auth(auth, %{usage_snapshot: usage, usage_checked_at: DateTime.truncate(DateTime.utc_now(), :second)}) do
      keep_sample(updated.id, usage)
      ClaudiverseServer.AnthropicAuths.UsagePoller.apply_threshold(updated)
      fresh = get_auth(updated.id)

      for event <- PoolEvents.detect(previous, usage, fresh) do
        Logger.info("[anthropic_auths] #{event["text"]}")
        Phoenix.PubSub.broadcast(ClaudiverseServer.PubSub, pool_topic(), {"pool", Map.put(event, "at", now_iso())})
      end

      {:ok, fresh}
    end
  end

  # The reading, for the usage history. Bookkeeping: a failed write is logged
  # and never costs the reading.
  defp keep_sample(auth_id, usage) do
    case ClaudiverseServer.AnthropicAuths.UsageHistory.record(auth_id, usage) do
      {:ok, _} -> :ok
      {:error, e} -> Logger.warning("[anthropic_auths] usage sample not kept for auth #{auth_id}: #{inspect(e)}")
    end
  rescue
    e -> Logger.warning("[anthropic_auths] usage sample not kept for auth #{auth_id}: #{Exception.message(e)}")
  end

  defp now_iso, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  # --- Enrolment ------------------------------------------------------------

  def start_authorization, do: OAuth.start_authorization()

  @doc """
  Complete a paste-the-code enrolment and store the account.
  """
  def complete_authorization(label, pasted_code, verifier, state, attrs \\ %{}) do
    with {:ok, tokens} <- OAuth.exchange_code(pasted_code, verifier, state) do
      login = login_identity(tokens)
      store_enrolment(label, tokens, login.email, enrolment_usage(tokens), Map.put(attrs, :account_uuid, login.uuid))
    end
  end

  @doc """
  Re-authorize the account `auth` from a pasted code (the verifier and state of
  a `start_authorization/0`): new credentials in the same row, so its id,
  label and priority stay, and its cooldown with them. See
  `store_reauthorization/5`.
  """
  def reauthorize(%AnthropicAuth{} = auth, pasted_code, verifier, state, opts \\ []) do
    with {:ok, tokens} <- OAuth.exchange_code(pasted_code, verifier, state) do
      store_reauthorization(auth, tokens, login_identity(tokens), enrolment_usage(tokens), opts)
    end
  end

  @doc """
  Store a re-authorization of `auth` (`tokens` from the code exchange, `login`
  the `%{email, uuid}` of the account signed in, `usage` read with them).

  The login must be the row's own account: re-authorizing "Personal" while
  signed in to Work would quietly make "Personal" Work. The account uuid
  decides when both sides have one, else the email (case-insensitive). Another
  account is `{:error, {:account_mismatch, row, login}}` (each an
  `%{email, uuid}`); a login that named no account the row could be compared
  with is `{:error, {:email_unknown, row}}`; nothing is stored. `force: true`
  takes the login all the same (a deliberate swap). A row with neither an email
  nor a uuid on record has nothing to compare: the check is skipped and the
  row takes the login's identity.
  """
  def store_reauthorization(%AnthropicAuth{} = auth, tokens, login, usage, opts \\ []) do
    row = %{email: auth.account_email, uuid: auth.account_uuid}

    with :ok <- same_account(row, login, Keyword.get(opts, :force, false)) do
      store_enrolment(auth.label, tokens, login.email, usage, %{priority: auth.priority, account_uuid: login.uuid})
    end
  end

  defp same_account(_row, _login, true), do: :ok
  defp same_account(%{email: nil, uuid: nil}, _login, _force), do: :ok

  defp same_account(%{uuid: u1} = row, %{uuid: u2} = login, _force) when is_binary(u1) and is_binary(u2),
    do: if(u1 == u2, do: :ok, else: {:error, {:account_mismatch, row, login}})

  defp same_account(%{email: e1} = row, %{email: e2} = login, _force) when is_binary(e1) and is_binary(e2),
    do: if(normal_email(e1) == normal_email(e2), do: :ok, else: {:error, {:account_mismatch, row, login}})

  defp same_account(row, _login, _force), do: {:error, {:email_unknown, row}}

  defp normal_email(e), do: e |> String.trim() |> String.downcase()

  @doc """
  The account `tokens` belong to, `%{email, uuid}`: the token response's own
  `account` (`email_address`, `uuid`), which is where Claude Code reads it
  (its formatTokens' tokenAccount), else the profile endpoint's. MEASURED
  2026-10-12: every pool row's email was empty; the profile read was the only
  source, and its answer matched neither shape we read, with nothing logged.
  """
  def login_identity(tokens) do
    case account_of(tokens) do
      %{email: e, uuid: u} = id when is_binary(e) and is_binary(u) -> id
      id -> fill_from_profile(id, tokens["access_token"])
    end
  end

  @doc "The `%{email, uuid}` a token response names (nil for what it does not)."
  def account_of(%{"account" => %{} = a}),
    do: %{email: string_or_nil(a["email_address"]), uuid: string_or_nil(a["uuid"])}

  def account_of(_tokens), do: %{email: nil, uuid: nil}

  defp fill_from_profile(id, access_token) do
    profile =
      case OAuth.profile(access_token) do
        {:ok, %{"account" => %{} = a}} -> %{email: string_or_nil(a["email_address"]), uuid: string_or_nil(a["uuid"])}
        {:ok, %{"email_address" => e}} -> %{email: string_or_nil(e), uuid: nil}
        # Keys only, never values: this is how the shape is learned next time.
        {:ok, %{} = other} -> Logger.info("[anthropic_auths] the profile named no account; its keys: #{inspect(Map.keys(other))}") && %{email: nil, uuid: nil}
        _ -> %{email: nil, uuid: nil}
      end

    filled = %{email: id.email || profile.email, uuid: id.uuid || profile.uuid}

    if filled.email == nil and filled.uuid == nil,
      do: Logger.warning("[anthropic_auths] the login named no account (token response or profile): a re-authorization cannot check it is the same account")

    filled
  end

  defp string_or_nil(v) when is_binary(v) and v != "", do: v
  defp string_or_nil(_), do: nil

  # Read usage BEFORE storing, so an account enrolled at its limit is stored
  # cooling_down and is never leasable, not even until the next poll (MEASURED
  # 2026-10-10: an account enrolled at weekly 100% read available for its first
  # minute). A failed read stores no snapshot and changes nothing: unknown is
  # not exhausted.
  defp enrolment_usage(tokens) do
    case OAuth.usage(tokens["access_token"]) do
      {:ok, u} -> u
      _ -> nil
    end
  end

  @doc """
  Store an enrolled account (`tokens` from the code exchange) in ONE write,
  with its status from both an existing cooldown and the `usage` read at
  enrolment: whichever cooldown lasts longer wins.

  Under a label that exists this is a re-enrolment: the same row gets the new
  credentials, keeps its priority unless `attrs` names one (a new account
  defaults to 100), and leaves needs_reauth. Then the proxy drops its cached
  lease, the poller re-picks the best account (seats move back to it), and a
  `reauthorized` pool event is broadcast and pinged to `@pool` watchers.
  """
  def store_enrolment(label, tokens, email, usage, attrs \\ %{}) do
    # 🔴 DO NOT CLEAR AN ACTIVE COOLDOWN ON RE-ENROLMENT.
    # Re-authenticating replaces CREDENTIALS; it does not replace USAGE. An
    # account rate-limited until tomorrow is still rate-limited with a shiny
    # new token. The first version reset status/cooldown unconditionally, and
    # MEASURED consequence: an account sitting at weekly_all=100% flipped to
    # `available` the moment it was re-enrolled, and stayed leasable until the
    # next poll re-derived the truth — up to five minutes of handing out an
    # account that cannot serve a request.
    # Self-correcting is not the same as correct: the window is small, silent,
    # and lands exactly when someone is fiddling with accounts.
    existing = get_auth_by_label(label)

    kept =
      case existing do
        %AnthropicAuth{cooldown_until: until} = e when not is_nil(until) ->
          # Still cooling: keep it, and keep why. A row that needed re-auth
          # holds that reason instead (mark_needs_reauth/2 writes it there).
          if DateTime.compare(until, DateTime.utc_now()) == :gt,
            do: %{status: "cooling_down", cooldown_until: until,
                  cooldown_reason: if(e.status == "needs_reauth", do: "cooldown kept through re-authorization", else: e.cooldown_reason)}

        _ ->
          nil
      end

    measured = ClaudiverseServer.AnthropicAuths.UsagePoller.cooldown_for(usage)

    cooldown_attrs =
      case Enum.reject([kept, measured], &is_nil/1) do
        # No cooldown: no reason either (a needs_reauth row's would linger).
        [] -> %{status: "available", cooldown_until: nil, cooldown_reason: nil}
        list -> Enum.max_by(list, &DateTime.to_unix(&1.cooldown_until))
      end

    usage_attrs =
      if usage, do: %{usage_snapshot: usage, usage_checked_at: DateTime.truncate(DateTime.utc_now(), :second)}, else: %{}

    # MEASURED 2026-10-12: the panel re-enrolled Personal with no priority and
    # it dropped from 10 to 100, behind every other account.
    priority = Map.get(attrs, :priority) || (existing && existing.priority) || 100

    stored =
      attrs
      |> Map.put(:priority, priority)
      |> Map.merge(%{
        label: label,
        account_email: email,
        scopes: tokens["scope"]
      })
      |> Map.merge(token_attrs(tokens, nil))
      |> Map.merge(usage_attrs)
      # Last, so nothing can overwrite it: this is the guard above.
      |> Map.merge(cooldown_attrs)
      |> upsert_by_label(label)

    with {:ok, auth} <- stored, %AnthropicAuth{} <- existing, do: reauthorized(existing, auth)
    stored
  end

  # New credentials in an existing row: leases pick them up at once, and when
  # the account came back (from needs_reauth, or out of a cooldown) or is now
  # another account, the best account is chosen again: it may be the preferred
  # one, and seats move back to it.
  defp reauthorized(%AnthropicAuth{} = before, %AnthropicAuth{} = auth) do
    swapped =
      case same_account(%{email: before.account_email, uuid: before.account_uuid}, %{email: auth.account_email, uuid: auth.account_uuid}, false) do
        {:error, {:account_mismatch, _, _}} -> true
        _ -> false
      end

    ClaudiverseServer.Proxy.Credentials.reset()

    if AnthropicAuth.leasable?(before) != AnthropicAuth.leasable?(auth) or swapped,
      do: ClaudiverseServer.AnthropicAuths.UsagePoller.reconsider()

    state =
      if auth.status == "cooling_down" and auth.cooldown_until,
        do: "cooling until #{Calendar.strftime(auth.cooldown_until, "%a %H:%M")} UTC",
        else: auth.status

    event = %{
      "change" => "reauthorized",
      "auth_id" => auth.id,
      "label" => auth.label,
      "was" => before.status,
      "status" => auth.status,
      "account_changed" => swapped == true,
      "text" => "POOL re-authorized: #{auth.label} (#{state}#{if swapped, do: "; now a different account", else: ""})"
    }

    Logger.info("[anthropic_auths] #{event["text"]}")
    Phoenix.PubSub.broadcast(ClaudiverseServer.PubSub, pool_topic(), {"pool", Map.put(event, "at", now_iso())})
  end

  # --- internals ------------------------------------------------------------

  defp upsert_by_label(attrs, label) do
    case get_auth_by_label(label) do
      nil -> create_auth(attrs)
      existing -> update_auth(existing, attrs)
    end
  end

  # Reads the TIMESTAMP, never the cached `status` string — the string is a
  # render cache and the timestamp is the truth.
  # Is a 429 report contradicted by our own recent measurement?
  # Only a FRESH snapshot counts — a stale one cannot contradict anything.
  defp suspect_report?(%AnthropicAuth{usage_snapshot: nil}), do: {false, nil}
  defp suspect_report?(%AnthropicAuth{usage_checked_at: nil}), do: {false, nil}

  defp suspect_report?(%AnthropicAuth{usage_snapshot: usage, usage_checked_at: checked}) do
    age = DateTime.diff(DateTime.utc_now(), checked, :second)

    worst =
      (usage["limits"] || [])
      |> Enum.filter(&is_map/1)
      |> Enum.map(& &1["percent"])
      |> Enum.filter(&is_number/1)
      |> Enum.max(fn -> nil end)

    cond do
      age > @snapshot_fresh_seconds -> {false, nil}
      is_nil(worst) -> {false, nil}
      # Well clear of the limit: a real 429 here is possible but unlikely.
      worst < 80 -> {true, worst}
      true -> {false, worst}
    end
  end

  @doc false
  # Which account a lease would get, before any token handling: public so the
  # choice can be tested without a vault-encrypted token.
  #
  # Order: a subscription account outside its cooldown, then one cooled only by
  # the usage poll's margin (last_resort/2), and only then a pay-per-token API
  # key. A key costs money per token and a subscription's last 5% does not, so
  # the key never jumps the margin whatever its priority says.
  #
  # The exception is a FREE key (billing "free": a monthly allowance that
  # resets on the account's billing day, so unspent allowance is lost), or any key with
  # `ahead_until` in the future: it competes with the subscriptions by
  # priority. A CREDIT key (a prepaid balance, real money) never does.
  # Operator 2026-11-27: "temporary before keys, but keys above work".
  def pick(exclude \\ []) do
    now = DateTime.utc_now()

    leasable(exclude, now)
    |> where([a], a.kind != "api_key" or a.billing == "free" or a.ahead_until > ^now)
    |> Repo.one()
    |> case do
      nil -> last_resort(exclude, now) || paid(exclude, now)
      auth -> auth
    end
  end

  defp leasable(exclude, now) do
    from(a in AnthropicAuth,
      where: a.status != "needs_reauth",
      where: is_nil(a.cooldown_until) or a.cooldown_until < ^now,
      where: a.id not in ^exclude,
      # AnthropicAuth.rank/1: an account Pacing promoted goes first.
      order_by: [asc: fragment("CASE WHEN ? IS NULL THEN 1 ELSE 0 END", a.pace_promoted_at), asc: a.priority, asc: a.id],
      limit: 1
    )
  end

  defp paid(exclude, now) do
    leasable(exclude, now)
    |> where([a], a.kind == "api_key")
    |> Repo.one()
    |> tap(fn
      nil -> :ok
      a -> Logger.info("[anthropic_auths] every subscription account is out: leasing the API key #{a.label} (billed per token)")
    end)
  end

  # 🔑 THE POLL'S MARGIN IS A PREFERENCE, NOT A LIMIT. The usage poll cools an
  # account at 95% so seats move off it BEFORE it runs dry — which only helps
  # while there is somewhere to move. With every account cooling, an account
  # cooled ONLY by that margin (reason exactly the poll's own, every limit it
  # reports still under 100%) is still leased, best priority first.
  # Operator 2026-10-03: Work sat at weekly 96% unused while Personal was out
  # of its 5-hour session, and the fleet had nothing.
  # Never a 429-derived cooldown (its reason is not the poll's — a 429 can come
  # from limits the poll cannot see) and never a limit at 100%: those are real.
  defp last_resort(exclude, now) do
    from(a in AnthropicAuth,
      where: a.status != "needs_reauth",
      where: a.kind != "api_key",
      where: a.cooldown_until >= ^now,
      where: a.id not in ^exclude,
      order_by: [asc: fragment("CASE WHEN ? IS NULL THEN 1 ELSE 0 END", a.pace_promoted_at), asc: a.priority, asc: a.id]
    )
    |> Repo.all()
    |> Enum.find(&margin_only?/1)
    |> tap(fn
      nil -> :ok
      a -> Logger.info("[anthropic_auths] last resort: leasing #{a.label} inside its usage margin (#{a.cooldown_reason})")
    end)
  end

  defp margin_only?(%AnthropicAuth{cooldown_reason: reason, usage_snapshot: usage}) do
    readable = for l <- (usage || %{})["limits"] || [], is_map(l), is_number(l["percent"]), do: l["percent"]

    is_binary(reason) and String.ends_with?(reason, "(usage poll)") and
      readable != [] and Enum.all?(readable, &(&1 < 100))
  end

  # The auth with a currently valid access token, refreshing it under lock if
  # needed. It does NOT count as a lease: a usage read goes through here too,
  # and stamping last_leased_at for it showed an account the pool had never
  # handed out as leased (MEASURED 2026-10-10, at enrolment). lease/1 stamps.
  # `margin_s`: refresh unless the token lives at least this long (60 s for a
  # lease; more for host_pool/1, whose copies are used away from the server).
  @doc false
  def valid_token(%AnthropicAuth{} = auth, margin_s \\ 60) do
    if AnthropicAuth.token_valid?(auth, margin_s) do
      {:ok, auth}
    else
      # Serialise: concurrent leases at expiry collapse into one refresh.
      RefreshLock.with_lock(auth.id, fn ->
        # Re-read INSIDE the lock. Another caller may have refreshed while we
        # waited, in which case there is nothing to do — re-checking here is
        # what makes the lock useful rather than merely sequential.
        fresh = Repo.get(AnthropicAuth, auth.id)

        if AnthropicAuth.token_valid?(fresh, margin_s) do
          {:ok, fresh}
        else
          do_refresh(fresh)
        end
      end)
    end
  end

  # The token endpoint's client: OAuth, or a stub a test puts in
  # `:anthropic_oauth` (the refresh's success path has no other seam).
  defp oauth, do: Application.get_env(:claudiverse_server, :anthropic_oauth, OAuth)

  defp do_refresh(%AnthropicAuth{} = auth) do
    case AnthropicAuth.decrypt_refresh_token(auth) do
      nil ->
        mark_needs_reauth(auth, "no refresh token stored")

      refresh_token ->
        case oauth().refresh(refresh_token) do
          {:ok, tokens} ->
            apply_refresh(auth, tokens)

          {:error, {:http, status, _}} when status in [400, 401, 403] ->
            # The refresh token itself is rejected. No amount of retrying fixes
            # this — it needs a human to re-enrol, so say so in the panel rather
            # than failing a lease every few seconds forever.
            mark_needs_reauth(auth, "refresh rejected with HTTP #{status}")

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @doc false
  def apply_refresh(%AnthropicAuth{} = auth, tokens) do
    prior = AnthropicAuth.decrypt_refresh_token(auth)

    update_auth(auth, token_attrs(tokens, prior) |> Map.merge(refreshed_status(auth)) |> Map.merge(identity_attrs(tokens)))
  end

  # 🔑 KEEP THE OLD REFRESH TOKEN WHEN THE RESPONSE OMITS ONE.
  # Anthropic does not always return a replacement. Writing nil would destroy
  # the only way back into the account and force a manual re-enrol — a
  # self-inflicted needs_reauth. The reference implementation
  # (trickv/hass-claude-usage) does exactly this fallback.
  # 🔴 CREDENTIALS ONLY. A refresh replaces the TOKEN; it says nothing about
  # USAGE, so it must not touch cooldown_until.
  # The first version wrote `status: "available", cooldown_until: nil` here, and
  # every hourly refresh of a weekly-exhausted account erased its cooldown.
  # MEASURED 2026-09-20 ~20:45: Personal at weekly_all 100% had its token
  # refreshed, became leasable for the instant before the poll re-cooled it, the
  # poller announced it as the preferred account, and every seat moved INTO the
  # exhausted account — 429, failover, retries, weekly-limit dialog, on a fleet
  # whose fallback sat at weekly 10%. The re-enrolment guard in
  # complete_authorization had already been written for this exact hazard and
  # was being overwritten by this map, merged after it.
  # Status is derived from the timestamp by the caller — see refreshed_status/1.
  defp token_attrs(tokens, prior_refresh) do
    expires_in = tokens["expires_in"] || 3600

    %{
      access_token: tokens["access_token"],
      refresh_token: tokens["refresh_token"] || prior_refresh,
      expires_at:
        DateTime.utc_now() |> DateTime.add(expires_in, :second) |> DateTime.truncate(:second),
      last_refreshed_at: DateTime.truncate(DateTime.utc_now(), :second)
    }
  end

  # A refresh response names the account as an exchange does: rows enrolled
  # before the identity was read from it get theirs on their next refresh. The
  # same refresh token is the same account, so it is written as given; what
  # the response leaves out is left as it was.
  defp identity_attrs(tokens) do
    case account_of(tokens) do
      %{email: nil, uuid: nil} -> %{}
      id -> for {k, v} <- [account_email: id.email, account_uuid: id.uuid], v != nil, into: %{}, do: {k, v}
    end
  end

  # The status string is a render cache of the timestamp. A successful refresh
  # is the one event that legitimately clears needs_reauth — and only that; an
  # account still inside its cooldown stays cooling_down.
  defp refreshed_status(%AnthropicAuth{cooldown_until: %DateTime{} = until}) do
    if DateTime.compare(until, DateTime.utc_now()) == :gt,
      do: %{status: "cooling_down"},
      else: %{status: "available"}
  end

  defp refreshed_status(_), do: %{status: "available"}

  # The status is the only state: an account that already needs re-auth (a
  # Check usage, a 401 report on it) changes nothing and announces nothing, and
  # after a restart the stored status is already needs_reauth. So the
  # `needs_reauth` pool event, and its ping to `@pool` watchers, fires once per
  # transition.
  defp mark_needs_reauth(auth, reason) do
    {n, _} =
      from(a in AnthropicAuth, where: a.id == ^auth.id and a.status != "needs_reauth")
      |> Repo.update_all(set: [status: "needs_reauth", cooldown_reason: reason, updated_at: DateTime.truncate(DateTime.utc_now(), :second)])

    if n == 1 do
      Logger.error("[anthropic_auths] #{auth.label} needs re-auth: #{reason}")

      event = %{
        "change" => "needs_reauth",
        "auth_id" => auth.id,
        "label" => auth.label,
        "reason" => reason,
        "text" => "POOL needs re-auth: #{auth.label} (#{reason}) — re-authorize in the app"
      }

      Phoenix.PubSub.broadcast(ClaudiverseServer.PubSub, pool_topic(), {"pool", Map.put(event, "at", now_iso())})
    end

    {:error, :needs_reauth}
  end

  defp lease_result(auth) do
    Repo.update_all(
      from(a in AnthropicAuth, where: a.id == ^auth.id),
      set: [last_leased_at: DateTime.truncate(DateTime.utc_now(), :second)]
    )

    %{
      auth: auth,
      auth_id: auth.id,
      label: auth.label,
      kind: auth.kind,
      access_token: AnthropicAuth.decrypt_access_token(auth),
      expires_at: auth.expires_at,
      scopes: auth.scopes
    }
  end

  # --- host agents' copies ------------------------------------------------------

  # A host's copy must outlive its sync interval (the agent's default 5 min).
  @host_pool_margin_s 600

  @doc """
  The subscription accounts' CURRENT access tokens, for a host agent's local
  relay (HostChannel "pool_tokens"), which sends a pooled seat's requests
  straight to Anthropic with them only while this server cannot serve it.
  2026-12-08: the server hung ~40 min and no pooled seat, the ops seat meant
  to fix it included, could make a model call.

  `%{accounts: [%{id, label, access_token, expires_at, status,
  cooldown_until}], order: [label], at: iso8601}`. `order` is pick/1's order
  now: leasable accounts by rank, then those cooled only by the usage margin
  (last_resort/2). An account outside it is cooling; it is listed so the
  relay can take it once its cooldown has passed.

  🔴 Never a refresh token: refresh tokens rotate, so only this server may
  refresh (see the moduledoc). A token living less than `margin_s` is
  refreshed HERE first (valid_token/2), so the host pulls a fresh one and
  never needs to refresh. Never an API key either (x-api-key, not Bearer).
  """
  def host_pool(margin_s \\ @host_pool_margin_s) do
    accounts =
      list_auths()
      |> Enum.filter(&(&1.kind == "oauth" and &1.status != "needs_reauth" and &1.access_token != nil))
      |> Enum.flat_map(fn auth ->
        case valid_token(auth, margin_s) do
          {:ok, valid} ->
            [valid]

          {:error, reason} ->
            Logger.warning("[anthropic_auths] host pull: #{auth.label} left out (#{inspect(reason)})")
            []
        end
      end)
      # A failed or short refresh: what is left must still be usable at all.
      |> Enum.filter(&AnthropicAuth.token_valid?/1)
      |> Enum.sort_by(&AnthropicAuth.rank/1)

    {leasable, cooling} = Enum.split_with(accounts, &AnthropicAuth.leasable?/1)

    %{
      accounts:
        Enum.map(accounts, fn a ->
          %{id: a.id, label: a.label, access_token: AnthropicAuth.decrypt_access_token(a), expires_at: a.expires_at,
            status: a.status, cooldown_until: a.cooldown_until}
        end),
      order: Enum.map(leasable ++ Enum.filter(cooling, &margin_only?/1), & &1.label),
      at: now_iso()
    }
  end

  # --- who is on what ---------------------------------------------------------

  @doc """
  Record that `identity` is now using `auth_id`.

  ⭐ CALLED AT THE DECISION POINT. Every account change goes through a server
  call — the startup lease, the 429 failover, the upgrade push and the 401
  renewal — so recording here means the mapping is written by the party that
  chose it, at the moment it chose. Nothing depends on a client reporting its own
  state later, which is the design that made "which seat is on Work?"
  unanswerable in the first place.

  🔴 NEVER FAILS THE CALLER. This is bookkeeping hanging off the lease path, and
  the lease path is how the entire fleet obtains credentials. A bad title, a
  constraint race, a closed connection — none of that may turn "here is your
  account" into an error. It returns :ok regardless and logs the reason, because
  a missing diagnostic row costs one unanswered question while a failed lease
  costs a stalled seat.
  """
  def record_assignment(identity, auth_id, via)

  def record_assignment(%{title: title} = identity, auth_id, via)
      when is_binary(title) and title != "" and is_integer(auth_id) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    attrs = %{
      title: title,
      claude_session_id: nil,
      instance_id: identity_instance(identity),
      anthropic_auth_id: auth_id,
      assigned_at: now,
      via: via
    }

    attrs =
      case identity_session_id(identity) do
        nil -> Map.delete(attrs, :claude_session_id)
        sid -> %{attrs | claude_session_id: sid}
      end

    # ⛔ try/rescue, NOT just the changeset's foreign_key_constraint. MEASURED on
    # SQLite: a bad anthropic_auth_id surfaces with the constraint name reported
    # as nil, so Ecto cannot match it to the declared constraint and RAISES
    # instead of returning {:error, changeset}. That would turn a bookkeeping
    # miss into a 500 on the lease endpoint — a stalled seat caused by the
    # diagnostic meant to explain stalled seats. Caught by a test that asserted
    # the documented promise rather than the happy path.
    try do
      write_assignment(attrs)
    rescue
      e ->
        Logger.warning("[anthropic_auths] could not record assignment for #{title}: #{Exception.message(e)}")
        :ok
    end
  end


  # No title means an unidentified seat — an old binary that does not send the
  # header, or a direct curl. Silently skipped: this is the normal state for
  # every pre-AnthropicAuths client, and logging it would be pure noise.
  def record_assignment(_identity, _auth_id, _via), do: :ok

  defp write_assignment(attrs) do
    # ⭐ UPSERT ON instance_id WHEN THE CLIENT SENDS ONE. That is the key that
    # survives every rename; title is only the fallback for a client predating
    # it, and the migration's partial indexes mirror exactly this split.
    # ⛔ THE PREDICATE IS PART OF THE TARGET. Both unique indexes are PARTIAL, and
    # SQLite rejects an ON CONFLICT whose target does not restate the index's
    # WHERE clause: "ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE
    # constraint". A bare `conflict_target: :title` compiles and then fails at
    # runtime — where write_assignment swallows it and returns :ok, so the row
    # simply never appears. Caught by a test asserting the row exists.
    {target, replace} =
      if attrs[:instance_id] do
        {{:unsafe_fragment, "(instance_id) WHERE instance_id IS NOT NULL"},
         [:title, :claude_session_id, :anthropic_auth_id, :assigned_at, :via, :updated_at]}
      else
        {{:unsafe_fragment, "(title) WHERE instance_id IS NULL"},
         [:claude_session_id, :anthropic_auth_id, :assigned_at, :via, :updated_at]}
      end

    # ⛔ A TITLE BELONGS TO ONE LIVE INSTANCE. Keying on instance_id fixed renames
    # but replaced a UNIQUE title index with a PARTIAL one, so two rows may now
    # share a title whenever their instances differ — and every restart mints a
    # fresh instance. MEASURED four hours later: 19 rows for ~10 seats, with
    # 'claudiverse-account-failover' and 'ipsum-w5-t24955' at three apiece, because
    # nothing ever reaped the row the previous incarnation left behind.
    # The seat answering to a name NOW is the one that owns it; older rows under
    # that name describe processes that are gone.
    if attrs[:instance_id] do
      # ⛔ is_nil OR mismatch — NOT a bare `!=`. In SQL, NULL != 'abc' evaluates
      #    to NULL, not TRUE, so a bare inequality silently SKIPS every row whose
      #    instance_id is null — which is exactly the legacy rows this is meant
      #    to clear. MEASURED: a seat restarted and its pre-instance_id row
      #    survived alongside the new one, because the delete never matched it.
      #    The unit tests all used rows that HAD an instance_id, so they passed.
      Repo.delete_all(
        from a in Assignment,
          where:
            a.title == ^attrs.title and
              (is_nil(a.instance_id) or a.instance_id != ^attrs.instance_id)
      )
    end

    %Assignment{}
    |> Assignment.changeset(attrs)
    |> Repo.insert(on_conflict: {:replace, replace}, conflict_target: target)
    |> case do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("[anthropic_auths] could not record assignment: #{inspect(reason)}")
        :ok
    end
  end

  defp identity_instance(%{instance_id: i}) when is_binary(i) and i != "", do: i
  defp identity_instance(_), do: nil

  defp identity_session_id(%{claude_session_id: sid}) when is_binary(sid) and sid != "", do: sid
  defp identity_session_id(_), do: nil

  @doc """
  Every seat's current account, newest assignment first.

  ⚠️ `assigned_at` is when the account was handed over, NOT when the seat was
  last alive — nothing here observes a seat dying, so an entry for a killed seat
  sits there looking current. Callers that care about liveness must age these out
  themselves; this function will not pretend to know.
  """
  def list_assignments do
    Repo.all(
      from a in Assignment,
        order_by: [desc: a.assigned_at],
        preload: [:anthropic_auth]
    )
  end

  @doc """
  Note the title a seat is currently using.

  ⭐ NO GUESSING. Called from session creation, where the request carries the
  seat's instance_id, so this is a direct update of a known row rather than an
  attempt to infer which assignment belongs to which seat from a title that has
  already changed. The previous version tried to match on the OLD title or the
  session id and could match neither: the assignment was written at the startup
  lease (title = a timestamp, no session id) and the session moments later under
  the session UUID, so the two records had never shared a value.

  ⚠️ Never raises, never fails its caller — same contract as
  record_assignment/3. Session creation must succeed even when bookkeeping
  cannot be updated.
  """
  def note_seat_title(identity, title)

  def note_seat_title(%{instance_id: inst} = identity, title)
      when is_binary(inst) and inst != "" and is_binary(title) and title != "" do
    try do
      fields =
        [title: title, updated_at: NaiveDateTime.truncate(NaiveDateTime.utc_now(), :second)]

      fields =
        case identity do
          %{claude_session_id: sid} when is_binary(sid) and sid != "" ->
            Keyword.put(fields, :claude_session_id, sid)

          _ ->
            fields
        end

      # Any other row already holding this title must not block the update. It
      # describes a seat that no longer answers to the name.
      # Same NULL-safety as record_assignment/3: a bare `!=` never matches a row
      # whose instance_id is null.
      Repo.delete_all(
        from a in Assignment,
          where: a.title == ^title and (is_nil(a.instance_id) or a.instance_id != ^inst)
      )

      Repo.update_all(from(a in Assignment, where: a.instance_id == ^inst), set: fields)
      :ok
    rescue
      e ->
        Logger.warning("[anthropic_auths] could not note seat title #{inspect(title)}: #{Exception.message(e)}")
        :ok
    end
  end

  def note_seat_title(_identity, _title), do: :ok
end
