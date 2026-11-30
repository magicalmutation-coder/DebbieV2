# Dawn Callback Agent

The callback agent runs on an authorized device inside a remote network. It
connects outbound to Dawn, receives allowlisted Nmap jobs, runs Nmap locally,
and returns the result. No inbound port is required on the remote device.

## Windows: Sally

- Windows PowerShell 5.1
- Tailscale installed and connected to the same tailnet as DebbieBot, or another
  private HTTPS route to Dawn

Use the HTTPS address you use to open Dawn's Agents tab (the DebbieBot `/dawnui`
proxy). The tailnet-only address for this deployment is
`https://your-host.tailnet.ts.net:8443/dawnui`. The copied PowerShell
command sets `DAWN_URL` and the one-time pairing code for that process. Sally
can also be launched directly; it prompts for the one-time code and defaults to
the tailnet URL.

Sally makes outbound HTTPS requests to Dawn on port 443. It needs no inbound
connection, router port-forward, or open listener on the Windows PC. The
Tailscale route must be connected and the HTTPS hostname must match its
certificate. Do not use the sidecar's plain HTTP `:5000` address or a raw IP
unless a trusted certificate is issued for that IP.

1. Sign into Dawn and open the **Agents** tab.
2. Download `Sally.ps1` in the browser.
3. Generate a one-use pairing code, then run `Sally.ps1` directly from a visible
   Windows PowerShell 5.1 terminal while the code is valid. Sally prompts for
   the code and pre-fills the usual HTTPS URL. The optional generated command
   sets both values automatically. Sally sets execution policy to Bypass for
   that PowerShell process only; it does not change machine or user policy.

If Sally reports that `DAWN_URL` is missing or not HTTPS, open Dawn through its
private HTTPS/Tailscale URL and use the command generated in the **Agents** tab.
The command contains the correct `/dawnui` URL and the temporary pairing code.
Opening every router port will not fix an unset URL; the agent only needs its
outbound HTTPS connection to Dawn.

Sally asks before downloading the official signed Nmap installer from `nmap.org`
if Nmap is not installed. Review the installer and any interactive Npcap/UAC
prompts. Sally does not bundle Nmap or its probe database, install a Windows
service, or configure startup persistence. Continuous mode opens a live dashboard
for job progress, recent activity, and discovered hosts/services. Stop Sally with
the dashboard button; `-NoGui` uses console mode and Ctrl+C.

The code expires in five minutes. Dawn exchanges it for a random, agent-scoped
token and stores only the token's SHA-256 hash. Sally saves its id/token to
`%LOCALAPPDATA%\DawnAgent\credentials.json` with an ACL limited to the current
Windows account and SYSTEM. The pairing code is not saved. Later runs use the
saved token and do not require another pairing code unless the token must be
rotated.
The generated command uses `-DebugLog` to keep a rotated local diagnostic log at
`%LOCALAPPDATA%\DawnAgent\Sally.log`. Pass `-Once` for one headless poll cycle.

### Running without Nmap

If Nmap is unavailable and you decline the installer — no admin rights, a
locked-down or unsupported host — Sally falls back to a built-in scanner
rather than refusing to run. It reports the job as `sally-fallback` in the
command field so the reduced coverage is visible in the report.

It answers only two questions: which hosts are up, and which answer on a port.
It emits Nmap-shaped XML, so Dawn's parsing, the report and product-aware
module selection are unchanged.

It is **not** equivalent to Nmap:

| | Nmap | Fallback |
|---|---|---|
| Version detection | yes | no |
| NSE scripts | yes | no |
| OS fingerprinting | yes | no |
| Service name | probed | port-table lookup only |
| Product reported | yes | **never** |
| Speed | fast | slower (sequential connect timeouts) |

The fallback never reports a `product`. Dawn's module selection treats a
detected product as evidence and an absent one as unknown, so inventing one
would make it pick modules on the strength of a guess. The same reasoning
applies to the service name: it comes from the port number, and is labelled
`method="table"` to mark it as a lookup rather than a probe.

Discovery is an asynchronous ping sweep of the local `/24`, unioned with the
local ARP cache so hosts that drop ICMP are still found. That merge is skipped
when the operator named a single host. The port list is the same fixed set for
every mode, and a deep scan's `-p` list is honoured when Dawn supplies one.

The Python client requires Nmap and has no fallback.

## Other Platforms: Python Client

The Python 3.9+ standard-library client remains available from Dawn's authenticated
`GET /api/agent/download` endpoint. It requires Nmap installed and available on
`PATH`.

### Enroll from Dawn's Web UI

Sign into Dawn and open the **Agents** tab to generate a one-use pairing code.
Download `dawn_agent.py` from the authenticated `GET /api/agent/download`
endpoint, then launch it with the same URL and code. The Python
client runs in the foreground and does not install a service or configure
auto-start.

The code expires in five minutes. Dawn exchanges it for a random, agent-scoped
token and stores only the token's SHA-256 hash. The client saves its id/token to
`~/.dawn_agent_credentials.json`; POSIX applies mode 0600 and Windows removes
inherited ACLs and grants access only to the current account and SYSTEM. The
pairing code is not saved.

Targets are operator-managed. The client validates target syntax, caps large
CIDR expansions, and uses a fixed Nmap profile; authorize each target before
submitting it. The server retains separate scope checks for follow-on
exploitation and post-exploitation actions.

### Pair with a one-time code

```sh
export DAWN_URL='https://dawn.tailnet.example/dawnui'
export DAWN_PAIRING_CODE='<one-time-code>'
python3 dawn_agent.py --name remote-lab
unset DAWN_PAIRING_CODE
```

## Manual Bootstrap (Alternative)

Set the bootstrap key in an environment variable, not a command-line argument:

```sh
export DAWN_URL='https://dawn.tailnet.example/dawnui'
export DAWN_API_KEY='<bootstrap-key>'
python3 dawn_agent.py --name remote-lab
unset DAWN_API_KEY
```

Subsequent launches need only the URL:

```sh
export DAWN_URL='https://dawn.tailnet.example/dawnui'
python3 dawn_agent.py --name remote-lab
```

The agent polls for jobs continuously. Use `--once` to register and perform one
poll cycle, or `--verbose` for diagnostic logging. Stop it with Ctrl+C.
If an old saved agent token is rejected, provide a fresh pairing code or
bootstrap key; Dawn rotates the existing agent token only after authenticating
that bootstrap request.

## Delegate a Scan

In Dawn's authenticated UI/API, submit the normal scan request with the agent's
registered id or name:

```json
{
  "target": "<host-or-CIDR-within-both-allowlists>",
  "mode": "passive",
  "via_agent": "remote-lab"
}
```

Dawn applies its existing scope guard before dispatch. Nmap runs from the
agent's network; report storage and Dawn's remaining scan pipeline stay on the
Dawn server. The agent accepts only allowlisted Nmap arguments and never
invokes a shell.

Revoke an agent with `DELETE /api/agent/<agent_id>` through an owner-authenticated
session. This removes its token hash from Dawn's registry; delete the local
`~/.dawn_agent_credentials.json` file from the device as well.

Only scan systems and networks for which you have explicit authorization.
