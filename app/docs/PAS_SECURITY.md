# PAS security - what the store does, and what it does not

PAS is a **code distribution platform**, not a catalogue. A package can ship a page
that runs in the dashboard's origin and a `.psm1` that runs in the PowerAgent
process with the operator's own rights. That is the trust model, and this file says
which parts of it are now enforced and which are still a person's judgement.

Written 2026-11-27 against the security review of the store. Every "done" below has
a test in the commit that added it.

## The trust model, stated plainly

| Layer | What it can do | Enforced by |
|---|---|---|
| A page (`<name>.html`) | Runs in the dashboard's **origin**: same cookies, same DOM, same `fetch`, same localStorage | Nothing yet. Treat a page as a script in your dashboard. |
| Server code (`<name>.psm1`) | Runs **in the PowerAgent process**, as the signed-in Windows user: files, credentials, network, child processes | Nothing yet beyond the operator's decision to install. |
| A Python app (`runtime: python`) | A child process under the same user, proxied behind `/api/py/<name>/` | The process is separate; its rights are not. |
| The catalogue (`index.json`) | Names, versions, `certified` (a claim), and since 2026-11-27 a content hash | Hash verification at install. |

**Certified means "someone looked at it". It is not a signature, and it does not
survive a repository compromise.**

## Done: package integrity (2026-11-27)

- **A content hash per package.** `Publish-StoreApp` writes `sha256` and
  `hashAlgo: content-lf-sha256/1` into the index entry, computed from the folder it
  just copied: every file, path and content, sorted, hashed, with `CRLF` folded to
  `LF` **in the bytes of every file** so a git checkout does not change the answer.
  `Get-AppPackageDigest` is the one implementation (`core\76-store.ps1`), and it
  enumerates with `Get-ChildItem -Name` - a `FullName.Substring(root.Length)` cut
  breaks under an 8.3 temp path and made the same package hash differently. Verified
  by rehashing all 52 packages from a fresh clone: every digest matched.
- **Install refuses a mismatch.** `Install-StoreApp` recomputes the hash of the
  store folder and throws before copying anything if it differs from the catalogue,
  naming both digests. `force` does **not** bypass it - a folder that changed after
  publication is the exact shape of a tampered package. Re-publish, or rehash
  deliberately with `store-hash.ps1`.
- **A store with no hash is not refused, but is labelled.** Every entry that
  predates hashing still installs, and the result says `verified: false`; the page
  prints "unverified (the store published no hash)" rather than a green tick.
- **All 52 PAS apps hashed** without touching a version (`store-hash.ps1`,
  store commit `cc09ad5`). The script is idempotent: it rewrites only entries whose
  digest changed.
- Verified end to end: a folder with a deliberately wrong catalogue hash is refused
  with nothing copied (and the app is not installed), the same folder with its real
  hash installs with `verified: true` and serves its page, and removal goes to
  `workspace\.trash`.

## Done: capability disclosure before install (2026-11-27)

- **Measured, not claimed.** `Get-AppPackageCapabilities` derives what the package
  can do from the files in it: `page.sameorigin` (any `.html`), `server.code`
  (`.psm1`/`.ps1`), `python.code` (`.py`), `assets.write` (an `avatars\` folder),
  `personalities` (a `personality-packs\` folder), plus `http.routes`,
  `server.boot` and `process.python` from the manifest. A
  manifest cannot understate what it ships by leaving out a field.
- **A manifest may also declare `permissions`** (`network.outbound`,
  `filesystem.read`, ...). Both lists are shown - declared and observed - so a
  mismatch is visible rather than papered over. Nothing enforces the declared list
  yet; it is a disclosure, not a sandbox.
- **Install always confirms.** The store page shows a capability line per app and a
  `hash` / `no hash` badge, and the confirm dialog lists what the app gets, in
  plain words: "THIS APP RUNS SERVER-SIDE POWERSHELL. It has the same rights as
  PowerAgent: your files, your saved credentials, your network and the ability to
  start processes." 34 of the 52 apps are flagged `server code`.
- Verified in the browser: 52 of 53 cards carry a hash badge (the local store's
  `routines` predates hashing), 34 carry the server badge, and the dialog text is
  built from the catalogue, not from a hard-coded list.

## Done: repository integrity (2026-11-27)

- **`main` is protected** (`gh api .../branches/main/protection`): force pushes and
  branch deletion are refused **for administrators too** (`enforce_admins: true`).
  A rewrite of history - which is how a malicious package gets planted under an
  existing name - is now impossible without deliberately lifting the protection:
  `gh api -X DELETE repos/<owner>/pas/branches/main/protection`.
- That is a real trade-off: the Dawn removal on 2026-11-26 needed a force push. A
  secret that reaches history now takes one deliberate API call to clean, which is
  the point.

## Not done, and why (the honest list)

| Review item | State | What it needs |
|---|---|---|
| Signed commits / required signatures | off | A signing key and a habit. Turning `required_signatures` on blocks every push from a machine without one, including `Publish-StoreApp` on this box. Documented as a deliberate deferral, not an oversight. |
| Package signatures (Ed25519 / Authenticode / Sigstore) | not implemented | PowerAgent already signs its own zips (`packaging.key` + `verify-package.ps1`) - reusing that key per package, with the public half in the store, is the smallest real step. A hash proves the folder matches the catalogue; only a signature proves **who** wrote the catalogue. |
| Permission enforcement (a manifest's `permissions` limiting what a module can do) | not implemented | Needs an execution boundary (below). Disclosure without enforcement is honest only while it is labelled as disclosure. |
| Sandboxed app execution | not implemented | A page is same-origin by design (`pane: true` embeds it, `/api/*` is same-origin), so `sandbox="allow-scripts"` in an iframe would break every app that calls its own routes. A per-app sub-origin needs a second listener and cookie scope; a restricted runspace or worker process for `.psm1` needs the module contract (`Invoke-ModuleRoute`, `toolsFunction`, `startFunction`) to be re-plumbed. Both are real projects, not settings. |
| Route security framework (central auth/validation/rate limit) | partially | Every route already sits behind the same auth gate (`/api/*` needs a session; loopback exempt unless `-Auth`), and feature routes are imported in a runspace pool. Input validation, per-route permissions and rate limiting are the app's own - the store cannot supply them. |
| CI: PSScriptAnalyzer, CodeQL, secret scanning, signed commits enforcement | not implemented | The store has no CI. The cheap version is a workflow that runs `PSScriptAnalyzer` and `gitleaks` on pull requests plus the hash check on push; it needs a `.github\workflows\` in the PAS repo and a decision about what blocks a merge. |

## What a person should do before installing an app

1. Read the capability line. **server code** means it can do anything PowerAgent can;
   **python** is a child process under your user, which is not a sandbox either.
2. Check the badge: `hash` means the folder matches the catalogue; `no hash` means
   nothing is verified (the app may still be fine - most of the store shipped that
   way before 2026-11-27).
3. `certified` is the store owner's opinion, not a signature.
4. If an installed app misbehaves, remove it (it goes to `workspace\.trash`), read
   its `.psm1`, and check `jobs\audit.log` and the run transcripts.

## Where the code is

- `core\76-store.ps1` - `Get-AppPackageDigest`, `Get-AppPackageCapabilities`,
  `Install-StoreApp` (verify-then-copy), `Publish-StoreApp` (hash into the index).
- `store-hash.ps1` - backfill/refresh a store's hashes; `-WhatIf` first.
- `modules\store\store.html` - capability chips, hash badge, install confirmation.
- `modules\store\module.json` - the app's own Help entries for all of the above.
