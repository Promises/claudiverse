defmodule ClaudiverseServer.Trello.Token do
  @moduledoc """
  A stored Trello credential (`trello_tokens`): an API key and a user token.
  `key` and `token` are ciphertext; they never leave the server.
  """
  use Ecto.Schema

  schema "trello_tokens" do
    field :label, :string
    field :key, :binary, redact: true
    field :token, :binary, redact: true
    field :member_id, :string
    field :username, :string
    field :full_name, :string
    # From GET /1/tokens/{token}: whether any of its permissions writes. Only
    # writes (Trello.Writes) use such a token; the poller prefers one that cannot.
    field :can_write, :boolean, default: false
    field :permissions, :string
    field :expires_at, :utc_datetime
    # Each open board it reaches, at its last check: %{"id", "short_link",
    # "name", "workspace", "last_activity", "url"}.
    field :boards, {:array, :map}
    field :boards_count, :integer
    field :status, :string, default: "ok"
    field :last_error, :string
    field :checked_at, :utc_datetime
    belongs_to :user, ClaudiverseServer.Accounts.User
    timestamps()
  end
end
