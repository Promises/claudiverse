defmodule ClaudiverseServer.Forge.Cursor do
  @moduledoc """
  Where a watched Forgejo/Gitea repository was read up to (`forge_cursors`),
  per user. `key` is `host/owner/repo` (the watch title's own spelling);
  `state` is the poller's: the window's end (`since`), the open pull requests
  and the checks of their heads.
  """
  use Ecto.Schema
  import Ecto.Query

  alias ClaudiverseServer.Repo

  schema "forge_cursors" do
    field :key, :string
    field :state, :map, default: %{}
    belongs_to :user, ClaudiverseServer.Accounts.User
    timestamps()
  end

  @doc "The key's state, or nil if it was never read."
  def get(user_id, key) do
    Repo.one(from c in __MODULE__, where: c.user_id == ^user_id and c.key == ^key, select: c.state)
  end

  @doc "When the key was last read (its row's updated_at), or nil."
  def read_at(user_id, key) do
    Repo.one(from c in __MODULE__, where: c.user_id == ^user_id and c.key == ^key, select: c.updated_at)
  end

  def put(user_id, key, state) do
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    Repo.insert!(%__MODULE__{user_id: user_id, key: key, state: state, inserted_at: now, updated_at: now},
      on_conflict: [set: [state: state, updated_at: now]],
      conflict_target: [:user_id, :key]
    )

    :ok
  end
end
