defmodule ClaudiverseServerWeb.AutoRestartSettingsTest do
  @moduledoc """
  The operator's auto-restart setting (AutoRestart): GET/PUT /api/settings,
  and a fleet's override on GET/PATCH /api/fleets. Changed by an app token only.
  """
  use ClaudiverseServerWeb.ConnCase, async: false

  import ClaudiverseServer.Fixtures

  alias ClaudiverseServer.Accounts

  setup do
    {user, api} = user_with_token()
    %{user: user, api: api, app: Accounts.create_user_api_token(user, "app")}
  end

  defp as(token), do: build_conn() |> put_req_header("authorization", "Bearer " <> token)
  defp fleet(ctx, name), do: as(ctx.api) |> get("/api/fleets") |> json_response(200) |> Map.fetch!("fleets") |> Enum.find(&(&1["fleet"] == name))

  test "off by default; an app token turns it on, any other is refused, and a bad value changes nothing", ctx do
    off = %{"auto_restart" => %{"enabled" => false, "min_idle_s" => 300}}
    assert as(ctx.api) |> get("/api/settings") |> json_response(200) |> Map.take(["auto_restart"]) == off

    assert %{"error" => "changing settings is app-only"} =
             as(ctx.api) |> put("/api/settings", %{auto_restart: %{enabled: true}}) |> json_response(403)

    on = %{"auto_restart" => %{"enabled" => true, "min_idle_s" => 300}}
    assert as(ctx.app) |> put("/api/settings", %{auto_restart: %{enabled: true}}) |> json_response(200) |> Map.take(["auto_restart"]) == on

    for bad <- [%{min_idle_s: 30}, %{min_idle_s: "600"}, %{enabled: "yes"}, %{enabled: nil}] do
      assert %{"error" => _} = as(ctx.app) |> put("/api/settings", %{auto_restart: bad}) |> json_response(400)
    end

    assert as(ctx.api) |> get("/api/settings") |> json_response(200) |> Map.take(["auto_restart"]) == on
    assert %{"auto_restart" => %{"min_idle_s" => 900, "enabled" => true}} =
             as(ctx.app) |> put("/api/settings", %{auto_restart: %{min_idle_s: 900}}) |> json_response(200)
  end

  test "a fleet's override, with its fields inheriting, shown with what applies; cleared with null", ctx do
    as(ctx.app) |> put("/api/settings", %{auto_restart: %{min_idle_s: 600}}) |> json_response(200)

    assert %{"error" => "changing a fleet is app-only"} =
             as(ctx.api) |> patch("/api/fleets/pe", %{auto_restart: %{enabled: true}}) |> json_response(403)

    r = as(ctx.app) |> patch("/api/fleets/pe", %{auto_restart: %{enabled: true}}) |> json_response(200)
    assert r == %{"fleet" => "ipsum-fleet", "paused" => false, "auto_restart" => %{"enabled" => true, "min_idle_s" => nil},
                  "auto_restart_effective" => %{"enabled" => true, "min_idle_s" => 600}}
    assert Map.take(fleet(ctx, "ipsum-fleet"), ["auto_restart", "auto_restart_effective"]) == Map.take(r, ["auto_restart", "auto_restart_effective"])

    # paused alone leaves the override; a bad override changes nothing at all.
    assert %{"paused" => true, "auto_restart" => %{"enabled" => true}} = as(ctx.app) |> patch("/api/fleets/pe", %{paused: true}) |> json_response(200)
    assert %{"error" => _} = as(ctx.app) |> patch("/api/fleets/pe", %{paused: false, auto_restart: %{min_idle_s: 5}}) |> json_response(400)
    assert %{"paused" => true} = fleet(ctx, "ipsum-fleet")

    assert %{"auto_restart" => nil, "auto_restart_effective" => %{"enabled" => false, "min_idle_s" => 600}} =
             as(ctx.app) |> patch("/api/fleets/pe", %{auto_restart: nil}) |> json_response(200)

    assert %{"error" => "give paused or auto_restart"} = as(ctx.app) |> patch("/api/fleets/pe", %{}) |> json_response(400)
  end
end
