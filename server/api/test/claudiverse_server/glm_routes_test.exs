defmodule ClaudiverseServer.Proxy.GlmRoutesTest do
  @moduledoc """
  Proxy.GlmRoutes' rules, from samples written directly: the size limit moves
  only on repeated, consistent evidence; a seed holds until a success above it;
  the estimate follows the seat's last request.
  """
  use ClaudiverseServer.DataCase, async: false

  alias ClaudiverseServer.Proxy.GlmRoutes
  alias ClaudiverseServer.Proxy.GlmRoutes.Sample

  setup do
    prev = Application.get_env(:claudiverse_server, :glm_route_seeds)
    Application.put_env(:claudiverse_server, :glm_route_seeds, %{{"opencode-go", "glm-5.3"} => 530_000})

    on_exit(fn ->
      if prev, do: Application.put_env(:claudiverse_server, :glm_route_seeds, prev), else: Application.delete_env(:claudiverse_server, :glm_route_seeds)
    end)

    GlmRoutes.reset()
    :ok
  end

  defp sample!(provider, outcome, size, opts \\ []) do
    at = DateTime.utc_now() |> DateTime.add(Keyword.get(opts, :ago_s, 0), :second) |> DateTime.truncate(:second)
    {est, prompt} = if outcome == "ok", do: {size, size}, else: {size, nil}

    Repo.insert!(%Sample{provider: provider, model: "glm-5.3", outcome: outcome, est_tokens: est, prompt_tokens: prompt,
                         seat: Keyword.get(opts, :seat, "s1"), inserted_at: at})
  end

  defp floors do
    GlmRoutes.invalidate()
    GlmRoutes.floors()
  end

  test "with no samples, the seed is the limit; providers without one have none" do
    assert floors() == %{{"opencode-go", "glm-5.3"} => 530_000}
    refute GlmRoutes.too_big?(floors(), "zai", "glm-5.3[1m]", 900_000)
    assert GlmRoutes.too_big?(floors(), "opencode-go", "glm-5.3[1m]", 600_000)
  end

  test "a success above the seed shows it wrong: no limit" do
    sample!("opencode-go", "ok", 600_000)
    assert floors() == %{}
  end

  test "one failure never sets a limit; a second, from another seat or minute, does: the second smallest" do
    sample!("zai", "no_first_byte", 900_000, seat: "a")
    assert Map.get(floors(), {"zai", "glm-5.3"}) == nil

    sample!("zai", "no_first_byte", 800_000, seat: "b")
    assert Map.get(floors(), {"zai", "glm-5.3"}) == 900_000
  end

  test "one seat's failures in the same minute (a request and its own retry) count once" do
    sample!("zai", "invalid", 800_000, seat: "a")
    sample!("zai", "invalid", 800_000, seat: "a")
    assert Map.get(floors(), {"zai", "glm-5.3"}) == nil

    # Control: the same two a minute and more apart are two events.
    sample!("zai", "invalid", 820_000, seat: "a", ago_s: -120)
    assert Map.get(floors(), {"zai", "glm-5.3"}) == 820_000
  end

  test "failures at or below a size the provider served are noise, not a limit" do
    sample!("zai", "ok", 700_000)
    sample!("zai", "no_first_byte", 650_000, seat: "a")
    sample!("zai", "no_first_byte", 690_000, seat: "b")
    assert Map.get(floors(), {"zai", "glm-5.3"}) == nil
  end

  test "learned evidence replaces the seed" do
    sample!("opencode-go", "invalid", 480_000, seat: "a")
    sample!("opencode-go", "no_first_byte", 500_000, seat: "b")
    assert Map.get(floors(), {"opencode-go", "glm-5.3"}) == 500_000
  end

  test "samples older than 14 days count for nothing" do
    sample!("opencode-go", "ok", 600_000, ago_s: -15 * 86_400)
    assert Map.get(floors(), {"opencode-go", "glm-5.3"}) == 530_000
  end

  test "the estimate scales the body by the seat's last answered request, else bytes / 6" do
    assert GlmRoutes.estimate("fresh", 600_000) == 100_000

    GlmRoutes.record(%{provider: "zai", model: "glm-5.3", seat: "s1", outcome: "ok", prompt_tokens: 200_000, body_bytes: 1_000_000})
    GlmRoutes.flush()
    assert GlmRoutes.estimate("s1", 1_100_000) == 220_000
    assert GlmRoutes.estimate("fresh", 600_000) == 100_000
  end

  test "after a restart (cache empty), the seat's last answered sample in the table sets the estimate" do
    Repo.insert!(%Sample{provider: "zai", model: "glm-5.3", outcome: "ok", seat: "flasher", prompt_tokens: 531_000, body_bytes: 2_070_000,
                         inserted_at: DateTime.truncate(DateTime.utc_now(), :second)})
    GlmRoutes.reset()
    # ~3.9 bytes per token, not 6.
    assert GlmRoutes.estimate("flasher", 2_070_000) == 531_000
    assert GlmRoutes.estimate("nobody", 2_070_000) == 345_000
  end

  test "the first-byte deadline grows with the prompt, capped at 5 minutes" do
    assert GlmRoutes.first_byte_ms(10_000) == 90_000
    assert GlmRoutes.first_byte_ms(500_000) == 150_000
    assert GlmRoutes.first_byte_ms(5_000_000) == 300_000
  end
end
