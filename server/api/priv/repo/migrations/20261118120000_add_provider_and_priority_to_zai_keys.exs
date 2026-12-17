defmodule ClaudiverseServer.Repo.Migrations.AddProviderAndPriorityToZaiKeys do
  use Ecto.Migration

  # `zai_keys` becomes the table of every GLM credential the proxy may use,
  # not only Z.ai's (ClaudiverseServer.Zai):
  #
  # - provider: "zai" (a Z.ai API key, as before) or "opencode-go" (an
  #   OpenCode Go OAuth credential: `key` then holds its JSON, encrypted under
  #   its own AAD);
  # - priority: the order the proxy tries them in, lower first; NULL takes the
  #   provider's default (Z.ai plan 10, OpenCode Go 20, Z.ai balance 30), and
  #   so does a priority whose priority_until has passed;
  # - models: the base GLM model ids the credential serves (["glm-5.3"]);
  #   NULL or empty serves every GLM model;
  # - expires_at: an OpenCode Go access token's expiry, kept beside the
  #   ciphertext so the apps and the refresh check read it without decrypting.
  def change do
    alter table(:zai_keys) do
      add :provider, :string, null: false, default: "zai"
      add :priority, :integer
      add :priority_until, :utc_datetime
      add :models, {:array, :string}
      add :expires_at, :utc_datetime
    end
  end
end
