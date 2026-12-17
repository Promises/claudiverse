defmodule ClaudiverseServerWeb.SeatSettingsController do
  @moduledoc """
  The operator's per-seat settings (SeatSettings).

  - `GET /api/seat_settings` — `{seats: [{title, accept_all, force_send, keep_online}]}`,
    the seats with a setting on.
  - `GET /api/seat_settings/:seat` — `{title, accept_all, force_send, keep_online}`.
  - `PUT /api/seat_settings/:seat` `{accept_all?: bool, force_send?: bool, keep_online?: bool}` —
    app or super token only: a seat's own token can never arm its own. 200
    with the settings as they now are; 400 for a bad value, and nothing is
    changed. A setting not given is left as it is. Also `model_mix` (a map of
    model id or "default" to a whole weight, or null) and `model_next` (a
    model id or "default", or null): a runner slot's model choice.
  - `POST /api/seat_settings/:seat/pick_model` `{default: "glm-5.3" | null}` —
    the runner slot asks at each claim which model its task runs on:
    `{model, via}` (SeatSettings.pick_model/4). Any of the user's tokens: the
    runner holds a seat's. It consumes a `model_next`.
  """
  use ClaudiverseServerWeb, :controller

  require Logger

  alias ClaudiverseServer.{Accounts, SeatSettings}

  def index(conn, _params),
    do: json(conn, %{seats: SeatSettings.list(conn.assigns.current_user.id)})

  def show(conn, %{"seat" => seat}),
    do: json(conn, SeatSettings.get(conn.assigns.current_user.id, seat))

  def update(conn, %{"seat" => seat} = params) do
    if Accounts.app_powers?(conn.assigns[:token_context]) do
      case SeatSettings.put(
             conn.assigns.current_user.id,
             seat,
             Map.take(params, [
               "accept_all",
               "force_send",
               "keep_online",
               "model_mix",
               "model_next"
             ])
           ) do
        {:ok, setting} ->
          Logger.warning(
            "[seat_settings] #{seat}: accept_all #{on(setting.accept_all)}, force_send #{on(setting.force_send)}, keep_online #{on(setting.keep_online)}, " <>
              "model_mix #{inspect(setting.model_mix)}, model_next #{inspect(setting.model_next)}"
          )

          json(conn, setting)

        {:error, message} ->
          conn |> put_status(:bad_request) |> json(%{error: message})
      end
    else
      conn |> put_status(:forbidden) |> json(%{error: "changing a seat's settings is app-only"})
    end
  end

  def pick_model(conn, %{"seat" => seat} = params) do
    default = if is_binary(params["default"]) and params["default"] != "", do: params["default"]
    {model, via} = SeatSettings.pick_model(conn.assigns.current_user.id, seat, default)

    if via != "default",
      do:
        Logger.info(
          "[seat_settings] #{seat}: next task on #{model || "(binary default)"} (#{via})"
        )

    json(conn, %{model: model, via: via})
  end

  defp on(true), do: "ON"
  defp on(_), do: "off"
end
