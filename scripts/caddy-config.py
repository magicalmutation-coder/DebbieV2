#!/usr/bin/env python3
"""Generate /data/caddy/Caddyfile from the environment and the editable site list.

One front door for everything:
  * :8443  the public Funnel vhost (games + landing page only)
  * :8444  named LAN sites over TLS (Caddy's internal CA), one per entry
  * :8080  HTTP, redirecting to the matching HTTPS name

The site list lives in /data/caddy/sites.json so Settings can edit it:

    [{"host": "lanes.example.co.uk",
      "upstream": "host.docker.internal:3100",
      "tls": "internal",          # internal | auto | off
      "auth": true}]              # also send the player sign-in routes here

Seeded once from the environment; after that the file is the truth.
"""
import json
import os
import pathlib
import sys

CADDY_DIR = pathlib.Path(os.environ.get("CADDY_DIR", "/data/caddy"))
SITES = CADDY_DIR / "sites.json"
UI_PORT = os.environ.get("PA_UI_PORT", "7795")
PUBLIC_DOMAIN = os.environ.get("PA_TLS_DOMAIN", "").strip()
GAMES_DOMAIN = os.environ.get("PA_GAMES_DOMAIN", "").strip()
SL_PORT = os.environ.get("PA_STARLANES_PORT", "3100")
TT_PORT = os.environ.get("PA_TAPTAP_PORT", "3001")

AUTH_PATHS = (
    "/games/login /api/modules/gameusers/* "
    "/assets/theme.css /assets/qrcode.js /assets/embed.js"
)

# The only player routes a guest may reach on the public vhost. Everything else
# under /api/ is answered 404 there, so the dashboard, settings, jobs and the
# agent are not merely unauthorised - they are not routed to the app at all.
#
# This list is deliberately explicit rather than /api/modules/gameusers/*: the
# operator routes (list, add, reset, block, catalog) live under the same prefix,
# and a wildcard would put the decision entirely inside the app. Two gates is
# the point.
PUBLIC_PLAYER_PATHS = (
    "/games /games/* "
    "/api/modules/gameusers/login "
    "/api/modules/gameusers/me "
    "/api/modules/gameusers/logout "
    "/api/modules/gameusers/bridge "
    "/api/modules/gameusers/games "
    "/api/modules/gameusers/signup "
    "/api/modules/gameusers/verify "
    "/api/modules/gameusers/verify/resend "
    "/api/modules/gameusers/totp/* "
    # The mutant arcade: eleven self-contained pages with no server calls of their
    # own (a best score lives in localStorage). Listed one by one on purpose - a
    # wildcard here would also expose every other module page.
    "/invaders /pong /snake /breakout /whack /asteroids "
    "/missile /defender /galaga /memory /stacker"
)

# The sign-in page loads the shared theme and the QR library; the hub is
# self-contained. Nothing here may be framed or used as a form target off-origin.
PLAYER_CSP = (
    "default-src 'self'; img-src 'self' data:; "
    "style-src 'self' 'unsafe-inline'; script-src 'self' 'unsafe-inline'; "
    "connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'"
)


def default_sites():
    if not GAMES_DOMAIN:
        return []
    lanes = os.environ.get("PA_STARLANES_HOST") or "lanes." + GAMES_DOMAIN
    ttg = os.environ.get("PA_TAPTAP_HOST") or "ttg." + GAMES_DOMAIN
    return [
        {"host": lanes, "upstream": "host.docker.internal:" + SL_PORT, "tls": "internal", "auth": True},
        {"host": ttg, "upstream": "host.docker.internal:" + TT_PORT, "tls": "internal", "auth": True},
    ]


def load_sites():
    if SITES.is_file():
        try:
            data = json.loads(SITES.read_text(encoding="utf-8"))
            if isinstance(data, list):
                return data
        except Exception as exc:
            print("caddy-config: sites.json is invalid (%s); using defaults" % exc, file=sys.stderr)
    sites = default_sites()
    CADDY_DIR.mkdir(parents=True, exist_ok=True)
    SITES.write_text(json.dumps(sites, indent=2) + "\n", encoding="utf-8")
    return sites


def public_block():
    if not PUBLIC_DOMAIN:
        return ""
    return """
# Guests cannot join a tailnet. Tailscale Funnel terminates TLS on the host at
# 443 and proxies here, so this vhost exposes the game module, its assets and a
# static landing page - and nothing else. The dashboard stays private.
:8443 {
\troot * /data/public

\t@games path /api/modules/games* /assets/*
\thandle @games {
\t\treverse_proxy 127.0.0.1:%(port)s
\t}

\t# Player sign-in and the player hub: the only account pages a guest may see.
\t# /games is the hub for a signed-in player and the Game House lobby for the
\t# dashboard - the app decides, because only it can see the session cookie.
\t@player path %(player)s
\thandle @player {
\t\theader {
\t\t\tX-Content-Type-Options nosniff
\t\t\tX-Frame-Options DENY
\t\t\tReferrer-Policy no-referrer
\t\t\tX-Robots-Tag noindex
\t\t\tContent-Security-Policy "%(csp)s"
\t\t}
\t\treverse_proxy 127.0.0.1:%(port)s
\t}

\t@api path /api/*
\thandle @api {
\t\trespond "not found" 404
\t}

\thandle {
\t\theader {
\t\t\tX-Content-Type-Options nosniff
\t\t\tX-Frame-Options DENY
\t\t\tReferrer-Policy no-referrer
\t\t\tX-Robots-Tag noindex
\t\t\tContent-Security-Policy "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'"
\t\t}
\t\ttry_files {path} /index.html
\t\tfile_server
\t}
}
""" % {"port": UI_PORT, "player": PUBLIC_PLAYER_PATHS, "csp": PLAYER_CSP}


def auth_block(enabled):
    if not enabled:
        return ""
    # Caddy wants the opening brace to end its line; an inline block is a parse
    # error ("Unexpected next token after '{'").
    return (
        "\t\t@auth path " + AUTH_PATHS + "\n"
        "\t\thandle @auth {\n"
        "\t\t\treverse_proxy 127.0.0.1:" + UI_PORT + "\n"
        "\t\t}\n"
    )


def api_block(site):
    # A game can be two processes: a web page and a game server behind it. Tap-Tap
    # is exactly that - Next.js on 3001 for the page, the socket.io server on 8081
    # for everything that moves - and its client connects to `wss://<page host>`
    # when the page is https (client/network/socket.js), so the proxy has to split
    # them or the game loads and then cannot connect at all.
    #
    # Set on the site as:
    #   "api": "host.docker.internal:8081",
    #   "api_paths": ["/socket.io/*", "/api/*"]        (the default)
    api = str(site.get("api", "")).strip()
    if not api:
        return "", []
    paths = site.get("api_paths")
    if not isinstance(paths, list) or not paths:
        paths = ["/socket.io/*", "/api/*"]
    paths = [str(p).strip() for p in paths if str(p).strip()]
    if not paths:
        return "", []
    block = (
        "\t\t@gameapi path " + " ".join(paths) + "\n"
        "\t\thandle @gameapi {\n"
        "\t\t\treverse_proxy " + api + "\n"
        "\t\t}\n"
    )
    return block, paths


def site_blocks(sites):
    out = []
    for site in sites:
        host = str(site.get("host", "")).strip().lower()
        upstream = str(site.get("upstream", "")).strip()
        if not host or not upstream:
            continue
        mode = str(site.get("tls", "internal")).strip().lower()
        auth = auth_block(bool(site.get("auth", True)))
        api, _paths = api_block(site)

        if mode == "off":
            out.append(
                "\nhttp://%s:8080 {\n\troute {\n%s%s\t\treverse_proxy %s\n\t}\n}\n"
                % (host, auth, api, upstream)
            )
            continue

        if mode == "auto":
            # A public name with a real certificate. This has to listen on the
            # standard ports: ACME HTTP-01 is fetched from port 80, and TLS-ALPN
            # from 443, so a site on :8444 can never obtain a certificate no
            # matter what Caddy is told. Both listeners are in this block, so
            # Caddy does the redirect and the certificate itself.
            out.append(
                "\nhttp://%s {\n\tredir https://%s{uri} permanent\n}\n"
                "\nhttps://%s {\n\troute {\n%s%s\t\treverse_proxy %s\n\t}\n}\n"
                % (host, host, host, auth, api, upstream)
            )
            continue

        if mode == "internal-public":
            # A private-CA certificate on the standard ports. For a name that is
            # only served inside the network - a public CA cannot vouch for it, and
            # the gateway answering 443 on the WAN address means ACME can never
            # complete anyway. Devices trust it by installing the root once.
            out.append(
                "\nhttp://%s {\n\tredir https://%s{uri} permanent\n}\n"
                "\nhttps://%s {\n\ttls internal\n\troute {\n%s%s\t\treverse_proxy %s\n\t}\n}\n"
                % (host, host, host, auth, api, upstream)
            )
            continue

        tls_line = "\ttls internal\n" if mode == "internal" else ""
        out.append(
            "\nhttp://%s:8080 {\n\tredir https://%s{uri} permanent\n}\n"
            "\nhttps://%s:8444 {\n%s\troute {\n%s%s\t\treverse_proxy %s\n\t}\n}\n"
            % (host, host, host, tls_line, auth, api, upstream)
        )
    return "".join(out)


def main():
    sites = load_sites()
    email = os.environ.get("PA_TLS_EMAIL", "").strip()
    header = (
        "{\n"
        "\tadmin 127.0.0.1:2019\n"
        # The ACME account address for a "tls": "auto" site. Without it Caddy still
        # issues, but Let's Encrypt has nobody to warn when a renewal is about to
        # fail, which is how a certificate expires silently three months later.
        + (("\temail %s\n" % email) if email else "")
        # A "tls": "auto" site should ask Let's Encrypt directly. Caddy's default
        # order tries ZeroSSL first, and a ZeroSSL failure is reported only in the
        # log - one issuer, one failure mode, is easier to reason about on a host
        # where 443 may or may not reach us.
        + ("\tacme_ca https://acme-v02.api.letsencrypt.org/directory\n"
           if any(str(s.get("tls", "")).lower() == "auto" for s in sites) else "")
        + "\t# The internal CA and certificates live in the volume, so the LAN names\n"
        "\t# keep the same certificate across container rebuilds.\n"
        "\tstorage file_system /data/caddy/storage\n"
        "}\n"
    )
    body = header + public_block() + site_blocks(sites)
    CADDY_DIR.mkdir(parents=True, exist_ok=True)
    tmp = CADDY_DIR / "Caddyfile.tmp"
    tmp.write_text(body, encoding="utf-8")
    tmp.replace(CADDY_DIR / "Caddyfile")
    print("caddy-config: %d named site(s), public=%s"
          % (len(sites), "yes" if PUBLIC_DOMAIN else "no"))


if __name__ == "__main__":
    main()
