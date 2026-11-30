"""Weather - one place, three layers, all keyless.

The Python port of modules\\weather. The route shapes are the ones the existing page
already asks for, so the 28 KB of map/canvas JavaScript is reused unchanged.

  Open-Meteo   current, hourly and daily, and a 9x9 wind grid (one request, many
               coordinates - cheaper than one request per cell)
  RainViewer   radar frames; the page draws the tiles, the server only lists them
  NASA GIBS    true-colour satellite passes, probed backwards because "default" lags
               the clock and a future date returns 404

Everything is fetched here rather than in the page: these endpoints have no CORS headers
worth relying on, and one cache in jobs\\weather-cache serves both the page and the tools.

Settings are read from ollamamon.settings.json (weather.place / lat / lon / units) because
a python app has no settings schema of its own. Read-only, and defaults if absent.
"""

import hashlib
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from papyapp import App, Response

app = App("weather", version="3.0", label="Weather",
          description="Current conditions, a seven-day forecast, a wind field, rain radar and satellite passes for the configured place. No API key.")

UA = "papy-weather/3.0"
DEFAULTS = {"place": "Bristol", "lat": 51.4545, "lon": -2.5879, "units": "metric"}
COMPASS = ["N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE",
           "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW"]
GIBS = "https://gibs.earthdata.nasa.gov/wmts/epsg3857/best/"
GIBS_LAYERS = [
    ("VIIRS_NOAA20_CorrectedReflectance_TrueColor", "VIIRS NOAA-20"),
    ("MODIS_Terra_CorrectedReflectance_TrueColor", "MODIS Terra"),
    ("VIIRS_SNPP_CorrectedReflectance_TrueColor", "VIIRS SNPP"),
]


# ---- settings, cache, http ----------------------------------------------

def host_root():
    return (app.root or "").strip()


_settings = {"at": 0.0, "config": {}}


def config():
    """weather.* out of the dashboard's settings file, cached for a minute."""
    now = time.time()
    if now - _settings["at"] < 60 and _settings["config"]:
        return _settings["config"]
    cfg = {}
    path = os.path.join(host_root(), "ollamamon.settings.json") if host_root() else ""
    if path and os.path.exists(path):
        try:
            with open(path, "r", encoding="utf-8") as fh:
                doc = json.load(fh)
            cfg = doc.get("config") or {}
        except Exception:
            cfg = {}
    _settings["config"] = cfg
    _settings["at"] = now
    return cfg


def setting(key, default):
    v = config().get(key)
    if v is None or str(v).strip() == "":
        return default
    return v


def point():
    lat = float(setting("weather.lat", DEFAULTS["lat"]))
    lon = float(setting("weather.lon", DEFAULTS["lon"]))
    if not (-90 <= lat <= 90):
        lat = DEFAULTS["lat"]
    if not (-180 <= lon <= 180):
        lon = DEFAULTS["lon"]
    units = "imperial" if str(setting("weather.units", "metric")) == "imperial" else "metric"
    return {"lat": lat, "lon": lon, "place": str(setting("weather.place", DEFAULTS["place"])), "units": units}


def cache_dir():
    d = os.path.join(app.data, "weather-cache")
    os.makedirs(d, exist_ok=True)
    return d


def fetch(url, cache_name="", max_age_minutes=10, timeout=30, head=False):
    """-> (ok, body, cached, error). One retry, a real UA, optional file cache."""
    cache = os.path.join(cache_dir(), cache_name + ".json") if cache_name else ""
    if cache and max_age_minutes > 0 and os.path.exists(cache):
        try:
            if (time.time() - os.path.getmtime(cache)) / 60.0 < max_age_minutes:
                with open(cache, "r", encoding="utf-8") as fh:
                    return True, fh.read(), True, ""
        except Exception:
            pass
    for attempt in (0, 1):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": UA},
                                         method="HEAD" if head else "GET")
            with urllib.request.urlopen(req, timeout=max(5, timeout)) as resp:
                body = "" if head else resp.read(8 * 1024 * 1024).decode("utf-8", "replace")
            if cache and body:
                try:
                    with open(cache, "w", encoding="utf-8") as fh:
                        fh.write(body)
                except Exception:
                    pass
            return True, body, False, ""
        except urllib.error.HTTPError as exc:
            if exc.code == 404:
                return False, "", False, "HTTP 404"
            if attempt:
                return False, "", False, "HTTP %s" % exc.code
        except Exception as exc:
            if attempt:
                return False, "", False, str(exc)
    return False, "", False, "fetch failed"


def as_json(text):
    try:
        return json.loads(text) if text else None
    except Exception:
        return None


def cache_name(prefix, key):
    digest = hashlib.sha1(str(key).encode("utf-8")).hexdigest()[:12]
    return "%s-%s" % (prefix, digest)


def wind_name(degrees):
    try:
        return COMPASS[int(round((float(degrees) % 360) / 22.5)) % 16]
    except Exception:
        return ""


def weather_text(code):
    try:
        c = int(code)
    except Exception:
        return "cloudy"
    if c in (0,):
        return "clear"
    if c == 1:
        return "mostly clear"
    if c == 2:
        return "partly cloudy"
    if c == 3:
        return "overcast"
    if c == 45:
        return "fog"
    if c == 48:
        return "freezing fog"
    if c in (51, 53, 55, 56, 57):
        return "drizzle"
    if c in (61, 63, 65, 66, 67):
        return "rain"
    if c in (71, 73, 75, 77):
        return "snow"
    if c in (80, 81, 82):
        return "rain showers"
    if c in (85, 86):
        return "snow showers"
    if c in (95, 96, 99):
        return "thunderstorm"
    return "cloudy"


def num(v, default=0.0):
    try:
        return float(v)
    except Exception:
        return default


def rnd(v):
    return int(round(num(v)))


# ---- the data ------------------------------------------------------------

def now_block():
    p = point()
    imperial = p["units"] == "imperial"
    unit = ("&temperature_unit=fahrenheit&wind_speed_unit=mph&precipitation_unit=inch"
            if imperial else "&wind_speed_unit=kmh")
    url = ("https://api.open-meteo.com/v1/forecast?latitude=%s&longitude=%s"
           "&current=temperature_2m,relative_humidity_2m,apparent_temperature,is_day,precipitation,"
           "weather_code,cloud_cover,pressure_msl,wind_speed_10m,wind_direction_10m,wind_gusts_10m"
           "&hourly=temperature_2m,precipitation_probability,weather_code,wind_speed_10m,wind_direction_10m"
           "&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max,sunrise,sunset"
           "&forecast_days=7&forecast_hours=13&timezone=auto%s" % (p["lat"], p["lon"], unit))
    ok, body, cached, error = fetch(url, "now-%s_%s-%s" % (p["lat"], p["lon"], p["units"]), 10, 25)
    if not ok:
        return {"ok": False, "error": error, "place": p["place"]}
    doc = as_json(body)
    cur = (doc or {}).get("current") or {}
    if not cur:
        return {"ok": False, "error": "Open-Meteo returned no current block", "place": p["place"]}

    hourly = []
    try:
        times = doc["hourly"]["time"]
        for i in range(1, min(13, len(times))):
            hourly.append({
                "time": str(times[i]),
                "temp": num(doc["hourly"]["temperature_2m"][i]),
                "rain": rnd(doc["hourly"]["precipitation_probability"][i]),
                "code": rnd(doc["hourly"]["weather_code"][i]),
                "text": weather_text(doc["hourly"]["weather_code"][i]),
                "wind": num(doc["hourly"]["wind_speed_10m"][i]),
                "dir": num(doc["hourly"]["wind_direction_10m"][i]),
            })
    except Exception:
        pass

    daily = []
    try:
        days = doc["daily"]["time"]
        for i in range(min(7, len(days))):
            daily.append({
                "date": str(days[i]),
                "code": rnd(doc["daily"]["weather_code"][i]),
                "text": weather_text(doc["daily"]["weather_code"][i]),
                "min": num(doc["daily"]["temperature_2m_min"][i]),
                "max": num(doc["daily"]["temperature_2m_max"][i]),
                "rain": rnd(doc["daily"]["precipitation_probability_max"][i]),
            })
    except Exception:
        pass

    temp_unit = "F" if imperial else "C"
    wind_unit = "mph" if imperial else "km/h"
    text = weather_text(cur.get("weather_code"))
    return {
        "ok": True, "cached": bool(cached), "place": p["place"], "lat": p["lat"], "lon": p["lon"],
        "units": p["units"], "updated": str(cur.get("time") or ""),
        "temp": num(cur.get("temperature_2m")), "feels": num(cur.get("apparent_temperature")),
        "tempUnit": temp_unit, "windUnit": wind_unit,
        "wind": num(cur.get("wind_speed_10m")), "gust": num(cur.get("wind_gusts_10m")),
        "windFrom": num(cur.get("wind_direction_10m")), "windDir": wind_name(cur.get("wind_direction_10m")),
        "rain": num(cur.get("precipitation")), "code": rnd(cur.get("weather_code")), "text": text,
        "cloud": rnd(cur.get("cloud_cover")), "humidity": rnd(cur.get("relative_humidity_2m")),
        "pressure": num(cur.get("pressure_msl")), "isDay": rnd(cur.get("is_day")) == 1,
        "sunrise": str(((doc.get("daily") or {}).get("sunrise") or [""])[0]),
        "sunset": str(((doc.get("daily") or {}).get("sunset") or [""])[0]),
        "summary": "%s: %d%s, %s, wind %d %s %s (gust %d)" % (
            p["place"], rnd(cur.get("temperature_2m")), temp_unit, text,
            rnd(cur.get("wind_speed_10m")), wind_unit, wind_name(cur.get("wind_direction_10m")),
            rnd(cur.get("wind_gusts_10m"))),
        "hourly": hourly, "daily": daily,
    }


def wind_grid():
    p = point()
    lats, lons = [], []
    for la in range(-4, 5):
        for lo in range(-4, 5):
            lats.append(round(p["lat"] + la, 2))
            lons.append(round(p["lon"] + lo, 2))
    unit = "&wind_speed_unit=mph" if p["units"] == "imperial" else "&wind_speed_unit=kmh"
    url = ("https://api.open-meteo.com/v1/forecast?latitude=%s&longitude=%s"
           "&hourly=wind_speed_10m,wind_direction_10m,wind_gusts_10m&forecast_hours=6"
           "&models=gfs_seamless&timezone=UTC%s"
           % (",".join(str(x) for x in lats), ",".join(str(x) for x in lons), unit))
    ok, body, cached, error = fetch(url, "wind-%s_%s-%s" % (p["lat"], p["lon"], p["units"]), 30, 40)
    if not ok:
        return {"ok": False, "error": error}
    doc = as_json(body)
    rows = doc if isinstance(doc, list) else [doc]
    rows = [r for r in rows if isinstance(r, dict)]
    if not rows:
        return {"ok": False, "error": "no grid points returned"}
    times = ((rows[0].get("hourly") or {}).get("time") or [])
    frames = []
    for ti in range(len(times)):
        speed, direction, gust = [], [], []
        for row in rows:
            hourly = row.get("hourly") or {}
            def pick(key):
                arr = hourly.get(key) or []
                return arr[ti] if ti < len(arr) else None
            speed.append(num(pick("wind_speed_10m")))
            direction.append(num(pick("wind_direction_10m")))
            g = pick("wind_gusts_10m")
            gust.append(None if g is None else num(g))
        frames.append({"time": str(times[ti]), "speed": speed, "dir": direction, "gust": gust})
    top = max(frames[0]["speed"]) if frames and frames[0]["speed"] else 0
    return {
        "ok": True, "cached": bool(cached), "place": p["place"], "lat": p["lat"], "lon": p["lon"],
        "units": p["units"], "lat0": round(p["lat"] - 4, 2), "lon0": round(p["lon"] - 4, 2),
        "step": 1.0, "side": 9, "maxWind": top, "frames": frames,
    }


def radar():
    ok, body, cached, error = fetch("https://api.rainviewer.com/public/weather-maps.json", "radar", 5, 20)
    if not ok:
        return {"ok": False, "error": error}
    doc = as_json(body) or {}
    block = doc.get("radar") or {}
    if not block:
        return {"ok": False, "error": "RainViewer returned no radar block"}
    frames = []
    for f in block.get("past") or []:
        frames.append({"time": int(f.get("time") or 0), "path": str(f.get("path") or ""), "forecast": False})
    for f in block.get("nowcast") or []:
        frames.append({"time": int(f.get("time") or 0), "path": str(f.get("path") or ""), "forecast": True})
    return {"ok": True, "cached": bool(cached), "host": str(doc.get("host") or ""),
            "frames": frames, "past": len(block.get("past") or []),
            "nowcast": len(block.get("nowcast") or []), "generated": int(doc.get("generated") or 0)}


def clouds():
    cache = os.path.join(cache_dir(), "clouds.json")
    if os.path.exists(cache):
        try:
            if (time.time() - os.path.getmtime(cache)) / 3600.0 < 6:
                with open(cache, "r", encoding="utf-8") as fh:
                    doc = json.load(fh)
                if doc.get("dates"):
                    return {"ok": True, "cached": True, "dates": doc["dates"],
                            "template": doc.get("template", ""), "layer": doc.get("layer", "")}
        except Exception:
            pass
    found, chosen, label = [], None, ""
    for layer_id, layer_label in GIBS_LAYERS:
        found = []
        stamp = time.time()
        for i in range(40):
            if len(found) >= 8:
                break
            day = time.strftime("%Y-%m-%d", time.gmtime(stamp - i * 86400))
            probe = GIBS + layer_id + "/default/" + day + "/GoogleMapsCompatible_Level9/2/1/1.jpg"
            ok, _, _, _ = fetch(probe, "", 0, 10, head=True)
            if ok:
                found.append(day)
            time.sleep(0.05)
        if found:
            chosen, label = layer_id, layer_label
            break
    if not chosen:
        return {"ok": False, "error": "GIBS has no published imagery in the last 40 days"}
    found.sort()
    template = GIBS + chosen + "/default/{date}/GoogleMapsCompatible_Level9/{z}/{y}/{x}.jpg"
    try:
        with open(cache, "w", encoding="utf-8") as fh:
            json.dump({"dates": found, "template": template, "layer": label}, fh)
    except Exception:
        pass
    return {"ok": True, "cached": False, "dates": found, "template": template, "layer": label}


def geocode(q):
    q = str(q or "").strip()
    if len(q) < 2:
        return []
    url = ("https://geocoding-api.open-meteo.com/v1/search?name=" + urllib.parse.quote(q) +
           "&count=6&language=en&format=json")
    ok, body, _, _ = fetch(url, cache_name("geo", q.lower()), 1440, 20)
    if not ok:
        return []
    doc = as_json(body) or {}
    rows = []
    for x in doc.get("results") or []:
        if not x:
            continue
        label = ", ".join(str(b) for b in (x.get("name"), x.get("admin1"), x.get("country")) if b)
        rows.append({"name": str(x.get("name") or ""), "admin": str(x.get("admin1") or ""),
                     "country": str(x.get("country") or ""), "lat": num(x.get("latitude")),
                     "lon": num(x.get("longitude")), "zone": str(x.get("timezone") or ""),
                     "label": label})
    return rows


def reverse(lat, lon):
    url = ("https://api.bigdatacloud.net/data/reverse-geocode-client?latitude=%s&longitude=%s"
           "&localityLanguage=en" % (lat, lon))
    ok, body, _, error = fetch(url, cache_name("rev", "%s,%s" % (lat, lon)), 1440, 20)
    if not ok:
        return {"ok": False, "error": error}
    doc = as_json(body) or {}
    place = str(doc.get("city") or doc.get("locality") or doc.get("principalSubdivision") or "")
    if not place:
        place = "%.2f, %.2f" % (lat, lon)
    return {"ok": True, "place": place, "admin": str(doc.get("principalSubdivision") or ""),
            "country": str(doc.get("countryName") or ""), "lat": lat, "lon": lon}


def ip_location():
    body = ""
    for url in ("https://ipapi.co/json/",
                "http://ip-api.com/json/?fields=status,city,regionName,country,countryCode,lat,lon,timezone"):
        ok, text, _, _ = fetch(url, "ip-" + time.strftime("%Y%m%d"), 720, 15)
        if ok and text:
            body = text
            break
    if not body:
        return {"ok": False, "error": "no network geolocation service answered"}
    doc = as_json(body) or {}
    lat = num(doc.get("latitude")) or num(doc.get("lat"))
    lon = num(doc.get("longitude")) or num(doc.get("lon"))
    place = str(doc.get("city") or doc.get("region") or doc.get("regionName") or "")
    region = str(doc.get("region") or doc.get("regionName") or "")
    country = str(doc.get("country_name") or doc.get("country") or "")
    if not lat or not lon or not place:
        return {"ok": False, "error": "the location service did not return a usable point"}
    return {"ok": True, "place": place, "admin": region, "country": country, "lat": lat, "lon": lon}


# ---- routes --------------------------------------------------------------

@app.route("GET", "/now")
def r_now(req):
    return now_block()


@app.route("GET", "/wind")
def r_wind(req):
    return wind_grid()


@app.route("GET", "/radar")
def r_radar(req):
    return radar()


@app.route("GET", "/clouds")
def r_clouds(req):
    return clouds()


@app.route("GET", "/geocode")
def r_geocode(req):
    q = req.arg("q")
    return {"ok": True, "query": q, "results": geocode(q)}


@app.route("GET", "/ip")
def r_ip(req):
    return ip_location()


@app.route("GET", "/reverse")
def r_reverse(req):
    lat = float(req.arg("lat", "0") or 0)
    lon = float(req.arg("lon", "0") or 0)
    if not lat and not lon:
        return {"ok": False, "error": "lat and lon are required"}, 400
    return reverse(lat, lon)


@app.route("GET", "/asset")
def r_asset(req):
    # Whitelist only: a path from the query string is how a static route becomes a
    # file-read primitive.
    allowed = {"leaflet.js": "application/javascript", "leaflet.css": "text/css"}
    name = req.arg("name")
    if name not in allowed:
        return {"ok": False, "error": "no such asset"}, 404
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "vendor", name)
    if not os.path.exists(path):
        return {"ok": False, "error": "asset missing from the checkout"}, 404
    with open(path, "rb") as fh:
        body = fh.read()
    return Response(body, 200, allowed[name], {"Cache-Control": "public, max-age=86400"})


@app.route("POST", "/refresh")
def r_refresh(req):
    removed = 0
    for name in os.listdir(cache_dir()):
        if name.endswith(".json"):
            try:
                os.remove(os.path.join(cache_dir(), name))
                removed += 1
            except Exception:
                pass
    return {"ok": True, "removed": removed}


# ---- tools ---------------------------------------------------------------

@app.tool("weather_now", policy="allow",
          description="Current conditions for the configured place: temperature, what it is doing, wind speed, direction and gusts, plus the next few hours. No API key; uses Open-Meteo and a ten-minute cache.",
          parameters={"type": "object", "properties": {}, "required": []})
def t_now(args):
    w = now_block()
    if not w["ok"]:
        return "weather: " + w["error"]
    lines = [w["summary"]]
    lines.append("feels like %d%s, humidity %d%%, cloud %d%%, pressure %d hPa" % (
        rnd(w["feels"]), w["tempUnit"], w["humidity"], w["cloud"], rnd(w["pressure"])))
    lines.append("sunrise %s - sunset %s" % (w["sunrise"], w["sunset"]))
    nxt = w["hourly"][:4]
    if nxt:
        lines.append("next hours: " + "; ".join(
            "%s %d%s %s %d%% rain" % (h["time"][11:16], rnd(h["temp"]), w["tempUnit"], h["text"], rnd(h["rain"]))
            for h in nxt))
    return "\n".join(lines)


@app.tool("weather_forecast", policy="allow",
          description="The next seven days and the next twelve hours for the configured place: high/low, rain chance and wind.",
          parameters={"type": "object", "properties": {}, "required": []})
def t_forecast(args):
    w = now_block()
    if not w["ok"]:
        return "weather_forecast: " + w["error"]
    out = [w["summary"]]
    for d in w["daily"]:
        try:
            day = time.strftime("%a", time.strptime(d["date"], "%Y-%m-%d"))
        except Exception:
            day = d["date"]
        out.append("  %s: %s, %d-%d, rain %d%%" % (day, d["text"], rnd(d["min"]), rnd(d["max"]), rnd(d["rain"])))
    return "\n".join(out)


@app.tool("weather_wind", policy="allow",
          description="The gridded wind field over the configured place (nine by nine degrees, six hours): the strongest wind and its direction, for when \"how windy is it\" is about more than one point.",
          parameters={"type": "object", "properties": {}, "required": []})
def t_wind(args):
    g = wind_grid()
    if not g["ok"]:
        return "weather_wind: " + g["error"]
    if not g["frames"]:
        return "weather_wind: no frames returned"
    f = g["frames"][0]
    top, at = 0.0, 0
    for i, v in enumerate(f["speed"]):
        if v > top:
            top, at = v, i
    lat = g["lat0"] + at // g["side"]
    lon = g["lon0"] + (at % g["side"])
    unit = "mph" if g["units"] == "imperial" else "km/h"
    return ("wind over %s at %s: strongest %d %s from %s near %.1f,%.1f. %d hourly frames available on the Weather page."
            % (g["place"], f["time"], rnd(top), unit, wind_name(f["dir"][at]), lat, lon, len(g["frames"])))


if __name__ == "__main__":
    app.serve()
