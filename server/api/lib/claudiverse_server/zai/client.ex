defmodule ClaudiverseServer.Zai.Client do
  @moduledoc """
  Z.ai's Coding Plan quota, read with the plan's own key:
  `GET /api/monitor/usage/quota/limit` (`:zai_api_url`, https://api.z.ai, so
  tests serve fixtures from a local plug). Undocumented by Z.ai; several
  plan-usage tools read it, and its answer was measured on 2026-10-27:

      {"code": 200, "success": true, "data": {"level": "pro", "limits": [
        {"type": "CREDIT_LIMIT", "unit": 3, "number": 5, "usage": 12000,
         "currentValue": 840, "remaining": 11159, "percentage": 7,
         "nextResetTime": 1793150315342}, ...]}}

  `unit` 3 with `number` 5 is the 5-hour window, `unit` 6 the week; `usage` is
  the window's LIMIT and `currentValue` what is used. Older answers named the
  type TOKENS_LIMIT; both are read. Reading it costs no quota.

  Nothing here logs a request or its headers: the key is in them.
  """

  @finch ClaudiverseServer.Zai.Finch
  @timeout 15_000

  @doc "The key's plan and windows: {:ok, %{level, windows}} or {:error, sentence}."
  def quota(key) do
    req = Finch.build(:get, base_url() <> "/api/monitor/usage/quota/limit", [{"authorization", "Bearer " <> key}, {"user-agent", "claudiverse"}])

    case Finch.request(req, @finch, receive_timeout: @timeout) do
      {:ok, %Finch.Response{status: 200, body: body}} -> parse(body)
      {:ok, %Finch.Response{status: s}} when s in [401, 403] -> {:error, "Z.ai refused the key (#{s})"}
      {:ok, %Finch.Response{status: s}} -> {:error, "Z.ai answered #{s}"}
      {:error, e} -> {:error, "Z.ai could not be reached: #{Exception.message(e)}"}
    end
  end

  @doc "A quota answer's body, parsed (exposed for tests)."
  def parse(body) do
    with {:ok, %{"data" => %{"limits" => limits} = data}} when is_list(limits) <- Jason.decode(body) do
      windows = for l <- limits, is_map(l), l["type"] in ["CREDIT_LIMIT", "TOKENS_LIMIT"], do: window(l)
      {:ok, %{level: if(is_binary(data["level"]), do: data["level"]), windows: windows}}
    else
      {:ok, %{"msg" => msg}} when is_binary(msg) -> {:error, "Z.ai: #{msg}"}
      _ -> {:error, "Z.ai's answer was not a quota"}
    end
  end

  defp window(l) do
    %{
      "window" => name(l["unit"], l["number"]),
      "used" => l["currentValue"],
      "limit" => l["usage"],
      "remaining" => l["remaining"],
      "percent" => l["percentage"],
      "resets_at" => reset(l["nextResetTime"])
    }
  end

  defp name(3, 5), do: "5h"
  defp name(6, 1), do: "week"
  defp name(unit, number), do: "#{number}x#{unit}"

  defp reset(ms) when is_integer(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  defp reset(_), do: nil

  defp base_url, do: Application.get_env(:claudiverse_server, :zai_api_url, "https://api.z.ai")
end
