defmodule ClaudiverseServerWeb.ClientIp do
  @moduledoc """
  The address a request really comes from, behind the blue/green proxy.

  The server reads it for more than logs: a seat's address places it on its
  machine (Hosts.place, Hosts.host_at) and the login throttle counts by it.
  Behind a proxy every peer is the proxy, so the proxy's X-Forwarded-For is
  used instead, but only on a request whose peer IS the proxy
  (CLAUDIVERSE_TRUSTED_PROXY, its fixed address on the backend network). The
  proxy (Caddy) replaces any X-Forwarded-For a client sends with the address
  it sees, and its entry is the last one. Any other peer, or no
  CLAUDIVERSE_TRUSTED_PROXY, keeps its own address: a client cannot name one.

  As a plug, it sets `conn.remote_ip`. Sockets use `from/2` with their
  connect_info's peer address and x_headers.
  """
  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    %{conn | remote_ip: from(conn.remote_ip, Plug.Conn.get_req_header(conn, "x-forwarded-for"))}
  end

  @doc "The client's address: `forwarded`'s last entry when `peer` is the trusted proxy, else `peer`."
  def from(peer, forwarded, trusted \\ trusted_proxy())

  def from(peer, [_ | _] = forwarded, trusted) when trusted != nil do
    with true <- normal(peer) == trusted,
         last when last != "" <- forwarded |> Enum.join(",") |> String.split(",") |> List.last() |> String.trim(),
         {:ok, ip} <- :inet.parse_address(String.to_charlist(last)) do
      normal(ip)
    else
      _ -> peer
    end
  end

  def from(peer, _forwarded, _trusted), do: peer

  @doc "CLAUDIVERSE_TRUSTED_PROXY as an address tuple, or nil."
  def trusted_proxy do
    with v when is_binary(v) and v != "" <- System.get_env("CLAUDIVERSE_TRUSTED_PROXY"),
         {:ok, ip} <- :inet.parse_address(String.to_charlist(String.trim(v))) do
      normal(ip)
    else
      _ -> nil
    end
  end

  # IPv4-mapped IPv6 as plain IPv4, so the two spellings compare equal.
  defp normal({0, 0, 0, 0, 0, 0xFFFF, ab, cd}), do: {div(ab, 256), rem(ab, 256), div(cd, 256), rem(cd, 256)}
  defp normal(ip), do: ip
end
