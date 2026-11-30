# diag-store3.ps1 - the point of the database: filters, paging, project counts and
# session_list should cost a query, not a scan.
$base = 'http://127.0.0.1:7796'
$root = 'D:\ocg\poweragent'
Import-Module (Join-Path $root 'agent-core.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue
$A = New-AgentState -Root $root -Workspace (Join-Path $root 'workspace')

# a handful of runs, written straight into the store (no model needed)
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$i = 0
foreach ($p in @('beer', 'beer', 'starlanes', 'beer', 'notes')) {
    $i++
    $job = [hashtable]::Synchronized(@{
        id = 'job_diag_' + $i; objective = ("run $i about beer labels" + $(if ($p -ne 'beer') { ' and other things' } else { '' }))
        project = $p; workDir = (Join-Path $root ('workspace\' + $p)); status = 'done'; model = 'gemma4:12b'
        engine = 'ollama'; created = 5000 + $i; started = 5000 + $i; ended = 5001 + $i; step = 3; maxSteps = 12
        tokensIn = 10; tokensOut = 20; finishWhy = 'completed'; secondModel = ''; secondOpinion = $null; review = $null
    })
    Set-JobIndexEntry $A $job
}
$sw.Stop()
"wrote 5 rows in $([int]$sw.ElapsedMilliseconds) ms"

$s1 = Get-AgentSummary $A -Search 'beer'
"search 'beer': $($s1.count)"
$s2 = Get-AgentSummary $A -Project 'beer'
"project 'beer': $($s2.count)"
$s3 = Get-AgentSummary $A -Limit 2
"limit 2 (newest kept): $($s3.count) -> " + (($s3.jobs | ForEach-Object { $_.id }) -join ', ')

$p = Get-JobProjects $A
"projects: " + (($p | ForEach-Object { "$($_.name)=$($_.jobs)" }) -join ' | ')

$list = Invoke-AgentTool $A $null 'session_list' ([pscustomobject]@{ limit = 3 })
"session_list:`n" + $list

# clean up exactly the rows this script made
Remove-JobIndexEntry $A @(1..5 | ForEach-Object { 'job_diag_' + $_ })
"rows left: " + (Get-RunStoreStatus $A).runs
