defmodule ClaudiverseServerWeb.SettingsController do
  @moduledoc """
  The operator's own settings.

  - `GET /api/settings` — `{auto_restart: {enabled, min_idle_s}}`.
  - `PUT /api/settings` `{auto_restart: {enabled?, min_idle_s?}}` — app or
    super token. 200 with the settings as they now are; 400 for a bad value
    (min_idle_s: 60-86400 s), and nothing is changed.

  A fleet's override is on `PATCH /api/fleets/:fleet` (AutoRestart).
  """
  use ClaudiverseServerWeb, :controller

  alias ClaudiverseServer.{Accounts, AutoRestart}

  def show(conn, _params), do: json(conn, %{auto_restart: AutoRestart.get(conn.assigns.current_user.id)})

  def update(conn, params) do
    user_id = conn.assigns.current_user.id

    cond do
      not Accounts.app_powers?(conn.assigns[:token_context]) ->
        conn |> put_status(:forbidden) |> json(%{error: "changing settings is app-only"})

      not Map.has_key?(params, "auto_restart") ->
        conn |> put_status(:bad_request) |> json(%{error: "give auto_restart"})

      true ->
        case AutoRestart.put(user_id, params["auto_restart"]) do
          {:ok, setting} -> json(conn, %{auto_restart: setting})
          {:error, message} -> conn |> put_status(:bad_request) |> json(%{error: message})
        end
    end
  end
end
