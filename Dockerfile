# One image: PowerShell 7 (the PowerAgent app), Python + Playwright/Chromium
# (the Copilot bridge and the browser tool), sqlite3, Ollama, and the Linux
# compat layer. One container, one /data volume — the whole thing is portable.
FROM ollama/ollama:latest AS ollama-src

# StarLanes runs INSIDE this container (one image, one volume, one thing to
# move). Its dependencies are built here because better-sqlite3 is a native
# module: the binding must match the Node major the game is run with (ABI 115 =
# Node 20), and this image's own Node is 18. The source comes from
# games/starlanes, synced out of the game repo by scripts/sync-starlanes.sh.
FROM node:20-bookworm-slim AS starlanes-deps
WORKDIR /sl
COPY games/starlanes/package.json games/starlanes/package-lock.json* ./
RUN npm ci --omit=dev --no-audit --no-fund || npm install --omit=dev --no-audit --no-fund

# Trim the engine to CPU + Vulkan. The CUDA/ROCm trees are 4.4 GB and only help
# when a GPU is passed through; keeping them out keeps the portable image usable
# on a NAS or in the cloud. COPY from a stage so the removed files never land in
# the final image layers.
FROM ollama/ollama:latest AS ollama-trim
RUN rm -rf /usr/lib/ollama/cuda_v12 /usr/lib/ollama/cuda_v13 /usr/lib/ollama/mlx_cuda_v13

# Based on the Playwright image so the browser + its system libraries are already
# correct; PowerShell and Ollama are layered on top.
FROM mcr.microsoft.com/playwright/python:v1.60.0-noble

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      wget ca-certificates apt-transport-https \
      sqlite3 jq curl git procps iproute2 netcat-openbsd ripgrep \
      xvfb x11vnc novnc websockify python3-venv \
      nmap ffmpeg poppler-utils dnsutils whois traceroute rsync \
      tcpdump iputils-ping net-tools unzip sqlmap \
 && wget -q https://packages.microsoft.com/config/ubuntu/24.04/packages-microsoft-prod.deb \
      -O /tmp/packages-microsoft-prod.deb \
 && dpkg -i /tmp/packages-microsoft-prod.deb \
 && apt-get update \
 && apt-get install -y --no-install-recommends powershell \
 && rm -f /tmp/packages-microsoft-prod.deb \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app

# Copilot bridge runtime deps (small list — no TUI, no MCP server).
COPY app/bridges/copilot/requirements-runtime.txt /tmp/bridge-requirements.txt
RUN pip install --no-cache-dir --ignore-installed --break-system-packages \
      -r /tmp/bridge-requirements.txt \
 && python3 -m playwright install chromium \
 && rm -f /tmp/bridge-requirements.txt

# Caddy, for HTTPS in front of the dashboard. Optional: only used when
# PA_TLS_DOMAIN is set and a cert is mounted in /data/caddy.
RUN curl -fsSL -o /usr/local/bin/caddy \
      "https://caddyserver.com/api/download?os=linux&arch=$(dpkg --print-architecture)" \
 && chmod +x /usr/local/bin/caddy \
 && caddy version

# nuclei (vulnscan) is not packaged; take the latest release for this arch.
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    url="$(curl -fsSL https://api.github.com/repos/projectdiscovery/nuclei/releases/latest \
            | grep -oE 'https://[^"]*linux_'"$arch"'[^"]*[.]zip' | head -n1)"; \
    test -n "$url"; \
    curl -fsSL -o /tmp/nuclei.zip "$url"; \
    unzip -o /tmp/nuclei.zip nuclei -d /usr/local/bin; \
    chmod +x /usr/local/bin/nuclei; \
    rm -f /tmp/nuclei.zip; \
    /usr/local/bin/nuclei -version

# Piper TTS: a local neural voice, CPU only. Its own venv because it pins its
# own onnxruntime; PowerAgent looks for /app/.venv-piper/bin/python.
RUN /usr/bin/python3 -m venv /app/.venv-piper \
 && /app/.venv-piper/bin/pip install --no-cache-dir piper-tts

# Ollama runtime, copied from the official image so the app, bridge and engine
# all share one container and one data volume.
# /usr/bin matters: Ollama resolves its runners relative to the binary, so it
# looks in /usr/lib/ollama only when the binary is /usr/bin/ollama.
COPY --from=ollama-src /bin/ollama /usr/bin/ollama
COPY --from=ollama-trim /usr/lib/ollama /usr/lib/ollama

# Sources. app/ is a source-only snapshot of the working PowerAgent; the Copilot
# bridge is the copy under app/bridges/copilot (the current, refresh-capable one).
COPY app/ /app/
# A stable copy of the modules this image ships. /app/modules becomes a symlink to
# the volume on first boot, so the image's own copy stops being reachable - and
# modules-sync (which upgrades a module whose image version is newer than the
# volume's) had nothing to compare against on any later start. Seeding from here
# means every boot can upgrade, not only the one that creates the symlink.
RUN cp -a /app/modules /opt/modules-seed

# The bundled game: its own Node 20 runtime, the source, and the node_modules
# built above. Kept out of /app's PATH on purpose - nothing else in the app
# should start using a second Node by accident.
COPY --from=starlanes-deps /usr/local/bin/node /usr/local/node20/bin/node
COPY games/starlanes/ /app/games/starlanes/
COPY --from=starlanes-deps /sl/node_modules /app/games/starlanes/node_modules

# WhatsApp bridge: neonize speaks the phone's own protocol (no Node, no browser).
# faster-whisper (voice-note transcription) is optional and ~600 MB, so it is left
# out; the bridge still links, reads and sends, it just does not transcribe.
RUN /usr/bin/python3 -m venv /app/bridges/whatsapp/.venv \
 && /app/bridges/whatsapp/.venv/bin/pip install --no-cache-dir \
      'fastapi>=0.110' 'uvicorn>=0.29' 'segno>=1.6' 'pillow>=10.0' 'neonize>=0.12'

# Public landing page (seeded into /data/public on first boot, so it can be
# edited without a rebuild). Kept after the venv layers so they stay cached.
COPY public/ /opt/public/

# Linux compatibility + startup.
COPY linux-compat.psm1 /app/linux-compat.psm1
COPY scripts/apply-env.py /usr/local/bin/apply-env.py
COPY scripts/caddy-config.py /usr/local/bin/caddy-config.py
COPY scripts/modules-sync.py /usr/local/bin/modules-sync.py
COPY scripts/code-tools.py /usr/local/bin/code-tools.py
COPY scripts/vnc-up.sh scripts/vnc-watch.sh scripts/vnc-down.sh /usr/local/bin/
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN sed -i 's/\r$//' /usr/local/bin/*.sh /usr/local/bin/entrypoint.sh \
 && chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/apply-env.py \
             /usr/local/bin/caddy-config.py /usr/local/bin/modules-sync.py /usr/local/bin/code-tools.py \
             /usr/local/bin/vnc-up.sh /usr/local/bin/vnc-watch.sh /usr/local/bin/vnc-down.sh

ENV COPILOT_BROWSER_CHANNEL=bundled \
    COPILOT_TUI=0 \
    PLAYWRIGHT_BROWSERS_PATH=/ms-playwright \
    PA_OLLAMA_IN_CONTAINER=1 \
    PA_OLLAMA_HOST=http://127.0.0.1:11434 \
    OLLAMA_MODELS=/data/ollama/models \
    PA_UI_PORT=7795 \
    PA_BIND_ADDRESS=0.0.0.0 \
    PA_COPILOT_PORT=8100

EXPOSE 7795 6080

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
