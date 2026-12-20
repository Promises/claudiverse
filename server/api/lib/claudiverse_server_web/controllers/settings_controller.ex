defmodule ClaudiverseServerWeb.SettingsController do
  @moduledoc """
  The operator's own settings.

  - `GET /api/settings` — `{auto_restart: {enabled, min_idle_s}, usage_stats:
    {work_path, work_accounts, plans}}`.
  - `PUT /api/settings` `{auto_restart?: {enabled?, min_idle_s?}, usage_stats?:
    {work_path?, work_accounts?, plans?}}` (at least one) — app or super token. 200
    with the settings as they now are; 400 for a bad value (min_idle_s:
    60-86400 s; work_path a non-empty string; work_accounts a list of labels;
    plans a map of label to pro | max | ultra; any null = its default), and
    nothing is changed.

  A fleet's override is on `PATCH /api/fleets/:fleet` (AutoRestart).
  `usage_stats` is UsageStats.Settings.
  """
  use ClaudiverseServerWeb, :controller

  alias ClaudiverseServer.{Accounts, AutoRestart}
  alias ClaudiverseServer.UsageStats.Settings, as: UsageSettings

  def show(conn, _params), do: json(conn, settings(conn.assigns.current_user.id))

  def update(conn, params) do
    user_id = conn.assigns.current_user.id

    cond do
      not Accounts.app_powers?(conn.assigns[:token_context]) ->
        conn |> put_status(:forbidden) |> json(%{error: "changing settings is app-only"})

      not Map.has_key?(params, "auto_restart") and not Map.has_key?(params, "usage_stats") ->
        conn |> put_status(:bad_request) |> json(%{error: "give auto_restart or usage_stats"})

      true ->
        # Both are checked before either is written.
        with {:ok, usage} <- usage_changes(params),
             :ok <- put_auto_restart(user_id, params) do
          if usage, do: UsageSettings.put(user_id, usage)
          json(conn, settings(user_id))
        else
          {:error, message} -> conn |> put_status(:bad_request) |> json(%{error: message})
        end
    end
  end

  defp settings(user_id), do: %{auto_restart: AutoRestart.get(user_id), usage_stats: UsageSettings.get(user_id)}

  defp usage_changes(%{"usage_stats" => attrs}), do: UsageSettings.validate(attrs)
  defp usage_changes(_), do: {:ok, nil}

  defp put_auto_restart(user_id, %{"auto_restart" => attrs}) do
    with {:ok, _} <- AutoRestart.put(user_id, attrs), do: :ok
  end

  defp put_auto_restart(_user_id, _), do: :ok
end
