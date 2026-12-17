defmodule ClaudiverseServerWeb.ProxyFreebuffLeaseTest do
  @moduledoc """
  The lease side: a freebuff credential serves its models, is chosen for a
  fb- model, and a strike marks it spent for the day (ZaiKeys.spent), the
  same machinery a GLM 429 rides. The shim is a local stub answering the
  measured shapes (the real one is deploy/fbshim5.py).
  """
  use ClaudiverseServerWeb.ConnCase, async: false
  alias ClaudiverseServer.Proxy.Glm
  alias ClaudiverseServer.Zai
  alias ClaudiverseServer.Proxy.Freebuff

  @bundle ~s({"account":"freebuff-a","token":"opaque-token-36","user_id":"u1","device_key":{"privateKey":"MC4CAQAw","registrations":{"https://www.codebuff.com user:u1":"keyid"}}})

  # A stub shim on an ephemeral port: /v1/models (bundle-checked), /v1/messages
  # (403 strike for STRIKE ME, else 200 Anthropic Messages).
  # A Bandit stub answering the shim's measured shapes (the same harness the
  # GLM tests use).
  defmodule Shim do
    @moduledoc false
    def init(opts), do: opts

    def call(conn, bundle) do
      creds = Plug.Conn.get_req_header(conn, "x-fb-creds")

      cond do
        conn.request_path == "/v1/models" and creds == [bundle] ->
          Plug.Conn.resp(conn, 200,
            ~s({"object":"list","data":[{"id":"fb-deepseek-v41-flash-fast"},{"id":"fb-glm-55"}]}))
          |> Plug.Conn.send_resp()

        conn.request_path == "/v1/models" ->
          Plug.Conn.resp(conn, 401, ~s({"error":"no credentials"})) |> Plug.Conn.send_resp()

        conn.request_path == "/v1/messages" and creds == [bundle] ->
          body =
            case Plug.Conn.read_body(conn) do
              {b, _} -> b
              {:ok, b, _} -> b
            end

          if body =~ "STRIKE ME" do
            Plug.Conn.resp(conn, 403,
              ~s({"error":"prompt_policy_refused","strike":2,"ceiling":2}))
            |> Plug.Conn.send_resp()
          else
            model = Jason.decode!(body)["model"]

            Plug.Conn.resp(conn, 200,
              ~s({"id":"msg_1","type":"message","role":"assistant","model":"#{model}","content":[{"type":"text","text":"shim says hi"}],"stop_reason":"end_turn","usage":{"input_tokens":10,"output_tokens":4}})
            )
            |> Plug.Conn.send_resp()
          end

        true ->
          Plug.Conn.resp(conn, 401, ~s({"error":"no credentials"})) |> Plug.Conn.send_resp()
      end
    end
  end

  defp start_shim(bundle) do
    {:ok, up} = Bandit.start_link(plug: {Shim, bundle}, port: 0, ip: :loopback, startup_log: false)
    {:ok, {_, port}} = ThousandIsland.listener_info(up)
    "http://127.0.0.1:#{port}"
  end

  test "a fb- model is served through the credential, and a strike spends it for the day" do
    url = start_shim(@bundle)
    Application.put_env(:claudiverse_server, :freebuff_shim_url, url)
    on_exit(fn -> Application.delete_env(:claudiverse_server, :freebuff_shim_url) end)

    {user, _token} = ClaudiverseServer.Fixtures.user_with_token()
    # A seat whose fleet the credential names (fleet-limited credentials serve
    # only a seat whose fleet is KNOWN and in the list).
    ClaudiverseServer.Repo.insert!(%ClaudiverseServer.Sessions.Session{
      user_id: user.id, title: "stadia-v1-t9001", fleet: "stadia-fw"
    })
    assert {:ok, k} = Zai.add_freebuff(user.id, "freebuff-test", @bundle, fleets: ["stadia-fw"])
    assert k.models == ["fb-deepseek-v41-flash-fast", "fb-glm-55"]

    # The lease picks it for a fb- model.
    assert {:ok, lease} = zaikeys_lease(user.id, "fb-deepseek-v41-flash-fast")
    assert lease.provider == "freebuff"
    assert lease.label == "freebuff-test"

    # ask: a plain request answers; a strike answers 403 and is one.
    req = %{"model" => "fb-deepseek-v41-flash-fast",
            "max_tokens" => 16,
            "messages" => [%{"role" => "user", "content" => "hi"}]}
    assert {:ok, %{status: 200, body: raw}} = Freebuff.ask(lease, req, "fb-deepseek-v41-flash-fast")
    assert raw =~ "shim says hi"

    strike_req = put_in(req, ["messages", Access.at(0), "content"], "STRIKE ME")
    assert {:ok, %{status: 403, body: sraw}} = Freebuff.ask(lease, strike_req, "fb-deepseek-v41-flash-fast")
    assert Freebuff.strike?(403, sraw)

    # The GLM matcher: a fb- body is a GLM request (the plug routes it here).
    assert Glm.model("/v1/messages", Jason.encode!(req)) == "fb-deepseek-v41-flash-fast"

    # A strike spends the credential for the day through the same machinery
    # a GLM 429 rides: the spent call itself answers that nothing is left,
    # and the next lease finds the same spent window.
    assert {:error, {:spent, %{provider: "freebuff", window: "day", label: "freebuff-test"}}} =
             zaikeys_spent_day(user.id, k.id)

    assert {:error, {:spent, %{provider: "freebuff", window: "day", label: "freebuff-test"}}} =
             zaikeys_lease(user.id, "fb-deepseek-v41-flash-fast")
  end

  test "a mapped seat model reaches freebuff, for stadia runner workers only" do
    url = start_shim(@bundle)
    Application.put_env(:claudiverse_server, :freebuff_shim_url, url)
    on_exit(fn -> Application.delete_env(:claudiverse_server, :freebuff_shim_url) end)

    {user, _token} = ClaudiverseServer.Fixtures.user_with_token()

    for {title, fleet} <- [{"stadia-v1-t9001", "stadia-fw"}, {"stadia-orch", "stadia-fw"}, {"vm-mgmt-t42", "META"}],
        do: ClaudiverseServer.Repo.insert!(%ClaudiverseServer.Sessions.Session{user_id: user.id, title: title, fleet: fleet})

    # The stub lists fb-deepseek-v41-flash-fast and fb-glm-55; give the account
    # the alias the mapping targets, as the real shim lists it.
    assert {:ok, k} = Zai.add_freebuff(user.id, "freebuff-map", @bundle, fleets: ["stadia-fw"])
    ClaudiverseServer.Repo.update!(Ecto.Changeset.change(k, models: k.models ++ ["fb-deepseek-v41-flash"]))
    ClaudiverseServer.Proxy.ZaiKeys.reset()

    lease = fn seat, model -> ClaudiverseServer.Proxy.ZaiKeys.lease(user.id, model, nil, nil, seat) end

    # A stadia runner worker asking for our name gets freebuff; the shim is asked for the alias.
    assert {:ok, %{provider: "freebuff"} = l} = lease.("stadia-v1-t9001", "deepseek-v4.1-flash")
    req = %{"model" => "deepseek-v4.1-flash", "max_tokens" => 8, "messages" => [%{"role" => "user", "content" => "hi"}]}
    assert {:ok, %{status: 200, body: raw}} = Freebuff.ask(l, req, "deepseek-v4.1-flash")
    assert Jason.decode!(raw)["model"] == "fb-deepseek-v41-flash"
    assert {:ok, %{provider: "freebuff"}} = lease.("stadia-v1-t9001", "deepseek-v4.1-flash[1m]")

    # An interactive seat of the same fleet: no freebuff, pinned or not.
    assert {:error, _} = lease.("stadia-orch", "deepseek-v4.1-flash")
    assert {:error, _} = ClaudiverseServer.Proxy.ZaiKeys.lease(user.id, "deepseek-v4.1-flash", "freebuff", nil, "stadia-orch")
    # A runner worker of another fleet: no freebuff.
    assert {:error, _} = lease.("vm-mgmt-t42", "deepseek-v4.1-flash")
    # A model with no mapping and not in its list is not served.
    assert {:error, _} = lease.("stadia-v1-t9001", "glm-5.3")
  end

  test "runner?/1 and shim_model/1" do
    assert Freebuff.runner?("stadia-v1-t3872")
    refute Freebuff.runner?("stadia-orch")
    refute Freebuff.runner?("stadia-flasher-glm")
    refute Freebuff.runner?(nil)
    assert Freebuff.shim_model("deepseek-v4.1-flash") == "fb-deepseek-v41-flash"
    assert Freebuff.shim_model("deepseek-v4.1-flash[1m]") == "fb-deepseek-v41-flash"
    assert Freebuff.shim_model("glm-5.3") == "glm-5.3"
    assert Freebuff.shim_model("fb-deepseek-v41-flash-fast") == "fb-deepseek-v41-flash-fast"
  end

  # Local, thin wrappers over the real functions (the test env's lease entry).
  defp zaikeys_lease(user_id, model),
    do: ClaudiverseServer.Proxy.ZaiKeys.lease(user_id, model, nil, nil, "stadia-v1-t9001")

  defp zaikeys_spent_day(user_id, key_id),
    do: ClaudiverseServer.Proxy.ZaiKeys.spent(
      user_id,
      key_id,
      "day",
      DateTime.new!(Date.add(Date.utc_today(), 1), ~T[00:00:00]),
      "fb-deepseek-v41-flash-fast",
      nil,
      nil,
      "stadia-v1-t9001"
    )
end
