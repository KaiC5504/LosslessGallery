import ipaddress
import socket

_PRIVATE_V4 = [ipaddress.ip_network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16")]
_PRIVATE_V6 = [ipaddress.ip_network(n) for n in ("fe80::/10", "fc00::/7")]


def _parse(host: str | None) -> ipaddress.IPv4Address | ipaddress.IPv6Address | None:
    if not host:
        return None
    try:
        address = ipaddress.ip_address(host.split("%", 1)[0])
    except ValueError:
        return None
    if isinstance(address, ipaddress.IPv6Address) and address.ipv4_mapped:
        return address.ipv4_mapped
    return address


def is_private_address(host: str | None) -> bool:
    """Same list as the phone's LocalEndpoint: private IPv4 and link-local or unique-local IPv6."""
    address = _parse(host)
    if address is None:
        return False
    networks = _PRIVATE_V4 if address.version == 4 else _PRIVATE_V6
    return any(address in network for network in networks)


def is_allowed_peer(host: str | None) -> bool:
    address = _parse(host)
    return address is not None and (address.is_loopback or is_private_address(host))


def _default_route_address() -> str | None:
    probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        # Connecting a UDP socket only makes the OS pick a route; no packet is sent.
        probe.connect(("10.255.255.255", 9))
        return probe.getsockname()[0]
    except OSError:
        return None
    finally:
        probe.close()


def _host_addresses() -> list[str]:
    try:
        infos = socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET)
    except OSError:
        return []
    return [info[4][0] for info in infos]


def lan_addresses() -> list[str]:
    """Private IPv4 addresses of this PC; the one on the default route first, link-local last."""
    default = _default_route_address()
    found: list[str] = []
    for address in [default, *_host_addresses()]:
        if address and is_private_address(address) and address not in found:
            found.append(address)
    return sorted(found, key=lambda a: (a.startswith("169.254."), a != default))
