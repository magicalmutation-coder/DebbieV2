"""Invest Lab - the analysis the dashboard does not have.

A read-only analyst sitting beside modules\\invest: that module is a trading client
(T212 orders, positions) with a thin price history - 32 snapshots, one order. This
one fetches market history, computes risk and answers questions about a portfolio,
and never places an order.

Data sources, chosen because they need no key and no library:

  Yahoo     query1.finance.yahoo.com/v8/finance/chart   JSON, two years of daily
            closes; one source for shares, indices (^FTSE) and crypto (BTC-USD)
  CoinGecko api/v3/coins/<id>/market_chart             fallback for a coin id
            (`bitcoin`), which is not a Yahoo ticker

Stooq's CSV endpoint was the first choice and it now answers a bot-block page, which
is why it is not here - a free endpoint that decides to block you is not a data source.

Symbols are Yahoo tickers - `AAPL`, `MSFT`, `^FTSE`, `BTC-USD`, `LLOY.L`. T212 tickers
like `LLOYl_EQ` are not these; a mapping table is deliberately out of scope for v1,
because guessing one would produce confident nonsense about somebody's money.

State: <PAPY_DATA>/invest-lab-prices.json (a 12-hour price cache, prefixed with the
app name so it cannot collide with another app's file). The dashboard's own
jobs\\invest.db is opened read-only and copied out of, never written.
"""

import csv
import io
import json
import math
import os
import sqlite3
import statistics
import sys
import time
import urllib.parse
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from papyapp import App

app = App("invest-lab", version="1.0", label="Invest Lab",
          description="Market history, returns, volatility, drawdown and correlation for a portfolio - read-only analysis beside the trading module.")

UA = "papy-invest-lab/1.0"
CACHE_HOURS = 12


# ---- data ----------------------------------------------------------------

def _cache_path():
    return app.data_path("invest-lab-prices.json")


def _load_cache():
    doc = app.read_json("invest-lab-prices.json", {}) or {}
    return doc if isinstance(doc, dict) else {}


def _save_cache(cache):
    app.write_json("invest-lab-prices.json", cache)


def _yahoo(symbol):
    """Daily closes from Yahoo's chart endpoint - no key, and it also serves indices
    (^FTSE) and crypto (BTC-USD), so one source covers almost everything."""
    url = ("https://query1.finance.yahoo.com/v8/finance/chart/" +
           urllib.parse.quote(symbol) + "?range=2y&interval=1d")
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=25) as resp:
        doc = json.loads(resp.read().decode("utf-8", "replace"))
    chart = doc.get("chart") or {}
    if chart.get("error"):
        raise ValueError("%s: %s" % (symbol, (chart["error"] or {}).get("description") or "no data"))
    results = chart.get("result") or []
    if not results:
        raise ValueError("no data for " + symbol)
    res = results[0]
    stamps = res.get("timestamp") or []
    quote = ((res.get("indicators") or {}).get("quote") or [{}])[0]
    closes = quote.get("close") or []
    out = []
    for ts, px in zip(stamps, closes):
        if px is None:
            continue
        out.append((time.strftime("%Y-%m-%d", time.gmtime(float(ts))), float(px)))
    if not out:
        raise ValueError("no closes for " + symbol)
    return out


def _coingecko(symbol):
    url = "https://api.coingecko.com/api/v3/coins/" + urllib.parse.quote(symbol) + "/market_chart?vs_currency=usd&days=365"
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=25) as resp:
        doc = json.loads(resp.read().decode("utf-8"))
    prices = doc.get("prices") or []
    return [(time.strftime("%Y-%m-%d", time.gmtime(ms / 1000.0)), float(px)) for ms, px in prices]


def series(symbol, days=180, refresh=False):
    """Closing prices, oldest first, cached for twelve hours."""
    key = (symbol or "").strip().lower()
    if not key:
        raise ValueError("a symbol is required")
    cache = _load_cache()
    hit = cache.get(key)
    now = time.time()
    if hit and not refresh and (now - float(hit.get("at") or 0)) < CACHE_HOURS * 3600:
        rows = [tuple(r) for r in (hit.get("rows") or [])]
        return rows[-days:] if days else rows
    errors = []
    try:
        rows = _yahoo(key)
    except Exception as exc:
        errors.append(str(exc))
        try:
            # A CoinGecko id (bitcoin, ethereum) is not a Yahoo ticker; this is the
            # one fallback worth trying before saying no.
            rows = _coingecko(key)
        except Exception as exc2:
            errors.append(str(exc2))
            raise ValueError("no prices for %s (%s)" % (key, "; ".join(errors)))
    if not rows:
        raise ValueError("no prices for " + key)
    cache[key] = {"at": now, "rows": [[d, p] for d, p in rows[-800:]]}
    _save_cache(cache)
    return rows[-days:] if days else rows


# ---- maths ---------------------------------------------------------------

def log_returns(rows):
    out = []
    for i in range(1, len(rows)):
        a, b = rows[i - 1][1], rows[i][1]
        if a > 0 and b > 0:
            out.append(math.log(b / a))
    return out


def stats_for(rows):
    rets = log_returns(rows)
    if len(rets) < 2:
        return {"points": len(rows), "note": "not enough history"}
    mean = statistics.fmean(rets)
    sd = statistics.pstdev(rets)
    total = (rows[-1][1] / rows[0][1] - 1.0) if rows[0][1] > 0 else 0.0
    peak = -1e18
    worst = 0.0
    for _, px in rows:
        peak = max(peak, px)
        if peak > 0:
            worst = min(worst, px / peak - 1.0)
    return {
        "points": len(rows),
        "from": rows[0][0], "to": rows[-1][0],
        "first": rows[0][1], "last": rows[-1][1],
        "total_return": total,
        "volatility_annual": sd * math.sqrt(252),
        "avg_daily": mean,
        "max_drawdown": worst,
        "best_day": max(rets), "worst_day": min(rets),
    }


def correlation(a, b):
    """Daily log returns, aligned on date."""
    da = {d: p for d, p in a}
    db = {d: p for d, p in b}
    dates = sorted(set(da) & set(db))
    if len(dates) < 3:
        return None
    ra = log_returns([(d, da[d]) for d in dates])
    rb = log_returns([(d, db[d]) for d in dates])
    n = min(len(ra), len(rb))
    ra, rb = ra[-n:], rb[-n:]
    ma, mb = statistics.fmean(ra), statistics.fmean(rb)
    cov = sum((x - ma) * (y - mb) for x, y in zip(ra, rb)) / n
    sa = math.sqrt(sum((x - ma) ** 2 for x in ra) / n)
    sb = math.sqrt(sum((y - mb) ** 2 for y in rb) / n)
    if sa == 0 or sb == 0:
        return None
    return cov / (sa * sb)


def parse_symbols(text):
    return [s.strip().lower() for s in str(text or "").replace(",", " ").split() if s.strip()]


# ---- the dashboard's own database (read-only) ----------------------------

def read_snapshots(limit=30):
    db = os.path.join(app.data, "invest.db")
    if not os.path.exists(db):
        return []
    try:
        con = sqlite3.connect("file:%s?mode=ro" % db.replace("\\", "/"), uri=True)
        cur = con.execute("select taken,total,cash,invested,currency,source from snapshots order by id desc limit ?", (int(limit),))
        out = [{"taken": r[0], "total": r[1], "cash": r[2], "invested": r[3], "currency": r[4], "source": r[5]} for r in cur]
        con.close()
        return out
    except Exception:
        return []


# ---- routes --------------------------------------------------------------

@app.route("GET", "/holdings")
def r_holdings(req):
    snaps = read_snapshots(req.int_arg("limit", 10, 1, 200))
    return {"ok": True, "snapshots": snaps, "count": len(snaps)}


@app.route("GET", "/risk")
def r_risk(req):
    syms = parse_symbols(req.arg("symbols"))
    if not syms:
        return {"ok": False, "error": "symbols=AAPL,MSFT or ?symbols=AAPL%20MSFT"}, 400
    days = req.int_arg("days", 180, 20, 800)
    out = []
    for s in syms:
        try:
            out.append({"symbol": s, "stats": stats_for(series(s, days))})
        except Exception as exc:
            out.append({"symbol": s, "error": str(exc)})
    return {"ok": True, "days": days, "results": out}


# ---- tools ---------------------------------------------------------------

@app.tool("market_history", policy="allow",
          description="Closing prices for one market symbol over the last N days (Yahoo: shares, indices and crypto in one source). Use it before any claim about a trend. Symbols are Yahoo tickers: AAPL, ^FTSE, BTC-USD.",
          parameters={"type": "object",
                      "properties": {
                          "symbol": {"type": "string", "description": "e.g. AAPL, ^FTSE, BTC-USD"},
                          "days": {"type": "integer", "description": "How many trading days back, 10-800 (default 60)"}},
                      "required": ["symbol"]})
def t_history(args):
    sym = str(args.get("symbol") or "").strip()
    days = max(10, min(800, int(args.get("days") or 60)))
    rows = series(sym, days)
    if not rows:
        return "no prices for " + sym
    head = ["%s  %s" % (d, ("%.4f" % p).rstrip("0").rstrip(".")) for d, p in rows[-12:]]
    return "%s: %d closes %s..%s (last %d shown)\n%s" % (
        sym.lower(), len(rows), rows[0][0], rows[-1][0], len(head), "\n".join(head))


@app.tool("market_risk", policy="allow",
          description="Risk for one or more symbols: total return, annualised volatility, worst day, maximum drawdown, and the correlation between them. Read-only; it never places an order.",
          parameters={"type": "object",
                      "properties": {
                          "symbols": {"type": "string", "description": "Space or comma separated, e.g. 'AAPL MSFT'"},
                          "days": {"type": "integer", "description": "Trading days of history, 20-800 (default 180)"}},
                      "required": ["symbols"]})
def t_risk(args):
    syms = parse_symbols(args.get("symbols"))
    days = max(20, min(800, int(args.get("days") or 180)))
    if not syms:
        return "market_risk needs at least one symbol"
    lines = []
    loaded = {}
    for s in syms:
        try:
            rows = series(s, days)
            loaded[s] = rows
            st = stats_for(rows)
            if "note" in st:
                lines.append("%s: %s" % (s, st["note"]))
                continue
            lines.append("%-10s %s..%s  return %+6.1f%%  vol %5.1f%%/yr  maxDD %6.1f%%  worst day %+5.1f%%" % (
                s, st["from"], st["to"], st["total_return"] * 100,
                st["volatility_annual"] * 100, st["max_drawdown"] * 100, st["worst_day"] * 100))
        except Exception as exc:
            lines.append("%s: %s" % (s, exc))
    keys = [s for s in syms if s in loaded]
    if len(keys) > 1:
        lines.append("")
        for i in range(len(keys)):
            for j in range(i + 1, len(keys)):
                c = correlation(loaded[keys[i]], loaded[keys[j]])
                lines.append("correlation %s / %s: %s" % (
                    keys[i], keys[j], "not enough shared dates" if c is None else "%.2f" % c))
    return "\n".join(lines)


if __name__ == "__main__":
    app.serve()
