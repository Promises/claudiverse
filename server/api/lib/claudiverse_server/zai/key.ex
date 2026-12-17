defmodule ClaudiverseServer.Zai.Key do
  @moduledoc """
  A stored GLM credential (`zai_keys`): a Z.ai API key, or an OpenCode Go
  OAuth credential (`provider`). `key` is the ciphertext; it never leaves the
  server.
  """
  use Ecto.Schema

  schema "zai_keys" do
    field :label, :string
    # The provider account it belongs to, as the operator names it (e.g. an
    # email); the apps group credentials of one account into one block.
    field :account, :string
    field :key, :binary, redact: true
    # "zai", "opencode-go", "mistral", "vibe", "numes", "freebuff" or
    # "omniroute" (ClaudiverseServer.Zai, ClaudiverseServer.OpencodeGo,
    # Proxy.MistralVibe, Proxy.Numes, Proxy.Freebuff, Proxy.Omniroute).
    field :provider, :string, default: "zai"
    # The plan, as Z.ai names it ("lite", "pro", "max"). Z.ai only.
    field :level, :string

    # %{"windows" => [%{"window", "used", "limit", "remaining", "percent", "resets_at"}]}. For
    # OpenCode Go "5h", "week" and "month" with a percent and OpenCode's "status" only (OpencodeGo.Client.usage/1).
    # Numes has no windows (its models are free); its last availability check
    # (Zai.check/1) keeps the models it found not free under "unavailable".
    field :windows, :map
    # "ok"; "error" (the last check failed); "unauthorized" (an OpenCode Go
    # refresh token the console refused: someone must sign in again).
    field :status, :string, default: "ok"
    # "plan" (the Coding Plan's windows) or "balance" (the account's prepaid
    # balance: Z.ai's usage endpoint still reports the plan for such a key, so
    # the proxy must not read those windows as its own). Z.ai only.
    field :billing, :string, default: "plan"
    # Lower is tried first; nil takes the default (Zai.priority/2), and so
    # does a priority past its priority_until.
    field :priority, :integer
    field :priority_until, :utc_datetime
    # Base GLM model ids served (["glm-5.3"]); nil or [] serves every one.
    field :models, {:array, :string}
    # The fleets whose seats it serves (["stadia-fw"]); nil serves every
    # seat. A seat whose fleet is unknown is not in any list (Proxy.ZaiKeys).
    # A "numes", "freebuff" or "omniroute" credential always has one.
    field :fleets, {:array, :string}
    # The fleets whose seats it must NOT serve (["stadia-fw"]); nil excludes
    # no one. Only a seat whose fleet is KNOWN and in it is refused: a seat of
    # no fleet is served (operator 2026-12-13, a plan for every seat but
    # stadia's). Applied after `fleets`, so a fleet in both is refused.
    field :exclude_fleets, {:array, :string}
    # The Vibe OIDC session (provider "vibe" only), as a JSON string
    # encrypted like `key` (Vault, "zai_keys.v1"): the mistral-cc-proxy
    # bundle {issuer, client_id, refresh_token, id_token, expires_at,
    # id_token_expires_at, tenant}. The issuer rotates the refresh token on
    # EVERY grant, so a bundle in the row is the only live one.
    field :oidc, :binary, redact: true
    # An OpenCode Go access token's expiry (not secret).
    field :expires_at, :utc_datetime
    field :last_error, :string
    field :checked_at, :utc_datetime
    belongs_to :user, ClaudiverseServer.Accounts.User
    timestamps()
  end
end
