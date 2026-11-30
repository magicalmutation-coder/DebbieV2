# diag-store2.ps1 - the store against the live server: lazy open, delete, and a
# real run showing up in the list straight after it starts.
$base = 'http://127.0.0.1:7796'
$root = 'D:\ocg\poweragent'

$runs = (Invoke-RestMethod "$base/api/agent" -TimeoutSec 20).jobs
$old = @($runs | Where-Object { $_.status -ne 'running' })[0]
"picked $($old.id) project=[$($old.project)]"

# 1. opening a run that is not in memory must read that one transcript
$one = Invoke-RestMethod "$base/api/agent/jobs/$($old.id)" -TimeoutSec 20
"open: ok=$($one.ok) steps=$(@($one.job.steps).Count) status=$($one.job.status)"

# 2. start a run and watch the store pick it up
$body = @{
    objective = 'Reply with the single word: stored.'
    model = 'gemma4:12b'; engine = 'ollama'; maxSteps = 3; maxSeconds = 120; autoApprove = $true
} | ConvertTo-Json -Compress
$job = Invoke-RestMethod "$base/api/agent/jobs" -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 20
Start-Sleep -Seconds 1
$inList = @((Invoke-RestMethod "$base/api/agent" -TimeoutSec 20).jobs) | Where-Object { $_.id -eq $job.id }
"new run in the list: " + [bool]$inList + "  status=" + $(if ($inList) { $inList.status } else { '' })

$deadline = (Get-Date).AddSeconds(150)
do {
    Start-Sleep -Milliseconds 500
    $j = (Invoke-RestMethod "$base/api/agent/jobs/$($job.id)" -TimeoutSec 15).job
} while ($j.status -in @('queued', 'running', 'waiting_approval') -and (Get-Date) -lt $deadline)
Start-Sleep -Seconds 1
$row = @((Invoke-RestMethod "$base/api/agent" -TimeoutSec 20).jobs) | Where-Object { $_.id -eq $job.id }
"finished: $($j.status)  list says: $($row.status) steps=$($row.step)"

# 3. delete it: row, file and list entry must all go
$del = Invoke-RestMethod "$base/api/agent/jobs/delete" -Method Post -ContentType 'application/json' `
    -Body (@{ ids = @($job.id); mode = 'purge' } | ConvertTo-Json -Compress) -TimeoutSec 20
"delete: removed=$(@($del.removed).Count) refused=$(@($del.refused) -join ',')"
$file = Join-Path (Join-Path $root 'jobs') ($job.id + '.json')
"file gone: " + (-not (Test-Path -LiteralPath $file))
$stillListed = @((Invoke-RestMethod "$base/api/agent" -TimeoutSec 20).jobs) | Where-Object { $_.id -eq $job.id }
"still listed: " + [bool]$stillListed

# 4. and an old run can be deleted too (it was never in memory)
$del2 = Invoke-RestMethod "$base/api/agent/jobs/delete" -Method Post -ContentType 'application/json' `
    -Body (@{ ids = @($old.id); mode = 'trash' } | ConvertTo-Json -Compress) -TimeoutSec 20
"old run delete: removed=$(@($del2.removed).Count) refused=$(@($del2.refused) -join ',')"
$stillOld = @((Invoke-RestMethod "$base/api/agent" -TimeoutSec 20).jobs) | Where-Object { $_.id -eq $old.id }
"old still listed: " + [bool]$stillOld

$st = (Invoke-RestMethod "$base/api/agent/library" -TimeoutSec 20).projects
"runs after: " + @((Invoke-RestMethod "$base/api/agent" -TimeoutSec 20).jobs).Count
