defmodule ClaudiverseServer.Repo.Migrations.AddSessionTypeSequenceIndexToMessages do
  use Ecto.Migration

  # Sessions.recent_agent_payloads/2 (a Room seeding its agent buffer) asks for a
  # session's newest rows of a few `type`s by `sequence`. With only
  # (session_id, sequence) to go on, SQLite read back through the session's
  # whole history, payloads included, until it found enough of them: 23 s and
  # 34 s on 2026-12-18 for seats with 58k-82k messages. Those reads held the
  # database while logins, usage writes and the server lease waited, so the live
  # copy lost its lease and stepped down (21:18Z), and its restart re-seeded
  # every Room and did it again (21:20Z). With this index the same query is an
  # index range read.
  def change do
    create_if_not_exists index(:messages, [:session_id, :type, :sequence])
  end
end
