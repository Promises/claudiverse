defmodule ClaudiverseServer.Hosts.Machine do
  @moduledoc """
  A machine a host agent has joined as: its name and when it was last seen
  (its agent joined or left), and the last safe-reboot reopen the server
  acted on (`last_reopen_id`, Reboots.reopened/3).
  """
  use Ecto.Schema

  schema "machines" do
    field :name, :string
    field :last_seen_at, :utc_datetime
    field :last_reopen_id, :string

    belongs_to :user, ClaudiverseServer.Accounts.User
    timestamps()
  end
end
