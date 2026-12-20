defmodule ClaudiverseServer.UsageStats.Weekly do
  @moduledoc """
  What the Anthropic usage of a week went to, work or not, and who paid for it
  (operator 2026-12-19: "I need statistics for what we spend usage on … to
  know that on average the two work subscriptions cover at least the work
  stuff", and "what seats and fleets used most this week and last week").
  `report/3` answers `GET /api/usage/stats`.

  ## A week

  Monday 00:00 to the next Monday 00:00 in the operator's zone
  (UsageHistory.default_tz/0, Europe/Oslo), read from `usage_records` by its
  `at` range: an indexed SEARCH, never a scan of the table.

  ## Work

  A call is work when its seat's fleet is a work fleet or its seat is a work
  seat (UsageStats.Settings `work_path`):

  - work fleets: the fleets of every session whose working directory contains
    the work path;
  - work seats: the titles of every session in a work fleet or in such a
    directory (so a seat of no fleet counts when it ran there).

  A call recorded without a fleet (its seat's session was not known yet
  when it was written) takes the fleet of the newest session with its
  title and a fleet, before anything is classified or summed.

  ## Seats and slots

  `seats` has one row per seat and fleet. A runner worker's title is its
  slot and task, `<slot>-t<digits>` (norgips-v2-t65416): such a seat carries
  its `slot`, and `slots` sums the workers of each slot and fleet into one
  row (`workers` = how many), so a slot's hundreds of tasks read as one.

  Only Anthropic counts as money: `cost_usd`, the API list-price weight
  UsageStats records on an answered (200) Claude call. It is not what a
  subscription bills; it is how much each part of the work weighs. Other
  providers (GLM, DeepSeek, …) are never work and have no weight: they are
  counted in requests only.

  ## Who pays

  `work_accounts` are the pool accounts work pays for; any other account
  (or none) is the operator's. Work use on the operator's accounts, and
  non-work use on work's, are the two crossings. `net_usd` is what work's
  accounts served minus what work used: positive, work's subscriptions
  covered more than work used.

  ## Capacity

  A subscription (oauth) account's week in dollars, MEASURED: the weight it
  served since its seven-day window began (its reset − 7 days), over the
  window's utilization then, × 100. The current week reads the account's
  usage snapshot; a past week its last usage sample in that week, and an
  account with none there takes its current value, marked
  `current_estimate`. Under 20% utilization a measurement is too noisy: the
  account is sized by its plan (Settings `plans`: pro 1, max 5, ultra 10)
  at the mean dollars per plan unit of the accounts that were measured
  (method "plan"); with no plan, or nothing measured, it is "unknown". Use
  outside the proxy (claude.ai) raises the utilization without a weight, so
  a measurement reads low. API keys have no weekly capacity.

  ## Cache

  A completed week's numbers do not change: kept until restart. The current
  week's, the work fleets and seats, and the current capacity measurement:
  five minutes. Every read runs in this process, one at a time, so a burst of
  page loads is one read of the database.
  """
  use GenServer

  import Ecto.Query
  require Logger

  alias ClaudiverseServer.Repo
  alias ClaudiverseServer.AnthropicAuths.{AnthropicAuth, Pacing, UsageHistory, UsageSample}
  alias ClaudiverseServer.Sessions.Session
  alias ClaudiverseServer.UsageStats.{Record, Settings}

  @table __MODULE__
  @ttl_s 300
  @max_entries 500
  @week_s 7 * 86_400
  # Below this utilization a measurement is too noisy to divide by.
  @min_pct 20.0
  @read_timeout 30_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :protected, :set, read_concurrency: true])
    {:ok, nil}
  end

  # --- the report ---------------------------------------------------------------

  @doc """
  The report for the week holding `date` (nil: today, in the operator's zone)
  and the week before it, for `user_id`, as of `now`.
  """
  def report(user_id, date \\ nil, now \\ DateTime.utc_now()) do
    now = DateTime.truncate(now, :second)
    tz = UsageHistory.default_tz()
    this = bounds(date || UsageHistory.local_date(now, tz), tz, now)
    prev = bounds(Date.add(this.start, -7), tz, now)
    settings = Settings.get(user_id)
    work = cached({:work, user_id, settings.work_path}, {:ttl, now}, fn -> work_set(user_id, settings.work_path) end)
    auths = Repo.all(from a in AnthropicAuth, select: %{label: a.label, kind: a.kind, priority: a.priority})
    work_paid = MapSet.new(settings.work_accounts)

    rows_this = week_rows(user_id, this, now)
    rows_prev = week_rows(user_id, prev, now)
    {anth_this, other_this} = split(rows_this, work)
    {anth_prev, other_prev} = split(rows_prev, work)

    cap_this = capacity(this, now, auths, settings)
    cap_prev = capacity(prev, now, auths, settings)
    api_keys = auths |> Enum.filter(&(&1.kind != "oauth")) |> MapSet.new(& &1.label)

    %{
      week: week_json(this),
      previous_week: week_json(prev),
      settings: settings,
      work_fleets: work.fleets |> MapSet.to_list() |> Enum.sort(),
      capacity_usd: cap_this.work_usd,
      capacity: %{this: cap_this, previous: cap_prev},
      summary: %{
        this: summary(anth_this, this, cap_this, api_keys),
        previous: summary(anth_prev, prev, cap_prev, api_keys)
      },
      who_pays: %{this: who_pays(anth_this, work_paid), previous: who_pays(anth_prev, work_paid)},
      fleets: fleets(anth_this, anth_prev, work),
      seats: seats(anth_this, anth_prev),
      slots: slots(anth_this, anth_prev),
      accounts: accounts(anth_this, anth_prev, work_paid),
      other_providers: providers(other_this, other_prev)
    }
  end

  @doc """
  The week holding `date` in `tz`: its Monday (`start`), the next Monday
  (`end`), their local midnights in UTC (`since`, `until`), and how much of
  it has passed at `now`.
  """
  def bounds(%Date{} = date, tz, now) do
    start = Date.beginning_of_week(date, :monday)
    stop = Date.add(start, 7)
    since = UsageHistory.midnight(start, tz) |> DateTime.truncate(:second)
    until = UsageHistory.midnight(stop, tz) |> DateTime.truncate(:second)
    length = DateTime.diff(until, since)
    elapsed = DateTime.diff(now, since) |> max(0) |> min(length)

    %{
      start: start,
      end: stop,
      since: since,
      until: until,
      partial: DateTime.compare(now, until) == :lt,
      elapsed_fraction: Float.round(elapsed / length, 4)
    }
  end

  defp week_json(w), do: Map.take(w, [:start, :end, :since, :until, :partial, :elapsed_fraction])

  # --- reads (each in this process, cached) ------------------------------------------

  @doc false
  # The week's calls, summed per provider, fleet, seat and account: answered
  # (200) calls only.
  def week_rows(user_id, week, now) do
    cached({:week, user_id, week.start}, expiry(week, now), fn ->
      base = from(r in Record, where: r.at >= ^week.since and r.at < ^week.until and r.status == 200)

      base =
        if is_nil(user_id),
          do: base,
          else: where(base, [r], r.user_id == ^user_id or is_nil(r.user_id))

      base
      |> group_by([r], [r.provider, r.fleet, r.seat, r.account])
      |> select([r], %{
        provider: r.provider,
        fleet: r.fleet,
        seat: r.seat,
        account: r.account,
        requests: count(r.id),
        cost: sum(r.cost_usd)
      })
      |> Repo.all(timeout: @read_timeout)
      |> Enum.map(&%{&1 | cost: (&1.cost || 0.0) / 1})
    end)
  end

  @doc false
  # Work fleets and work seats for the work path (see the moduledoc).
  def work_set(user_id, path) do
    pattern = "%" <> escape_like(path) <> "%"

    fleets =
      from(s in Session,
        where: s.user_id == ^user_id and not is_nil(s.fleet),
        where: fragment("? LIKE ? ESCAPE '\\'", s.working_directory, ^pattern),
        distinct: true,
        select: s.fleet
      )
      |> Repo.all(timeout: @read_timeout)

    titles =
      from(s in Session,
        where: s.user_id == ^user_id and not is_nil(s.title),
        where: s.fleet in ^fleets or fragment("? LIKE ? ESCAPE '\\'", s.working_directory, ^pattern),
        distinct: true,
        select: s.title
      )
      |> Repo.all(timeout: @read_timeout)

    # The newest session's fleet per title, for calls recorded without one.
    newest = from(s in Session, where: s.user_id == ^user_id and not is_nil(s.fleet) and not is_nil(s.title),
                    group_by: s.title, select: max(s.id))

    seat_fleets =
      from(s in Session, where: s.id in subquery(newest), select: {s.title, s.fleet})
      |> Repo.all(timeout: @read_timeout)
      |> Map.new()

    %{fleets: MapSet.new(fleets), titles: MapSet.new(titles), seat_fleets: seat_fleets}
  end

  defp escape_like(s), do: String.replace(s, ["\\", "%", "_"], &("\\" <> &1))

  # A completed week never changes; anything else holds for five minutes.
  defp expiry(week, now), do: if(week.partial, do: {:ttl, now}, else: :never)

  defp cached(key, policy, fun) do
    case lookup(key, now_of(policy)) do
      {:ok, value} -> value
      :miss -> call({:fill, key, policy, fun})
    end
  end

  defp now_of({:ttl, now}), do: now
  defp now_of(:never), do: nil

  defp lookup(key, now) do
    case :ets.lookup(@table, key) do
      [{^key, value, :never}] -> {:ok, value}
      [{^key, value, exp}] when not is_nil(now) -> if DateTime.compare(now, exp) == :lt, do: {:ok, value}, else: :miss
      _ -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  defp call(msg) do
    case GenServer.call(__MODULE__, msg, @read_timeout * 2) do
      {:ok, value} -> value
      {:raise, e, stack} -> reraise e, stack
    end
  end

  @impl true
  def handle_call({:fill, key, policy, fun}, _from, state) do
    # A caller queued behind the one that filled it finds it here.
    case lookup(key, now_of(policy)) do
      {:ok, value} ->
        {:reply, {:ok, value}, state}

      :miss ->
        try do
          value = fun.()
          if :ets.info(@table, :size) >= @max_entries, do: :ets.delete_all_objects(@table)

          exp =
            case policy do
              :never -> :never
              {:ttl, now} -> DateTime.add(now, @ttl_s)
            end

          :ets.insert(@table, {key, value, exp})
          {:reply, {:ok, value}, state}
        rescue
          e ->
            Logger.warning("[usage-weekly] #{inspect(key)} failed: #{Exception.message(e)}")
            {:reply, {:raise, e, __STACKTRACE__}, state}
        end
    end
  end

  # --- capacity -------------------------------------------------------------------

  # The subscription accounts as the bar lays them out: work's in the order
  # of work_accounts, then the operator's by pool priority, highest first.
  defp capacity(week, now, auths, settings) do
    subs = Enum.filter(auths, &(&1.kind == "oauth"))
    current = resolve(cached({:measure, :current}, {:ttl, now}, fn -> measure_current(now) end), subs, settings.plans)

    resolved =
      if week.partial do
        current
      else
        in_week = resolve(cached({:measure, week.start}, :never, fn -> measure_week(week) end), subs, settings.plans)

        Map.new(subs, fn a ->
          case in_week[a.label] do
            %{method: "measured"} = m -> {a.label, m}
            _ -> {a.label, %{current[a.label] | current_estimate: true}}
          end
        end)
      end

    order = settings.work_accounts |> Enum.with_index() |> Map.new()

    accounts =
      subs
      |> Enum.map(fn a ->
        paid_by = if Map.has_key?(order, a.label), do: "work", else: "operator"
        Map.merge(resolved[a.label], %{label: a.label, paid_by: paid_by, priority: a.priority})
      end)
      |> Enum.sort_by(fn a ->
        if a.paid_by == "work", do: {0, order[a.label], 0, a.label}, else: {1, 0, -(a.priority || 0), a.label}
      end)
      |> Enum.map(&Map.delete(&1, :priority))

    %{
      accounts: accounts,
      work_usd: sum_capacity(accounts, "work"),
      operator_usd: sum_capacity(accounts, "operator"),
      total_usd: sum_capacity(accounts, nil)
    }
  end

  defp sum_capacity(accounts, paid_by) do
    caps = for a <- accounts, paid_by in [nil, a.paid_by], a.capacity_usd, do: a.capacity_usd
    if caps == [], do: nil, else: Float.round(Enum.sum(caps), 2)
  end

  @doc false
  # Each account's capacity from its measurement, else from its plan at the
  # dollars per plan unit the measured accounts show (their mean), else
  # unknown. `measures`: %{label => %{usd_per_pct, utilization}}.
  def resolve(measures, subs, plans) do
    units = fn label -> Settings.plan_units(plans[label]) end

    per_unit =
      for a <- subs,
          m = measures[a.label],
          m && m.usd_per_pct,
          u = units.(a.label),
          u,
          do: m.usd_per_pct * 100 / u

    per_unit = if per_unit == [], do: nil, else: Enum.sum(per_unit) / length(per_unit)

    Map.new(subs, fn a ->
      m = measures[a.label] || %{usd_per_pct: nil, utilization: nil}
      u = units.(a.label)

      base = %{
        plan: plans[a.label],
        plan_units: u,
        utilization: m.utilization,
        current_estimate: false
      }

      cond do
        m.usd_per_pct ->
          {a.label, Map.merge(base, %{method: "measured", capacity_usd: Float.round(m.usd_per_pct * 100, 2)})}

        u && per_unit ->
          {a.label, Map.merge(base, %{method: "plan", capacity_usd: Float.round(per_unit * u, 2)})}

        true ->
          {a.label, Map.merge(base, %{method: "unknown", capacity_usd: nil})}
      end
    end)
  end

  @doc false
  # The current measurement of every subscription account: its usage snapshot.
  def measure_current(now) do
    first = first_record()

    from(a in AnthropicAuth, where: a.kind == "oauth")
    |> Repo.all()
    |> Map.new(fn a ->
      {pct, resets_at} = Pacing.weekly(a.usage_snapshot)
      {a.label, measure(a.label, %{pct: pct, resets_at: resets_at, at: a.usage_checked_at || now}, first)}
    end)
  end

  @doc false
  # A past week's: the account's last usage sample in that week that is high
  # enough to measure; none, nil.
  def measure_week(week) do
    first = first_record()

    from(a in AnthropicAuth, where: a.kind == "oauth")
    |> Repo.all()
    |> Map.new(fn a ->
      reading =
        from(s in UsageSample,
          where: s.anthropic_auth_id == ^a.id and s.at >= ^week.since and s.at < ^week.until,
          where: s.weekly_pct >= ^@min_pct and not is_nil(s.weekly_resets_at),
          order_by: [desc: s.at],
          limit: 1,
          select: %{pct: s.weekly_pct, resets_at: s.weekly_resets_at, at: s.at}
        )
        |> Repo.one(timeout: @read_timeout)

      {a.label, reading && measure(a.label, reading, first)}
    end)
  end

  defp first_record, do: Repo.one(from(r in Record, select: min(r.at)), timeout: @read_timeout)

  # USD per 1%: the weight the account served from its window's start to the
  # reading, over the reading's utilization. nil below @min_pct, when the
  # records do not reach back to the window's start, or for nothing served.
  defp measure(label, %{pct: pct, resets_at: resets_at, at: at}, first) do
    pct = if is_number(pct), do: pct / 1
    start = resets_at && DateTime.add(resets_at, -@week_s)

    usd_per_pct =
      with true <- is_number(pct) and pct >= @min_pct and not is_nil(start),
           true <- not is_nil(first) and DateTime.compare(first, start) != :gt,
           usd when is_number(usd) and usd > 0 <- served(label, start, at) do
        usd / pct
      else
        _ -> nil
      end

    %{usd_per_pct: usd_per_pct, utilization: pct}
  end

  defp served(label, since, until) do
    from(r in Record,
      where: r.at >= ^since and r.at <= ^until,
      where: r.provider == "anthropic" and r.account == ^label and r.status == 200,
      select: sum(r.cost_usd)
    )
    |> Repo.one(timeout: @read_timeout)
  end

  # --- shaping (pure) ----------------------------------------------------------------

  # Anthropic rows with `work` set, and every other provider's rows; a row
  # without a fleet takes its seat's from the sessions.
  defp split(rows, work) do
    rows = Enum.map(rows, fn r -> %{r | fleet: r.fleet || Map.get(work.seat_fleets, r.seat)} end)
    {anth, other} = Enum.split_with(rows, &(&1.provider == "anthropic"))

    anth =
      Enum.map(anth, fn r ->
        Map.put(r, :work, MapSet.member?(work.fleets, r.fleet) or MapSet.member?(work.titles, r.seat))
      end)

    {anth, other}
  end

  defp usd(rows), do: rows |> Enum.reduce(0.0, &(&1.cost + &2)) |> Float.round(4)

  defp summary(rows, week, capacity, api_keys) do
    {work, other} = Enum.split_with(rows, & &1.work)
    work_usd = usd(work)
    other_usd = usd(other)
    total = work_usd + other_usd
    cap = capacity.work_usd

    %{
      work_usd: work_usd,
      other_usd: other_usd,
      total_usd: Float.round(total, 4),
      work_share: if(total > 0, do: Float.round(work_usd / total, 4)),
      work_of_capacity: if(cap && cap > 0, do: Float.round(work_usd / cap, 4)),
      projected_work_usd:
        if(week.partial and week.elapsed_fraction > 0, do: Float.round(work_usd / week.elapsed_fraction, 4)),
      api_keys_usd: rows |> Enum.filter(&MapSet.member?(api_keys, &1.account)) |> usd(),
      requests: rows |> Enum.map(& &1.requests) |> Enum.sum()
    }
  end

  defp who_pays(rows, work_paid) do
    part = fn work?, paid? ->
      rows |> Enum.filter(&(&1.work == work? and MapSet.member?(work_paid, &1.account) == paid?)) |> usd()
    end

    ww = part.(true, true)
    wo = part.(true, false)
    ow = part.(false, true)
    oo = part.(false, false)

    %{
      work_on_work_paid_usd: ww,
      work_on_operator_paid_usd: wo,
      other_on_work_paid_usd: ow,
      other_on_operator_paid_usd: oo,
      work_paid_usd: Float.round(ww + ow, 4),
      net_usd: Float.round(ww + ow - (ww + wo), 4)
    }
  end

  defp both(this, prev, key_fun) do
    t = Enum.group_by(this, key_fun)
    p = Enum.group_by(prev, key_fun)
    keys = Enum.uniq(Map.keys(t) ++ Map.keys(p))
    Enum.map(keys, &{&1, Map.get(t, &1, []), Map.get(p, &1, [])})
  end

  defp requests(rows), do: rows |> Enum.map(& &1.requests) |> Enum.sum()

  defp by_this(list), do: Enum.sort_by(list, &{-&1.this_usd, -&1.previous_usd})

  defp fleets(this, prev, work) do
    both(this, prev, & &1.fleet)
    |> Enum.map(fn {fleet, t, p} ->
      %{
        fleet: fleet,
        work: MapSet.member?(work.fleets, fleet),
        this_usd: usd(t),
        previous_usd: usd(p),
        this_work_usd: t |> Enum.filter(& &1.work) |> usd(),
        previous_work_usd: p |> Enum.filter(& &1.work) |> usd(),
        this_requests: requests(t),
        previous_requests: requests(p),
        seats: (t ++ p) |> Enum.map(& &1.seat) |> Enum.uniq() |> length()
      }
    end)
    |> by_this()
  end

  defp seats(this, prev) do
    both(this, prev, &{&1.seat, &1.fleet})
    |> Enum.map(fn {{seat, fleet}, t, p} ->
      %{
        seat: seat,
        fleet: fleet,
        slot: slot_of(seat),
        work: Enum.any?(t ++ p, & &1.work),
        this_usd: usd(t),
        previous_usd: usd(p),
        this_requests: requests(t),
        previous_requests: requests(p)
      }
    end)
    |> by_this()
  end

  @doc "A runner worker's slot: `norgips-v2` of `norgips-v2-t65416`; nil for any other seat."
  def slot_of(seat) when is_binary(seat) do
    case Regex.run(~r/\A(.+)-t\d{3,}\z/, seat) do
      [_, slot] -> slot
      nil -> nil
    end
  end

  def slot_of(_), do: nil

  defp slots(this, prev) do
    keyed = fn rows -> Enum.filter(rows, &slot_of(&1.seat)) end

    both(keyed.(this), keyed.(prev), &{slot_of(&1.seat), &1.fleet})
    |> Enum.map(fn {{slot, fleet}, t, p} ->
      %{
        slot: slot,
        fleet: fleet,
        work: Enum.any?(t ++ p, & &1.work),
        workers: (t ++ p) |> Enum.map(& &1.seat) |> Enum.uniq() |> length(),
        this_usd: usd(t),
        previous_usd: usd(p),
        this_requests: requests(t),
        previous_requests: requests(p)
      }
    end)
    |> by_this()
  end

  defp accounts(this, prev, work_paid) do
    both(this, prev, & &1.account)
    |> Enum.map(fn {account, t, p} ->
      %{
        account: account,
        work_paid: MapSet.member?(work_paid, account),
        this_usd: usd(t),
        previous_usd: usd(p),
        this_requests: requests(t),
        previous_requests: requests(p)
      }
    end)
    |> by_this()
  end

  defp providers(this, prev) do
    both(this, prev, & &1.provider)
    |> Enum.map(fn {provider, t, p} ->
      %{provider: provider, this_requests: requests(t), previous_requests: requests(p)}
    end)
    |> Enum.sort_by(&{-&1.this_requests, -&1.previous_requests, &1.provider})
  end
end
