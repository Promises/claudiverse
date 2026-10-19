defmodule ClaudiverseServerWeb.ClientIpTest do
  use ExUnit.Case, async: true

  alias ClaudiverseServerWeb.ClientIp

  @proxy {10, 231, 40, 2}

  test "from the trusted proxy: the forwarded address, its last entry" do
    assert ClientIp.from(@proxy, ["203.0.113.10"], @proxy) == {203, 0, 113, 10}
    assert ClientIp.from(@proxy, ["1.2.3.4, 203.0.113.10"], @proxy) == {203, 0, 113, 10}
    assert ClientIp.from({0, 0, 0, 0, 0, 0xFFFF, 0x0AE7, 0x2802}, ["203.0.113.20"], @proxy) == {203, 0, 113, 20},
           "the proxy as IPv4-mapped IPv6"
  end

  test "any other peer keeps its own address, whatever it forwards" do
    assert ClientIp.from({203, 0, 113, 20}, ["198.51.100.9"], @proxy) == {203, 0, 113, 20}
    assert ClientIp.from({203, 0, 113, 20}, ["198.51.100.9"], nil) == {203, 0, 113, 20}, "no trusted proxy configured"
  end

  test "the proxy with no or an unreadable forwarded address: the peer" do
    assert ClientIp.from(@proxy, [], @proxy) == @proxy
    assert ClientIp.from(@proxy, ["not-an-ip"], @proxy) == @proxy
    assert ClientIp.from(@proxy, ["1.2.3.4, "], @proxy) == @proxy
  end
end
