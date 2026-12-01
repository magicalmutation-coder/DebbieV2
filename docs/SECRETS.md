# Secrets, personal data and the repository audit

**Rule: the repository contains code and neutral examples. Secrets and personal
values live only in untracked files on the machine that runs it.**

## What is allowed in git

| Allowed | Not allowed |
|---|---|
| code, docs, example config | `.env`, `creds.env`, any real token or password |
| `*.env.example` with placeholders | a real host name, email or home path |
| `module.json`, pages, tools | `data/`, `jobs/`, `workspace/`, `media/` |
| a settings **seed** with empty secrets | a settings file with values filled in |

`app/ollamamon.settings.json` is the **seed** copied into `/data` on first boot
when no settings exist. It must stay neutral: empty tokens, no email, no domain,
no personal paths. The live settings file is `/data/ollamamon.settings.json`,
which is inside the volume and never committed.

`.gitignore` already covers `.env`, `creds.env`, `mcp.json`,
`ollamamon.settings.local.json`, `**/session/`, browser profiles and every state
directory. If you add a new kind of local file, add it there in the same commit.

## No embedded identity

Nothing that belongs to a person may be a default in the image or the repo:
no name, no email, no home path, no account. Anything install-specific is a
**variable** filled in at install time in the untracked `.env`, and
`scripts/apply-env.py` writes it into the settings file at boot.

| Variable | Settings key | Meaning |
|---|---|---|
| `PA_TLS_DOMAIN` | guest URL / Caddy vhost | public host name (the certificate's domain is chosen in Settings > TLS) |
| `PA_TLS_EMAIL` | `tls.email` | certificate contact |
| `PA_TLS_BIND` | `tls.bind` | address the TLS vhost binds |
| `PA_WEATHER_PLACE` / `_LAT` / `_LON` | `weather.*` | default weather location |
| `PA_AGENT_EMAIL` | `agentcomms.address` | the agent's own mailbox |
| `PA_PLEX_URL` | `plex.url` | media server |
| `PA_UNIFI_URL` | `unifi.url` | network controller |
| `PA_STARLANES_USER` / `_PASS` | — | launcher's game login (Settings > Games overrides once set) |
| `PA_STARLANES_AGENT_TOKEN` | — | service token: Settings can set the game owner password |
| `STARLANES_AGENT_TOKEN` (games/.env) | — | the same token, game side |
| `STARLANES_ADMIN_USER` / `_PASS` (games/.env) | — | the game's owner account |
| `TTA_WTF_DIR` (games/.env) | — | where the Tap-Tap checkout lives |

Absent variables are left alone, so a missing line never wipes a working
install. The settings **seed** (`app/ollamamon.settings.json`) ships empty.

Per-person *data* is different from a default: `jobs/profile.json`
(Settings > Primary user), routines in `schedules.json`, notes and the TLS
certificates are things the operator entered or the install created. They live
in the volume, are never committed, and are safe to differ per installation.

## Where secrets actually live (on this box)

| Secret | Location | Committed? |
|---|---|---|
| dashboard users, MFA secrets | `/data/users.json` (volume) | no |
| provider keys, M365 tokens, WhatsApp session | `/data/ollamamon.settings.json`, `/data/secrets.key` | no |
| game owner password | `games/.env` | no |
| launcher's copy of it | `.env` (`PA_STARLANES_PASS`) | no |
| GitHub push credential | `.git/config` remote URL on the host | not repo content, **but see below** |
| sudo password | not stored by the project | — |

**GitHub token in the remote.** On this box `git remote -v` embeds a personal
access token. It is not part of the repository and is not pushed, but it is a
live credential in a config file, printed by any `git remote -v`. Rotate it, and
prefer SSH or a credential helper so the token never sits in a URL. The same
token is what `git-sync` uses on debbiebot.

## Audit: run this before publishing anything

```sh
# 1. is anything secret tracked right now?
git ls-files | grep -iE '(^|/)(\.env|creds\.env|secrets?|.*\.pem|.*\.key)$'

# 2. do the patterns appear in tracked files?
git grep -nE 'ghp_[A-Za-z0-9]{20,}|github_pat_|sk-[A-Za-z0-9]{20,}|BEGIN [A-Z ]*PRIVATE KEY|password.*=' -- .

# 3. does a personal name or host appear? (case-insensitive, whole tree)
git grep -inE '<name>|<surname>|<personal-domain>|\.ts\.net|nas|C:\\\\Users\\\\<you>' -- .
#    and the install literals that must be variables:
git grep -inE 'old-host|ncc[0-9]|tail[0-9a-f]{6}\.ts\.net' -- .

# 4. does it appear anywhere in history?
git log -S'<name>' --oneline
for c in $(git rev-list --all); do git grep -ilE '<name>' "$c" -- . ; done | wc -l

# 5. were env files ever committed?
git log --all --name-only --pretty=format: | grep -iE '(^|/)(\.env|creds\.env)$' | sort -u
```

Run it in `DebbieV2`, `starlanes` and `pas` (the public one matters most).

## What was done on 2026-12-01

A full audit found no tracked `.env` file and no token in any history, but it did
find the operator's name and personal values spread through the trees:

- **`pas` is public** and carried the name in the launcher's defaults and docs.
- `app/ollamamon.settings.json` was **tracked** with a personal email, domain,
  town/coordinates, NAS host name, account ids and LAN addresses.
- Names, personal email and domain appeared across code defaults, help text,
  docs, tests, the Android shell and a RAG corpus file.

The fix was a history rewrite, not just a new commit:

1. `git bundle` of every repo saved to `$HOME/backups/git-rewrite-20261201/`
   (restore with `git clone <bundle>`).
2. `git filter-repo --replace-text` rewrote **every commit**: name → `owner` /
   `Owner`, personal email → `you@example.com`, domain → `agent.example.com`,
   home path → `/home/user/`; a mailmap anonymised the author/committer on every
   commit.
3. The tracked settings file was removed from history entirely
   (`--path app/ollamamon.settings.json --invert-paths`) and replaced by a neutral
   seed.
4. Host-specific values moved to untracked files: the Tap-Tap checkout path is
   now `TTA_WTF_DIR` in `games/.env`, and the game owner comes from `games/.env`.
5. Force-push to all three repos. `pas` has branch protection with
   `enforce_admins`; it was lifted with the GitHub API for the push and restored
   with the same settings afterwards.
6. Verified: zero name matches in any commit of any repo, no secret string, no
   `.env` ever tracked.

**Caveat worth knowing:** force-pushing makes the old commits unreachable, but
GitHub does not delete them immediately. Private repos are not readable by
others; for the public `pas`, someone holding an old commit SHA could still read
it until GitHub garbage-collects. The old content contained a name, not a
credential. If that matters, ask GitHub Support to purge the unreachable objects,
or delete and recreate the repository.

## Rotation checklist

If a secret was ever committed or shared (in a screenshot, a chat, a transcript):

1. **Rotate at the source first** — new token/password at the provider.
2. Update the live copy: `/data/ollamamon.settings.json` (or the `.env` file),
   then restart so the app re-reads it.
3. Update every consumer: the container, the Windows PowerAgent install, any
   scheduled job.
4. Remove the old value from the repo history (`filter-repo`, above) and
   force-push.
5. Re-run the audit and confirm zero hits.

Never "fix" a leaked secret by only editing the current commit — the old commit
still contains it.
