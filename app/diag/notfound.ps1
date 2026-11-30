# diag-notfound.ps1 - the "not found" message and the repetition guard.
# ASCII only.

$root = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'agent-core.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue

$A = New-AgentState -Root $root -Workspace (Join-Path $root 'workspace')
$A.Settings = [pscustomobject]@{ Config = @{}; Engines = @{} }
$Job = [hashtable]::Synchronized(@{
    id = 'nf-test'; step = 1; status = 'running'; autoApprove = $true
    steps = [System.Collections.Generic.List[object]]::new()
    messages = [System.Collections.Generic.List[object]]::new()
    lastToolKey = ''; lastToolCount = 0
})

"1. an invented absolute path:"
$r1 = Invoke-AgentTool $A $Job 'fs_read' ([pscustomobject]@{ path = 'D:\ocg\poweragent\.claude\tasks\b9z783542.output' })
"   $r1"

"2. a missing relative path in the workspace:"
$r2 = Invoke-AgentTool $A $Job 'fs_read' ([pscustomobject]@{ path = 'no-such-file.txt' })
"   $r2"

"3. the same failing call three times gets a STOP:"
$null = Invoke-AgentTool $A $Job 'fs_read' ([pscustomobject]@{ path = 'no-such-file.txt' })
$null = Invoke-AgentTool $A $Job 'fs_read' ([pscustomobject]@{ path = 'no-such-file.txt' })
$r3 = Invoke-AgentTool $A $Job 'fs_read' ([pscustomobject]@{ path = 'no-such-file.txt' })
"   " + ($r3 -split "`n")[0]

"4. a different call resets the count:"
$r4 = Invoke-AgentTool $A $Job 'fs_list' ([pscustomobject]@{ path = '.' })
"   first line: " + (($r4 -split "`n")[0]).Substring(0, [Math]::Min(60, (($r4 -split "`n")[0]).Length))
"   count after: $($Job.lastToolCount)"
