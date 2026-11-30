# Isolation: what is actually available on this machine

Measured 2026-11-19 on the machine running the live instance. This is a spike,
not a feature: nothing in the app changed. It exists so the next session does not
repeat the research, and so the honest statement in the Safety section ("not
enforced") has evidence behind it.

## What was measured

| Fact | Value | How |
|---|---|---|
| OS | Windows 11 **Pro**, build 26300 | `Win32_OperatingSystem` |
| Process | unelevated (`elevated: False`), user in `docker-users` | `WindowsPrincipal.IsInRole` |
| Hyper-V | feature **disabled** (HypervisorPresent true, from VBS/other) | `Win32_OptionalFeature` |
| Windows Sandbox | `Containers-DisposableClientVM` **disabled** | `Win32_OptionalFeature` |
| VirtualMachinePlatform / WSL | **enabled**; WSL2 with a `docker-desktop` distro, stopped | `wsl --status`, `wsl -l -v` |
| Docker | CLI installed; engine **not running** (named pipe absent) | `docker version` |
| Existing sandbox | `sandbox.psm1` job object: 2 GB/process, 4 GB/job, 32 processes, kill-on-close | source |

## The options, honestly

### 1. Job object (today)

What runs: `shell` in a job object with memory/process caps and kill-on-close, a
scrubbed environment, a timeout, and output caps.

Isolation: **resource only**. The process is the operator, at the operator's
integrity level, with the operator's file and network reach. It cannot leave
children running and cannot exhaust memory, but it can read `%USERPROFILE%` and
write anywhere the operator can. This is documented in REFERENCE §"Safety".

### 2. Windows Sandbox — the real boundary, needs a reboot

`Containers-DisposableClientVM` is available on Pro but **disabled**. Enabling it
needs elevation and a restart, and it is interactive: a `.wsb` file maps a host
folder into a disposable desktop session.

A workable design, if it is enabled:

- write `run.wsb` mapping `workspace\` read-write and a `jobs\shell\<job>\` folder;
- the mapped folder holds `command.ps1` and a `done.txt` the guest writes last;
- launch `WindowsSandbox.exe run.wsb`, wait for `done.txt` (or a 3-minute
  timeout), read `out.txt`, then close the sandbox;
- one at a time (the sandbox is a singleton), 30–60 s per call.

Verdict: the strongest simple answer for *untrusted Windows commands*, and the
only option that gives filesystem and network isolation without Docker. Cost is
a feature enable + reboot, a per-call latency, and a UI that opens a window.
It is not a drop-in replacement for the 60-second `shell`: it would be a separate
`shell_winbox` tool for "run this and I do not trust it".

### 3. Docker — **implemented** as `shell_sandbox`

Docker Desktop is installed with WSL2. On 2026-11-19 the engine was started and
the tool was built and verified: `shell_sandbox` runs `sh -lc` in a throwaway
container with the workspace at `/work`, `--network none` by default, all
capabilities dropped, 2 GB / 2 CPUs / 256 pids, and the container killed by name
on timeout. Evidence in REFERENCE §3w.

Verdict: genuine namespace isolation for POSIX work, used as a **separate tool**
rather than a mode of `shell`, because the agent's commands are PowerShell and a
Linux container cannot run them. Windows containers on 11 Pro would need Hyper-V
(disabled) and a multi-GB image; that is not worth it while Sandbox is the
better Windows-native answer.

### 4. Restricted / low-integrity token — no unelevated path

The textbook no-install improvement is a restricted token at low integrity:
`CreateRestrictedToken` + `SetTokenInformation(TokenIntegrityLevel, S-1-16-4096)`,
then start the child with it. Low integrity blocks writes to medium-integrity
objects (the profile, Program Files) while leaving reads open.

The blocker is process creation: `CreateProcessAsUser` needs
`SeAssignPrimaryToken`/`SeIncreaseQuota`, and `CreateProcessWithTokenW` needs
`SeImpersonate` — an unelevated standard user has neither. `runas
/trustlevel:0x20000` (SAFER) is the only unelevated variant, it is deprecated,
and on this box it produced no output at all (refused before the child ran).

Verdict: needs a privileged helper or an elevated parent; not shippable from the
current process. Recorded so nobody spends another evening on it.

### 5. AppContainer

A real per-app sandbox with capabilities, but creating a profile and launching
into it is a large P/Invoke surface, and PowerShell needs broad file access to
load its own modules. Not a spike-sized change.

## Recommendation

1. **Keep the job object**; it is the right default and costs nothing.
2. **`shell_sandbox` (Docker) is built and verified** — use it for untrusted or
   destructive POSIX work. It is the answer available today.
3. **If a Windows-native boundary is wanted**, enable Windows Sandbox (one
   elevation + reboot) and add a second tool, `shell_winbox`, so nothing that
   works today starts taking 40 seconds. Design above.
4. **Do not claim `shell` itself is isolated.** It is not: it runs as you. The
   README and the Safety section say so; this document is the "why", and §3w of
   REFERENCE is what the isolated path actually is.

The one-line version for the Help tab: *"`shell` runs as you. `shell_sandbox`
runs a Linux command in a container that can only see the workspace and has no
network; Windows Sandbox (off here) would be the native equivalent."*
