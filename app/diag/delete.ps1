# diag-delete.ps1 - a deleted run must stay deleted, even if its own loop is
# still finishing (the review and the offloaded rewrite land after "done").
$ErrorActionPreference = 'Stop'
$base = 'http://127.0.0.1:7796'
$root = 'D:\ocg\poweragent'

$body = @{
    objective    = 'Say the word ok.'
    model        = 'gemma4:12b'
    engine       = 'ollama'
    maxSteps     = 3
    maxSeconds   = 120
    autoApprove  = $true
    secondEngine = 'copilot'
    secondModel  = 'copilot'
    secondMode   = 'verify'
    project      = 'delete-test'
} | ConvertTo-Json -Compress

$job = Invoke-RestMethod "$base/api/agent/jobs" -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 20
$id = $job.id
"started $id"

$deadline = (Get-Date).AddSeconds(150)
do {
    Start-Sleep -Milliseconds 500
    $j = (Invoke-RestMethod "$base/api/agent/jobs/$id" -TimeoutSec 15).job
} while ($j.status -in @('queued', 'running', 'waiting_approval') -and (Get-Date) -lt $deadline)
"status=$($j.status)"

# Delete it the moment it is done - while the review/rewrite tail may still run.
$del = Invoke-RestMethod "$base/api/agent/jobs/delete" -Method Post -ContentType 'application/json' `
    -Body (@{ ids = @($id); mode = 'purge' } | ConvertTo-Json -Compress) -TimeoutSec 20
"delete: removed=$(@($del.removed).Count) refused=$(@($del.refused) -join ',')"

$file = Join-Path (Join-Path $root 'jobs') ($id + '.json')
"file right after delete: " + (Test-Path -LiteralPath $file)

Start-Sleep -Seconds 20
"file 20s later: " + (Test-Path -LiteralPath $file)

$list = (Invoke-RestMethod "$base/api/agent" -TimeoutSec 15).jobs
"in the list: " + [bool](@($list) | Where-Object { $_.id -eq $id })
"library entry: " + [bool]((Get-Content (Join-Path (Join-Path $root 'jobs') 'library.json') -Raw | ConvertFrom-Json).$id)
