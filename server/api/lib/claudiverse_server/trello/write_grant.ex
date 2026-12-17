defmodule ClaudiverseServer.Trello.WriteGrant do
  @moduledoc """
  The operator's approval of one seat writing to one Trello board
  (`trello_write_grants`), by the seat's title, until it is revoked.
  """
  use Ecto.Schema

  schema "trello_write_grants" do
    field :seat_title, :string
    field :board, :string
    field :board_name, :string
    belongs_to :request, ClaudiverseServer.Trello.WriteRequest
    belongs_to :user, ClaudiverseServer.Accounts.User
    timestamps(type: :utc_datetime)
  end
end
