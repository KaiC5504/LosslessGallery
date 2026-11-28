import pytest

from lgallery_helper import netcheck


@pytest.mark.parametrize("host", [
    "192.168.1.20", "10.0.0.5", "172.16.0.1", "172.31.255.255", "169.254.10.1", "fe80::1", "fd12::1",
    "fe80::1%eth0", "::ffff:192.168.1.20",
])
def test_private_addresses_are_accepted(host):
    assert netcheck.is_private_address(host)


@pytest.mark.parametrize("host", [
    "172.32.0.1", "8.8.8.8", "127.0.0.1", "2001:4860::8888", "::1", "example.com", "pc.local", "", "192.168.1",
    "::ffff:8.8.8.8", "100.64.0.1",
])
def test_everything_else_is_refused(host):
    assert not netcheck.is_private_address(host)


def test_loopback_is_allowed_as_a_peer_but_is_not_private():
    assert netcheck.is_allowed_peer("127.0.0.1")
    assert netcheck.is_allowed_peer("::1")
    assert netcheck.is_allowed_peer("192.168.1.20")
    assert not netcheck.is_allowed_peer("8.8.8.8")
    assert not netcheck.is_allowed_peer(None)


def test_lan_addresses_put_the_default_route_first_and_drop_public_ones(monkeypatch):
    monkeypatch.setattr(netcheck, "_default_route_address", lambda: "192.168.1.20")
    monkeypatch.setattr(
        netcheck, "_host_addresses", lambda: ["10.5.0.2", "8.8.8.8", "169.254.3.4", "192.168.1.20", "127.0.0.1"]
    )
    assert netcheck.lan_addresses() == ["192.168.1.20", "10.5.0.2", "169.254.3.4"]


def test_lan_addresses_without_a_default_route(monkeypatch):
    monkeypatch.setattr(netcheck, "_default_route_address", lambda: None)
    monkeypatch.setattr(netcheck, "_host_addresses", lambda: ["10.5.0.2"])
    assert netcheck.lan_addresses() == ["10.5.0.2"]


def test_a_public_default_route_address_is_ignored(monkeypatch):
    monkeypatch.setattr(netcheck, "_default_route_address", lambda: "203.0.113.9")
    monkeypatch.setattr(netcheck, "_host_addresses", lambda: ["192.168.0.4"])
    assert netcheck.lan_addresses() == ["192.168.0.4"]
