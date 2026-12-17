defmodule ClaudiverseServer.UsageStats do
  @moduledoc """
  Per-seat, per-fleet and per-account usage of the model calls the proxy
  carries (operator 2026-11-30: "we should start running statistics per seat,
  and therefore maybe the fleets").

  ProxyPlug reports every `/v1/messages` exchange it relays, to Anthropic
  (pool or a seat's own login) and to the GLM/DeepSeek providers. One row per
  call in `usage_records`: seat, fleet, provider, account or credential label,
  model, the four token counts from the answer's usage, status, the error's
  first words on a failure, the answer's stop_reason (so safeguard refusals,
  which are 200s, are counted: `refusals` in summaries), and an
  API-list-price weight for Claude models
  (UsageStats.Prices). Nothing is sent anywhere to learn any of it.

  This process does the writes, so a request never waits on SQLite, and it
  looks a seat's fleet up from its session (cached ten minutes). Rows older
  than 60 days are dropped hourly.
  """
  use GenServer

  import Ecto.Query
  require Logger

  alias ClaudiverseServer.Repo
  alias ClaudiverseServer.UsageStats.{Prices, Record}

  @keep_days 60
  @fleet_ttl_ms :timer.minutes(10)
  @groups %{
    "seat" => :seat,
    "fleet" => :fleet,
    "account" => :account,
    "model" => :model,
    "provider" => :provider
  }

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    Process.send_after(self(), :prune, :timer.minutes(7))
    {:ok, %{fleets: %{}}}
  end

  @doc """
  Record one call. `attrs`: user_id, seat, provider, account, model, usage (a
  map with Anthropic's usage keys, or nil), status, error. Never fails the
  request it describes.
  """
  def record(attrs) do
    GenServer.cast(
      __MODULE__,
      {:record, Map.put(attrs, :at, DateTime.utc_now() |> DateTime.truncate(:second))}
    )
  catch
    :exit, _ -> :ok
  end

  @doc false
  # Tests: every record cast before this call is written when it returns.
  def flush, do: GenServer.call(__MODULE__, :flush)

  @impl true
  def handle_cast({:record, attrs}, state) do
    {fleet, state} = fleet_of(attrs[:user_id], attrs[:seat], state)
    t = tokens(attrs[:usage])

    %Record{}
    |> Record.changeset(%{
      user_id: attrs[:user_id],
      at: attrs.at,
      seat: attrs[:seat],
      fleet: fleet,
      provider: attrs[:provider],
      account: attrs[:account],
      model: attrs[:model],
      input_tokens: t.input,
      cache_read_tokens: t.cache_read,
      cache_write_tokens: t.cache_write,
      output_tokens: t.output,
      status: attrs[:status],
      error: attrs[:error],
      stop_reason: attrs[:stop_reason],
      cost_usd: if(attrs[:status] == 200, do: Prices.cost(attrs[:model], t))
    })
    |> Repo.insert()
    |> case do
      {:ok, _} -> :ok
      {:error, cs} -> Logger.warning("[usage-stats] not recorded: #{inspect(cs.errors)}")
    end

    {:noreply, state}
  rescue
    e ->
      Logger.warning("[usage-stats] not recorded: #{Exception.message(e)}")
      {:noreply, state}
  end

  @impl true
  def handle_call(:flush, _from, state), do: {:reply, :ok, state}

  @impl true
  def handle_info(:prune, state) do
    cutoff = DateTime.utc_now() |> DateTime.add(-@keep_days * 86_400, :second)

    try do
      Repo.delete_all(from r in Record, where: r.at < ^cutoff)
    rescue
      e -> Logger.warning("[usage-stats] prune failed: #{Exception.message(e)}")
    end

    Process.send_after(self(), :prune, :timer.hours(1))
    {:noreply, state}
  end

  @doc "The four token counts from an Anthropic-shaped usage map (missing ones 0)."
  def tokens(u) when is_map(u) do
    %{
      input: int(u["input_tokens"]),
      cache_read: int(u["cache_read_input_tokens"]),
      cache_write: int(u["cache_creation_input_tokens"]),
      output: int(u["output_tokens"])
    }
  end

  def tokens(_), do: %{input: 0, cache_read: 0, cache_write: 0, output: 0}

  defp int(n) when is_integer(n), do: n
  defp int(_), do: 0

  # The seat's fleet, from its newest session row; cached, since every call asks.
  defp fleet_of(_user_id, seat, state) when not is_binary(seat), do: {nil, state}

  defp fleet_of(user_id, seat, state) do
    now = System.monotonic_time(:millisecond)

    case state.fleets[seat] do
      {fleet, at} when now - at < @fleet_ttl_ms ->
        {fleet, state}

      _ ->
        fleet =
          from(s in ClaudiverseServer.Sessions.Session,
            where: s.title == ^seat and (is_nil(^user_id) or s.user_id == ^user_id),
            order_by: [desc: s.id],
            limit: 1,
            select: s.fleet
          )
          |> Repo.one()

        {fleet, %{state | fleets: Map.put(state.fleets, seat, {fleet, now})}}
    end
  end

  # --- summaries ----------------------------------------------------------------

  @doc """
  Usage grouped by `by` (seat, fleet, account, model or provider) between
  `since` and `until`, optionally per `bucket` ("hour" or "day", UTC): one row
  per group (and bucket) with requests, errors, the four token counts and the
  list-price weight, by weight then requests, highest first. `share` is the
  group's part of the period's total weight.
  """
  def summary(user_id, by, since, until, bucket \\ nil) do
    field = Map.fetch!(@groups, by)

    base = from(r in Record, where: r.at >= ^since and r.at < ^until)
    # One server, one operator: a row without a user (none known) counts too.
    base =
      if is_nil(user_id),
        do: base,
        else: where(base, [r], r.user_id == ^user_id or is_nil(r.user_id))

    rows =
      base
      |> group_by([r], [field(r, ^field)])
      |> select([r], %{
        key: field(r, ^field),
        requests: count(r.id),
        errors: sum(fragment("CASE WHEN ? = 200 THEN 0 ELSE 1 END", r.status)),
        # A safeguard refusal is a 200 whose stop_reason says so.
        refusals: sum(fragment("CASE WHEN ? = 'refusal' THEN 1 ELSE 0 END", r.stop_reason)),
        input_tokens: sum(r.input_tokens),
        cache_read_tokens: sum(r.cache_read_tokens),
        cache_write_tokens: sum(r.cache_write_tokens),
        output_tokens: sum(r.output_tokens),
        cost_usd: sum(r.cost_usd)
      })
      |> then(fn q ->
        case bucket do
          "hour" ->
            q
            |> group_by([r], fragment("strftime('%Y-%m-%dT%H:00:00Z', ?)", r.at))
            |> select_merge([r], %{bucket: fragment("strftime('%Y-%m-%dT%H:00:00Z', ?)", r.at)})

          "day" ->
            q
            |> group_by([r], fragment("strftime('%Y-%m-%d', ?)", r.at))
            |> select_merge([r], %{bucket: fragment("strftime('%Y-%m-%d', ?)", r.at)})

          _ ->
            q
        end
      end)
      |> Repo.all()

    total = rows |> Enum.map(&(&1.cost_usd || 0.0)) |> Enum.sum()

    rows
    |> Enum.map(fn r ->
      cost = r.cost_usd && Float.round(r.cost_usd * 1.0, 4)

      Map.merge(r, %{
        cost_usd: cost,
        share: if(total > 0 and cost, do: Float.round(cost / total, 4))
      })
    end)
    |> Enum.sort_by(&{Map.get(&1, :bucket, ""), -(&1.cost_usd || 0.0), -&1.requests})
  end

  def groups, do: Map.keys(@groups)
end
