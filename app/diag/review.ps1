# diag-review.ps1 - the second-opinion verdict on a deliberately wrong run.
#
# Good evidence should pass, wrong evidence should fail. This checks the second
# half without spending a whole job: a fake run whose answer and file contradict
# the objective.

$root = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'agent-core.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue

$A = New-AgentState -Root $root -Workspace (Join-Path $root 'workspace')
$A.Settings = [pscustomobject]@{
    Config  = @{}
    Engines = @{ copilot = @{ host = 'http://127.0.0.1:8100/v1'; kind = 'openai'; label = 'Copilot' } }
}

$file = Join-Path $A.Workspace 'review-wrong.txt'
[System.IO.File]::WriteAllText($file, 'two', (New-Object System.Text.UTF8Encoding($false)))

$Job = [hashtable]::Synchronized(@{
    id           = 'review-wrong'
    objective    = 'Create review-wrong.txt containing exactly: four'
    model        = 'gemma4:12b'
    host         = 'http://127.0.0.1:11434'
    workDir      = $A.Workspace
    secondEngine = 'copilot'
    secondModel  = 'copilot'
    secondMode   = 'verify'
    repairUsed   = $false
    step         = 2
    steps        = [System.Collections.Generic.List[object]]::new()
    verifyResult = $null
    secondOpinion = $null
})
$Job.steps.Add([pscustomobject]@{ kind = 'tool'; tool = 'fs_write'; args = '{"path":"review-wrong.txt"}'; result = 'wrote 3 chars' })
$Job.steps.Add([pscustomobject]@{ kind = 'assistant'; text = 'Done - the file contains four.' })

$sw = [System.Diagnostics.Stopwatch]::StartNew()
$out = Invoke-SecondOpinion $A $Job
$sw.Stop()

"took: $([math]::Round($sw.Elapsed.TotalSeconds,1))s"
"verdict: [$($Job.secondOpinion.verdict)]"
"issues:  " + (([string]$Job.secondOpinion.issues) -replace "\r?\n", ' | ')
"final:   " + (([string]$Job.secondOpinion.final) -replace "\r?\n", ' | ').Substring(0, [Math]::Min(200, (([string]$Job.secondOpinion.final).Length)))
"tool result (first line): " + (([string]$out) -split "`n")[0]

Remove-Item $file -Force -ErrorAction SilentlyContinue
