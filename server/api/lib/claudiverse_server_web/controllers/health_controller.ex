defmodule ClaudiverseServerWeb.HealthController do
  @moduledoc """
  Liveness/readiness probe. Unauthenticated, dependency-light.

  Returns 200 with `{"status":"ok"}` once the app (and therefore the DB pool,
  since migrations run at boot) is up. Used by the container HEALTHCHECK and as
  a smoke-test target for deployments.

  With two copies (blue/green, ClaudiverseServer.Active) it also says which
  copy answered (`node`) and whether it is the live one (`active`).
  `/api/health/active` is the proxy's check: 200 only from the live copy, 503
  from the standby, so the proxy sends traffic to the holder of the lease.
  A copy that runs alone is always active.
  """
  use ClaudiverseServerWeb, :controller

  alias ClaudiverseServer.Active

  def index(conn, _params) do
    json(conn, body(Active.active?()))
  end

  def active(conn, _params) do
    active = Active.active?()
    conn |> put_status(if(active, do: 200, else: 503)) |> json(body(active))
  end

  defp body(active), do: %{status: "ok", node: Active.node_name(), active: active}
end
