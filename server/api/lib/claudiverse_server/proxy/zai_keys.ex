defmodule ClaudiverseServer.Proxy.ZaiKeys do
  @moduledoc """
  The GLM credential a GLM request goes out with (Proxy.Glm), chosen from the
  credentials the proxied seat's user stored (ClaudiverseServer.Zai): Z.ai
  Coding Plan and balance keys, and OpenCode Go credentials. Z.ai's
  counterpart of Proxy.Credentials, and deliberately apart from it: nothing
  here leases, cools or records an Anthropic account, so GLM traffic can never
  be billed to, or fail over, one.

  The name predates OpenCode Go (2026-11-18). It is kept: the module is named
  in the supervision tree, the proxy, its tests and the docs, and what it
  does, pick one of the user's `zai_keys` rows, is unchanged.

  ## Which credential

  The first, `ok` ones before ones whose last check failed, then by priority
  (Zai.priority/2: by default Z.ai plan 10, OpenCode Go 20, Z.ai balance 30;
  lower first), then by label, that serves the requested model (Zai.serves?/2:
  a credential limited to `["glm-5.3"]` is skipped for `glm-5.3-flash` as if
  it were not stored) and is not spent. Spent is known two ways:

  - Zai.QuotaPoller's last reading, for a Z.ai PLAN key only: a window with
    fewer than `min_credits/0` left whose reset is still ahead. The reading is
    up to five minutes old, so this only stops requests that would surely
    fail. A balance key draws on no window, and OpenCode Go has none the
    poller reads;
  - the upstream's own answer (`spent/5`): Z.ai's 1308/1310/1113, or an
    OpenCode Go 429, marks the credential spent until the reset named (or a
    default the caller chose), which the poller may not have seen yet.

  With every credential spent the answer is the one that comes back first, so
  the seat is told the earliest moment a GLM request can succeed again.

  ## Fleets

  A credential with `fleets` (Zai) serves only seats of those fleets, the
  seat's fleet read from its session rows (Sessions.fleet_of/2, cached
  `@fleet_ttl_ms`). A seat whose fleet is not known is in no list: it gets
  only credentials with no `fleets` (every credential before 2026-12-07).
  `exclude_fleets` is the opposite: a credential never serves a seat whose
  KNOWN fleet is in it, and serves every other seat, one of no known fleet
  included (operator 2026-12-13: a Z.ai plan for every seat but stadia's).
  The pin cannot get past either: a seat pinned to a credential of another fleet is
  refused as if it were not stored. A Numes credential (Proxy.Numes) always
  has a list, and serves only models with a free mapping that its last check
  found free. Freebuff and omniroute-free (Proxy.Omniroute) credentials have
  one too, and serve runner workers only (`runner_worker?/1`), never an
  interactive seat of the same fleet.

  ## Why a cache

  The credentials are read from SQLite and decrypted at most once per
  `@ttl_ms` per user, not per request: a GLM turn's requests must not each put
  the database on the path of a model call, as Credentials says of the pool.
  A credential added in the app is used within `@ttl_ms`; one OpencodeGo has
  just refreshed is read again at once (`forget/1`).

  Key values live in this process's state and nowhere else in memory;
  `format_status/1` keeps them out of crash reports.
  """
  use GenServer

  require Logger

  alias ClaudiverseServer.Proxy.GlmRoutes
  alias ClaudiverseServer.Proxy.Freebuff
  alias ClaudiverseServer.Proxy.Numes
  alias ClaudiverseServer.Proxy.OpencodeGo, as: OpencodeGoRequest
  alias ClaudiverseServer.Zai

  @ttl_ms 30_000
  # A seat's fleet is read again after this: a seat changes fleet rarely.
  @fleet_ttl_ms 60_000
  # ...but a seat with NO fleet yet is read again soon: a runner stamps a new
  # worker's fleet just after the observer registers its row, so the worker's
  # first requests find none. Cached for the full minute, that sent the first
  # 22 requests of NUMES-CANARY #3882 (2026-12-07, 52 s) past Numes to vibe-5.
  @fleet_unknown_ttl_ms 5_000
  # Credits a window must have left for a request to be sent on it. About one
  # prompt, if a prompt is ~20 credits: Pro's 5-hour window measured 12000
  # credits (2026-10-27), and Z.ai sells it as roughly 600 prompts. Unmeasured
  # per request; Z.ai's own 1308/1310 is the backstop either way.
  @min_credits 20
  # A spent answer that names no reset: try the key again in an hour, as
  # agent/tools/cv-quota.mjs does.
  @unknown_reset_s 3600
  # The providers that serve runner workers only (operator 2026-12-07 for
  # freebuff: "only for the runners in stadia"; 2026-12-08 for omniroute).
  @runner_only ~w(freebuff omniroute)
  # Models served only to seats of these fleets, whatever credential carries
  # them (`:zai_model_fleets` overrides). Free promotional tiers may train on
  # what they are sent: Meta's Muse Ember (OpenCode Go, free until ~15 Dec) is
  # for the Stadia fleet only (operator + stadia lead, 2026-12-09). A seat of
  # another fleet, or one whose fleet is not known, gets no credential.
  @model_fleets [{"muse-", ["stadia-fw"]}]
  # A runner worker's title: cv-runner names it <slot>-t<task id>.
  @runner_worker ~r/-t\d+\z/

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def min_credits,
    do: Application.get_env(:claudiverse_server, :zai_proxy_min_credits, @min_credits)

  @doc """
  The credential for `user_id`'s next request for `model` (nil: any model):
  `{:ok, %{id, label, secret, provider, expires_at}}`, `{:error, :no_key}`
  (none stored that serves the model), or
  `{:error, {:spent, %{label, provider, window, resets_at}}}`.

  `size` (optional, every lease function): `%{est: tokens, floors: map}`
  from Proxy.GlmRoutes. A credential whose provider is known not to answer a
  prompt that big for `model` is passed over; with none that fits, the one
  with the highest limit is tried.

  `seat` (optional, every lease function): the requesting seat's title, whose
  fleet decides which fleet-restricted credentials it may get (see Fleets).
  Without one, none.
  """
  def lease(user_id, model \\ nil, only \\ nil, size \\ nil, seat \\ nil),
    do: GenServer.call(__MODULE__, {:lease, user_id, model, only, size, seat}, 30_000)

  @doc """
  The upstream answered credential `key_id` that it is spent (`window`, until
  `resets_at`, nil when it did not say). Returns the next lease for `model`,
  as `lease/2`.
  """
  def spent(user_id, key_id, window, resets_at, model \\ nil, only \\ nil, size \\ nil, seat \\ nil),
    do: GenServer.call(__MODULE__, {:spent, user_id, key_id, window, resets_at, model, only, size, seat}, 30_000)

  @doc """
  The credential `user_id`'s request for `model` would get were `key_id` not
  there, without marking `key_id` spent: for a request one credential could
  not take that another may (OpenCode Go's opaque 400). As `lease/2`.
  """
  def other_than(user_id, key_id, model \\ nil, only \\ nil, size \\ nil, seat \\ nil),
    do: GenServer.call(__MODULE__, {:other_than, user_id, key_id, model, only, size, seat}, 30_000)

  @doc """
  As `other_than/3`, but skipping every credential of `provider`: for an
  answer that is about the provider, not one account (OpenCode Go's opaque
  400 on a request too long for its routes fails on every Go account alike).
  """
  def other_provider(user_id, provider, model \\ nil, only \\ nil, size \\ nil, seat \\ nil),
    do: GenServer.call(__MODULE__, {:other_provider, user_id, provider, model, only, size, seat}, 30_000)

  @doc "Read `user_id`'s credentials again on the next lease (OpencodeGo, after a refresh rotated one)."
  def forget(user_id), do: GenServer.call(__MODULE__, {:forget, user_id})

  @doc """
  The fleet a seat says it is in (cv-spawn's X-Claudiverse-Fleet header),
  taken as its fleet for the next lease instead of waiting for its session
  row: a runner stamps a new worker's fleet only after its first requests, so
  for ~5 s a fleet-restricted credential was withheld from it (#3887's first
  6 requests went to Mistral, 2026-12-08). Trusted as the seat's title is
  (every seat carries the same token): it keeps mistakes out, not a seat that
  lies about itself. Ignored for an empty value.
  """
  def note_fleet(user_id, seat, fleet) when is_binary(seat) and is_binary(fleet) and fleet != "",
    do: GenServer.cast(__MODULE__, {:note_fleet, user_id, seat, fleet})

  def note_fleet(_user_id, _seat, _fleet), do: :ok

  @doc "Forget cached keys and spent marks (tests; a key changed in the app is seen within the TTL anyway)."
  def reset, do: GenServer.call(__MODULE__, :reset)

  # --- Server ---

  @impl true
  def init(_opts), do: {:ok, empty()}

  @impl true
  def handle_call({:lease, user_id, model, only, size, seat}, _from, state) do
    state = load(state, user_id)
    {fleet, state} = fleet(state, user_id, seat)
    {:reply, pick(state, user_id, model, only, size, fleet, seat), state}
  end

  def handle_call({:spent, user_id, key_id, window, resets_at, model, only, size, seat}, _from, state) do
    until = resets_at || DateTime.add(DateTime.utc_now(), @unknown_reset_s, :second)

    state = %{
      state
      | marks:
          Map.put(state.marks, mark_key(key_id, model), %{
            "window" => window,
            "resets_at" => until
          })
    }

    state = load(state, user_id)
    {fleet, state} = fleet(state, user_id, seat)
    {:reply, pick(state, user_id, model, only, size, fleet, seat), state}
  end

  def handle_call({:other_than, user_id, key_id, model, only, size, seat}, _from, state) do
    state = load(state, user_id)
    {fleet, state} = fleet(state, user_id, seat)
    {at, keys} = Map.fetch!(state.users, user_id)

    without = %{
      state
      | users: Map.put(state.users, user_id, {at, Enum.reject(keys, &(&1.id == key_id))})
    }

    {:reply, pick(without, user_id, model, only, size, fleet, seat), state}
  end

  def handle_call({:other_provider, user_id, provider, model, only, size, seat}, _from, state) do
    state = load(state, user_id)
    {fleet, state} = fleet(state, user_id, seat)
    {at, keys} = Map.fetch!(state.users, user_id)

    without = %{
      state
      | users: Map.put(state.users, user_id, {at, Enum.reject(keys, &(&1.provider == provider))})
    }

    {:reply, pick(without, user_id, model, only, size, fleet, seat), state}
  end

  @impl true
  def handle_cast({:note_fleet, user_id, seat, fleet}, state),
    do: {:noreply, %{state | fleets: Map.put(state.fleets, {user_id, seat}, {fleet, now_ms()})}}

  def handle_call({:forget, user_id}, _from, state),
    do: {:reply, :ok, %{state | users: Map.delete(state.users, user_id)}}

  def handle_call(:reset, _from, _state), do: {:reply, :ok, empty()}

  @impl true
  def format_status(status) do
    Map.update(status, :state, nil, fn
      %{users: users} = s ->
        %{
          s
          | users:
              Map.new(users, fn {u, {at, keys}} ->
                {u, {at, Enum.map(keys, &%{&1 | secret: :redacted})}}
              end)
        }

      other ->
        other
    end)
  end

  # --- Helpers ---

  defp empty, do: %{users: %{}, marks: %{}, fleets: %{}}

  # The seat's fleet, read only when one of the user's credentials is limited
  # to fleets (the rest serve every seat, so no seat's fleet matters to them).
  defp fleet(state, user_id, seat) do
    {_, keys} = Map.fetch!(state.users, user_id)

    cond do
      # An exclude list needs the fleet too: skipping the lookup would serve the
      # excluded fleet as if no one were excluded.
      not is_binary(seat) or
          Enum.all?(keys, &(&1.fleets == nil and &1.exclude_fleets == nil and not carries_fleet_model?(&1.models))) ->
        {nil, state}

      true ->
        now = now_ms()

        case state.fleets[{user_id, seat}] do
          {fleet, at} when fleet != nil and now - at < @fleet_ttl_ms ->
            {fleet, state}

          {nil, at} when is_integer(at) ->
            if now - at < fleet_unknown_ttl_ms(),
              do: {nil, state},
              else: read_fleet(state, user_id, seat, now)

          _ ->
            read_fleet(state, user_id, seat, now)
        end
    end
  end

  defp read_fleet(state, user_id, seat, now) do
    fleet = ClaudiverseServer.Sessions.fleet_of(user_id, seat)
    {fleet, %{state | fleets: Map.put(state.fleets, {user_id, seat}, {fleet, now})}}
  end

  defp fleet_unknown_ttl_ms,
    do: Application.get_env(:claudiverse_server, :zai_fleet_unknown_ttl_ms, @fleet_unknown_ttl_ms)

  defp model_fleets, do: Application.get_env(:claudiverse_server, :zai_model_fleets, @model_fleets)

  # The fleets `model` is limited to, or nil for every seat.
  defp fleets_for_model(model) when is_binary(model) do
    Enum.find_value(model_fleets(), fn {prefix, fleets} -> if String.starts_with?(model, prefix), do: fleets end)
  end

  defp fleets_for_model(_), do: nil

  defp carries_fleet_model?(models) when is_list(models), do: Enum.any?(models, &(fleets_for_model(&1) != nil))
  defp carries_fleet_model?(_), do: false

  # nil: every seat. A list: only a seat whose fleet is known and in it.
  defp fleet_allowed?(nil, _fleet), do: true
  defp fleet_allowed?(fleets, fleet) when is_list(fleets), do: is_binary(fleet) and fleet in fleets

  # nil: no one. A list: a seat whose fleet is KNOWN and in it; a seat of no
  # known fleet is not excluded (an exclude list keeps one fleet off a
  # credential every other seat shares, fleet-less seats among them).
  defp fleet_excluded?(nil, _fleet), do: false
  defp fleet_excluded?(fleets, fleet) when is_list(fleets), do: is_binary(fleet) and fleet in fleets

  defp load(state, user_id) do
    case state.users do
      %{^user_id => {at, _}} when is_integer(at) ->
        if now_ms() - at < @ttl_ms, do: state, else: read(state, user_id)

      _ ->
        read(state, user_id)
    end
  end

  # A key that cannot be decrypted (another server's CV_VAULT_KEY) is no key.
  defp read(state, user_id) do
    now = DateTime.utc_now()

    keys =
      user_id
      |> Zai.list()
      |> Enum.map(fn k ->
        %{
          id: k.id,
          label: k.label,
          provider: k.provider,
          ok: k.status == "ok",
          priority: Zai.priority(k, now),
          # A Numes credential: its models less those its last check found
          # no longer free (Zai.check/1).
          models:
            if(k.provider == "numes",
              do: (k.models || Numes.default_models()) -- ((k.windows || %{})["unavailable"] || []),
              else: k.models
            ),
          fleets: k.fleets,
          exclude_fleets: k.exclude_fleets,
          expires_at: k.expires_at,
          secret: Zai.secret(k),
          # A mistral credential with its own API key goes straight to Mistral.
          direct: Zai.mistral_own_key(k) != nil,
          # Only a Z.ai PLAN key and the Mistral credentials draw on the windows
          # the poller reads — and each Mistral kind only its own allowance
          # (window_drawn?/2): the "month" window at 100% must not stop the
          # Vibe credential, whose requests draw the "vibe" window.
          # OpenCode Go's windows (5h, week, month) count too, for its Go lane
          # only (blocking/4): until 2026-12-08 they were read but not used, so
          # a spent month was still leased and every new worker's first
          # request took a 429 detour.
          windows:
            if(
              (k.provider == "zai" and k.billing != "balance") or
                k.provider in ["mistral", "vibe", "opencode-go"],
              do:
                ((k.windows || %{})["windows"] || [])
                |> Enum.filter(&window_drawn?(k.provider, &1["window"])),
              else: []
            )
        }
      end)
      |> Enum.filter(&(&1.provider == "vibe" or is_binary(&1.secret)))
      # By default: the plan's keys first, they are paid for already; then
      # OpenCode Go, a flat subscription; then a balance key, money per token.
      |> Enum.sort_by(&{not &1.ok, &1.priority, &1.label})

    %{state | users: Map.put(state.users, user_id, {now_ms(), keys})}
  end

  @doc "Whether `seat` is a runner worker (`<slot>-t<task id>`): the only seats a runner-only provider serves."
  def runner_worker?(seat) when is_binary(seat), do: Regex.match?(@runner_worker, seat)
  def runner_worker?(_), do: false

  @doc "Whether credential `k` is what a pin names: its provider (\"vibe\") or its label, case-insensitively."
  def pinned?(k, only) do
    # A pin may name several, comma-separated ("numes,freebuff": the stadia
    # runners' free lanes only, operator 2026-12-08): any one of them matches.
    names = [String.downcase(k.provider || ""), String.downcase(k.label || "")]

    only
    |> String.split(",", trim: true)
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.any?(&(&1 in names))
  end

  # A Mistral credential draws the API allowance ("month", Proxy.Mistral); the
  # Vibe credential the "vibe" one (metadata.call_source "vibe_code"). Other
  # kinds' windows pass as stored.
  defp window_drawn?("mistral", w), do: w == "month"
  defp window_drawn?("vibe", w), do: w == "vibe"
  defp window_drawn?(_, _), do: true

  defp pick(state, user_id, model, only, size, fleet, seat) do
    {_, keys} = Map.fetch!(state.users, user_id)
    # Before the pin: a pin chooses among the credentials this seat's fleet
    # may use, never past them.
    keys = Enum.filter(keys, &(fleet_allowed?(&1.fleets, fleet) and not fleet_excluded?(&1.exclude_fleets, fleet)))
    # A fleet-limited model (@model_fleets): no credential at all for another fleet.
    keys = if fleet_allowed?(fleets_for_model(model), fleet), do: keys, else: []
    # Freebuff and omniroute serve runner workers only, not every seat of their fleets.
    keys = Enum.filter(keys, &(&1.provider not in @runner_only or runner_worker?(seat)))
    # Numes serves a model only by its free mapping, and only while it is free.
    keys = Enum.filter(keys, &(&1.provider != "numes" or numes_serves?(&1, model)))
    # omniroute only a model its service listed (never "every GLM model" for an empty list).
    keys = Enum.filter(keys, &(&1.provider != "omniroute" or omniroute_serves?(&1, model)))
    # A seat pinned to a provider or one credential (x-claudiverse-glm-provider,
    # ProxyPlug): only those are tried, none of the others is fallen back on.
    keys = if only, do: Enum.filter(keys, &pinned?(&1, only)), else: keys

    keys =
      cond do
        # A billing-mode model: only OpenCode credentials, whatever models
        # their Go subscription is limited to (that limit is about the Go lane).
        OpencodeGoRequest.billing?(model) ->
          Enum.filter(
            keys,
            &(&1.provider == "opencode-go" or
                (&1.provider in ["mistral", "vibe"] and Zai.serves?(&1.models, model)))
          )

        model ->
          Enum.filter(keys, &serves_model?(&1, model))

        true ->
          keys
      end

    keys = fit_size(keys, model, size)

    now = DateTime.utc_now()

    blocked = for k <- keys, do: {k, blocking(k, state.marks, now, model)}

    case Enum.find(blocked, fn {_, windows} -> windows == [] end) do
      {k, []} ->
        {:ok, Map.take(k, [:id, :label, :secret, :provider, :expires_at, :direct])}

      nil when keys == [] ->
        {:error, :no_key}

      nil ->
        # Each key is usable again once its LAST spent window resets (nil:
        # unknown, so last of all); the seat hears of the key back first.
        {k, windows} = Enum.min_by(blocked, fn {_, ws} -> free_at(ws) end, &earlier?/2)
        w = Enum.max_by(windows, & &1["resets_at"], &later?/2)

        {:error,
         {:spent,
          %{label: k.label, provider: k.provider, window: w["window"], resets_at: w["resets_at"]}}}
    end
  end

  # Freebuff by its fb- names or a mapped seat model (Proxy.Freebuff); the rest as Zai says.
  defp serves_model?(%{provider: "freebuff"} = k, model), do: Freebuff.serves?(k.models, model)
  defp serves_model?(k, model), do: Zai.serves?(k.models, model)

  defp omniroute_serves?(k, model),
    do: is_binary(model) and Zai.base_model(model) in (k.models || [])

  defp numes_serves?(k, model),
    do: is_binary(model) and Numes.free_id(model) != nil and Zai.base_model(model) in (k.models || [])

  # Size-aware routing (Proxy.GlmRoutes): a credential whose provider is known
  # not to answer a prompt this big for this model goes LAST, the highest
  # limit first (none known counts as highest). It is an order, not a filter:
  # with every credential that fits spent, an attempt on one that may not
  # fit beats refusing the seat (MEASURED 2026-11-29 17:09Z: a ~531k prompt,
  # OpenCode Go passed over at its 530k seed and every Vibe/Mistral credential
  # spent, so the seat was refused for an hour that OpenCode might have served).
  defp fit_size(keys, model, %{est: est, floors: floors}) when is_integer(est) and keys != [] do
    {big, fit} = Enum.split_with(keys, &GlmRoutes.too_big?(floors, &1.provider, model, est))

    if big != [] do
      Logger.info(
        "[glm-route] ~#{div(est, 1000)}k tokens for #{model}: trying last " <>
          Enum.map_join(big, ", ", &"#{&1.label} (#{&1.provider} limit ~#{div(Map.get(floors, {&1.provider, Zai.base_model(model)}), 1000)}k)")
      )
    end

    fit ++ Enum.sort_by(big, &(Map.get(floors, {&1.provider, Zai.base_model(model)}) || :infinity), :desc)
  end

  defp fit_size(keys, _model, _size), do: keys

  # The windows that stop `key` now: the upstream's own answers, and the
  # poller's readings (a Z.ai plan key's only, `read/2`) with too little left
  # and a reset still ahead (or none known).
  # A credential's billing lane (OpenCode credits) and its Go lane are spent
  # apart: a used-up Go week does not stop credits, nor the reverse.
  # OpenCode's free models (OpencodeGoRequest.free?/1) are a third lane: served
  # at allowance 0, so a spent Go window never stops them, and their own
  # refusals never stop the Go lane.
  defp mark_key(key_id, model) do
    cond do
      OpencodeGoRequest.billing?(model) -> {key_id, :billing}
      OpencodeGoRequest.free?(model) -> {key_id, :free}
      true -> key_id
    end
  end

  defp blocking(key, marks, now, model) do
    marked =
      case Map.get(marks, mark_key(key.id, model)) do
        %{"resets_at" => until} = m -> if DateTime.after?(until, now), do: [m], else: []
        nil -> []
      end

    # A balance key draws on no window: what the poller read for it is the
    # account's plan (Z.ai's usage endpoint answers that for any key), and
    # only Z.ai's own refusal (insufficient balance, 1113) stops it. `read/2`
    # leaves its windows (and OpenCode Go's) empty.
    # OpenCode credits (the billing lane) are not the Go subscription's
    # windows: a spent Go month never stops them.
    polled_windows =
      if key.provider == "opencode-go" and (OpencodeGoRequest.billing?(model) or OpencodeGoRequest.free?(model)),
        do: [],
        else: key.windows || []

    polled =
      polled_windows
      # A Z.ai plan window: credits left under the minimum. A Mistral window
      # (a percent only): its allowance read at 100%. Each Mistral kind holds
      # only the window it draws on (window_drawn?/2: "month" for the API
      # credential, "vibe" for the Vibe one), so a full "vibe" stops the Vibe
      # credential and never the API one. (Until 2026-11-26 "vibe" was
      # excluded here too, left from before the Vibe credential: a spent $300
      # allowance never stopped it, and Mistral refused it every hour.)
      |> Enum.filter(
        &((is_integer(&1["limit"]) and is_integer(&1["used"]) and
             &1["limit"] - &1["used"] < min_credits()) or
            (is_nil(&1["limit"]) and is_number(&1["percent"]) and &1["percent"] >= 100))
      )
      |> Enum.map(&%{"window" => &1["window"], "resets_at" => reset(&1["resets_at"])})
      |> Enum.filter(&(&1["resets_at"] == nil or DateTime.after?(&1["resets_at"], now)))

    marked ++ polled
  end

  defp reset(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _} -> at
      _ -> nil
    end
  end

  defp reset(_), do: nil

  # An empty balance (Z.ai 1113) is marked for an hour so the key is asked
  # again after a top-up, but nothing refills it by itself: it is never the
  # credential "back first" while another names a real reset. MEASURED
  # 2026-11-22: seats were told the empty pay-as-you-go balance came back in an
  # hour while OpenCode Go's week reset that night.
  defp free_at(windows) do
    if Enum.any?(windows, &(is_nil(&1["resets_at"]) or &1["window"] == "balance")),
      do: nil,
      else: windows |> Enum.map(& &1["resets_at"]) |> Enum.max(DateTime)
  end

  # nil is "unknown": later than any time.
  defp earlier?(nil, _), do: false
  defp earlier?(_, nil), do: true
  defp earlier?(a, b), do: DateTime.compare(a, b) != :gt

  defp later?(nil, _), do: true
  defp later?(_, nil), do: false
  defp later?(a, b), do: DateTime.compare(a, b) != :lt

  defp now_ms, do: System.monotonic_time(:millisecond)
end
