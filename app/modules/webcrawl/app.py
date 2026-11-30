"""Web crawl - walk a site the way a reader would, then report what is there.

The Python port of modules\\webcrawl\\webcrawl.psm1. Breadth-first over one origin,
GET only, a hard page cap and an overall deadline: this maps a site (what pages
exist, which links are broken, what each page calls itself) rather than scraping
it. Same two tools, same report shape, same JSON file in the workspace.
"""

import datetime
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from papyapp import App

app = App("webcrawl", version="1.1", label="Web crawl",
          description="Walk a site: fetch a page, follow internal links breadth-first up to a cap, and report pages, broken links, titles and sizes.")

UA = "poweragent-crawl/1.0 (+read-only)"


def workspace():
    root = (app.root or "").strip() or app.data
    return os.path.join(root, "workspace")


def resolve_url(base, href):
    """Absolute, fragment-free, http/https only."""
    if not href:
        return ""
    import html as html_mod
    h = html_mod.unescape(str(href).strip())
    if not h:
        return ""
    if re.match(r"(?i)^(mailto|tel|javascript|data):", h):
        return ""
    try:
        u = urllib.parse.urljoin(base, h)
        p = urllib.parse.urlsplit(u)
        if p.scheme not in ("http", "https"):
            return ""
        # Drop the fragment, keep the rest, and trim a trailing slash as UriBuilder did.
        return urllib.parse.urlunsplit((p.scheme, p.netloc, p.path, p.query, "")).rstrip("/")
    except Exception:
        return ""


def origin_of(url):
    try:
        p = urllib.parse.urlsplit(url)
        port = "" if (p.port is None or (p.scheme == "http" and p.port == 80) or (p.scheme == "https" and p.port == 443)) else ":%d" % p.port
        return p.scheme + "://" + (p.hostname or "") + port
    except Exception:
        return ""


def page_title(html_text):
    if not html_text:
        return ""
    m = re.search(r"(?is)<title[^>]*>(.*?)</title>", html_text)
    if not m:
        return ""
    import html as html_mod
    t = re.sub(r"(?s)<[^>]+>", " ", m.group(1))
    t = html_mod.unescape(t)
    return re.sub(r"\s+", " ", t).strip()


def page_links(html_text, base_url):
    out = []
    if not html_text:
        return out
    import html as html_mod
    for m in re.finditer(r"""(?is)<a\s[^>]*href\s*=\s*["']([^"']+)["'][^>]*>(.*?)</a>""", html_text):
        u = resolve_url(base_url, m.group(1))
        if not u:
            continue
        text = re.sub(r"(?s)<[^>]+>", " ", m.group(2))
        text = re.sub(r"\s+", " ", html_mod.unescape(text)).strip()
        if len(text) > 80:
            text = text[:80]
        out.append({"url": u, "text": text})
    return out


def fetch(url, timeout_s=15):
    req = urllib.request.Request(url, headers={"User-Agent": UA}, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=timeout_s) as resp:
            status = int(getattr(resp, "status", 200) or 200)
            ctype = resp.headers.get("Content-Type", "") or ""
            final = resp.geturl() or url
            body = ""
            if re.search(r"(?i)text/html|application/xhtml|text/plain", ctype):
                raw = resp.read()
                body = raw.decode("utf-8", "replace")
            return {"ok": True, "status": status, "final": final, "type": ctype,
                    "body": body, "bytes": len(body), "error": ""}
    except urllib.error.HTTPError as exc:
        # A 404 is an answer, not a failure: the crawl reports its status.
        ctype = exc.headers.get("Content-Type", "") if exc.headers else ""
        body = ""
        if re.search(r"(?i)text/html|application/xhtml|text/plain", ctype or ""):
            try:
                body = exc.read().decode("utf-8", "replace")
            except Exception:
                body = ""
        return {"ok": True, "status": int(exc.code or 0), "final": url, "type": ctype or "",
                "body": body, "bytes": len(body), "error": ""}
    except Exception as exc:
        return {"ok": False, "status": 0, "final": url, "type": "", "body": "", "bytes": 0,
                "error": str(exc)}


@app.tool("extract_links", policy="allow",
          description="Every link on one page, resolved to absolute URLs, with its text and whether it is internal. One GET, no following.",
          parameters={"type": "object", "properties": {
              "url": {"type": "string", "description": "Page URL"},
          }, "required": ["url"]})
def t_extract_links(args):
    url = str(args.get("url") or "")
    if not url:
        return "url is required"
    if not re.match(r"(?i)^https?://", url):
        return "url must start with http:// or https://"

    page = fetch(url, 20)
    if not page["ok"]:
        return "could not fetch %s: %s" % (url, page["error"])
    links = page_links(page["body"], page["final"])
    origin = origin_of(url)
    seen = set()
    lines = ["links on %s  HTTP %d  %d link(s)" % (page["final"], page["status"], len(links))]
    for link in links:
        if link["url"] in seen:
            continue
        seen.add(link["url"])
        internal = link["url"].lower().startswith(origin.lower())
        lines.append("  %s  %s%s" % ("in " if internal else "out", link["url"],
                                     ("   " + link["text"]) if link["text"] else ""))
        if len(lines) > 120:
            lines.append("  ... (truncated)")
            break
    return "\n".join(lines)


@app.tool("crawl_site", policy="ask",
          description="Crawl a site breadth-first from one URL and report what is there: pages reached, HTTP status, title, size, link count, and every broken link with the page that linked to it. Same origin by default, GET only, hard page cap. Writes a JSON report to the workspace when write_report is true.",
          parameters={"type": "object", "properties": {
              "url": {"type": "string", "description": "Starting URL, http or https"},
              "max_pages": {"type": "integer", "description": "Page cap, default 20, max 200"},
              "max_depth": {"type": "integer", "description": "Link depth from the start page, default 2, max 5"},
              "same_origin": {"type": "boolean", "description": "Stay on the start URL origin (default true); false follows external links too"},
              "timeout_s": {"type": "integer", "description": "Overall seconds, default 120, max 600"},
              "write_report": {"type": "boolean", "description": "Write workspace\\crawl-<host>-<time>.json (default true)"},
          }, "required": ["url"]})
def t_crawl_site(args):
    start = str(args.get("url") or "")
    if not start:
        return "url is required"
    if not re.match(r"(?i)^https?://", start):
        return "url must start with http:// or https://"

    max_pages = min(200, max(1, int(args.get("max_pages") or 20)))
    max_depth = min(5, max(0, int(args.get("max_depth") if args.get("max_depth") is not None else 2)))
    same_origin = True if args.get("same_origin") is None else bool(args.get("same_origin"))
    timeout = min(600, max(10, int(args.get("timeout_s") or 120)))
    write = True if args.get("write_report") is None else bool(args.get("write_report"))

    origin = origin_of(start)
    began = time.monotonic()
    deadline = began + timeout

    queue = [(resolve_url(start, start), 0)]
    seen = set()
    pages = []
    broken = []
    skipped = 0

    while queue and len(pages) < max_pages and time.monotonic() < deadline:
        item_url, depth = queue.pop(0)
        if not item_url or item_url in seen:
            continue
        seen.add(item_url)

        page = fetch(item_url, min(20, timeout))
        title = ""
        links = []
        if page["ok"] and page["body"]:
            title = page_title(page["body"])
            links = page_links(page["body"], page["final"])

        rec = {"url": item_url, "status": int(page["status"]), "title": title,
               "bytes": int(page["bytes"]), "links": len(links), "depth": depth,
               "error": "" if page["ok"] else page["error"]}
        pages.append(rec)
        if not page["ok"] or page["status"] >= 400:
            broken.append(rec)

        if page["ok"] and depth < max_depth:
            for link in links:
                if link["url"] in seen:
                    continue
                if same_origin and not link["url"].lower().startswith(origin.lower()):
                    skipped += 1
                    continue
                queue.append((link["url"], depth + 1))

    elapsed = time.monotonic() - began
    # PowerShell's Round(x, 1).ToString() prints "0" rather than "0.0"; match it.
    secs = ("%.1f" % elapsed).rstrip("0").rstrip(".")
    broken_links = [p for p in broken if p["status"] >= 400 or p["status"] == 0]
    ok_pages = [p for p in pages if 200 <= p["status"] < 400]

    lines = ["crawl %s  %d page(s)  %d ok  %d broken  %ss"
             % (start, len(pages), len(ok_pages), len(broken_links), secs)]
    lines.append("origin %s  depth %d  cap %d%s"
                 % (origin, max_depth, max_pages,
                    ("  external links skipped: %d" % skipped) if skipped else ""))
    lines.append("")
    for p in pages:
        split = urllib.parse.urlsplit(p["url"])
        label = "/" + (split.path.lstrip("/") + (("?" + split.query) if split.query else ""))
        if label == "/":
            label = "/"
        lines.append("  [%d] %s%s  (%d B, %d links)"
                     % (p["status"], label, ("  " + p["title"]) if p["title"] else "",
                        p["bytes"], p["links"]))
    if broken_links:
        lines.append("")
        lines.append("broken:")
        for b in broken_links:
            lines.append("  %s  %s" % (b["url"], ("HTTP %d" % b["status"]) if b["status"] else b["error"]))
    if queue:
        lines.append("")
        lines.append("stopped with %d page(s) still queued (cap or timeout)" % len(queue))

    if write:
        try:
            folder = workspace()
            os.makedirs(folder, exist_ok=True)
            host_name = re.sub(r"[^A-Za-z0-9._-]", "_", urllib.parse.urlsplit(start).hostname or "site")
            stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
            path = os.path.join(folder, "crawl-%s-%s.json" % (host_name, stamp))
            doc = {"start": start, "origin": origin, "pages": pages, "broken": broken_links,
                   "seconds": round(elapsed, 1)}
            with open(path, "w", encoding="utf-8", newline="\n") as f:
                f.write(json.dumps(doc, ensure_ascii=False, indent=2).replace("\n", "\r\n"))
            lines.append("")
            lines.append("report: " + path)
        except Exception:
            pass

    return "\n".join(lines)


if __name__ == "__main__":
    app.serve()
