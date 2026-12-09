# tools\audit-tool-scopes.ps1
#
# What every tool belongs to, and what every app contributes - the "go through all
# the plugins" view, generated rather than hand-maintained.
#
#   docker exec debbiev2 pwsh -NoProfile -File /app/tools/audit-tool-scopes.ps1
#
# It reads the running dashboard's own tool list (/api/tools), so it reports what
# the agent can actually see, including tools that modules and MCP servers add. A
# tool in `other` is one the group table does not recognise: that is the list to
# look at when adding a group, and it is the only thing here that needs a human.

param([string]$Base = 'http://127.0.0.1:7795')

$ErrorActionPreference = 'Stop'
$here = Split-Path $PSScriptRoot -Parent
. (Join-Path (Join-Path $here 'agent') '29-toolgroups.ps1')

$list = @()
try {
    $r = Invoke-RestMethod ("$Base/api/tools") -TimeoutSec 20
    $list = @($r.tools)
} catch {
    "could not read $Base/api/tools - is the dashboard up? $($_.Exception.Message)"
    exit 1
}
if (-not $list.Count) { "no tools returned"; exit 1 }

$byGroup = @{}
$bySource = @{}
$other = @()
foreach ($t in $list) {
    $name = [string]$t.name
    if (-not $name) { continue }
    $g = Get-ToolGroup $name
    if (-not $byGroup.ContainsKey($g)) { $byGroup[$g] = @() }
    $byGroup[$g] += $name
    if ($g -eq 'other') { $other += $name }
    $src = [string]$t.source
    if (-not $src) { $src = 'core' }
    if (-not $bySource.ContainsKey($src)) { $bySource[$src] = @{} }
    $bySource[$src][$g] = 1
}

""
"tools: $($list.Count) in $(@($byGroup.Keys).Count) groups"

# A duplicate name is the one failure this audit exists to make loud. Get-ToolByName
# returns the FIRST match, so a name registered twice means the second implementation
# is dead code - and it looks like it works, which is worse than a missing tool. The
# self-test has this check, but it runs against a scratch instance that does not load
# every module, so it can pass while the live registry collides.
$dupes = @($list | Group-Object name | Where-Object { $_.Count -gt 1 })
if ($dupes.Count) {
    ""
    "DUPLICATE tool names ($($dupes.Count)) - the first registration runs, the rest are dead:"
    foreach ($d in $dupes) {
        $sources = @($d.Group | ForEach-Object { if ($_.source) { [string]$_.source } else { 'core' } })
        "  {0,-16} x{1}  from: {2}" -f $d.Name, $d.Count, ($sources -join ', ')
    }
}
""
"group            tools  scope that contains it"
"-----            -----  ----------------------"
$rows = @()
foreach ($k in $byGroup.Keys) { $rows += [pscustomobject]@{ group = $k; n = @($byGroup[$k]).Count } }
foreach ($row in ($rows | Sort-Object -Property @{ Expression = { $_.group } })) {
    $scopes = @()
    foreach ($s in $script:ToolScopes) { if (@($s.groups) -contains $row.group) { $scopes += $s.id } }
    $row2 = "{0,-16} {1,5}  {2}" -f $row.group, $row.n, $(if ($scopes.Count) { $scopes -join ', ' } else { '-' })
    $row2
}

""
"apps and the families their tools fall into:"
foreach ($src in ($bySource.Keys | Sort-Object)) {
    $gs = @($bySource[$src].Keys | Sort-Object)
    "  {0,-24} {1}" -f $src, ($gs -join ', ')
}

if ($other.Count) {
    ""
    "unclassified ($($other.Count)) - add these to a group in agent\29-toolgroups.ps1:"
    foreach ($n in ($other | Sort-Object)) { "  $n" }
}

""
"scopes:"
foreach ($s in $script:ToolScopes) {
    $g = $(if (@($s.groups).Count) { @($s.groups) -join ',' } else { 'everything (routed)' })
    "  {0,-8} {1,-28} {2}" -f $s.id, $g, $s.description
}

# Exit non-zero on a collision so this can gate a change: a name that resolves by
# list order is a bug that no other check reliably sees.
if ($dupes.Count) {
    ""
    "FAILED: $($dupes.Count) duplicate tool name(s) - see the list above"
    exit 1
}
