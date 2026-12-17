defmodule ClaudiverseServerWeb.RebootController do
  @moduledoc """
  Safe reboot of a machine (Reboots). APP OR SUPER TOKEN ONLY: every seat
  carries the shared api token, and these start and write down every seat on
  a machine.

  - `POST /api/hosts/:host/prepare_reboot`: the machine writes down every seat
    and runner slot it runs; after the reboot its agent reopens them by
    itself. 200 the list's summary: `{kind, taken_at, checked_at, boot_time,
    seats: [{title, busy, dir, session_id, mode, fleet, origin, profile_id,
    terminal, argv, env, dropped}], runners: [{slot, tmux, cwd, env}],
    excluded: [{title, reason}], workers, others}` (argv and env are names).
  - `GET /api/hosts/:host/reboot`: what the machine reports: 200 `{host,
    online, reboot}`, `reboot` = `{recoverable, prepared, last_reopen,
    reopening}` (each null or an object; null altogether from an agent before
    0.23). `recoverable` is a list an unexpected reboot left: `{kind,
    taken_at, checked_at, boot_time, seats: [{title, busy}], runners:
    [{slot}], busy}`.
  - `POST /api/hosts/:host/reopen_seats`: reopen the recoverable list. 202
    `{reopen_id}` at once; the outcome as "host_reopen" on operator:events,
    `result` = `{id, kind, taken_at, reopened_at, seats: [{title, session_id,
    busy, resumed, outcome: started|skipped|failed, code, reason}], runners:
    [{slot, tmux, outcome, code, reason}], counts}`. 404 when the machine
    offers nothing, 409 while a reopen of it runs.

  An offline machine is 504; an agent that refuses, its code as HTTP.
  """
  use ClaudiverseServerWeb, :controller

  alias ClaudiverseServer.{Accounts, Reboots}

  def prepare(conn, %{"host" => host}) do
    with :ok <- app_only(conn) do
      case Reboots.prepare(conn.assigns.current_user.id, host) do
        {:ok, summary} -> json(conn, summary)
        {:error, :old_agent} -> conn |> put_status(:conflict) |> json(%{error: "#{host}'s host agent cannot prepare a reboot (it needs 0.23); update it"})
        {:error, :offline} -> conn |> put_status(:gateway_timeout) |> json(%{error: "host #{host} is offline"})
        {:error, :timeout} -> conn |> put_status(:gateway_timeout) |> json(%{error: "host #{host} did not answer"})
        {:error, code, message} -> conn |> put_status(:bad_gateway) |> json(%{error: message, code: code})
      end
    end
  end

  def show(conn, %{"host" => host}) do
    with :ok <- app_only(conn) do
      case Reboots.status(conn.assigns.current_user.id, host) do
        {:ok, reboot} -> json(conn, %{host: host, online: true, reboot: reboot})
        {:error, :offline} -> json(conn, %{host: host, online: false, reboot: nil})
      end
    end
  end

  def reopen(conn, %{"host" => host}) do
    with :ok <- app_only(conn) do
      case Reboots.reopen(conn.assigns.current_user.id, host) do
        {:ok, id} -> conn |> put_status(:accepted) |> json(%{reopen_id: id})
        {:error, :offline} -> conn |> put_status(:gateway_timeout) |> json(%{error: "host #{host} is offline"})
        {:error, :nothing} -> conn |> put_status(:not_found) |> json(%{error: "#{host} has no seats to reopen"})
        {:error, :reopening} -> conn |> put_status(:conflict) |> json(%{error: "#{host} is reopening its seats already"})
        {:error, :timeout} -> conn |> put_status(:gateway_timeout) |> json(%{error: "the reopen of #{host} did not start"})
      end
    end
  end

  defp app_only(conn) do
    if Accounts.app_powers?(conn.assigns[:token_context]),
      do: :ok,
      else: conn |> put_status(:forbidden) |> json(%{error: "rebooting machines is app-only"})
  end
end
