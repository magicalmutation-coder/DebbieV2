# Refreshing a copy of this folder on another machine

`git pull` needs a `.git` folder. A folder that was **copied** (from a zip, a USB
stick, or another machine's drive) is not a repository, so `git pull` answers
"not a git repository" — the code is there, the history is not.

There are two ways to fix it. Both keep your own data (`jobs\`, `ollamamon.settings.json`,
`vendor\python`), because those are ignored by the repository: untracked files are
never touched by a fetch or a checkout.

## A. Adopt the copy you already have (no re-download of your data)

In the folder that `git pull` failed in — `pa2` in the example:

```powershell
cd pa2
git init
git remote add origin https://github.com/magicalmutation-coder/Omon.git
git fetch origin
git checkout -f -B master origin/master
```

Then, from time to time:

```powershell
git pull
```

What each line does: `init` makes it a repository; `remote add` says where the truth
lives; `fetch` downloads the history (not your files yet); `checkout -f -B master
origin/master` makes your working tree match that branch — `-f` because the files that
are already there came from a copy, so git has to be told to take them over. Anything
untracked that you added yourself, including the whole `jobs` folder, stays.

**The repository is private**, so `fetch` asks for credentials. Either sign in once:

```powershell
gh auth login          # if the GitHub CLI is installed on that machine
```

or paste a token when git asks for a password — a fine-grained token with *Contents:
read* on this repository is enough. Username `x-access-token`, password the token.

## B. Clone fresh beside the copy, then move your data in

```powershell
cd ..
git clone https://github.com/magicalmutation-coder/Omon.git poweragent
```

Then copy your own data from the old folder into the new one: `jobs\` (feeds, caches,
`schedules.json`, `profile.json`), `ollamamon.settings.json`, and `vendor\python` if the
new machine has no Python (see below). Nothing else needs moving.

## Python: what the apps need

`vendor\python` is **not** in the repository (it is a runtime, not source). A machine
that has no Python still runs the dashboard; the Python apps then report *needs
install* or fail to start. Either:

- install Python 3.10+ on that machine and put it on `PATH`, or
- run `install.ps1 -Check` (it reports which dependency is missing and the one-line
  fix), or
- copy `vendor\python` from a machine that has it.

The apps themselves are stdlib-only on purpose, so there is nothing to `pip install`.

## If the copy brought `jobs\` with it: one machine, one mailbox

`jobs\schedules.json` holds the routines, including `email-replies`, which polls the
agent's mailbox and answers it. **Two machines with that file will both answer the same
mail** - double replies, and two runs racing over one handled-list. On the second machine
either set **Settings > Agent comms > Poll every** to `0` (which switches the poll off and
keeps the routine), or delete the `email-replies` routine on the Routines page. The same
goes for any other routine that talks to a shared service.

Secrets do not travel either: `jobs\graph-tokens*.json` and any `type: "secret"` setting
are DPAPI blobs for *this* Windows user on *this* machine, so on the other machine the
mail, calendar and WhatsApp surfaces will ask you to sign in again. That is the design,
not a fault.

## Letting another machine reach this dashboard

Loopback is the default, so a laptop - on the LAN or over Tailscale - gets "connection
timed out" on every port until three things are true:

```powershell
# 1. in an elevated PowerShell: reserve the URL for your user
netsh http add urlacl url=http://+:7795/ user=$env:USERNAME
# 2. in an elevated PowerShell: open the port (Private/Domain only)
New-NetFirewallRule -DisplayName "PowerAgent dashboard 7795" -Direction Inbound `
    -Action Allow -Protocol TCP -LocalPort 7795 -Profile Private,Domain
# 3. start the dashboard bound to all interfaces
pwsh -File .\poweragent.ps1 -Port 7795 -BindAddress 0.0.0.0
```

`tools\enable-lan.ps1` prints exactly these for the live port (read from
`jobs\server.port`), whether each is already present, and the addresses to try;
`-Apply` runs them from an elevated shell and `-Remove` takes them back out. The
**watcher** binds `0.0.0.0` by itself once the reservation exists - it asks `netsh`
first, because without the reservation `HttpListener` throws "Access is denied" and the
dashboard never starts.

A remote browser always needs a user and password (Settings > Me and security);
loopback is exempt, which is why the LAN test has to be done from the other machine.

## Then restart

Stop the dashboard and start it again (`poweragent.ps1`), or just stop the process and
let the **PowerAgent watcher** scheduled task bring it back within a minute. A Python
app that was already running keeps its old code in memory — restart the app too if you
changed it (invariant 173 in `docs\REFERENCE.md`).

Check it came back:

```powershell
(Invoke-RestMethod http://127.0.0.1:7795/api/version).version
(Invoke-RestMethod http://127.0.0.1:7795/api/help).tools.name -match '^(rss|market)_'
```

You should see `rss_latest`, `rss_add`, `market_history`, `market_risk`, each once.
