defmodule ClaudiverseServer.AnthropicAuths.Pacing do
  @moduledoc """
  Pacing (operator 2026-12-02): an account with a `pace_target` (work, the
  Ultra account with no 5-hour limit) stays the FAILOVER for most of its week
  and is promoted ahead of the priority order only LATE in the week, just
  early enough to spend its weekly limit down to the target by its reset.

  > "i prefer to spend temporary first, but switch to work later, switching
  > now means we might hit 5hr windows on friday, the point of the failover is
  > that work should last to just about its reset" … "it could also have
  > learned data based on the week so far"

  So it is back-loaded: spending the account early would leave only
  5-hour-limited accounts late in the week; never spending it wastes the week.

  ## What it learns (the week so far, `inputs/2`)

  - **USD per 1%** of this account's week: the list-price weight the proxy
    recorded on it (UsageStats) over its weekly percent's rise in the same
    span (UsageHistory samples), once the rise is at least
    3 points. Kept on the account (`pace_usd_per_pct`), so a new week starts
    from last week's figure. Other use of the account outside the proxy (the
    operator's own claude.ai) makes it read low, which promotes later: the
    caution factor below covers some of that.
  - **Fleet demand**: the Claude list-price weight per hour over the last 24
    hours, across every pool account. While promoted, the account takes all
    of it.

  ## The decision (`decide/3`, pure; every usage poll, ~5 min)

  `need` = target − percent now; `rate` = demand × 0.75 ÷ USD-per-1%
  (%/hour while promoted, discounted because demand varies);
  `hours_needed` = need ÷ rate; `hours_left` to the weekly reset.

  - **Promote** when `hours_needed + margin ≥ hours_left`: from here on it
    must carry the fleet to reach the target. The margin is the larger of 2 h
    and a quarter of `hours_needed`.
  - **Stay promoted** until the target is reached, or until it is more than
    6 h ahead of that line (a load spike did the work), or the week resets.
  - **Warn, never act**, when the account runs more than 12 points ahead of
    an even pace (target × the fraction of the week gone): at that rate it
    would run dry before its reset, and the operator may want more capacity.
    Once per week, as a pool event.
  - Not enough known (no usage reading, no USD-per-1% yet, no demand): hold
    and say so in `pace_note`. A held account keeps its promotion state.

  Promotion only changes the ORDER (`AnthropicAuth.rank/1`): a promoted
  account that is cooling or needs re-auth is skipped like any other.
  """
  import Ecto.Query
  require Logger

  alias ClaudiverseServer.Repo
  alias ClaudiverseServer.AnthropicAuths
  alias ClaudiverseServer.AnthropicAuths.{AnthropicAuth, UsageSample}
  alias ClaudiverseServer.UsageStats.Record

  @week_s 7 * 86_400
  @min_learn_pct 3.0
  @caution 0.75
  @min_margin_h 2.0
  @hysteresis_h 6.0
  @warn_ahead_pts 12.0
  # The same period as a sample's reset: within an hour (UsageHistory's rule).
  @same_period_s 3600

  @doc """
  Decide every paced account and apply the decisions. Returns
  `{:ok, decisions}`; each decision is `%{auth_id, label, action, note}`,
  `action` one of :promote, :demote, :hold.
  """
  def run(now \\ DateTime.utc_now()) do
    decisions =
      from(a in AnthropicAuth, where: not is_nil(a.pace_target) and a.kind == "oauth")
      |> Repo.all()
      |> Enum.map(fn auth ->
        d = decide(auth, inputs(auth, now), now)
        apply_decision(auth, d, now)
        Map.merge(d, %{auth_id: auth.id, label: auth.label})
      end)

    {:ok, decisions}
  end

  # --- learning ----------------------------------------------------------------

  @doc false
  # What decide/3 needs, read from the account, its samples and UsageStats.
  def inputs(%AnthropicAuth{} = auth, now) do
    {pct, resets_at} = weekly(auth.usage_snapshot)

    %{
      pct: pct,
      resets_at: resets_at,
      usd_per_pct: learn_usd_per_pct(auth, pct, resets_at) || auth.pace_usd_per_pct,
      demand_usd_h: demand(now)
    }
  end

  @doc "The weekly percent (precise when given) and its reset time from a usage snapshot."
  def weekly(%{"seven_day" => %{} = sd}) do
    pct = sd["utilization_precise"] || sd["utilization"]
    {if(is_number(pct), do: pct / 1), parse(sd["resets_at"])}
  end

  def weekly(%{"limits" => limits}) when is_list(limits) do
    case Enum.find(limits, &(is_map(&1) and &1["kind"] == "weekly_all")) do
      %{"percent" => p} = l when is_number(p) -> {p / 1, parse(l["resets_at"])}
      _ -> {nil, nil}
    end
  end

  def weekly(_), do: {nil, nil}

  # USD per 1%: the weight on this account since the first sample of this week
  # that UsageStats also covers, over the percent risen since that sample.
  defp learn_usd_per_pct(_auth, pct, resets_at) when is_nil(pct) or is_nil(resets_at), do: nil

  defp learn_usd_per_pct(auth, pct, resets_at) do
    week_start = DateTime.add(resets_at, -@week_s)

    since =
      case Repo.one(from r in Record, select: min(r.at)) do
        nil -> nil
        first -> Enum.max([week_start, first], DateTime)
      end

    first_sample =
      since &&
        from(s in UsageSample,
          where: s.anthropic_auth_id == ^auth.id and s.at >= ^since and not is_nil(s.weekly_pct),
          order_by: [asc: s.at],
          limit: 20
        )
        |> Repo.all()
        |> Enum.find(&same_period?(&1.weekly_resets_at, resets_at))

    with %UsageSample{} = s0 <- first_sample,
         rise when rise >= @min_learn_pct <- pct - s0.weekly_pct,
         usd when is_number(usd) and usd > 0 <- weight(auth.label, s0.at) do
      usd / rise
    else
      _ -> nil
    end
  end

  defp same_period?(nil, _), do: false
  defp same_period?(a, b), do: abs(DateTime.diff(a, b)) <= @same_period_s

  defp weight(label, since) do
    from(r in Record,
      where:
        r.provider == "anthropic" and r.account == ^label and r.at >= ^since and r.status == 200,
      select: sum(r.cost_usd)
    )
    |> Repo.one()
  end

  # The fleet's Claude demand: list-price USD per hour over the last 24 hours.
  defp demand(now) do
    since = DateTime.add(now, -86_400)

    case from(r in Record,
           where: r.provider == "anthropic" and r.at >= ^since and r.status == 200,
           select: sum(r.cost_usd)
         )
         |> Repo.one() do
      usd when is_number(usd) and usd > 0 -> usd / 24
      _ -> nil
    end
  end

  # --- deciding (pure) --------------------------------------------------------------

  @doc """
  The decision for `auth` given `inputs` (pct, resets_at, usd_per_pct,
  demand_usd_h) at `now`: `%{action, note, warn}`, `warn` the run-dry warning
  text or nil.
  """
  def decide(%AnthropicAuth{} = auth, inputs, now) do
    promoted = not is_nil(auth.pace_promoted_at)
    target = auth.pace_target / 1
    %{pct: pct, resets_at: resets_at, usd_per_pct: k, demand_usd_h: demand} = inputs

    cond do
      is_nil(pct) or is_nil(resets_at) ->
        hold("no weekly usage reading yet")

      DateTime.compare(resets_at, now) != :gt ->
        if promoted, do: demote("its week has reset"), else: hold("its week has reset")

      pct >= target ->
        if promoted,
          do: demote("reached its target: #{fmt(pct)}% ≥ #{fmt(target)}%"),
          else: hold("at its target: #{fmt(pct)}% ≥ #{fmt(target)}%")

      is_nil(k) ->
        hold("learning: not enough use on it yet to know its USD per 1%")

      is_nil(demand) ->
        hold("no Claude demand in the last 24 h")

      true ->
        hours_left = DateTime.diff(resets_at, now) / 3600
        rate = demand * @caution / k
        hours_needed = (target - pct) / rate
        margin = max(@min_margin_h, hours_needed / 4)

        why =
          "#{fmt(pct)}% of #{fmt(target)}%, #{fmt(hours_left)} h to its reset; promoted it would take " <>
            "~#{fmt(hours_needed)} h at #{fmt(rate)}%/h (fleet $#{fmt(demand)}/h × #{@caution} ÷ $#{fmt(k)} per 1%)"

        warn = warning(auth, pct, target, hours_left, resets_at)

        cond do
          not promoted and hours_needed + margin >= hours_left ->
            %{action: :promote, note: "promoted: " <> why, warn: warn}

          promoted and hours_needed + margin + @hysteresis_h < hours_left ->
            %{action: :demote, note: "demoted (well ahead): " <> why, warn: warn}

          promoted ->
            %{action: :hold, note: "promoted: " <> why, warn: warn}

          true ->
            %{action: :hold, note: "failover: " <> why, warn: warn}
        end
    end
  end

  # Ahead of an even pace by more than @warn_ahead_pts: it would run dry before
  # its reset. Once per week (pace_warned_for).
  defp warning(auth, pct, target, hours_left, resets_at) do
    even = target * (1 - hours_left / (@week_s / 3600))

    if pct - even > @warn_ahead_pts and
         auth.pace_warned_for != DateTime.truncate(resets_at, :second) do
      "#{auth.label} is #{fmt(pct - even)} points ahead of an even pace (#{fmt(pct)}% used, #{fmt(even)}% expected " <>
        "with #{fmt(hours_left)} h to its reset): at this rate it runs dry before the reset. " <>
        "More capacity (extra usage) or less load would keep it as the failover to the end."
    end
  end

  defp hold(why), do: %{action: :hold, note: "held: " <> why, warn: nil}
  defp demote(why), do: %{action: :demote, note: "demoted: " <> why, warn: nil}

  # --- applying ----------------------------------------------------------------

  defp apply_decision(auth, d, now) do
    now = DateTime.truncate(now, :second)

    changes =
      case d.action do
        :promote -> %{pace_promoted_at: now}
        :demote -> %{pace_promoted_at: nil}
        :hold -> %{}
      end

    {pct, resets_at} = weekly(auth.usage_snapshot)
    learned = learn_usd_per_pct(auth, pct, resets_at)

    changes =
      changes
      |> Map.put(:pace_note, String.slice(d.note, 0, 250))
      |> then(fn c -> if learned, do: Map.put(c, :pace_usd_per_pct, learned), else: c end)
      |> then(fn c ->
        if d.warn && resets_at,
          do: Map.put(c, :pace_warned_for, DateTime.truncate(resets_at, :second)),
          else: c
      end)

    auth |> Ecto.Changeset.change(changes) |> Repo.update!()

    if d.action in [:promote, :demote] do
      Logger.info("[pacing] #{auth.label} #{d.note}")
      ClaudiverseServer.Proxy.Credentials.reset()
    end

    if d.warn do
      Logger.warning("[pacing] #{d.warn}")

      Phoenix.PubSub.broadcast(
        ClaudiverseServer.PubSub,
        AnthropicAuths.pool_topic(),
        {"pool",
         %{
           "change" => "pace_warning",
           "auth_id" => auth.id,
           "label" => auth.label,
           "text" => "POOL PACE: " <> d.warn
         }}
      )
    end
  end

  # --- setting -------------------------------------------------------------------

  @doc "Pace `auth` to `target` percent by each weekly reset (nil: stop pacing, and demote it)."
  def set_target(%AnthropicAuth{kind: "api_key"}, _target), do: {:error, :api_key_is_never_paced}

  def set_target(%AnthropicAuth{} = auth, nil) do
    auth
    |> Ecto.Changeset.change(pace_target: nil, pace_promoted_at: nil, pace_note: nil)
    |> Repo.update()
  end

  def set_target(%AnthropicAuth{} = auth, target)
      when is_integer(target) and target >= 10 and target <= 99 do
    auth |> Ecto.Changeset.change(pace_target: target) |> Repo.update()
  end

  def set_target(_auth, _target), do: {:error, :bad_target}

  # --- helpers -------------------------------------------------------------------

  defp parse(v) when is_binary(v) do
    case DateTime.from_iso8601(v) do
      {:ok, dt, _} -> DateTime.truncate(dt, :second)
      _ -> nil
    end
  end

  defp parse(_), do: nil

  defp fmt(n) when is_float(n), do: :erlang.float_to_binary(n, decimals: 1)
  defp fmt(n), do: to_string(n)
end
