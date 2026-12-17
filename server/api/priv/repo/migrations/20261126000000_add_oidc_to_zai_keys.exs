defmodule ClaudiverseServer.Repo.Migrations.AddOidcToZaiKeys do
  use Ecto.Migration

  # The Vibe credential kind ("vibe", provider on zai_keys is "vibe" too):
  # the operator's signed-in Mistral Vibe session, as a JSON bundle encrypted
  # like every other secret (Vault, "zai_keys.v1"). The bundle is the
  # mistral-cc-proxy shape: issuer, client_id, refresh_token, id_token,
  # expires_at, id_token_expires_at, tenant.
  def change do
    alter table(:zai_keys) do
      add :oidc, :binary
    end
  end
end
