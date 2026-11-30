# vendor\sqlite

`sqlite3.exe` — the official SQLite command-line shell, version **3.54.1**
(build 3540100, 2026-10-16, 64-bit).

- Source: <https://www.sqlite.org/2026/sqlite-tools-win-x64-3540100.zip>
  (only `sqlite3.exe` is kept; the zip also carries sqldiff, sqlite3_analyzer and
  sqlite3_rsync, which this app does not use).
- Licence: SQLite is in the **public domain** — <https://www.sqlite.org/copyright.html>.
- Why it is here: `agent\58-store.ps1` keeps the run list in `jobs\runs.db` and
  drives this tool rather than loading a .NET assembly and its native loader. One
  exe, no install step beyond copying it.

`deps.ps1 -Install` re-downloads it (same pinned version) if the file is missing, so
a source checkout works without this folder. Bump the version in `deps.ps1`
(`$script:SqliteVersion` and `$script:SqliteUrl`) and in this file together.

Verify:

```
vendor\sqlite\sqlite3.exe -version
3.54.1 2026-10-16 14:45:20 ...
```
