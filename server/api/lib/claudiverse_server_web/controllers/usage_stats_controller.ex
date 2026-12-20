defmodule ClaudiverseServerWeb.UsageStatsController do
  @moduledoc """
  `GET /api/usage_stats` — the model calls the proxy carried, summed
  (ClaudiverseServer.UsageStats).

  Params: `by` = seat | fleet | account | model | provider (default seat);
  `since`, `until` = ISO 8601 (default the last 24 hours); `bucket` = hour |
  day for one row per group per bucket. Answers `{by, since, until, rows}`,
  each row `{key, requests, errors, input_tokens, cache_read_tokens,
  cache_write_tokens, output_tokens, cost_usd, share[, bucket]}`.

  `GET /api/usage/stats?week=YYYY-MM-DD` — the week holding that date
  (default today; Monday to Monday in the operator's zone) and the week
  before it: work against other use, who paid, per fleet, seat, runner slot,
  account and provider (UsageStats.Weekly.report/3). 400 for a date that is
  not one.
  Any token may read either, as `GET /api/anthropic_auths`.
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

  def weekly(conn, params) do
    case week(params["week"]) do
      {:ok, date} ->
        report = UsageStats.Weekly.report(conn.assigns.current_user.id, date)
        # Where the web panel is, so an app can link to its /stats page.
        json(conn, Map.put(report, :web_url, Application.get_env(:claudiverse_server, :web_url)))
      {:error, why} -> conn |> put_status(:bad_request) |> json(%{error: why})
    end
  end

  defp week(nil), do: {:ok, nil}
  defp week(""), do: {:ok, nil}

  defp week(s) when is_binary(s) do
    case Date.from_iso8601(s) do
      {:ok, date} -> {:ok, date}
      _ -> {:error, "week is a date, YYYY-MM-DD"}
    end
  end

  defp week(_), do: {:error, "week is a date, YYYY-MM-DD"}

  defp time(nil, default), do: {:ok, default}

  defp time(s, _default) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> {:ok, DateTime.truncate(dt, :second)}
      _ -> {:error, "since and until are ISO 8601 times, e.g. 2026-11-30T00:00:00Z"}
    end
  end
end
