defmodule ClaudiverseServerWeb.SeatSettingsTest do
  @moduledoc """
  A seat's settings (SeatSettings): GET/PUT /api/seat_settings/:seat, keyed by
  title. Changed by an app token only: a seat's own token must never arm
  accept-all for itself.
  """
  use ClaudiverseServerWeb.ConnCase, async: false

  import ClaudiverseServer.Fixtures

  alias ClaudiverseServer.Accounts

  setup do
    {user, api} = user_with_token()
    %{api: api, app: Accounts.create_user_api_token(user, "app")}
  end

  defp as(token), do: build_conn() |> put_req_header("authorization", "Bearer " <> token)

  test "off by default; an app token turns accept-all on and off, a seat's token is refused",
       ctx do
    assert as(ctx.api) |> get("/api/seat_settings/seat-a") |> json_response(200) == %{
             "title" => "seat-a",
             "accept_all" => false,
             "force_send" => false,
             "keep_online" => false,
             "model_mix" => nil,
             "model_next" => nil
           }

    assert %{"error" => "changing a seat's settings is app-only"} =
             as(ctx.api)
             |> put("/api/seat_settings/seat-a", %{accept_all: true})
             |> json_response(403)

    assert as(ctx.api) |> get("/api/seat_settings/seat-a") |> json_response(200) == %{
             "title" => "seat-a",
             "accept_all" => false,
             "force_send" => false,
             "keep_online" => false,
             "model_mix" => nil,
             "model_next" => nil
           }

    on = %{
      "title" => "seat-a",
      "accept_all" => true,
      "force_send" => false,
      "keep_online" => false,
      "model_mix" => nil,
      "model_next" => nil
    }

    assert as(ctx.app)
           |> put("/api/seat_settings/seat-a", %{accept_all: true})
           |> json_response(200) == on

    assert as(ctx.api) |> get("/api/seat_settings/seat-a") |> json_response(200) == on
    assert as(ctx.api) |> get("/api/seat_settings") |> json_response(200) == %{"seats" => [on]}

    assert as(ctx.app)
           |> put("/api/seat_settings/seat-a", %{accept_all: false})
           |> json_response(200) == %{on | "accept_all" => false}

    assert as(ctx.api) |> get("/api/seat_settings") |> json_response(200) == %{"seats" => []}
  end

  test "keep online: an app token turns it on and off, a seat's token is refused; a slot covers its workers",
       ctx do
    {:ok, user} = Accounts.fetch_user_by_api_token(ctx.app)
    alias ClaudiverseServer.SeatSettings

    assert as(ctx.api)
           |> put("/api/seat_settings/flasher", %{keep_online: true})
           |> json_response(403)

    refute SeatSettings.keep_online?(user.id, "flasher")

    assert %{"keep_online" => true, "accept_all" => false} =
             as(ctx.app)
             |> put("/api/seat_settings/flasher", %{keep_online: true})
             |> json_response(200)

    assert SeatSettings.keep_online?(user.id, "flasher")

    assert %{"seats" => [%{"title" => "flasher", "keep_online" => true}]} =
             as(ctx.api) |> get("/api/seat_settings") |> json_response(200)

    as(ctx.app) |> put("/api/seat_settings/stadia-g1", %{keep_online: true}) |> json_response(200)
    assert SeatSettings.keep_online?(user.id, "stadia-g1-t42")
    refute SeatSettings.keep_online?(user.id, "stadia-g2-t42")

    as(ctx.app) |> put("/api/seat_settings/flasher", %{keep_online: false}) |> json_response(200)
    refute SeatSettings.keep_online?(user.id, "flasher")
  end

  test "accept-all on a runner slot covers its workers (<slot>-t<id>); a worker's own row wins",
       ctx do
    {:ok, user} = Accounts.fetch_user_by_api_token(ctx.app)
    alias ClaudiverseServer.SeatSettings

    refute SeatSettings.accept_all?(user.id, "stadia-v1-t123"),
           "control: off before the slot is armed"

    as(ctx.app) |> put("/api/seat_settings/stadia-v1", %{accept_all: true}) |> json_response(200)

    assert SeatSettings.accept_all?(user.id, "stadia-v1")
    assert SeatSettings.accept_all?(user.id, "stadia-v1-t123")
    assert SeatSettings.accept_all?(user.id, "stadia-v1-t9")
    # Not a worker name, and not another slot's workers.
    refute SeatSettings.accept_all?(user.id, "stadia-v1-tx")
    refute SeatSettings.accept_all?(user.id, "stadia-v1x-t1")
    refute SeatSettings.accept_all?(user.id, "stadia-v2-t123")
    # A worker turned off explicitly stays off.
    as(ctx.app)
    |> put("/api/seat_settings/stadia-v1-t7", %{accept_all: false})
    |> json_response(200)

    refute SeatSettings.accept_all?(user.id, "stadia-v1-t7")
    # The slot turned off disarms its workers.
    as(ctx.app) |> put("/api/seat_settings/stadia-v1", %{accept_all: false}) |> json_response(200)
    refute SeatSettings.accept_all?(user.id, "stadia-v1-t123")
  end

  test "a bad value changes nothing", ctx do
    as(ctx.app) |> put("/api/seat_settings/seat-b", %{accept_all: true}) |> json_response(200)

    for bad <- [%{accept_all: "yes"}, %{accept_all: nil}, %{}] do
      assert %{"error" => _} =
               as(ctx.app) |> put("/api/seat_settings/seat-b", bad) |> json_response(400)
    end

    assert %{"accept_all" => true} =
             as(ctx.api) |> get("/api/seat_settings/seat-b") |> json_response(200)
  end

  describe "model mix (a runner slot's model choice)" do
    test "an app token sets a mix and a one-shot; a seat's token is refused; bad values change nothing",
         ctx do
      assert as(ctx.api)
             |> put("/api/seat_settings/stadia-g1", %{model_mix: %{"default" => 1}})
             |> json_response(403)

      mix = %{"default" => 70, "claude-sonnet-5" => 20, "claude-opus-5-5" => 10}

      assert %{"model_mix" => ^mix, "model_next" => "claude-opus-5-5"} =
               as(ctx.app)
               |> put("/api/seat_settings/stadia-g1", %{
                 model_mix: mix,
                 model_next: "claude-opus-5-5"
               })
               |> json_response(200)

      assert [%{"title" => "stadia-g1", "model_mix" => ^mix}] =
               as(ctx.api) |> get("/api/seat_settings") |> json_response(200) |> Map.get("seats")

      for bad <- [
            %{model_mix: %{"gpt-6" => 1}},
            %{model_mix: %{"default" => -1}},
            %{model_mix: %{"default" => 0}},
            %{model_mix: %{"default" => 1.5}},
            %{model_mix: %{}},
            %{model_mix: "glm-5.3"},
            %{model_next: "opus"}
          ] do
        assert %{"error" => _} =
                 as(ctx.app) |> put("/api/seat_settings/stadia-g1", bad) |> json_response(400)
      end

      assert %{"model_mix" => ^mix} =
               as(ctx.api) |> get("/api/seat_settings/stadia-g1") |> json_response(200)

      assert %{"model_mix" => nil, "model_next" => nil} =
               as(ctx.app)
               |> put("/api/seat_settings/stadia-g1", %{model_mix: nil, model_next: nil})
               |> json_response(200)
    end

    test "pick_model: the one-shot first and once, then the mix by weight, \"default\" is the slot's own model",
         ctx do
      {:ok, user} = Accounts.fetch_user_by_api_token(ctx.app)
      alias ClaudiverseServer.SeatSettings

      # No row: the slot's default, through the endpoint a runner calls with its seat token.
      assert %{"model" => "glm-5.3", "via" => "default"} =
               as(ctx.api)
               |> post("/api/seat_settings/stadia-g1/pick_model", %{default: "glm-5.3"})
               |> json_response(200)

      as(ctx.app)
      |> put("/api/seat_settings/stadia-g1", %{
        model_mix: %{"default" => 70, "claude-sonnet-5" => 20, "claude-opus-5-5" => 10},
        model_next: "claude-opus-5-5"
      })
      |> json_response(200)

      assert %{"model" => "claude-opus-5-5", "via" => "next"} =
               as(ctx.api)
               |> post("/api/seat_settings/stadia-g1/pick_model", %{default: "glm-5.3"})
               |> json_response(200)

      # A Muse model (Meta, OpenCode Go) is a valid one-shot too; a made-up family is not.
      as(ctx.app) |> put("/api/seat_settings/stadia-g1", %{model_next: "muse-ember-1.1-free"}) |> json_response(200)
      assert %{"model" => "muse-ember-1.1-free", "via" => "next"} =
               as(ctx.api) |> post("/api/seat_settings/stadia-g1/pick_model", %{default: "glm-5.3"}) |> json_response(200)
      assert as(ctx.app) |> put("/api/seat_settings/stadia-g1", %{model_next: "gpt-6-luna"}) |> json_response(400)

      assert SeatSettings.get(user.id, "stadia-g1").model_next == nil

      # Sorted by model: claude-opus-5-5 1..10, claude-sonnet-5 11..30, default 31..100.
      assert {"claude-opus-5-5", "mix"} =
               SeatSettings.pick_model(user.id, "stadia-g1", "glm-5.3", fn 100 -> 10 end)

      assert {"claude-sonnet-5", "mix"} =
               SeatSettings.pick_model(user.id, "stadia-g1", "glm-5.3", fn 100 -> 11 end)

      assert {"claude-sonnet-5", "mix"} =
               SeatSettings.pick_model(user.id, "stadia-g1", "glm-5.3", fn 100 -> 30 end)

      assert {"glm-5.3", "mix"} =
               SeatSettings.pick_model(user.id, "stadia-g1", "glm-5.3", fn 100 -> 31 end)

      assert {nil, "mix"} = SeatSettings.pick_model(user.id, "stadia-g1", nil, fn 100 -> 100 end)

      # A real draw lands in proportion (a loose band: 2,000 draws).
      counts =
        Enum.frequencies(
          for _ <- 1..2000, do: elem(SeatSettings.pick_model(user.id, "stadia-g1", "glm-5.3"), 0)
        )

      assert counts["glm-5.3"] in 1250..1550
      assert counts["claude-sonnet-5"] in 300..500
      assert counts["claude-opus-5-5"] in 120..280
    end

    test "a zero weight is never drawn", ctx do
      {:ok, user} = Accounts.fetch_user_by_api_token(ctx.app)

      as(ctx.app)
      |> put("/api/seat_settings/stadia-v1", %{
        model_mix: %{"default" => 0, "claude-sonnet-5" => 3}
      })
      |> json_response(200)

      assert Enum.all?(1..200, fn _ ->
               ClaudiverseServer.SeatSettings.pick_model(
                 user.id,
                 "stadia-v1",
                 "deepseek-v4.1-flash"
               ) == {"claude-sonnet-5", "mix"}
             end)
    end
  end
end
