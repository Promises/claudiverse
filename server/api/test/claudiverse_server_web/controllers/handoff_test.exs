defmodule ClaudiverseServerWeb.HandoffTest do
  @moduledoc """
  The operator's handoff editor (the web panel): the light list
  (GET /api/forum/handoffs?q=&summary=1) and the app-only edit
  (PUT /api/forum/handoff/:role) with its version check. A seat's own
  handoff/set is unchanged.
  """
  use ClaudiverseServerWeb.ConnCase, async: false

  import ClaudiverseServer.Fixtures

  alias ClaudiverseServer.Accounts

  setup do
    {user, api} = user_with_token()
    %{api: api, app: Accounts.create_user_api_token(user, "app")}
  end

  defp as(token), do: build_conn() |> put_req_header("authorization", "Bearer " <> token)
  defp seat_set(ctx, role, body), do: as(ctx.api) |> post("/api/forum/handoff/set", %{self: role, body: body}) |> json_response(200)

  test "the list: q keeps matching roles, summary sends size and first line instead of the body", ctx do
    seat_set(ctx, "ipsum-w5", "## State\nlong body")
    seat_set(ctx, "lorem-w1", "other")

    assert %{"handoffs" => [%{"role" => "ipsum-w5", "version" => 1, "size" => 18, "first_line" => "## State"} = h]} =
             as(ctx.api) |> get("/api/forum/handoffs?q=PE-&summary=1") |> json_response(200)

    refute Map.has_key?(h, "body")
    assert length(json_response(as(ctx.api) |> get("/api/forum/handoffs"), 200)["handoffs"]) == 2, "no params: as before"
  end

  test "an app token edits any role's handoff; a seat's token is refused", ctx do
    seat_set(ctx, "wc3-re", "v1 by the seat")

    assert %{"error" => "editing a handoff is app-only"} =
             as(ctx.api) |> put("/api/forum/handoff/wc3-re", %{body: "x", if_version: 1}) |> json_response(403)

    assert %{"handoff" => %{"version" => 2, "body" => "edited"}} =
             as(ctx.app) |> put("/api/forum/handoff/wc3-re", %{body: "edited", if_version: 1}) |> json_response(200)

    assert %{"history" => [%{"version" => 2}, %{"version" => 1, "body" => "v1 by the seat"}]} =
             as(ctx.api) |> get("/api/forum/handoff/wc3-re?history=5") |> json_response(200)
  end

  test "an edit over a version the seat has since replaced is refused, and nothing is written", ctx do
    seat_set(ctx, "ipsum-admin", "v1")
    seat_set(ctx, "ipsum-admin", "v2, saved while the operator edited v1")

    assert %{"error" => "the handoff changed while you edited it", "handoff" => %{"version" => 2}} =
             as(ctx.app) |> put("/api/forum/handoff/ipsum-admin", %{body: "operator's edit of v1", if_version: 1}) |> json_response(409)

    assert %{"handoff" => %{"version" => 2, "body" => "v2, saved while the operator edited v1"}} =
             as(ctx.api) |> get("/api/forum/handoff/ipsum-admin") |> json_response(200)
  end

  test "if_version 0 creates a handoff for a role that has none, and only then", ctx do
    assert %{"handoff" => %{"version" => 1}} =
             as(ctx.app) |> put("/api/forum/handoff/new-seat", %{body: "first", if_version: 0}) |> json_response(200)

    assert %{"error" => _} = as(ctx.app) |> put("/api/forum/handoff/new-seat", %{body: "again", if_version: 0}) |> json_response(409)
  end
end
