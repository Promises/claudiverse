defmodule ClaudiverseServer.Zai.QuotaPoller do
  @moduledoc """
  Reads every stored Z.ai key's quota every @every_ms (Zai.check/1), so the
  apps show it current. Live-only (ClaudiverseServer.Active): one copy polls.
  Reading the quota costs no quota.
  """
  use GenServer
  require Logger

  @every_ms 5 * 60_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    # Off in tests: a tick reads whatever keys a test has in its sandbox, and
    # once that test has put :zai_api_url back it would check them against
    # the real Z.ai (it did, 2026-11-12). Tests call Zai.check/1 by hand.
    if enabled?(), do: Process.send_after(self(), :tick, 5_000)
    {:ok, %{}}
  end

  defp enabled?, do: Keyword.get(Application.get_env(:claudiverse_server, __MODULE__, []), :enabled, true)

  @impl true
  def handle_info(:tick, state) do
    for k <- ClaudiverseServer.Zai.list_all() do
      case ClaudiverseServer.Zai.check(k) do
        {:ok, %{status: "error", last_error: why}} -> Logger.warning("[zai] #{k.label}: #{why}")
        _ -> :ok
      end
    end

    Process.send_after(self(), :tick, Application.get_env(:claudiverse_server, :zai_poll_ms, @every_ms))
    {:noreply, state}
  end
end
