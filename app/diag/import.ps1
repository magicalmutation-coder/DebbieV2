# diag-import.ps1 - why a restart shows no runs even though jobs\ is full.
$root = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'agent-core.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue
$A = New-AgentState -Root $root -Workspace (Join-Path $root 'workspace')

$n = Import-AgentHistory $A -Limit 25
"restored: $n"
$jobs = @($A.Jobs)
"in memory: $($jobs.Count)"
$jobs | Select-Object -First 4 | ForEach-Object { "  $($_.id) status=$($_.status) project=[$($_.project)] workDir=[$($_.workDir)]" }

"--- files it looked at ---"
$files = @(Get-ChildItem -LiteralPath (Join-Path $root 'jobs') -Filter 'job_*.json' -File |
    Sort-Object LastWriteTime -Descending | Select-Object -First 3)
foreach ($f in $files) {
    try {
        $o = Get-Content -LiteralPath $f.FullName -Raw -ErrorAction Stop | ConvertFrom-Json
        "  $($f.Name): id=[$($o.id)] keys=" + (@($o.PSObject.Properties.Name).Count)
    } catch {
        "  $($f.Name): FAILED " + $_.Exception.Message
    }
}
