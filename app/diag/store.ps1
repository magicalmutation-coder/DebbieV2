# diag-store.ps1 - the SQLite run store on its own: schema, upsert, quoting,
# escaping, delete. Uses a scratch folder so the live jobs folder is untouched.
$root = Join-Path $env:TEMP ('pa-store-' + [guid]::NewGuid().ToString('N'))
$jobs = Join-Path $root 'jobs'
New-Item -ItemType Directory -Path $jobs -Force | Out-Null

Import-Module 'D:\ocg\poweragent\agent-core.psm1' -Force -DisableNameChecking -WarningAction SilentlyContinue
$A = New-AgentState -Root $root -Workspace (Join-Path $root 'workspace')
$A.JobsDir = $jobs
# the tool lives in the app, the store lives in the scratch folder
$A.Root = 'D:\ocg\poweragent'

"sqlite: " + (Get-SqliteExe $A)
"init: " + (Initialize-RunStore $A)

$job = [hashtable]::Synchronized(@{
    id = 'job_test_1'; objective = "He said `"hi`" and it's fine`nsecond line"; project = "o'brien"; workDir = 'D:\x\y'
    status = 'done'; model = 'gemma4:12b'; engine = 'ollama'; created = 1000.5; started = 1001; ended = 1002
    step = 3; maxSteps = 12; tokensIn = 10; tokensOut = 20; finishWhy = 'completed'; secondModel = 'copilot'
    secondOpinion = [pscustomobject]@{ verdict = 'pass' }; review = $null
})
Set-JobIndexEntry $A $job

$idx = Get-JobIndex $A
"rows: $($idx.Count)"
$e = $idx['job_test_1']
if ($e) {
    "  objective=[$($e.objective)]"
    "  project=[$($e.project)] status=$($e.status) verdict=$($e.verdict) step=$($e.step) tokens=$($e.tokensIn)/$($e.tokensOut)"
} else { '  MISSING' }

# second write of the same id must update, not duplicate
$job.step = 4
$job.status = 'stopped'
Set-JobIndexEntry $A $job
$idx = Get-JobIndex $A
"after update: rows=$($idx.Count) step=$($idx['job_test_1'].step) status=$($idx['job_test_1'].status)"

Remove-JobIndexEntry $A @('job_test_1')
$idx = Get-JobIndex $A
"after delete: rows=$($idx.Count)"

$st = Get-RunStoreStatus $A
"status: ok=$($st.ok) version=$($st.version) runs=$($st.runs) size=$($st.sizeKB) KB"

Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
