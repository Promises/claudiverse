defmodule ClaudiverseServerWeb.UsageStatsWeeklyControllerTest do
  @moduledoc """
  `GET /api/usage/stats` (UsageStats.Weekly) and the `usage_stats` settings
  on `GET/PUT /api/settings` (UsageStats.Settings).
  """
  use ClaudiverseServerWeb.ConnCase, async: false

  import ClaudiverseServer.Fixtures

  alias ClaudiverseServer.{Accounts, Repo}
  alias ClaudiverseServer.UsageStats.Record

  setup do
    {user, api} = user_with_token()
    %{user: user, api: api, app: Accounts.create_user_api_token(user, "app")}
  end

  defp as(token), do: build_conn() |> put_req_header("authorization", "Bearer " <> token)

  @defaults %{
    "work_path" => "/Work",
    "work_accounts" => ["work", "work-2", "api-key-2", "work2-api-key"],
    "plans" => %{"work" => "ultra", "work-2" => "ultra", "personal" => "max", "temporary" => "max"}
  }

  describe "GET /api/usage/stats" do
    test "needs a token; any token reads it", ctx do
      assert build_conn() |> get("/api/usage/stats") |> response(401)

      r = as(ctx.api) |> get("/api/usage/stats") |> json_response(200)

      for key <- ~w(week previous_week settings work_fleets capacity_usd capacity summary who_pays fleets seats accounts other_providers),
          do: assert(Map.has_key?(r, key), key)

      assert r["settings"] == @defaults
    end

    test "web_url says where the web panel is (WEB_URL), or null when it isn't configured", ctx do
      prev = Application.get_env(:claudiverse_server, :web_url)
      on_exit(fn -> Application.put_env(:claudiverse_server, :web_url, prev) end)

      Application.put_env(:claudiverse_server, :web_url, nil)
      assert %{"web_url" => nil} = as(ctx.api) |> get("/api/usage/stats") |> json_response(200)

      Application.put_env(:claudiverse_server, :web_url, "http://panel.example:4080")
      assert %{"web_url" => "http://panel.example:4080"} = as(ctx.api) |> get("/api/usage/stats") |> json_response(200)
    end

    test "any date is its week, Monday to Monday, with the week before; a bad date is a 400", ctx do
      Repo.insert!(%Record{
        user_id: ctx.user.id,
        at: ~U[2026-12-09 10:00:00Z],
        seat: "s",
        provider: "anthropic",
        account: "work",
        status: 200,
        cost_usd: 12.5
      })

      r = as(ctx.api) |> get("/api/usage/stats?week=2026-12-13") |> json_response(200)
      assert %{"start" => "2026-12-07", "end" => "2026-12-14", "partial" => false} = r["week"]
      assert %{"start" => "2026-11-30", "end" => "2026-12-07"} = r["previous_week"]
      assert %{"other_usd" => 12.5, "requests" => 1} = r["summary"]["this"]
      assert [%{"seat" => "s", "this_usd" => 12.5, "previous_usd" => +0.0}] = r["seats"]

      assert %{"error" => "week is a date, YYYY-MM-DD"} =
               as(ctx.api) |> get("/api/usage/stats?week=last-week") |> json_response(400)
    end
  end

  describe "usage_stats settings" do
    test "defaults; an app token changes them; null goes back to the default", ctx do
      assert %{"usage_stats" => @defaults} = as(ctx.api) |> get("/api/settings") |> json_response(200)

      assert %{"error" => "changing settings is app-only"} =
               as(ctx.api) |> put("/api/settings", %{usage_stats: %{work_path: "/Work"}}) |> json_response(403)

      new = %{work_path: " /Work ", work_accounts: ["w1", "w1", "w2"], plans: %{"w1" => "pro"}}

      assert %{"usage_stats" => %{"work_path" => "/Work", "work_accounts" => ["w1", "w2"], "plans" => %{"w1" => "pro"}}} =
               as(ctx.app) |> put("/api/settings", %{usage_stats: new}) |> json_response(200)

      # Settings of the other kind are left as they are, and both keep.
      assert %{"auto_restart" => %{"enabled" => true}, "usage_stats" => %{"work_path" => "/Work"}} =
               as(ctx.app) |> put("/api/settings", %{auto_restart: %{enabled: true}}) |> json_response(200)

      assert %{"usage_stats" => %{"work_path" => "/Work", "work_accounts" => ["w1", "w2"]}} =
               as(ctx.app) |> put("/api/settings", %{usage_stats: %{work_path: nil}}) |> json_response(200)

      assert %{"work_path" => "/Work"} = as(ctx.api) |> get("/api/usage/stats") |> json_response(200) |> Map.fetch!("settings")
    end

    test "a bad value is a 400 and changes nothing, not even a good value beside it", ctx do
      for bad <- [
            %{work_path: ""},
            %{work_path: "   "},
            %{work_path: 7},
            %{work_path: String.duplicate("x", 201)},
            %{work_accounts: "work"},
            %{work_accounts: ["work", ""]},
            %{work_accounts: [1]},
            %{plans: %{"work" => "gold"}},
            %{plans: ["work"]},
            "everything"
          ] do
        assert %{"error" => _} = as(ctx.app) |> put("/api/settings", %{usage_stats: bad}) |> json_response(400)
      end

      assert %{"error" => _} =
               as(ctx.app)
               |> put("/api/settings", %{usage_stats: %{work_path: "/Work"}, auto_restart: %{min_idle_s: 1}})
               |> json_response(400)

      assert %{"error" => _} =
               as(ctx.app)
               |> put("/api/settings", %{usage_stats: %{work_path: ""}, auto_restart: %{enabled: true}})
               |> json_response(400)

      assert %{"usage_stats" => @defaults, "auto_restart" => %{"enabled" => false}} =
               as(ctx.api) |> get("/api/settings") |> json_response(200)

      assert %{"error" => "give auto_restart or usage_stats"} =
               as(ctx.app) |> put("/api/settings", %{}) |> json_response(400)
    end
  end
end
