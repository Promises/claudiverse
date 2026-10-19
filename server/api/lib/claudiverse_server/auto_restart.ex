defmodule ClaudiverseServer.AutoRestart do
  @moduledoc """
  The operator's setting for restarting outdated idle seats on their own
  (AutoRestart.Job): `%{enabled, min_idle_s}`, the user's own (`user_settings`;
  no row = off, 300 s) and a fleet's override of either field (`fleet_settings`;
  nil = the user's). Off until the operator turns it on. Changed by an app or
  super token only (SettingsController, RunnerController.update_fleet).
  """
  import Ecto.Query

  alias ClaudiverseServer.{Fleets, Repo}

  @default %{enabled: false, min_idle_s: 300}
  # Restarts never takes a seat idle for less than a minute; a day is plenty.
  @min_idle_range 60..86_400

  defmodule UserSetting do
    @moduledoc false
    use Ecto.Schema

    schema "user_settings" do
      field :auto_restart_enabled, :boolean, default: false
      field :auto_restart_min_idle_s, :integer, default: 300
      belongs_to :user, ClaudiverseServer.Accounts.User
      timestamps()
    end
  end

  @doc "The user's own setting: %{enabled, min_idle_s}."
  def get(user_id) do
    case Repo.get_by(UserSetting, user_id: user_id) do
      nil -> @default
      s -> %{enabled: s.auto_restart_enabled, min_idle_s: s.auto_restart_min_idle_s}
    end
  end

  @doc """
  Change the user's setting with `attrs` (%{"enabled" => bool, "min_idle_s" =>
  int}, either or both). `{:ok, setting}` or `{:error, message}`.
  """
  def put(user_id, attrs) when is_map(attrs) do
    with {:ok, changes} <- validate(attrs, false) do
      new = Map.merge(get(user_id), changes)
      now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
      row = [auto_restart_enabled: new.enabled, auto_restart_min_idle_s: new.min_idle_s, updated_at: now]

      Repo.insert!(struct(UserSetting, [user_id: user_id, inserted_at: now] ++ row),
        on_conflict: [set: row],
        conflict_target: [:user_id]
      )

      {:ok, new}
    end
  end

  def put(_user_id, _attrs), do: {:error, "auto_restart must be an object"}

  @doc "Each fleet's override, %{fleet => %{enabled, min_idle_s}} (either nil = the user's); fleets with none left out."
  def fleet_overrides(user_id) do
    from(f in Fleets.Setting,
      where: f.user_id == ^user_id and (not is_nil(f.auto_restart_enabled) or not is_nil(f.auto_restart_min_idle_s)),
      select: {f.fleet, %{enabled: f.auto_restart_enabled, min_idle_s: f.auto_restart_min_idle_s}}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Set `fleet`'s override: `nil` clears it, else %{"enabled", "min_idle_s"},
  each a value or nil (= the user's). `:ok` or `{:error, message}`.
  """
  def put_fleet(user_id, fleet, override) do
    with true <- Regex.match?(~r/\A[A-Za-z0-9._-]{1,64}\z/, fleet) || {:error, "fleet must be 1-64 of A-Z a-z 0-9 . _ -"},
         {:ok, o} <- fleet_override(override) do
      now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
      set = [auto_restart_enabled: o.enabled, auto_restart_min_idle_s: o.min_idle_s, updated_at: now]

      Repo.insert!(struct(Fleets.Setting, [user_id: user_id, fleet: fleet, inserted_at: now] ++ set),
        on_conflict: [set: set],
        conflict_target: [:user_id, :fleet]
      )

      :ok
    end
  end

  defp fleet_override(nil), do: {:ok, %{enabled: nil, min_idle_s: nil}}

  defp fleet_override(attrs) when is_map(attrs) do
    with {:ok, changes} <- validate(attrs, true), do: {:ok, Map.merge(%{enabled: nil, min_idle_s: nil}, changes)}
  end

  defp fleet_override(_), do: {:error, "auto_restart must be an object or null"}

  # Only the keys given; `nullable` lets a fleet's field go back to the user's.
  defp validate(attrs, nullable) do
    Enum.reduce_while([{"enabled", :enabled}, {"min_idle_s", :min_idle_s}], {:ok, %{}}, fn {k, key}, {:ok, acc} ->
      case {key, Map.fetch(attrs, k)} do
        {_, :error} -> {:cont, {:ok, acc}}
        {_, {:ok, nil}} when nullable -> {:cont, {:ok, Map.put(acc, key, nil)}}
        {:enabled, {:ok, v}} when is_boolean(v) -> {:cont, {:ok, Map.put(acc, key, v)}}
        {:min_idle_s, {:ok, v}} when is_integer(v) and v in @min_idle_range -> {:cont, {:ok, Map.put(acc, key, v)}}
        {:enabled, _} -> {:halt, {:error, "enabled must be true or false#{if nullable, do: " (or null: the user's)"}"}}
        {:min_idle_s, _} -> {:halt, {:error, "min_idle_s must be a whole number of seconds from #{@min_idle_range.first} to #{@min_idle_range.last}#{if nullable, do: " (or null: the user's)"}"}}
      end
    end)
  end

  @doc "What applies to a seat of `fleet` (nil: none): the fleet's override where it has one, else the user's."
  def effective(global, overrides, fleet) do
    o = (fleet && overrides[fleet]) || %{}
    %{enabled: if(is_nil(o[:enabled]), do: global.enabled, else: o.enabled),
      min_idle_s: o[:min_idle_s] || global.min_idle_s}
  end

  @doc "The users with auto-restart on anywhere: their own setting, or a fleet's override."
  def users_enabled do
    own = from(s in UserSetting, where: s.auto_restart_enabled, select: s.user_id) |> Repo.all()
    fleets = from(f in Fleets.Setting, where: f.auto_restart_enabled == true, select: f.user_id) |> Repo.all()
    Enum.uniq(own ++ fleets)
  end
end
