import ipaddress
import os
import socket
import threading
import logging
from typing import List, Optional, Tuple

logger = logging.getLogger(__name__)

_lport_lock = threading.Lock()
_allocated_lports = set()

# Suffixes tried for bare LAN names when the container has no DNS search domain
# (Windows hosts often use ConnectionSpecificSuffix; Docker does not inherit it).
DEFAULT_SEARCH_SUFFIXES = (
    "",
    ".local",
    ".MagicalMutation.com",
    ".magicalmutation.com",
)


def resolve_host(token: str, suffixes: Optional[List[str]] = None) -> List[str]:
    """Resolve a hostname or IP to IP addresses.

    Tries the name as-is, then common search-domain suffixes, so operators can
    type bare names like `nas` even when the container resolv.conf has
    no `search` line. Returns [] if nothing resolves.
    """
    tok = str(token or "").strip()
    if not tok:
        return []

    # CIDR ranges are validated as networks by ScopeGuard, not resolved as hosts.
    try:
        import ipaddress
        ip = ipaddress.ip_address(tok)
        return [str(ip)]
    except ValueError:
        pass

    candidates = []
    for suf in (suffixes if suffixes is not None else DEFAULT_SEARCH_SUFFIXES):
        name = tok if not suf or tok.lower().endswith(suf.lower()) else tok + suf
        if name not in candidates:
            candidates.append(name)

    seen = []
    for name in candidates:
        try:
            infos = socket.getaddrinfo(name, None)
        except (socket.gaierror, UnicodeError, OSError):
            continue
        for info in infos:
            addr = info[4][0]
            if addr not in seen:
                seen.append(addr)
        if seen:
            # First name that resolves wins (as-is before suffixes).
            break
    if not seen:
        logger.warning("resolve_host failed for %r (tried %s)", tok, candidates)
    return seen


def resolve_target_ip(token: str) -> str:
    """Best-effort single IP for a target string (original token if unresolvable)."""
    ips = resolve_host(token)
    return ips[0] if ips else str(token or "").strip()


def _parse_ip(value: str) -> Optional[ipaddress._BaseAddress]:
    try:
        return ipaddress.ip_address(str(value or "").strip())
    except ValueError:
        return None


def is_bridge_address(value: str) -> bool:
    """True for addresses a LAN target cannot reach (loopback, link-local, Docker bridges)."""
    ip = _parse_ip(value)
    if ip is None:
        return False
    if ip.is_loopback or ip.is_link_local:
        return True
    # Docker Desktop/Engine bridges (172.16.0.0/12) and its host gateway.
    if ip.version == 4 and ip in ipaddress.ip_network("172.16.0.0/12"):
        return True
    if str(ip) in ("192.168.65.254",):
        return True
    return False


def is_public_address(value: str) -> bool:
    ip = _parse_ip(value)
    return bool(ip is not None and not ip.is_private and not ip.is_loopback)


def _local_address_toward(target: str = "") -> str:
    """Local address the kernel would use to reach `target` (no packets are sent)."""
    destination = str(target or "").strip()
    if not destination:
        destination = "8.8.8.8"
    if "/" in destination:
        destination = destination.split("/", 1)[0]
    try:
        probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            probe.settimeout(1)
            probe.connect((destination, 9))
            return str(probe.getsockname()[0])
        finally:
            probe.close()
    except OSError:
        return ""


def _resolve_single(name: str) -> str:
    if not name:
        return ""
    try:
        return socket.gethostbyname(name)
    except OSError:
        return ""


def detect_lhost(configured: str = "", target: str = "") -> Tuple[str, str]:
    """Resolve the reverse-shell callback address and report where it came from.

    Precedence: explicit routable setting -> LHOST/DAWN_LHOST env -> Docker host
    gateway -> the local address that routes toward the target -> the deployment
    hostname (public IP) -> the local address as-is (bridge) -> loopback.

    A configured value that is itself a container/loopback address is treated as
    stale (it is what a previous auto-detection wrote on a different host) and
    skipped, so a DHCP change or a move to another machine self-heals. It is still
    used as the last-resort fallback so detection can never be worse than before.
    """
    explicit = str(configured or "").strip()
    stale_bridge = ""
    if explicit and not is_bridge_address(explicit):
        return explicit, "setting"
    if explicit:
        stale_bridge = explicit
        logger.info("Ignoring container/loopback LHOST %s in settings; re-detecting", explicit)

    for variable in ("LHOST", "DAWN_LHOST"):
        env_value = os.environ.get(variable, "").strip()
        if env_value:
            return env_value, "env:" + variable

    gateway = _resolve_single("host.docker.internal")
    if gateway and not is_bridge_address(gateway):
        return gateway, "docker-host-gateway"

    toward_target = _local_address_toward(target)
    if toward_target and not is_bridge_address(toward_target):
        return toward_target, "route-to-target"

    public_name = os.environ.get("DAWN_PUBLIC_HOST", "").strip() or \
        os.environ.get("DEBBIE_DOMAIN", "").strip()
    public_ip = _resolve_single(public_name)
    if public_ip and is_public_address(public_ip):
        return public_ip, "public-hostname:" + public_name

    if toward_target:
        return toward_target, "route-to-target-bridge"

    if stale_bridge:
        return stale_bridge, "stale-setting-bridge"

    return "127.0.0.1", "loopback"


def get_lhost(configured: str = "", target: str = "") -> str:
    """Resolve a reachable callback address (LHOST) for reverse payloads."""
    return detect_lhost(configured, target)[0]


def lhost_warning(lhost: str, source: str = "") -> str:
    """Return a human warning if the callback address likely isn't reachable from the target."""
    if not lhost:
        return "No LHOST resolved — reverse shells will not connect."
    origin = f" (from {source})" if source else ""
    if is_bridge_address(lhost):
        return (f"LHOST {lhost}{origin} is a container/loopback address, so LAN targets cannot call back. "
                f"Set 'Callback address (LHOST)' to this host's LAN IP, publish the reverse-shell port range "
                f"in Docker, or set the LHOST environment variable when creating the container.")
    if is_public_address(lhost):
        return (f"LHOST {lhost}{origin} is a public address — targets must be able to route to it and the "
                f"reverse-shell port range must be forwarded on the gateway. Set 'Callback address (LHOST)' "
                f"to a LAN address if hairpin routing is unavailable.")
    return ""


def allocate_lport(range_start: int = 4444, range_size: int = 200) -> int:
    """Reserve a locally bindable LPORT so handlers avoid both Dawn and OS listeners."""
    def available(port):
        probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            probe.bind(("0.0.0.0", port))
            return True
        except OSError:
            return False
        finally:
            probe.close()

    with _lport_lock:
        for port in range(range_start, range_start + range_size):
            if port not in _allocated_lports and available(port):
                _allocated_lports.add(port)
                return port
        # Keep working when the configured range is occupied, but never guess
        # that an arbitrary fallback port is free.
        for port in range(40000, 60000):
            if port not in _allocated_lports and available(port):
                _allocated_lports.add(port)
                return port
        raise RuntimeError("No free local callback port is available")


def release_lport(port: int) -> None:
    with _lport_lock:
        _allocated_lports.discard(port)
