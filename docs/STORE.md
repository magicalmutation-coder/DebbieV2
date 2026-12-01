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

## Installing

Apps → App Store → pull the store → install. The flow:

1. fetch/clone the store (`/api/store/pull`);
2. read `index.json`, show the card (capabilities, `requires`, hash present?);
3. on install, copy the folder to `modules/<name>/` and verify the digest;
4. import the module and reconcile its tools/panes (`Activate-FeatureApp`);
5. record the installed version.

Removal moves the folder to trash; the manifest is the only registry.

## A store package that is a launcher

`starlanes` is the reference case:

- the **app** is the launcher (`module.json`, page, status/telemetry routes, two
  tools);
- the **game** is a separate Docker stack (`games/docker-compose.yml` or the
  package's `starlanes.compose.yml`);
- the package **documents** the container step and ships the compose file, but
  cannot start it.

That split is deliberate: mounting `docker.sock` into the agent would hand it
root-equivalent host control, and a game restart would then be able to touch the
dashboard. See `GAMES.md`.
