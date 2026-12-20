defmodule ClaudiverseServerWeb.ForgeController do
  @moduledoc """
  The operator's Forgejo/Gitea tokens (ClaudiverseServer.Forge). App or super
  token only, as GitHub's are: a token can reach the operator's private
  repositories.

  - `GET /api/forge/tokens` → {tokens, vault_configured}
  - `POST /api/forge/tokens` {base_url, label, token} → 201 {token}: checked
    against the forge first, then stored encrypted
  - `POST /api/forge/tokens/:id/check` → {token}: asks the forge again
  - `DELETE /api/forge/tokens/:id` → 204
  - `GET /api/forge/subscriptions` → {subscriptions}: what the user's seats
    watch on forges, how each is read and when it was last read (any token:
    cv_forge_subscriptions)

  A token's secret is never in a response: `serialize/1` lists its fields.
  """
  use ClaudiverseServerWeb, :controller

  alias ClaudiverseServer.AnthropicAuths.Vault
  alias ClaudiverseServer.Forge

  # The list a seat reads for its own subscriptions; the tokens are the operator's.
  plug :app_only when action not in [:subscriptions]

  def index(conn, _params) do
    json(conn, %{tokens: Enum.map(Forge.list(user_id(conn)), &serialize/1), vault_configured: Vault.configured?()})
  end

  def subscriptions(conn, _params), do: json(conn, %{subscriptions: Forge.subscriptions(user_id(conn))})

  def create(conn, params) do
    case Forge.add(user_id(conn), params["base_url"], params["label"], params["token"]) do
      {:ok, t} -> conn |> put_status(:created) |> json(%{token: serialize(t)})
      {:error, :vault} -> error(conn, :service_unavailable, "CV_VAULT_KEY is not set on the server: a token is never stored unencrypted")
      {:error, :bad_base_url} -> error(conn, :bad_request, "base_url must be http(s)://host[:port], with no path")
      {:error, :bad_label} -> error(conn, :bad_request, "label must be 1-64 of A-Z a-z 0-9 . _ - and spaces")
      {:error, :bad_token} -> error(conn, :bad_request, "that is not a Forgejo/Gitea token (20 to 255 of A-Z a-z 0-9 _)")
      {:error, :taken} -> error(conn, :conflict, "a token with that label exists for that forge")
      {:error, {:forge, why}} -> error(conn, :unprocessable_entity, why)
    end
  end

  def check(conn, %{"id" => id}) do
    with %Forge.Token{} = t <- Forge.get(user_id(conn), id),
         {:ok, t} <- Forge.check(t) do
      json(conn, %{token: serialize(t)})
    else
      nil -> error(conn, :not_found, "no such token")
    end
  end

  def delete(conn, %{"id" => id}) do
    case Forge.get(user_id(conn), id) do
      nil -> error(conn, :not_found, "no such token")
      t -> {:ok, _} = Forge.delete(t); send_resp(conn, :no_content, "")
    end
  end

  @doc "A token as the API shows it: what the forge said about it, never the token."
  def serialize(t) do
    %{id: t.id, base_url: t.base_url, host: Forge.host_of(t.base_url), label: t.label, login: t.login, version: t.version,
      status: t.status, last_error: t.last_error, checked_at: t.checked_at}
  end

  defp app_only(conn, _opts) do
    if ClaudiverseServer.Accounts.app_powers?(conn.assigns[:token_context]),
      do: conn,
      else: conn |> error(:forbidden, "forge tokens are app-only") |> halt()
  end

  defp user_id(conn), do: conn.assigns.current_user.id
  defp error(conn, status, message), do: conn |> put_status(status) |> json(%{error: message})
end
