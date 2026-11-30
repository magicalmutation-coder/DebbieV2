"""Weather for Dawn's HUD, from Open-Meteo.

Mirrors the main app's weather path (server.js weatherForPlace) so both show the
same numbers. Results are cached for CACHE_SECONDS because the HUD polls, and
Open-Meteo is free but rate-limited. Every failure returns None instead of raising:
a weather outage must never break the Dawn dashboard.
"""

import json
import logging
import threading
import time
import urllib.parse
import urllib.request

log = logging.getLogger(__name__)

CACHE_SECONDS = 15 * 60
TIMEOUT_SECONDS = 8
_GEOCODE = "https://geocoding-api.open-meteo.com/v1/search"
_FORECAST = "https://api.open-meteo.com/v1/forecast"

_lock = threading.Lock()
_cache = {"place": None, "at": 0.0, "value": None}


def _get_json(url):
    req = urllib.request.Request(url, headers={"User-Agent": "Dawn/1.0"})
    with urllib.request.urlopen(req, timeout=TIMEOUT_SECONDS) as resp:
        return json.loads(resp.read().decode("utf-8"))


def _describe(code):
    # WMO weather interpretation codes, as used by Open-Meteo.
    table = {
        0: ("Clear sky", "☀️"), 1: ("Mainly clear", "🌤️"), 2: ("Partly cloudy", "⛅"),
        3: ("Overcast", "☁️"), 45: ("Fog", "🌫️"), 48: ("Icy fog", "🌫️"),
        51: ("Light drizzle", "🌦️"), 53: ("Drizzle", "🌦️"), 55: ("Heavy drizzle", "🌧️"),
        61: ("Light rain", "🌦️"), 63: ("Rain", "🌧️"), 65: ("Heavy rain", "🌧️"),
        71: ("Light snow", "🌨️"), 73: ("Snow", "🌨️"), 75: ("Heavy snow", "❄️"),
        80: ("Rain showers", "🌦️"), 81: ("Rain showers", "🌧️"), 82: ("Violent showers", "⛈️"),
        95: ("Thunderstorm", "⛈️"), 96: ("Thunderstorm, hail", "⛈️"), 99: ("Thunderstorm, hail", "⛈️"),
    }
    return table.get(int(code), ("Unknown", "🌡️"))


def fetch_weather(place):
    """Return {place, current, daily} for `place`, or None if unavailable."""
    place = (place or "").strip()
    if not place:
        return None
    now = time.time()
    with _lock:
        if _cache["place"] == place and now - _cache["at"] < CACHE_SECONDS and _cache["value"]:
            return _cache["value"]

    try:
        geo = _get_json(_GEOCODE + "?" + urllib.parse.urlencode(
            {"name": place, "count": 1, "language": "en", "format": "json"}))
        hit = (geo.get("results") or [None])[0]
        if not hit:
            return None
        params = urllib.parse.urlencode({
            "latitude": hit["latitude"], "longitude": hit["longitude"],
            "current": "temperature_2m,apparent_temperature,relative_humidity_2m,"
                       "weather_code,wind_speed_10m",
            "daily": "weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max",
            "timezone": "auto", "forecast_days": 3,
        })
        fc = _get_json(_FORECAST + "?" + params)
    except Exception as exc:  # network, DNS, bad JSON: all soft failures
        log.warning("weather fetch failed for %r: %s", place, exc)
        return None

    cur = fc.get("current") or {}
    daily = fc.get("daily") or {}
    label = ", ".join(p for p in [hit.get("name"), hit.get("admin1"), hit.get("country")] if p)

    desc, icon = _describe(cur.get("weather_code", -1))
    days = []
    for i, date in enumerate(daily.get("time") or []):
        dd, di = _describe((daily.get("weather_code") or [])[i])
        days.append({
            "date": date, "desc": dd, "icon": di,
            "maxC": (daily.get("temperature_2m_max") or [None])[i],
            "minC": (daily.get("temperature_2m_min") or [None])[i],
            "precipPct": (daily.get("precipitation_probability_max") or [None])[i],
        })

    value = {
        "place": label,
        "current": {
            "tempC": cur.get("temperature_2m"),
            "feelsC": cur.get("apparent_temperature"),
            "humidity": cur.get("relative_humidity_2m"),
            "windKph": cur.get("wind_speed_10m"),
            "desc": desc, "icon": icon,
        },
        "daily": days,
    }
    with _lock:
        _cache.update({"place": place, "at": time.time(), "value": value})
    return value
