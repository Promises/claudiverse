defmodule ClaudiverseServerWeb.NodeInfo do
  @moduledoc """
  Which server copy a socket is on, and whether it is the live one: in every
  session/operator join reply, and the answer to a "whoami" push on those
  topics. The apps compare it with /api/health's live node (on a fresh
  connection) and reconnect when they differ.

  MEASURED 2026-11-05: WUD recreated the proxy at 04:00Z. In its first second
  a fresh Caddy counts both copies as healthy and `lb_policy first` picks
  server-blue, the standby. The Mac app's socket reconnected then and stayed
  on blue for five hours, with empty transcripts. An HTTP health check could
  not see that: it runs on a different connection, which reaches green.
  """
  alias ClaudiverseServer.Active

  @doc "%{node: \"green\" | \"blue\" | nil (a copy running alone), active: bool}"
  def reply, do: %{node: Active.node_name(), active: Active.active?()}
end
