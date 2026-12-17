defmodule ClaudiverseServer.Proxy.GlmRoutes do
  @moduledoc """
  What each GLM/DeepSeek provider has delivered, and what that says about the
  next request (operator 2026-11-28: "smarter priorities based on needs of the
  model and what we see the service can deliver").

  ## Recorded

  Every exchange ProxyPlug has with a GLM/DeepSeek upstream is one row in
  `glm_route_samples`: provider, credential label, model (without `[1m]`),
  seat, the prompt size estimated before sending, the real one from the
  answer's usage (input + cache read + cache creation), the request body's
  bytes, the outcome and the time to the first byte.

  Outcomes: `ok`; `no_first_byte` (nothing arrived within the first-byte
  deadline, `first_byte_ms/1`); `invalid` (OpenCode Go's opaque 400, which
  it answers a prompt too long for its route with); `aborted` (the seat hung
  up); `error` (any other status).

  ## The size limit, per provider and model

  `floors/0`: the prompt size above which a provider+model is known not to
  answer. Learned from the samples of the last 14 days, and moved only by
  repeated, consistent evidence:

  - successes count by their real prompt size; `largest_ok` is the biggest;
  - size failures (`no_first_byte`, `invalid`) count by their estimate, and
    only those ABOVE `largest_ok`: a failure below a size the provider has
    served is noise (a blip), not a limit;
  - with two or more such failures, the floor is the second smallest of them,
    so one odd failure never sets it (one seat's failures within the same
    minute, a request and its own retries, count as one);
  - otherwise a seeded floor (`:glm_route_seeds`) applies, until a success
    above it shows it wrong.

  Seeds, MEASURED: OpenCode Go glm-5.3 answered an opaque 400 at ~537k
  (2026-11-19) and nothing at ~725k (2026-11-28, stadia-flasher-glm, its turn
  and two /compact attempts); Z.ai served that same 726k compaction in 94 s,
  so it has no seed.

  ## The estimate

  `estimate/2`: a seat's next prompt is its last one plus what was added, so
  the estimate scales this request's body bytes by the tokens-per-byte of the
  seat's last answered request. Without one, bytes / 6 (MEASURED 2026-11-19:
  ~537k tokens were 3.4-3.6 MB of request).
  """
  use GenServer

  import Ecto.Query
  require Logger

  alias ClaudiverseServer.Repo
  alias ClaudiverseServer.Proxy.GlmRoutes.Sample
  alias ClaudiverseServer.Zai

  @table __MODULE__
  @window_days 14
  @floors_ttl_ms 60_000
  @size_failures ~w(no_first_byte invalid)
  @bytes_per_token 6
  @default_seeds %{{"opencode-go", "glm-5.3"} => 530_000}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    Process.send_after(self(), :prune, :timer.minutes(5))
    {:ok, nil}
  end

  # Samples older than the window are dropped hourly, here: never on a request's path.
  @impl true
  def handle_info(:prune, state) do
    try do
      Repo.delete_all(from s in Sample, where: s.inserted_at <= ^cutoff())
    rescue
      e -> Logger.warning("[glm-routes] prune failed: #{Exception.message(e)}")
    end

    Process.send_after(self(), :prune, :timer.hours(1))
    {:noreply, state}
  end

  # --- recording --------------------------------------------------------------

  @doc """
  Record one exchange. `attrs`: provider, label, model, seat, est_tokens,
  prompt_tokens, body_bytes, outcome, status, ttfb_ms. Handed to this
  process: the request never waits on the write, and a write that fails
  never touches the request it describes.
  """
  def record(attrs) do
    GenServer.cast(__MODULE__, {:record, attrs})
  catch
    :exit, _ -> :ok
  end

  @doc false
  # Tests: every record cast before this call is written when it returns.
  def flush, do: GenServer.call(__MODULE__, :flush)

  @impl true
  def handle_cast({:record, attrs}, state) do
    write(attrs)
    {:noreply, state}
  end

  @impl true
  def handle_call(:flush, _from, state), do: {:reply, :ok, state}

  defp write(attrs) do
    attrs = Map.update(attrs, :model, nil, &base/1)

    %Sample{}
    |> Sample.changeset(attrs)
    |> Repo.insert()
    |> case do
      {:ok, s} ->
        if s.outcome == "ok" and is_integer(s.prompt_tokens) and is_integer(s.body_bytes) and s.body_bytes > 0 and is_binary(s.seat),
          do: put(:seat, s.seat, {s.prompt_tokens, s.body_bytes})

        # A size failure, or a success that may lift a floor: recompute next time.
        if s.outcome in @size_failures or s.outcome == "ok", do: invalidate()
        {:ok, s}

      {:error, cs} ->
        Logger.warning("[glm-routes] sample not recorded: #{inspect(cs.errors)}")
        :error
    end
  rescue
    e ->
      Logger.warning("[glm-routes] sample not recorded: #{Exception.message(e)}")
      :error
  end

  # --- the estimate -------------------------------------------------------------

  @doc "The prompt tokens a request of `body_bytes` from `seat` is likely to carry."
  def estimate(seat, body_bytes) when is_integer(body_bytes) do
    case get(:seat, seat) || last_answered(seat) do
      {tokens, bytes} when bytes > 0 -> round(body_bytes * tokens / bytes)
      _ -> div(body_bytes, @bytes_per_token)
    end
  end

  # After a restart the cache is empty, and bytes / 6 can be far off for one
  # seat: MEASURED 2026-11-29 17:52Z, stadia-flasher-glm estimated at ~342k on
  # a fresh server copy when it was ~531k (~3.9 bytes per token), so its
  # hang was filed at the wrong size. So the seat's last answered sample is
  # read once, and cached as if it had just been recorded.
  defp last_answered(seat) when is_binary(seat) do
    from(s in Sample,
      where: s.seat == ^seat and s.outcome == "ok" and not is_nil(s.prompt_tokens) and s.body_bytes > 0,
      order_by: [desc: s.id],
      limit: 1,
      select: {s.prompt_tokens, s.body_bytes}
    )
    |> Repo.one()
    |> tap(fn
      nil -> :ok
      v -> put(:seat, seat, v)
    end)
  rescue
    _ -> nil
  end

  defp last_answered(_), do: nil

  @doc """
  How long to wait for a provider's first byte before giving up on it: 90 s,
  plus 20 s for each 100k tokens above 200k, at most 5 minutes
  (`:glm_first_byte_ms` replaces the 90 s base, for tests).
  """
  def first_byte_ms(est_tokens) do
    base = Application.get_env(:claudiverse_server, :glm_first_byte_ms, 90_000)
    extra = max(0, (est_tokens || 0) - 200_000) |> div(100_000) |> Kernel.*(20_000)
    min(base + extra, max(base, 300_000))
  end

  # --- the limits ---------------------------------------------------------------

  @doc """
  `%{{provider, model} => floor_tokens}`: the size above which each
  provider+model is known not to answer (see the moduledoc). Cached for a
  minute, and recomputed after a sample that can change it.
  """
  def floors do
    now = System.monotonic_time(:millisecond)

    case get(:floors, :all) do
      {at, floors} when now - at < @floors_ttl_ms -> floors
      _ -> compute_and_cache(now)
    end
  end

  @doc "Whether a credential of `provider` should not be sent a request of `est_tokens` for `model`."
  def too_big?(floors, provider, model, est_tokens) when is_integer(est_tokens) do
    case Map.get(floors, {provider, base(model)}) do
      floor when is_integer(floor) -> est_tokens > floor
      _ -> false
    end
  end

  def too_big?(_, _, _, _), do: false

  @doc """
  Per provider+model: requests, successes, the largest prompt served, size
  failures above it, and the floor in force (learned or seeded). For the app
  and for whoever reads why a seat was routed as it was.
  """
  def summary do
    cutoff = cutoff()
    floors = compute()

    stats =
      from(s in Sample,
        where: s.inserted_at > ^cutoff,
        group_by: [s.provider, s.model, s.outcome],
        select: {s.provider, s.model, s.outcome, count(s.id), max(s.prompt_tokens), max(s.ttfb_ms)}
      )
      |> Repo.all()

    stats
    |> Enum.group_by(fn {p, m, _, _, _, _} -> {p, m} end)
    |> Enum.map(fn {{p, m}, rows} ->
      by = Map.new(rows, fn {_, _, o, n, max_ok, ttfb} -> {o, %{count: n, max_prompt: max_ok, max_ttfb_ms: ttfb}} end)

      %{
        provider: p,
        model: m,
        outcomes: Map.new(by, fn {o, v} -> {o, v.count} end),
        largest_ok: get_in(by, ["ok", :max_prompt]),
        slowest_first_byte_ms: get_in(by, ["ok", :max_ttfb_ms]),
        floor: Map.get(floors, {p, m}),
        seeded: Map.get(seeds(), {p, m})
      }
    end)
    |> Enum.sort_by(&{&1.provider, &1.model})
  end

  # --- internals ----------------------------------------------------------------

  defp compute_and_cache(now) do
    floors = compute()
    put(:floors, :all, {now, floors})
    floors
  rescue
    e ->
      Logger.warning("[glm-routes] floors not computed: #{Exception.message(e)}")
      %{}
  end

  defp compute do
    cutoff = cutoff()

    largest_ok =
      from(s in Sample,
        where: s.outcome == "ok" and s.inserted_at > ^cutoff and not is_nil(s.prompt_tokens),
        group_by: [s.provider, s.model],
        select: {{s.provider, s.model}, max(s.prompt_tokens)}
      )
      |> Repo.all()
      |> Map.new()

    # One seat's failures within a minute are one event: a request's own
    # retries (OpenCode Go's second route) are not two pieces of evidence.
    failures =
      from(s in Sample,
        where: s.outcome in ^@size_failures and s.inserted_at > ^cutoff and not is_nil(s.est_tokens),
        select: {{s.provider, s.model}, s.est_tokens, s.seat, s.inserted_at}
      )
      |> Repo.all()
      |> Enum.uniq_by(fn {k, _, seat, at} -> {k, seat, div(DateTime.to_unix(at), 60)} end)
      |> Enum.group_by(fn {k, _, _, _} -> k end, fn {_, t, _, _} -> t end)

    keys = Map.keys(largest_ok) ++ Map.keys(failures) ++ Map.keys(seeds())

    for k <- Enum.uniq(keys), floor = floor_for(k, Map.get(largest_ok, k), Map.get(failures, k, [])), into: %{} do
      {k, floor}
    end
  end

  # nil: no limit known.
  defp floor_for(key, largest_ok, failures) do
    above = failures |> Enum.filter(&(&1 > (largest_ok || 0))) |> Enum.sort()

    case above do
      [_, second | _] ->
        second

      _ ->
        case Map.get(seeds(), key) do
          seed when is_integer(seed) and (is_nil(largest_ok) or largest_ok < seed) -> seed
          _ -> nil
        end
    end
  end

  defp seeds, do: Application.get_env(:claudiverse_server, :glm_route_seeds, @default_seeds)

  defp cutoff,
    do: DateTime.utc_now() |> DateTime.add(-@window_days * 86_400, :second) |> DateTime.truncate(:second)

  defp base(nil), do: nil
  defp base(model), do: Zai.base_model(model)

  @doc """
  A keep-online seat was just told its prompt is too long (Proxy.KeepOnline).
  For the next 15 minutes the same oversized turn is answered by DeepSeek
  instead of refused again: if Claude Code does not compact on that answer,
  the seat still keeps working.
  """
  def note_too_long(seat) when is_binary(seat), do: put(:too_long, seat, System.monotonic_time(:millisecond))
  def note_too_long(_), do: nil

  def told_too_long?(seat) when is_binary(seat) do
    case get(:too_long, seat) do
      at when is_integer(at) -> System.monotonic_time(:millisecond) - at < :timer.minutes(15)
      _ -> false
    end
  end

  def told_too_long?(_), do: false

  @doc false
  def invalidate, do: safe(fn -> :ets.delete(@table, {:floors, :all}) end)

  @doc false
  # Tests: forget the cache and every seat's last request.
  def reset, do: safe(fn -> :ets.delete_all_objects(@table) end)

  defp put(kind, key, value), do: safe(fn -> :ets.insert(@table, {{kind, key}, value}) end)

  defp get(kind, key) do
    case safe(fn -> :ets.lookup(@table, {kind, key}) end) do
      [{_, v}] -> v
      _ -> nil
    end
  end

  # The table is gone only while the server stops; nothing here may crash a request then.
  defp safe(fun) do
    fun.()
  rescue
    ArgumentError -> nil
  end
end
