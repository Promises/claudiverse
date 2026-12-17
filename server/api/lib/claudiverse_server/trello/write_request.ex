defmodule ClaudiverseServer.Trello.WriteRequest do
  @moduledoc """
  A seat asking for write access to a Trello board (`trello_write_requests`):
  open until the operator approves or denies it. One open per seat title and
  board; asking again refreshes it (Trello.WriteAccess).
  """
  use Ecto.Schema
  import Ecto.Changeset

  schema "trello_write_requests" do
    field :seat_title, :string
    field :board, :string
    field :board_name, :string
    field :reason, :string
    field :status, :string, default: "open"
    field :decided_at, :utc_datetime
    belongs_to :session, ClaudiverseServer.Sessions.Session
    belongs_to :user, ClaudiverseServer.Accounts.User
    timestamps(type: :utc_datetime)
  end

  def changeset(request, attrs) do
    request
    |> cast(attrs, [:seat_title, :board, :board_name, :reason, :status, :decided_at, :session_id, :user_id])
    |> validate_required([:seat_title, :board, :status, :user_id])
    |> validate_length(:reason, max: 500)
    |> validate_inclusion(:status, ~w(open approved denied))
    |> unique_constraint([:user_id, :seat_title, :board], name: :trello_write_requests_one_open)
  end
end
