# Sandboxes and virtual environments

The agent can build and test code **without touching the machine**. It does not
hold the Docker socket; it calls a narrow service on the host.

## The shape

```
agent container  ──HTTP+token──▶  pa-sandbox.service (host, 172.17.0.1:7799)
                                    └─ docker create/start/exec
                                       unprivileged, capped, /work only
```

- **vm_run** — one throwaway container: image from the allowlist, files copied
  into `/work`, `sh -lc <cmd>`, stdout/stderr/exit returned, container removed.
- **vm_session / vm_exec / vm_list / vm_stop** — a container that stays up for a
  multi-step build or test loop.
- **vm_images** — what is allowed, and whether Docker is answering.

The container has **no network** unless `network=true`, **no host filesystem**
(only a `/work` volume owned by the service), all capabilities dropped,
`no-new-privileges`, a pids limit and CPU/memory caps. A token is required.

## Install (host, once)

```sh
bash scripts/install-sandbox-service.sh
```

It copies the service to `/home/operator/pa-sandbox/`, writes a token to
`/home/operator/.config/pa-sandbox.env` (bound to the Docker bridge address so the
container can reach it as `host.docker.internal`), installs the systemd unit and
starts it. It prints the token.

Put that value in the dashboard `.env`:

```ini
PA_SANDBOX_TOKEN=<printed token>
```

and restart the container. The agent then has `vm_run`, `vm_session`,
`vm_exec`, `vm_list`, `vm_stop`, `vm_images`.

## Why not mount the Docker socket

A socket mount is root on the host: the agent could start a privileged
container, mount `/`, and own the machine. The service only accepts the verbs
above, only allowlisted images, and never a host bind mount. Adding an image is
a one-line change in `ALLOWED_IMAGES` and a service restart.

## Real virtual machines

Docker containers share the host kernel. For a **true VM** boundary, the same
service is the place to add a QEMU backend:

1. `qemu-system-x86_64` + `/dev/kvm` on the host (check `ls /dev/kvm`).
2. A cloud image (Debian/Ubuntu) with cloud-init that injects an SSH key and a
   startup command.
3. `POST /vm` creates a copy-on-write overlay, boots it with `-snapshot`, runs
   the command over SSH, returns the log and destroys it.

That is a later phase: it needs KVM, an image cache and a boot wait, and the
container path already covers builds and tests. The tool names stay the same so
the agent does not have to relearn anything.

## What it is not

- Not a security boundary against a **kernel** exploit (same kernel as the
  host); that is what the VM backend is for.
- Not a place to keep state: a session's `/work` is deleted with the session.
- Not a network gateway: `network=true` gives the container the bridge network,
  not your files.
