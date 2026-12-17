defmodule ClaudiverseServer.OpencodeGo.Client do
  @moduledoc """
  OpenCode's console token endpoint, the one call that keeps an OpenCode Go
  credential alive. Read from the console CLI's own `ConsoleClient.refresh`
  (@opencode/console, chunk-y2a9ybh3.js, 2026-11-18; read, never run):

      POST {server}/auth/device/token          (redirects not followed)
      content-type: application/json
      {"grant_type":"refresh_token","refresh_token":<refresh>,"client_id":"opencode-console-cli"}

      200 {"access_token","refresh_token","expires_in" (seconds),"org_id"?}
      400 {"error":"invalid_grant"}            the CLI's "signed out": sign in again

  The CLI's `S(url, params)` sends the params with `wc`, which is
  `JSON.stringify` with `application/json` (chunk-sp7ez45h.js `Nr`), not a
  form body. The refresh token ROTATES: the caller must persist the new one
  before anything else (OpencodeGo).

  Nothing here logs a request, a body or an answer: tokens are in all three.
  """

  @finch ClaudiverseServer.Zai.Finch
  @timeout 15_000

  @doc """
  Refresh `cred` (`%{"server", "refresh", "client_id"}`):
  `{:ok, %{access, refresh, expires_in, org_id}}`, `{:error, :invalid_grant}`
  (the refresh token is dead), or `{:error, sentence}` (anything else: worth
  trying again later).
  """
  def refresh(%{"server" => server, "refresh" => refresh, "client_id" => client_id}) do
    body =
      Jason.encode!(%{grant_type: "refresh_token", refresh_token: refresh, client_id: client_id})

    headers = [
      {"content-type", "application/json"},
      {"accept", "application/json"},
      {"user-agent", "claudiverse"}
    ]

    req = Finch.build(:post, server <> "/auth/device/token", headers, body)

    case Finch.request(req, @finch, receive_timeout: @timeout) do
      {:ok, %Finch.Response{status: s, body: raw}} when s in 200..299 ->
        parse(raw)

      {:ok, %Finch.Response{status: 400, body: raw}} ->
        if invalid_grant?(raw),
          do: {:error, :invalid_grant},
          else: {:error, "OpenCode's console answered 400"}

      {:ok, %Finch.Response{status: s}} ->
        {:error, "OpenCode's console answered #{s}"}

      {:error, e} ->
        {:error, "OpenCode's console could not be reached: #{Exception.message(e)}"}
    end
  end

  defp parse(raw) do
    case Jason.decode(raw) do
      {:ok, %{"access_token" => a, "refresh_token" => r, "expires_in" => e} = m}
      when is_binary(a) and a != "" and is_binary(r) and r != "" and is_integer(e) and e > 0 ->
        {:ok,
         %{
           access: a,
           refresh: r,
           expires_in: e,
           org_id: if(is_binary(m["org_id"]), do: m["org_id"])
         }}

      _ ->
        {:error, "OpenCode's console answered without a token"}
    end
  end

  defp invalid_grant?(raw), do: match?({:ok, %{"error" => "invalid_grant"}}, Jason.decode(raw))

  @doc """
  The Go subscription's usage windows, read with an access token:

      GET {:opencode_go_url}/zen/go/v1/usage       authorization: Bearer <access>
      200 {"usage":{"rolling":{"status":"ok","percent":73,"resetsAt":"…Z"},
                    "weekly":{…},"monthly":{…}}}

  MEASURED 2026-11-18 with the console OAuth access token (not a Go API
  key, which third-party tools use with the same endpoint). Reading it costs
  no allowance. `{:ok, windows}` in a Z.ai key's window shape (`window` "5h",
  "week" or "month"; `percent`, `resets_at`, OpenCode's `status`), with no
  `used`/`limit`/`remaining`: OpenCode gives a percent only. Or
  `{:error, sentence}`.
  """
  def usage(access) when is_binary(access) do
    url = Application.get_env(:claudiverse_server, :opencode_go_url, "https://opencode.ai") <> "/zen/go/v1/usage"
    req = Finch.build(:get, url, [{"authorization", "Bearer " <> access}, {"accept", "application/json"}, {"user-agent", "claudiverse"}])

    case Finch.request(req, @finch, receive_timeout: @timeout) do
      {:ok, %Finch.Response{status: 200, body: raw}} ->
        case Jason.decode(raw) do
          {:ok, %{"usage" => %{} = u}} ->
            {:ok, for({key, name} <- [{"rolling", "5h"}, {"weekly", "week"}, {"monthly", "month"}], w = window(name, u[key]), w != nil, do: w)}

          _ ->
            {:error, "OpenCode Go's usage answer had no usage"}
        end

      {:ok, %Finch.Response{status: s}} ->
        {:error, "OpenCode Go's usage endpoint answered #{s}"}

      {:error, e} ->
        {:error, "OpenCode Go's usage endpoint could not be reached: #{Exception.message(e)}"}
    end
  end

  defp window(name, %{"percent" => p} = w) when is_number(p) do
    %{"window" => name, "percent" => round(p), "resets_at" => reset(w["resetsAt"]), "status" => w["status"],
      "used" => nil, "limit" => nil, "remaining" => nil}
  end

  defp window(_name, _), do: nil

  defp reset(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, t, _} -> t |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      _ -> nil
    end
  end

  defp reset(_), do: nil
end
