# The App Store: packaging, hashing, publishing

The store is a git repository of app folders plus one `index.json`. DebbieV2
clones it into the state volume at `/data/data/store/pas` and reads it on every
store page. This machine publishes to `github.com/magicalmutation-coder/pas`
(**public**), and also has the `pas` store in its own container.

```
pas/
  index.json         one entry per app: version, capabilities, requires, sha256
  starlanes/         the package: exactly the files that are installed
    module.json
    starlanes.html
    starlanes.psm1
    README.md        (documentation for the installer, not used at runtime)
    starlanes.compose.yml
  games/
  ...
```

## How it reaches a fresh volume

`app/data/store/` is **gitignored**, so it is not a pinned snapshot. Whatever is
in the build host's working copy at build time is what gets baked into the image,
and nothing verifies it. Seeding a new volume from that would let a fresh install
start with an arbitrary — possibly ancient — catalogue, and a wiped `/data` would
seed from the same arbitrary copy.

So the entrypoint does not trust it. On boot, if the volume has no git clone of
the remote (`/data/data/store/pas/.git` absent), it reads the `pas` entry from
`store.json` and `git clone`s it, replacing the baked copy. The baked copy is
only a fallback for a host with no network. A real clone has `.git`, so this
happens once; a failed clone leaves no `.git` and is retried on the next boot.
The log says which path ran (`[store] cloned …` or `[store] clone … failed …`).

That clone can only work if `store.json` *names* the pas store, so a fresh volume
ships with both: `local` and `pas`. Until 2026-12-11 the default was the local
store alone, which is why a new install opened an empty App Store — and why this
PC had no catalogue until the entry was added by hand.

Two things follow:

- A rebuilt image whose `app/data/store` is stale no longer matters online: the
  volume is a clone and the store page pulls from the remote.
- A **deterministic offline** first boot would require pinning the store in git
  (a submodule or a committed snapshot). Today the baked copy is best-effort and
  the entrypoint log says so rather than pretending it is current.

## What a package is

A package is a **module folder**, the same shape the dashboard loads from
`modules/`. Nothing else is possible: the install copies the folder into
`modules/<name>/` and activates it. The store cannot run containers, install
system packages, or reach the Docker socket.

That is why apps that need something external declare it in `module.json`:

```json
"requires": ["docker"]
```

The store carries `requires` through the catalogue, so the card shows a
**needs Docker** badge and the install dialog says the app is a launcher and the
container is started separately. Today only `docker` is defined; add a token
here before inventing another one (`index.json` entries must carry the same
value).

## Capabilities

`Get-AppPackageCapabilities` derives these from what the folder contains, and
the UI explains each one before install:

| Capability | Meaning |
|---|---|
| `server.code` | ships a `.psm1` that runs with the dashboard's rights |
| `python.code` / `process.python` | runs a Python process |
| `http.routes` | declares routes under `/api/modules/<name>/` |
| `page.sameorigin` | its page shares the dashboard origin |
| `assets.write` | writes into `assets\` |
| `server.boot` | starts something at boot |
| `personalities` | adds voices under Settings > Personalities |

## The hash

`sha256` in `index.json` is **not** a zip hash. It is:

1. every file in the folder, relative path with `/`, excluding `.git`;
2. CRLF folded to LF (a clone must not change the hash);
3. `sha256` per file → `"<lowercase rel path>\t<hex>"`;
4. sort those lines, join with `\n`;
5. `sha256` of that string.

Algorithm name: `content-lf-sha256/1`. Any file added, removed or edited changes
it. `Get-AppPackageDigest` in `app/core/76-store.ps1` is the implementation; the
publish scripts reproduce it in Python, and the two must agree — that agreement
is the test.

If the hash in `index.json` and the folder disagree, the install is **refused**:
that is what stops a store folder being edited after publication.

## Publishing (what we do)

```sh
# 1. the package files come from the app that is running here
cp app/modules/starlanes/{module.json,starlanes.html,starlanes.psm1} <pas>/starlanes/

# 2. bump "version" in the package's module.json, and keep index.json in step
#    (version is how an installed copy notices an update)

# 3. recompute the hash with the algorithm above and write it into index.json

# 4. commit and push; the container pulls it on the next store refresh
cd <pas> && git add starlanes index.json
git commit -m 'apps: StarLanes 1.2 - filed under the Games menu'
git push
docker exec debbiev2 sh -c 'cd /data/data/store/pas && git pull --ff-only'
```

`Publish-StoreApp`/`Export-FeatureAppPackage` in `appstore.psm1` do the same from
inside the dashboard (they write the hash for you). The manual path above is
what the operator runs from the box.

### Versioning rules

- Bump `version` in `module.json` **and** `index.json`. The store compares the
  installed manifest version to the index; equal versions mean "no update".
- Never edit a published folder without recomputing the hash — the next install
  fails the check.
- A published app that changes a default (for example moving itself under a
  different menu) is a version bump, not a silent edit.

### A published folder stays writable — treat it as read-only by rule

The store is a working git clone, so nothing physically stops a file being added
or edited after `index.json`'s hash was written. That is exactly how the
`starlanes` entry went stale: `README.md` and `starlanes.compose.yml` were added
to the published folder after the index was recorded, and the digest check then
refused the install — the guard working, but only at the point of use.

The durable fix is process, not code: **publish from a separate checkout and
treat a published folder as immutable.** Change the app in its source, re-export
the package, bump the version, recompute the hash, then commit all of it
together. Editing a published folder in place re-breaks the hash every time.

### What the app does about it now

The guard used to fire only at the point of use, as a refused install with no
explanation. `Test-StoreIntegrity` (`core/76-store.ps1`) now compares every
folder against the entry that describes it and names four different problems,
because they need four different answers:

| Problem | Meaning | Answer |
|---|---|---|
| `drifted` | the folder changed after publishing | recompute the hash and republish |
| `not-in-index` | a package folder nobody published | publish it, or remove it |
| `missing` | the index lists a folder that is not there | restore it or drop the entry |
| `no-hash` | published without a `sha256` | republish; an install can only be unverified |

It runs in two places:

- **after every pull** — the result rides on `/api/store/pull`, because a pull is
  precisely when new files arrive;
- **`POST /api/store/verify`** — the App Store page calls it on load and shows a
  warning naming the packages that are out of step.

That converts "the install was refused and I do not know why" into a sentence
before anyone clicks. It does not stop a folder being edited — the store is still
a working clone — so the process rule above still stands.

A store with **no url** is a folder you drop packages into, not a published
catalogue, so `no-hash` and `not-in-index` are not reported for it: an app with
no hash there is the normal case, and saying so would put a permanent warning on
screen for something that is not wrong. `drifted` and `missing` still are,
because those are wrong in any store.

Enforcing immutability (read-only files, a pre-commit digest check, a CI job that
runs the same comparison on push) remains a larger change; the check above is the
part that can live in the dashboard without changing how the store works.

## Installing

Apps → App Store → pull the store → install. The flow:

1. fetch/clone the store (`/api/store/pull`);
2. read `index.json`, show the card (capabilities, `requires`, hash present?);
3. on install, copy the folder to `modules/<name>/` and verify the digest;
4. import the module and reconcile its tools/panes (`Activate-FeatureApp`);
5. record the installed version.

Removal moves the folder to trash; the manifest is the only registry.

## Apps live on the volume, not in the image

`modules/` is a symlink to `/data/modules` (`entrypoint.sh`). The image ships a
starting set and seeds it once; after that the volume is the truth. This is what
makes the store authoritative:

- an app removed by the operator stays removed across rebuilds - the entrypoint
  will not restore a name listed in `/data/apps-removed.txt`;
- an app installed from a store survives an image change, because it was never
  in the image to begin with;
- a **new** module that a new image ships is copied in on boot, unless the
  operator had removed that name.

`appstore.psm1` writes the marker on removal and clears it on install. Before
this, removal only touched the running container's writable layer, so the next
`docker compose build` quietly resurrected the app - a removal that does not
survive a rebuild is not a removal.

The other half of that coin: a **built-in** app edited in a new image would never
reach an existing install, because the volume copy is what runs.
`scripts/modules-sync.py` (called from `entrypoint.sh`) upgrades a module whose
image `version` is newer than the volume's, replaces nothing when they are equal,
and never restores a removed name. So fixing a built-in app means bumping its
`module.json` version in the same commit as the fix - the version is the upgrade
trigger, not the file timestamp.

## Cleaning up what the folder does not own

Moving `modules/<name>` and sweeping its routines is the whole story only for a
page-and-tools app. Others reach outside:

| reaches outside | example | handled by |
|---|---|---|
| a child process | StarLanes' game server | manifest `removeFunction` |
| `assets/avatars/` | avatar packs | the store, generically |
| settings lists | personality packs | manifest `removeFunction` |

A manifest may name a **`removeFunction`** - a function the module exports. The
store calls it *before* the folder moves, records what it returned in the removal
result, and does not fail the removal if it throws (a half-removed app is worse
than an untidy one). The hook is called with the app state, because an app whose
product is a settings entry cannot clean up without it.

- `starlanes` uses it to stop its game and delete `/data/starlanes`.
- `harry-potter-pack` uses it to take its cast back out of
  `agent.personalities` and to clear its entry in `jobs\personality-packs.json`
  (so a reinstall adds it again). Only entries whose prompt matches the pack
  byte-for-byte are removed - a character the operator edited, or wrote with the
  same name, is theirs and survives. Verified: 161 characters removed, the list
  went 167 -> 6, and a reinstall restored 167.

Avatar packs are handled without a hook: the store removes the SVGs the app
shipped from `assets/avatars`, skipping any filename another installed app also
ships, so uninstalling one pack cannot take an avatar from the pack that stays.

## Tools are capabilities, and the store is where they come from

A package that declares `toolsFunction` contributes tools; the store marks it
**tools** (`kind`), with `hasPage` saying whether it also has a screen. That is
the whole vocabulary: an app like StarLanes is a page *and* tools, a pack like
Tuya is mostly tools.

`Settings > Tools` (the `tools` app) shows every tool the agent can call, from
`GET /api/tools`:

```
name · source app or core · policy in force · configured? · who names it
```

- **Policy per tool** — `allow`, `ask`, `deny` — in `data\tool-policy.json`, read
  by the dispatcher on every call, so it applies without a restart. `deny` refuses
  before anything runs; `ask` puts the approval bar in front of a tool that
  normally runs silently. This is how a capability is switched off without
  uninstalling the app that provides it.
- **"Not configured"** comes from `Get-ToolConfigNote`: no M365 sign-in, no
  WhatsApp link, no Tuya credentials. The same fact is prefixed onto the tool's
  description, so the model stops choosing a tool that cannot work.
- **"used by"** lists the routines and runbooks that name the tool. Removing or
  denying a tool a routine depends on is meant to be visible *before* it fails at
  3am, not after.

The rule that decides where a tool lives: *could the agent install the app that
provides it?* `fs_*`, `shell`, `apply_patch`, `tools_search` are core because
nothing can be installed without them. Integrations are packages.

## A store package that is a launcher

`starlanes` was the reference case for a launcher app. It is now bundled:

- the **app** is still a launcher (`module.json`, page, status/telemetry routes,
  two tools);
- the **game** ships inside the agent image and runs as a child process,
  supervised by `entrypoint.sh`, which idles while the app is absent;
- removing the app therefore stops the game and deletes its database, and
  reinstalling it starts a fresh galaxy - the data is disposable by design.

That is still the shape to copy for another game: the store moves folders, so
anything with a process or a data directory needs a `removeFunction`. See
`GAMES.md` for why Tap-Tap stays external.
