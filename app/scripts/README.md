# scripts\ - drop-in script library

Put a `.ps1`, `.cmd` or `.bat` file in this folder and it appears in the
**Links** tab automatically, in the `scripts` category. Clicking the tile runs it
with `pwsh -NoProfile -ExecutionPolicy Bypass -File`.

- Delete the file to remove it from Links.
- Links saved by hand still live in `links.json`; these are read-only views of
  the folder, so the same file is never saved twice.
- The RAG module indexes this folder when `rag.paths` includes `scripts`
  (the default), so the agent can search the scripts as well as launch them.

## watch-agent.ps1 (now at the app root)

Keeps the dashboard alive. Runs hidden forever once started (a scheduled task
"PowerAgent watcher" launches it at logon); every 60 seconds it checks `/api/version`
and, if nothing answers and no poweragent process is loading, starts
`poweragent.ps1 -Port 7795 -StrictPort` detached. It never kills anything, so
deliberate restarts are safe. Pause it for maintenance by creating
`jobs\watch-agent.pause`; delete the file to resume. Log: `jobs\watch-agent.log`.
