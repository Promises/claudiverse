defmodule ClaudiverseServerWeb.PaceAuthTest do
  @moduledoc """
  POST /api/anthropic_auths/:id/pace: the operator paces an account to a
  weekly percent by each reset (AnthropicAuths.Pacing, 2026-12-02). App or
  super token only, like /preferred.
  """
  # Not async: SQLite has one writer (see anthropic_auth_last_resort_test).
  use ClaudiverseServerWeb.ConnCase, async: false

  import ClaudiverseServer.Fixtures

  alias ClaudiverseServer.{Accounts, Repo}
  alias ClaudiverseServer.AnthropicAuths.AnthropicAuth

  setup do
    {user, api} = user_with_token()
    app = Accounts.create_user_api_token(user, "app")
    work = Repo.insert!(%AnthropicAuth{label: "work", priority: 30, status: "available"})

    key =
      Repo.insert!(%AnthropicAuth{
        label: "api-key-1",
        kind: "api_key",
        priority: 11,
        status: "available"
      })

    # Setting a target nudges the usage poller, which reads the pool.
    if poller = Process.whereis(ClaudiverseServer.AnthropicAuths.UsagePoller) do
      Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), poller)
      on_exit(fn -> :sys.get_state(poller) end)
    end

    %{api: api, app: app, work: work, key: key}
  end

  defp as(token), do: build_conn() |> put_req_header("authorization", "Bearer " <> token)

  test "the app sets a target and stops pacing; the listing shows it", ctx do
    %{"auth" => a} =
      as(ctx.app)
      |> post("/api/anthropic_auths/#{ctx.work.id}/pace", %{target: 97})
      |> json_response(200)

    assert a["pace_target"] == 97 and a["pace_promoted_at"] == nil

    listed = as(ctx.app) |> get("/api/anthropic_auths") |> json_response(200)
    auths = listed["auths"] || listed["anthropic_auths"] || listed
    assert Enum.find(auths, &(&1["label"] == "work"))["pace_target"] == 97

    %{"auth" => a} =
      as(ctx.app)
      |> post("/api/anthropic_auths/#{ctx.work.id}/pace", %{target: nil})
      |> json_response(200)

    assert a["pace_target"] == nil
  end

  test "a seat's token may not pace; an API key and a bad target are refused", ctx do
    assert as(ctx.api)
           |> post("/api/anthropic_auths/#{ctx.work.id}/pace", %{target: 97})
           |> json_response(403)

    assert %{"error" => "api-key-1 is an API key" <> _} =
             as(ctx.app)
             |> post("/api/anthropic_auths/#{ctx.key.id}/pace", %{target: 97})
             |> json_response(400)

    assert as(ctx.app)
           |> post("/api/anthropic_auths/#{ctx.work.id}/pace", %{target: 150})
           |> json_response(400)

    assert %{"error" => "target is required" <> _} =
             as(ctx.app)
             |> post("/api/anthropic_auths/#{ctx.work.id}/pace", %{})
             |> json_response(400)

    assert Repo.reload!(ctx.work).pace_target == nil
  end
end
