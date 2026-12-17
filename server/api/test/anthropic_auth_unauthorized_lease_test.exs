defmodule ClaudiverseServer.AnthropicAuthUnauthorizedLeaseTest do
  @moduledoc """
  A 401 forces a token refresh, and what comes back must be a LEASE whose
  access_token is the DECRYPTED token.

  🔴 MEASURED 2026-12-11/12. report_unauthorized/1 returned the stored ROW
  (`{:ok, %AnthropicAuth{}}`, access_token encrypted at rest), and
  Credentials kept it as the lease: every request on the account went out as
  "Bearer <ciphertext>" and failed with Finch :invalid_header_value until the
  lease went stale (three incidents, 80 s to 5 min each, every seat on the
  account).
  """
  # Not async: SQLite has one writer, and Credentials is one named GenServer.
  use ClaudiverseServer.DataCase, async: false

  alias ClaudiverseServer.AnthropicAuths
  alias ClaudiverseServer.AnthropicAuths.AnthropicAuth
  alias ClaudiverseServer.Proxy.Credentials

  defmodule RefreshOk do
    def refresh("old-refresh"), do: {:ok, %{"access_token" => "fresh-access", "refresh_token" => "fresh-refresh", "expires_in" => 3600}}
  end

  setup do
    prev = Application.get_env(:claudiverse_server, :anthropic_oauth)
    Application.put_env(:claudiverse_server, :anthropic_oauth, RefreshOk)
    Credentials.reset()

    on_exit(fn ->
      if prev, do: Application.put_env(:claudiverse_server, :anthropic_oauth, prev),
        else: Application.delete_env(:claudiverse_server, :anthropic_oauth)
    end)

    auth =
      %AnthropicAuth{}
      |> AnthropicAuth.changeset(%{
        label: "Work", kind: "oauth", priority: 10, status: "available",
        access_token: "old-access", refresh_token: "old-refresh",
        expires_at: DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)
      })
      |> Repo.insert!()

    %{auth: auth}
  end

  test "report_unauthorized refreshes and returns a lease with the decrypted token", %{auth: auth} do
    assert {:ok, lease} = AnthropicAuths.report_unauthorized(auth)

    refute is_struct(lease, AnthropicAuth), "a stored row came back as the lease (its access_token is ciphertext)"
    assert lease.access_token == "fresh-access"
    assert lease.auth_id == auth.id
    assert AnthropicAuth.decrypt_access_token(Repo.get!(AnthropicAuth, auth.id)) == "fresh-access"
  end

  test "after a 401 through Credentials, the proxy's next lease carries the plain token", %{auth: auth} do
    assert {:ok, %{access_token: "old-access", auth_id: id}} = Credentials.current("seat-a")
    assert id == auth.id

    assert {:ok, renewed} = Credentials.unauthorized(auth.id, "seat-a")
    assert renewed.access_token == "fresh-access"

    # What ProxyPlug.forward/6 puts in the authorization header.
    assert {:ok, %{access_token: "fresh-access"}} = Credentials.current("seat-b")
  end
end
