defmodule ClaudiverseServer.UsageStats.Settings do
  @moduledoc """
  The weekly usage statistics' settings (UsageStats.Weekly), the operator's
  own, on `user_settings` (no row, or a NULL field = the default):

  - `work_path`: a seat is work when one of its sessions ran in a working
    directory containing this (case-insensitive, as SQLite's LIKE), and so is
    every seat of a fleet any such session belonged to. Default
    "/Work"; a deployment sets its own (the operator's is stored in its
    settings).
  - `work_accounts`: the pool account labels work pays for. Their weekly
    capacity is what the stats compare work's use against, and what they
    served is "work-paid" in who-pays. Default the two work subscriptions and
    the API keys of those organisations.
  - `plans`: each subscription account's plan, label => "pro" | "max" |
    "ultra" (a weekly limit of 1, 5 and 10 × Pro's). Weekly.report sizes an
    account it cannot measure from those it can. An account not in it is of
    an unknown plan.

  Read with `get/1`, changed by an app or super token through
  `PUT /api/settings` (SettingsController) with `validate/1` then `put/2`.
  """
  use Ecto.Schema

  alias ClaudiverseServer.Repo

  @default_work_path "/Work"
  @default_work_accounts ["work", "work-2", "api-key-2", "work2-api-key"]
  @default_plans %{"work" => "ultra", "work-2" => "ultra", "personal" => "max", "temporary" => "max"}
  @plan_units %{"pro" => 1, "max" => 5, "ultra" => 10}
  @max_path 200
  @max_accounts 20
  @max_label 64

  # The same table as AutoRestart.UserSetting, its own columns only: an insert
  # from either leaves the other's columns at their defaults.
  schema "user_settings" do
    field :usage_work_path, :string
    field :usage_work_accounts, {:array, :string}
    field :usage_plans, :map
    field :user_id, :integer
    timestamps()
  end

  def defaults, do: %{work_path: @default_work_path, work_accounts: @default_work_accounts, plans: @default_plans}

  @doc "A plan's weekly limit in Pro weeks: pro 1, max 5, ultra 10; nil for none or another."
  def plan_units(plan), do: Map.get(@plan_units, plan)

  @doc "The user's settings: %{work_path, work_accounts, plans}, a default for any not set."
  def get(user_id) do
    case Repo.get_by(__MODULE__, user_id: user_id) do
      nil ->
        defaults()

      s ->
        %{
          work_path: s.usage_work_path || @default_work_path,
          work_accounts: s.usage_work_accounts || @default_work_accounts,
          plans: s.usage_plans || @default_plans
        }
    end
  end

  @doc """
  Check `attrs` (%{"work_path" => string | nil, "work_accounts" => [string] |
  nil, "plans" => %{label => plan} | nil}, any of them; nil = back to the
  default) without writing.
  `{:ok, changes}` (column => value) or `{:error, message}`.
  """
  def validate(attrs) when is_map(attrs) do
    Enum.reduce_while(["work_path", "work_accounts", "plans"], {:ok, %{}}, fn key, {:ok, acc} ->
      case {key, Map.fetch(attrs, key)} do
        {_, :error} -> {:cont, {:ok, acc}}
        {"work_path", {:ok, v}} -> step(acc, :usage_work_path, path(v))
        {"work_accounts", {:ok, v}} -> step(acc, :usage_work_accounts, accounts(v))
        {"plans", {:ok, v}} -> step(acc, :usage_plans, plans(v))
      end
    end)
  end

  def validate(_), do: {:error, "usage_stats must be an object"}

  @doc "Write changes `validate/1` accepted. Returns the settings as they now are."
  def put(user_id, changes) when is_map(changes) do
    if changes != %{} do
      now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
      set = Map.to_list(changes) ++ [updated_at: now]

      Repo.insert!(struct(__MODULE__, [user_id: user_id, inserted_at: now] ++ set),
        on_conflict: [set: set],
        conflict_target: [:user_id]
      )
    end

    get(user_id)
  end

  defp step(acc, column, {:ok, v}), do: {:cont, {:ok, Map.put(acc, column, v)}}
  defp step(_acc, _column, {:error, _} = e), do: {:halt, e}

  defp path(nil), do: {:ok, nil}

  defp path(v) when is_binary(v) do
    v = String.trim(v)
    if v != "" and String.length(v) <= @max_path, do: {:ok, v}, else: path(:bad)
  end

  defp path(_),
    do: {:error, "work_path must be a non-empty string of at most #{@max_path} characters (or null: #{@default_work_path})"}

  defp accounts(nil), do: {:ok, nil}

  defp accounts(list) when is_list(list) and length(list) <= @max_accounts do
    labels = Enum.map(list, &(is_binary(&1) && String.trim(&1)))

    if Enum.all?(labels, &(is_binary(&1) and &1 != "" and String.length(&1) <= @max_label)),
      do: {:ok, Enum.uniq(labels)},
      else: accounts(:bad)
  end

  defp accounts(_),
    do: {:error, "work_accounts must be a list of at most #{@max_accounts} account labels, each 1-#{@max_label} characters (or null: the default)"}

  defp plans(nil), do: {:ok, nil}

  defp plans(map) when is_map(map) and map_size(map) <= @max_accounts do
    if Enum.all?(map, fn {k, v} -> is_binary(k) and k != "" and String.length(k) <= @max_label and Map.has_key?(@plan_units, v) end),
      do: {:ok, map},
      else: plans(:bad)
  end

  defp plans(_),
    do: {:error, "plans must map at most #{@max_accounts} account labels to pro, max or ultra (or null: the default)"}
end
