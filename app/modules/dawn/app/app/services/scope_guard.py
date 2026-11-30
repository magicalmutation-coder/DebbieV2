import ipaddress
import logging
from typing import Dict, List, Optional

from app.services.net_utils import resolve_host

logger = logging.getLogger(__name__)


# The policy this install starts with.  It is not a convenience default that
# can be ignored: ScopeGuard always runs, whether or not anybody ticked a box.
# The allow list is the operator's own LAN plus the Tailscale CGNAT range; the
# deny list is the handful of addresses a pentest must never touch even when
# Unrestricted is on (cloud metadata and the public resolvers).
DEFAULT_ALLOW = "192.168.123.0/24,100.64.0.0/10"
DEFAULT_DENY = "169.254.169.254/32,8.8.8.8/32,8.8.4.4/32,1.1.1.1/32,9.9.9.9/32"


def split_entries(value) -> List[str]:
    """Accept a comma/semicolon string or a list; return clean entries."""
    if isinstance(value, (list, tuple, set)):
        parts = [str(v) for v in value]
    else:
        parts = str(value or "").replace(";", ",").split(",")
    return [part.strip() for part in parts if part.strip()]


class ScopeGuard:
    """The single policy every scan and exploit is checked against.

    Rules, in order:

    * **deny always wins.**  A deny entry blocks a target even when
      ``unrestricted`` is on.  Deny is checked on hostnames, literal addresses
      and every CIDR that overlaps the target.
    * **allow is the default boundary.**  With Unrestricted off, a target must
      sit wholly inside one allow entry (and inside any per-scan narrowing).
      An empty allow list therefore means "nothing", which is honest.
    * **Unrestricted is one switch**, read from settings, never from a scan
      request.  It removes the allow boundary but not deny.
    * **per-scan narrowing can only narrow.**  ``narrowing`` entries are an
      additional boundary; they are never merged into the allow list, so a
      scan cannot widen the operator's policy.

    Hostnames are resolved before matching so a CIDR covers a domain target.
    An unresolvable target is blocked unless it is an explicit allow host,
    because "could not check" is not the same as "allowed".
    """

    def __init__(self, scan_config: Optional[Dict] = None, narrowing=None):
        cfg = scan_config or {}
        self.unrestricted = bool(cfg.get("scope_unrestricted", False))
        # A missing key means "fall back to the shipped policy"; an explicitly
        # empty string means the operator cleared the list and meant it.
        self.allow = split_entries(cfg["scope_allow"]) if "scope_allow" in cfg else split_entries(DEFAULT_ALLOW)
        self.deny = split_entries(cfg["scope_deny"]) if "scope_deny" in cfg else split_entries(DEFAULT_DENY)
        self.narrowing = split_entries(narrowing)

        self._allow_nets = self._parse(self.allow)
        self._deny_nets = self._parse(self.deny)
        self._narrow_nets = self._parse(self.narrowing)
        # Non-CIDR allow entries are exact hostnames (case-insensitive).
        self._allow_hosts = [e.lower() for e in self.allow if self._is_host(e)]
        self._deny_hosts = [e.lower() for e in self.deny if self._is_host(e)]

    @staticmethod
    def _parse(entries: List[str]):
        nets = []
        for entry in entries:
            try:
                nets.append(ipaddress.ip_network(entry, strict=False))
            except ValueError:
                if ScopeGuard._is_host(entry):
                    continue
                logger.warning("Invalid scope entry ignored: %s", entry)
        return nets

    @staticmethod
    def _is_host(entry: str) -> bool:
        text = str(entry or "").strip().lower()
        if not text or "/" in text:
            return False
        try:
            ipaddress.ip_address(text)
            return False
        except ValueError:
            return True

    @staticmethod
    def _targets(target: str):
        parts = [p.strip() for p in str(target).replace(";", ",").split(",") if p.strip()]
        return parts or [str(target).strip()]

    @staticmethod
    def _resolve_ips(token: str) -> List[str]:
        return resolve_host(token)

    def check(self, target: str) -> Dict[str, object]:
        """Return {allowed, reason, rule, resolved_targets} for a target."""
        if not str(target or "").strip():
            return {"allowed": False, "reason": "empty target", "rule": "allow"}

        # Fast path: unrestricted and nothing denied can never block.
        if self.unrestricted and not self.deny:
            return {"allowed": True, "reason": "unrestricted", "rule": None}

        validated_targets = []
        for token in self._targets(target):
            host = token.lower()

            # Deny first, by hostname, so a deny host blocks before resolution.
            if host in self._deny_hosts:
                return {"allowed": False, "reason": f"{token} matches deny host {host}", "rule": "deny"}

            try:
                target_net = ipaddress.ip_network(token, strict=False)
                target_nets = [target_net]
                validated_targets.append(
                    str(target_net) if "/" in token else str(target_net.network_address)
                )
                is_allow_host = False
            except ValueError:
                resolved = self._resolve_ips(token)
                if not resolved:
                    if host in self._allow_hosts:
                        continue
                    return {"allowed": False, "reason": f"{token} cannot be resolved for scope validation", "rule": "allow"}
                target_nets = [ipaddress.ip_network(ip, strict=False) for ip in resolved]
                validated_targets.extend(resolved)
                is_allow_host = host in self._allow_hosts

            for target_net in target_nets:
                for net in self._deny_nets:
                    if target_net.version == net.version and target_net.overlaps(net):
                        return {"allowed": False, "reason": f"{token} overlaps deny rule {net}", "rule": "deny"}

            if self.unrestricted or is_allow_host:
                continue

            if not self.allow:
                return {"allowed": False, "reason": "no allowlist is configured (or Unrestricted is off)", "rule": "allow"}

            if not all(
                any(
                    target_net.version == net.version and target_net.subnet_of(net)
                    for net in self._allow_nets
                )
                for target_net in target_nets
            ):
                return {"allowed": False, "reason": f"{token} not wholly within allowlist", "rule": "allow"}

            if self._narrow_nets and not all(
                any(
                    target_net.version == net.version and target_net.subnet_of(net)
                    for net in self._narrow_nets
                )
                for target_net in target_nets
            ):
                return {"allowed": False, "reason": f"{token} outside this scan's narrowed target", "rule": "allow"}

        return {
            "allowed": True,
            "reason": "unrestricted (deny list still applies)" if self.unrestricted else "within scope",
            "rule": None,
            "resolved_targets": validated_targets,
        }

    def status(self) -> Dict[str, object]:
        return {
            "enforced": True,
            "unrestricted": self.unrestricted,
            "allow": self.allow,
            "deny": self.deny,
            "narrowing": self.narrowing,
            "default_allow": split_entries(DEFAULT_ALLOW),
            "default_deny": split_entries(DEFAULT_DENY),
        }
