#!/usr/bin/env python3
"""Apply container environment variables to a copy of ollamamon.settings.json.

The image ships a sanitized settings file. Runtime values (engine addresses,
bridge port, guest URL) come from the environment so the same image can be run
on your-host, a NAS, or in the cloud without editing source.
"""
import json
import os
import sys

path = sys.argv[1] if len(sys.argv) > 1 else "/data/ollamamon.settings.json"
with open(path, encoding="utf-8") as f:
    settings = json.load(f)

hosts = settings.setdefault("hosts", {})
ollama_host = os.environ.get("PA_OLLAMA_HOST", hosts.get("ollama", "http://127.0.0.1:11434"))
hosts["ollama"] = ollama_host
# The engine address is a separate setting from the monitor's host list.
config = settings.setdefault("config", {})
config["engine.ollamaHost"] = ollama_host
if os.environ.get("OLLAMA_LOG"):
    config["engine.ollamaLog"] = os.environ["OLLAMA_LOG"]
# Upstream defaults to true; a fresh container has no authenticator yet, so
# password-only remote sign-in is the V2 default until one is set up.
config["auth.requireTotp"] = os.environ.get("PA_REQUIRE_TOTP", "0") == "1"
if os.environ.get("PA_LMSTUDIO_HOST"):
    hosts["lmstudio"] = os.environ["PA_LMSTUDIO_HOST"]

port = os.environ.get("PA_COPILOT_PORT", "8100")
settings["copilot.port"] = int(port)
for provider in settings.get("providers", []):
    if provider.get("name") == "copilot":
        provider["baseUrl"] = f"http://127.0.0.1:{port}/v1"

guest = os.environ.get("PA_GUEST_URL")
if not guest and os.environ.get("PA_TLS_DOMAIN"):
    # One variable for a new setup: the public name is the guest address too.
    guest = "https://" + os.environ["PA_TLS_DOMAIN"]
if guest:
    settings["games.guestUrl"] = guest

# Install identity. Nothing personal is baked into the image or the repository:
# an operator fills these in .env, and they are written into the settings file
# here. Absent variables are left alone, so an existing install is never wiped
# by a missing line. See docs/SECRETS.md ("no embedded identity").
for key, env_name in (
    ("tls.email", "PA_TLS_EMAIL"),
    ("tls.bind", "PA_TLS_BIND"),
    ("weather.place", "PA_WEATHER_PLACE"),
    ("agentcomms.address", "PA_AGENT_EMAIL"),
    ("plex.url", "PA_PLEX_URL"),
    ("unifi.url", "PA_UNIFI_URL"),
):
    value = os.environ.get(env_name)
    if value is not None:
        config[key] = value

for key, env_name in (
    ("weather.lat", "PA_WEATHER_LAT"),
    ("weather.lon", "PA_WEATHER_LON"),
):
    value = os.environ.get(env_name)
    if value is None:
        continue
    try:
        config[key] = float(value)
    except ValueError:
        pass

# Credentials are never baked into the image. Anything present at build time
# is cleared unless the operator explicitly supplies it at runtime.
if os.environ.get("PA_KEEP_API_KEYS", "") != "1":
    for provider in settings.get("providers", []):
        provider["apiKey"] = os.environ.get("PA_API_KEY_" + provider.get("name", "").upper(), "")

with open(path, "w", encoding="utf-8") as f:
    json.dump(settings, f, indent=2, ensure_ascii=False)
    f.write("\n")

print(f"Applied environment overrides to {path}")
print(f"  ollama      = {hosts['ollama']}")
print(f"  copilot     = http://127.0.0.1:{port}/v1")
