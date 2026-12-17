defmodule ClaudiverseServerWeb.UsageStatsController do
  @moduledoc """
  `GET /api/usage_stats` — the model calls the proxy carried, summed
  (ClaudiverseServer.UsageStats).

  Params: `by` = seat | fleet | account | model | provider (default seat);
  `since`, `until` = ISO 8601 (default the last 24 hours); `bucket` = hour |
  day for one row per group per bucket. Answers `{by, since, until, rows}`,
  each row `{key, requests, errors, input_tokens, cache_read_tokens,
  cache_write_tokens, output_tokens, cost_usd, share[, bucket]}`.
  """
  use ClaudiverseServerWeb, :controller

  alias ClaudiverseServer.UsageStats

  def index(conn, params) do
    by = params["by"] || "seat"
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    with true <- by in UsageStats.groups() || {:error, "by is one of #{Enum.join(Enum.sort(UsageStats.groups()), ", ")}"},
         {:ok, since} <- time(params["since"], DateTime.add(now, -86_400, :second)),
         {:ok, until} <- time(params["until"], now),
         true <- params["bucket"] in [nil, "hour", "day"] || {:error, "bucket is hour or day"} do
      rows = UsageStats.summary(conn.assigns.current_user.id, by, since, until, params["bucket"])
      json(conn, %{by: by, since: since, until: until, rows: rows})
    else
      {:error, why} -> conn |> put_status(:bad_request) |> json(%{error: why})
    end
  end

  defp time(nil, default), do: {:ok, default}

  defp time(s, _default) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> {:ok, DateTime.truncate(dt, :second)}
      _ -> {:error, "since and until are ISO 8601 times, e.g. 2026-11-30T00:00:00Z"}
    end
  end
end
