defmodule ClaudiverseServer.SeatSettings do
  @moduledoc """
  The operator's per-seat settings, keyed by the seat's title so they survive
  its restarts (a restart is a new session row under the same title). No row
  = every setting off. Changed by an app or super token only
  (SeatSettingsController): a seat must never be able to arm its own.

  - `accept_all` — ⚠️ DANGEROUS. Every permission prompt the seat relays
    (HookController.permission_request) is answered yes at once, with the
    seat switched to accept-edits mode, so edits stop asking altogether. A
    plan approval (ExitPlanMode) still comes to the operator. Deny rules and
    managed settings still apply: they decide before any prompt is shown.
    Turning it off makes the seat ask again, but the session stays in
    accept-edits mode until it restarts or its mode is changed.
    A RUNNER SLOT's setting also covers its workers: cv-runner names each
    worker `<slot>-t<task id>` (a new title per task, so it cannot be armed
    ahead), and `accept_all` on `<slot>` arms them all (operator 2026-11-26:
    "runners with glm or deepseek probably need accept all on"). A worker's
    own row still wins when it exists.
  - `force_send` — this seat's cv_send may force (`force: true`): a busy
    pi seat takes it as a STEER, entering its running run at the next step
    (operator 2026-10-28: "the force send should interrupt the pi seat so it
    gets delivered"); a busy Claude seat takes it into its queue after the
    server's hold, never cutting its turn. Every other seat stays
    reject-busy. Interrupt stays app-only.
    ⚠️ A seat is known by the title it SAYS it is (`self`), as for schedules
    and subscriptions: every seat carries the same token. The grant stops
    mistakes, not a seat that claims another's title.
  - `keep_online` — "keep online, semi cheap" (operator 2026-11-29), for a
    GLM seat. GLM stays its model; when no GLM route can serve a request the
    proxy keeps the seat working instead of refusing it: a prompt too big for
    every GLM route is compacted on DeepSeek (the seat is told "prompt is too
    long", compacts, and its compaction goes to DeepSeek), and with no GLM
    credential left at all the request goes to Sonnet 5.5 on the Anthropic
    pool. Every request tries GLM first, so it moves back by itself. A runner
    slot's setting covers its workers, as for accept_all.
  - `model_mix` — a RUNNER SLOT's model mix (operator 2026-12-03: "set up the
    runners so they can randomly use another model like opus/sonnet, then we
    can dynamically adjust how many goes to glm/deepseek/claude"): weights per
    model, `%{"default" => 70, "claude-sonnet-5" => 20, "claude-opus-5-5" => 10}`.
    At each claim the runner asks `pick_model/3`, which draws one by weight;
    "default" is the slot's own `--model`. nil = off (always the default).
    Changing it takes effect at the slot's next claim; nothing restarts.
  - `model_next` — one-shot: the model the slot's NEXT task runs on, ahead
    of the mix; cleared as it is used.
  """
  import Ecto.Query

  alias ClaudiverseServer.Repo

  defmodule Setting do
    @moduledoc false
    use Ecto.Schema

    schema "seat_settings" do
      field :title, :string
      field :accept_all, :boolean, default: false
      field :force_send, :boolean, default: false
      field :keep_online, :boolean, default: false
      field :model_mix, :map
      field :model_next, :string
      belongs_to :user, ClaudiverseServer.Accounts.User
      timestamps()
    end
  end

  @worker ~r/\A(.+)-t\d+\z/

  @doc "Is accept-all on for this user's seat `title`, or for the runner slot a worker title `<slot>-t<id>` names?"
  def accept_all?(user_id, title) when is_binary(title) do
    case Repo.one(
           from s in Setting,
             where: s.user_id == ^user_id and s.title == ^title,
             select: s.accept_all
         ) do
      nil ->
        case Regex.run(@worker, title) do
          [_, slot] ->
            Repo.exists?(
              from s in Setting,
                where: s.user_id == ^user_id and s.title == ^slot and s.accept_all
            )

          nil ->
            false
        end

      own ->
        own
    end
  end

  def accept_all?(_user_id, _title), do: false

  @doc "May this user's seat `title` force a cv_send into a busy seat?"
  def force_send?(user_id, title) when is_binary(title) and title != "" do
    Repo.exists?(
      from s in Setting, where: s.user_id == ^user_id and s.title == ^title and s.force_send
    )
  end

  def force_send?(_user_id, _title), do: false

  @doc "Every seat with a setting on: [%{title, accept_all, force_send, keep_online, model_mix, model_next}], by title."
  def list(user_id) do
    from(s in Setting,
      where:
        s.user_id == ^user_id and
          (s.accept_all or s.force_send or s.keep_online or not is_nil(s.model_mix) or
             not is_nil(s.model_next)),
      order_by: s.title,
      select: %{
        title: s.title,
        accept_all: s.accept_all,
        force_send: s.force_send,
        keep_online: s.keep_online,
        model_mix: s.model_mix,
        model_next: s.model_next
      }
    )
    |> Repo.all()
  end

  @doc "Seat `title`'s settings, all off when it has no row."
  def get(user_id, title) do
    Repo.one(
      from s in Setting,
        where: s.user_id == ^user_id and s.title == ^title,
        select: %{
          title: s.title,
          accept_all: s.accept_all,
          force_send: s.force_send,
          keep_online: s.keep_online,
          model_mix: s.model_mix,
          model_next: s.model_next
        }
    ) ||
      %{
        title: title,
        accept_all: false,
        force_send: false,
        keep_online: false,
        model_mix: nil,
        model_next: nil
      }
  end

  @booleans ["accept_all", "force_send", "keep_online"]
  @keys @booleans ++ ["model_mix", "model_next"]
  # "default" (the slot's own --model) or a model id the proxy routes: Claude, GLM, DeepSeek.
  # muse-: Meta's Muse Ember on OpenCode Go (2026-12-09, stadia only: the
  # proxy serves it to stadia-fw seats alone, Proxy.ZaiKeys @model_fleets).
  @model ~r/\A(default|(claude|glm|deepseek|muse)-[a-z0-9][a-z0-9.\-]*(\[1m\])?)\z/

  @doc """
  Change seat `title`'s settings with `attrs`: "accept_all", "force_send"
  and/or "keep_online", each true or false; "model_mix", a map of model id
  (or "default") to a whole weight ≥ 0 with at least one above 0, or null to
  turn it off; "model_next", a model id (or "default"), or null. The ones not
  given are left as they are. `{:ok, settings}` or `{:error, message}`.
  """
  def put(user_id, title, attrs) when is_binary(title) and title != "" and is_map(attrs) do
    given = Map.take(attrs, @keys)

    with :ok <- if(given == %{}, do: {:error, usage()}, else: :ok),
         :ok <- check(given) do
      now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
      changes = for {k, v} <- given, do: {String.to_existing_atom(k), v}

      row =
        struct(
          %Setting{user_id: user_id, title: title, inserted_at: now, updated_at: now},
          changes
        )

      Repo.insert!(row,
        on_conflict: [set: changes ++ [updated_at: now]],
        conflict_target: [:user_id, :title]
      )

      {:ok, get(user_id, title)}
    end
  end

  def put(_user_id, _title, _attrs), do: {:error, usage()}

  defp usage,
    do:
      "give accept_all, force_send and/or keep_online (true or false), model_mix ({model: weight} or null) and/or model_next (a model or null)"

  defp check(given) do
    Enum.find_value(given, :ok, fn
      {k, v} when k in @booleans ->
        if is_boolean(v), do: nil, else: {:error, "#{k} is true or false"}

      {"model_next", nil} ->
        nil

      {"model_next", m} ->
        if model?(m),
          do: nil,
          else: {:error, "model_next is \"default\" or a claude-/glm-/deepseek-/muse- model id"}

      {"model_mix", nil} ->
        nil

      {"model_mix", mix} ->
        check_mix(mix)
    end)
  end

  defp check_mix(mix) when is_map(mix) and map_size(mix) > 0 do
    cond do
      not Enum.all?(Map.keys(mix), &model?/1) ->
        {:error, "model_mix keys are \"default\" or claude-/glm-/deepseek-/muse- model ids"}

      not Enum.all?(Map.values(mix), &(is_integer(&1) and &1 >= 0)) ->
        {:error, "model_mix weights are whole numbers ≥ 0"}

      Enum.sum(Map.values(mix)) == 0 ->
        {:error, "model_mix needs at least one weight above 0"}

      true ->
        nil
    end
  end

  defp check_mix(_), do: {:error, "model_mix is a map of model to weight, or null"}

  defp model?(m), do: is_binary(m) and Regex.match?(@model, m)

  @doc """
  The model a runner slot's next task runs on: `model_next` if set (and
  cleared, in the same transaction, so it is used exactly once), else one
  drawn from `model_mix` by weight, else the slot's default. "default"
  resolves to `default` (the slot's own --model, which may be nil).
  `{model_or_nil, via}`, `via` one of "next", "mix", "default".
  `draw` picks a number in 1..total (tests pass a fixed one).
  """
  def pick_model(user_id, slot, default, draw \\ &:rand.uniform/1) do
    Repo.transaction(fn ->
      case Repo.one(from s in Setting, where: s.user_id == ^user_id and s.title == ^slot) do
        %Setting{model_next: m} = row when is_binary(m) ->
          row |> Ecto.Changeset.change(model_next: nil) |> Repo.update!()
          {resolve(m, default), "next"}

        %Setting{model_mix: %{} = mix} when map_size(mix) > 0 ->
          weighted = mix |> Enum.filter(fn {_m, w} -> is_integer(w) and w > 0 end) |> Enum.sort()
          total = weighted |> Enum.map(&elem(&1, 1)) |> Enum.sum()

          if total > 0 do
            n = draw.(total)

            {m, _} =
              Enum.reduce_while(weighted, 0, fn {m, w}, acc ->
                if n <= acc + w, do: {:halt, {m, w}}, else: {:cont, acc + w}
              end)

            {resolve(m, default), "mix"}
          else
            {default, "default"}
          end

        _ ->
          {default, "default"}
      end
    end)
    |> case do
      {:ok, picked} -> picked
      {:error, _} -> {default, "default"}
    end
  end

  defp resolve("default", default), do: default
  defp resolve(m, _default), do: m

  @doc "Is \"keep online, semi cheap\" on for seat `title`, or for the runner slot a worker title `<slot>-t<id>` names?"
  def keep_online?(user_id, title) when is_binary(title) and title != "" do
    case Repo.one(
           from s in Setting,
             where: s.user_id == ^user_id and s.title == ^title,
             select: s.keep_online
         ) do
      nil ->
        case Regex.run(@worker, title) do
          [_, slot] ->
            Repo.exists?(
              from s in Setting,
                where: s.user_id == ^user_id and s.title == ^slot and s.keep_online
            )

          _ ->
            false
        end

      own ->
        own
    end
  end

  def keep_online?(_user_id, _title), do: false
end
