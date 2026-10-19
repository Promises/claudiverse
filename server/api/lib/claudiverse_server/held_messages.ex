defmodule ClaudiverseServer.HeldMessages do
  @moduledoc """
  The record of an app's Send that a busy seat's Room holds for its cancel
  window (Room: `queue_message/3`). The Room is what holds and delivers it;
  this row is how a cancel or a Send now finds the seat by message id, how a
  late cancel learns it went out ("too_late"), and how a hold survives a
  server restart (the Room holds it again when it starts). Status: held |
  delivered | cancelled.
  """
  use Ecto.Schema

  import Ecto.Query

  alias ClaudiverseServer.Repo
  alias ClaudiverseServer.Sessions.Session

  schema "held_messages" do
    field :message_id, :string
    field :text, :string
    field :status, :string, default: "held"
    field :held_at, :utc_datetime_usec
    belongs_to :session, Session
    timestamps()
  end

  # A delivered or cancelled row answers a late cancel for this long.
  @keep_s 24 * 3600

  def hold!(session_id, message_id, text, held_at) do
    Repo.insert!(%__MODULE__{session_id: session_id, message_id: message_id, text: text, held_at: held_at})
  end

  def mark(message_id, status) when status in ~w(delivered cancelled) do
    from(h in __MODULE__, where: h.message_id == ^message_id) |> Repo.update_all(set: [status: status, updated_at: now()])
    :ok
  end

  @doc "The session's messages still held, oldest first (what a Room starting holds again)."
  def held(session_id) do
    from(h in __MODULE__, where: h.session_id == ^session_id and h.status == "held", order_by: [asc: h.id]) |> Repo.all()
  end

  @doc "The row for `message_id` of one of `user_id`'s seats, or nil."
  def get_for_user(user_id, message_id) when is_binary(message_id) do
    from(h in __MODULE__, join: s in Session, on: s.id == h.session_id, where: h.message_id == ^message_id and s.user_id == ^user_id)
    |> Repo.one()
  end

  def get_for_user(_user_id, _message_id), do: nil

  @doc "Forget the session's delivered and cancelled rows older than a day."
  def prune(session_id) do
    cutoff = NaiveDateTime.add(now(), -@keep_s)
    from(h in __MODULE__, where: h.session_id == ^session_id and h.status != "held" and h.updated_at < ^cutoff) |> Repo.delete_all()
    :ok
  end

  defp now, do: NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
end
