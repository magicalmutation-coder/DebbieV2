# eval-run.ps1
# Runs evals.json through the agent and scores each task with its own checks.
# The model never marks its own homework: pass/fail comes from verifyResult.
#
#   pwsh -File .\eval-run.ps1                 # default model
#   pwsh -File .\eval-run.ps1 -Model qwen3.5:4b
#
# Requires a running dashboard (it drives the HTTP API).

param(
    [string]$Base = 'http://127.0.0.1:7795',
    [string]$Model = 'gemma4:12b',
    [int]$TimeoutSec = 240,
    [switch]$Keep
)

$ErrorActionPreference = 'Continue'
$root = $PSScriptRoot
$specPath = Join-Path $root 'evals.json'
if (-not (Test-Path -LiteralPath $specPath)) { Write-Host " evals.json not found" -ForegroundColor Red; exit 1 }

$spec = Get-Content -LiteralPath $specPath -Raw | ConvertFrom-Json
$workspace = Join-Path $root 'workspace'

# Deterministic start: clear leftovers from a previous run.
Get-ChildItem -LiteralPath $workspace -Force -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -like 'eval-*' } |
    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }

Write-Host ''
Write-Host (' EVAL RUN  ' + $Model) -ForegroundColor Cyan
Write-Host (' ' + ('-' * 66)) -ForegroundColor DarkGray

$rows = @()
$passed = 0
$failed = 0

foreach ($task in $spec.tasks) {
    $body = ConvertTo-Json -Depth 8 -Compress -InputObject ([ordered]@{
        objective = $task.objective
        model     = $Model
        engine    = 'ollama'
        maxSteps  = $(if ($task.maxSteps) { [int]$task.maxSteps } else { 6 })
        verify    = $task.verify
    })

    $id = ''
    try {
        $created = Invoke-RestMethod "$Base/api/agent/jobs" -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 30
        $id = [string]$created.id
    } catch {
        Write-Host ("   ERR   " + $task.name + "  could not start: " + $_.Exception.Message) -ForegroundColor Red
        $failed++
        $rows += [pscustomobject]@{ task = $task.name; result = 'ERR'; detail = $_.Exception.Message }
        continue
    }

    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $job = $null
    do {
        Start-Sleep -Milliseconds 800
        try { $job = (Invoke-RestMethod "$Base/api/agent/jobs/$id" -TimeoutSec 20).job } catch { }
    } while ($job -and $job.status -in @('queued', 'running', 'waiting_approval') -and (Get-Date) -lt $deadline)

    if (-not $job) {
        $failed++
        $rows += [pscustomobject]@{ task = $task.name; result = 'ERR'; detail = 'no job state' }
        continue
    }

    if ($job.verifyResult) {
        $ok = [bool]$job.verifyResult.ok
        $detail = ((@($job.verifyResult.results) | Where-Object { -not $_.ok } | ForEach-Object { $_.detail }) -join '; ')
        if (-not $detail) { $detail = 'all checks passed' }
    } else {
        $ok = $false
        $detail = "no checks ran (status $($job.status), $($job.finishWhy))"
    }

    if ($ok) { $passed++; $label = 'PASS' } else { $failed++; $label = 'FAIL' }
    $colour = if ($ok) { 'Green' } else { 'Red' }
    Write-Host ("   {0}   {1,-20} {2,3} step(s) {3,6:N1}s   {4}" -f $label, $task.name, $job.step, [double]$job.elapsed, $detail) -ForegroundColor $colour

    $rows += [pscustomobject]@{
        task    = $task.name
        result  = $(if ($ok) { 'PASS' } else { 'FAIL' })
        steps   = $job.step
        seconds = [double]$job.elapsed
        detail  = $detail
        job     = $id
    }
}

Write-Host (' ' + ('-' * 66)) -ForegroundColor DarkGray
$total = $passed + $failed
Write-Host ("   {0}/{1} passed" -f $passed, $total) -ForegroundColor $(if ($failed -eq 0) { 'Green' } else { 'Yellow' })

if (-not $Keep) {
    Get-ChildItem -LiteralPath $workspace -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like 'eval-*' } |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
}

$report = Join-Path $root 'eval-results.json'
[pscustomobject]@{
    model   = $Model
    when    = (Get-Date).ToString('s')
    passed  = $passed
    failed  = $failed
    results = $rows
} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $report -Encoding utf8
Write-Host ("   report: " + $report) -ForegroundColor DarkGray
Write-Host ''

if ($failed -gt 0) { exit 1 }
exit 0
