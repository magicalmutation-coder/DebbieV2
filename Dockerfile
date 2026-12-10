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

# Tap-Tap is two applications: a Next.js UI and a socket.io game server. Both are
# built here so the image ships compiled output rather than a toolchain, and so
# the runtime is this image's Node 20 rather than a second interpreter.
# Source comes from games/taptap, synced out of its repo by scripts/sync-taptap.sh.
FROM node:20-bookworm-slim AS taptap-client
WORKDIR /tt
COPY games/taptap/package.json games/taptap/package-lock.json* ./
RUN npm ci --no-audit --no-fund
COPY games/taptap/ ./
# Build, then drop the build-only dependencies: `next start` needs next + react,
# not jest, esdoc or the coverage tools.
RUN npm run build && npm prune --omit=dev --no-audit --no-fund

FROM node:20-bookworm-slim AS taptap-server
WORKDIR /ts
COPY games/taptap/server/package.json games/taptap/server/package-lock.json* ./
# Dev dependencies included on purpose: the server starts through babel-node,
# which is a devDependency upstream. Changing how it starts is a change to their
# code, not a packaging decision for this image.
RUN npm install --no-audit --no-fund
COPY games/taptap/server/ ./

# The MCP runtime. Not Node 20: firecrawl-mcp 3.42 declares engines >=22.0.0, and
# context7/mcp-remote need >=20.18.1, so one Node 22 satisfies all of them. The
# app's own Node 18 on PATH is untouched - StarLanes' native binding depends on
# that major - and every MCP entry points PATH here instead.
FROM node:22-bookworm-slim AS node22

# Trim the engine to CPU + Vulkan. The CUDA/ROCm trees are 4.4 GB and only help
# when a GPU is passed through; keeping them out keeps the portable image usable
# on a NAS or in the cloud. COPY from a stage so the removed files never land in
# the final image layers.
FROM ollama/ollama:latest AS ollama-trim
RUN rm -rf /usr/lib/ollama/cuda_v12 /usr/lib/ollama/cuda_v13 /usr/lib/ollama/mlx_cuda_v13

# Based on the Playwright image so the browser + its system libraries are already
# correct; PowerShell and Ollama are layered on top.
FROM mcr.microsoft.com/playwright/python:v1.60.0-noble AS base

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
#
# The same venv also carries the ESP32/Xiaozhi voice path: opuslib + websockets
# for the bridge, and faster-whisper for speech-to-text. base.en is baked at
# /opt/whisper; the download is best-effort, so a build without network still
# produces an image and the xiaozhi module reports stt:false instead of failing.
#
# av is pinned below 19 deliberately: faster-whisper 1.2.1 still calls
# av.open(..., metadata_errors="ignore") when it is handed a filename, and PyAV
# 19 dropped that kwarg, so a path-based transcribe dies with a TypeError two
# layers down. The xiaozhi module passes samples and never reaches it, but
# anything else transcribing a path would. 18.1.1 accepts the kwarg (tested).
RUN /usr/bin/python3 -m venv /app/.venv-piper \
 && /app/.venv-piper/bin/pip install --no-cache-dir piper-tts opuslib websockets faster-whisper 'av<19'
ENV WHISPER_MODEL_DIR=/opt/whisper
RUN mkdir -p /opt/whisper \
 && /app/.venv-piper/bin/python -c "from faster_whisper import WhisperModel; WhisperModel('base.en', device='cpu', compute_type='int8', download_root='/opt/whisper')" \
 || echo "[xiaozhi] whisper base.en not downloaded; speech recognition will report unavailable"

# MCP servers are Node programs and need a newer runtime than the app uses: the
# StarLanes native binding depends on Node 20, the app itself is on 18, and
# firecrawl-mcp 3.42 declares engines >=22.0.0. A complete Node 22 lives at
# /opt/node22; every MCP entry puts /opt/node22/bin first on PATH so node, the
# global bins and npx resolve to it. Nothing else in the app sees it.
#
# Installed at build time rather than fetched by npx at boot: no network at
# startup, no version drift, and the entry path is the same forever.
COPY --from=node22 /usr/local /opt/node22
RUN PATH=/opt/node22/bin:$PATH npm install -g --no-audit --no-fund \
      @upstash/context7-mcp@4.9.8 \
      firecrawl-mcp@3.43.0 \
      @playwright/mcp@0.0.86 \
      mcp-remote@0.18.1 \
 && PATH=/opt/node22/bin:$PATH npm cache clean --force \
 && /opt/node22/bin/node --version \
 && ls /opt/node22/bin

# Ollama runtime, copied from the official image so the app, bridge and engine
# all share one container and one data volume.
# /usr/bin matters: Ollama resolves its runners relative to the binary, so it
# looks in /usr/lib/ollama only when the binary is /usr/bin/ollama.
COPY --from=ollama-src /bin/ollama /usr/bin/ollama
COPY --from=ollama-trim /usr/lib/ollama /usr/lib/ollama

# The WhatsApp bridge's virtualenv installs five packages and does not depend on
# app/ code, so it is built BEFORE the source copy. Its layer then survives every
# app-only change: a rebuild reuses it instead of spending minutes in pip. It is
# linked into place after the copy, because COPY would otherwise sit under it.
RUN /usr/bin/python3 -m venv /opt/wa-venv \
 && /opt/wa-venv/bin/pip install --no-cache-dir \
      'fastapi>=0.110' 'uvicorn>=0.29' 'segno>=1.6' 'pillow>=10.0' 'neonize>=0.12'

# Sources. app/ is a source-only snapshot of the working PowerAgent; the Copilot
# bridge is the copy under app/bridges/copilot (the current, refresh-capable one).
COPY app/ /app/
RUN ln -sfn /opt/wa-venv /app/bridges/whatsapp/.venv
# A stable copy of the modules this image ships. /app/modules becomes a symlink to
# the volume on first boot, so the image's own copy stops being reachable - and
# modules-sync (which upgrades a module whose image version is newer than the
# volume's) had nothing to compare against on any later start. Seeding from here
# means every boot can upgrade, not only the one that creates the symlink.
RUN cp -a /app/modules /opt/modules-seed


# WhatsApp bridge: neonize speaks the phone's own protocol (no Node, no browser).
# faster-whisper (voice-note transcription) is optional and ~600 MB, so it is left
# out; the bridge still links, reads and sends, it just does not transcribe.
# Its venv is built before COPY app/ (see above) and linked in there; nothing to
# install here, which is what makes an app-only rebuild fast.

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
COPY scripts/taptap-start.sh /usr/local/bin/taptap-start.sh
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN sed -i 's/\r$//' /usr/local/bin/*.sh /usr/local/bin/entrypoint.sh \
 && chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/apply-env.py \
             /usr/local/bin/caddy-config.py /usr/local/bin/modules-sync.py /usr/local/bin/code-tools.py \
             /usr/local/bin/taptap-start.sh \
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

# ---------------------------------------------------------------------------
# The bundled games are their own build targets, because their sources are
# separate private repositories: scripts/sync-starlanes.sh and
# scripts/sync-taptap.sh copy them into this build context. A clone without them
# is a perfectly good install of the app without the two games, and before this
# split it was not buildable at all - the COPY below failed with "failed to
# compute cache key: games/taptap/public: not found".
#
# install.sh picks the target from what is present (PA_BUILD_TARGET), and the
# entrypoint already skips a game whose files are absent.
# ---------------------------------------------------------------------------
FROM base AS nogames

FROM base AS games
# The bundled game: its own Node 20 runtime, the source, and the node_modules
# built above. Kept out of /app's PATH on purpose - nothing else in the app
# should start using a second Node by accident.
COPY --from=starlanes-deps /usr/local/bin/node /usr/local/node20/bin/node
COPY games/starlanes/ /app/games/starlanes/
COPY --from=starlanes-deps /sl/node_modules /app/games/starlanes/node_modules

# Tap-Tap, inside this container: the built UI, the game server, the game's
# public assets, and MariaDB. One container, one volume, one thing to move - the
# same arrangement as StarLanes, and the reason the three separate wtf-* services
# are being retired.
#
# MariaDB is a package here rather than a second container because the game was
# written against MySQL and its data layer is 33 KB of hand-written SQL: running
# the database in-process is a packaging change, porting the queries is a rewrite.
# policy-rc.d stops the package trying to start a service during the build.
RUN printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d && chmod +x /usr/sbin/policy-rc.d \
 && apt-get update \
 && apt-get install -y --no-install-recommends mariadb-server mariadb-client \
 && rm -rf /var/lib/apt/lists/* /var/lib/mysql /etc/mysql/mariadb.conf.d/50-server.cnf \
 && rm -f /usr/sbin/policy-rc.d \
 && mkdir -p /run/mysqld /var/log/mysql \
 && chown -R mysql:mysql /run/mysqld /var/log/mysql

COPY --from=taptap-client /tt/.next /app/games/taptap/client/.next
COPY --from=taptap-client /tt/node_modules /app/games/taptap/client/node_modules
COPY --from=taptap-client /tt/package.json /tt/next.config.js /app/games/taptap/client/
COPY games/taptap/public /app/games/taptap/client/public
COPY --from=taptap-server /ts /app/games/taptap/server
# A stable seed of the game's own assets, so an install can put them on the volume
# the first time and the admin panel's edits then live there instead.
COPY games/taptap/public /opt/taptap-public/
