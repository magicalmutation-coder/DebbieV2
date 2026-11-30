# Deploying DebbieV2

The image is self-contained — app, Copilot bridge, browser and Ollama all run
inside it. Only one thing is host-specific: the `debbiev2-state` Docker volume,
which holds runs, settings, models and the bridge session.

## your-host (current)

```sh
cd /home/user/DebbieV2
docker compose up -d --build
docker logs -f debbiev2
```

The container uses `restart: unless-stopped`, so it returns after a reboot. Unlike
the old stack, no other container needs to be running for it to work.

## QNAP NAS

Clone the repo into a shared folder, then run the same two commands over SSH.
Rebuild on the NAS rather than copying the image — the base image must match the
NAS CPU architecture. Bridge the container to the LAN and publish port 7795.

`shell_sandbox` needs `/var/run/docker.sock`; leave that mount commented out if
the NAS does not expose it. Everything else works without it.

## Cloud

Same two commands. Set:

- `PA_AUTH_TOKEN` — mandatory on a public interface.
- `PA_GUEST_URL` — the public URL used in game invites.
- `PA_OLLAMA_PULL` — models to fetch on first boot, e.g. `qwen3:1.7b`.

If the cloud host has a GPU, add the `deploy.resources.reservations.devices`
block from the README. Without one, Ollama falls back to CPU automatically.

To reuse an engine you already run rather than the bundled one, set
`PA_OLLAMA_IN_CONTAINER=0` and `PA_OLLAMA_HOST` to its address.

Back up the `debbiev2-state` volume; it contains every run, the settings file and
the Copilot bridge session.

## Moving between hosts

```sh
# on the old host
docker compose stop
docker run --rm -v debbiev2-state:/data -v "$PWD:/backup" alpine \
  tar czf /backup/state.tgz -C /data .

# on the new host, after cloning the repo
docker compose up -d --build      # creates an empty volume
docker compose stop
docker run --rm -v debbiev2-state:/data -v "$PWD:/backup" alpine \
  tar xzf /backup/state.tgz -C /data
docker compose up -d
```

The Copilot bridge session travels with the volume, so no re-sign-in is needed
after a move.
