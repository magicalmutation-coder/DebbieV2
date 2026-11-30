# diag\research.ps1 - one research run end to end: search -> nudge -> fetch ->
# answer, with a second model checking it. It uses the live dashboard on 7795 and
# starts one only if nothing answers there.
#
#   pwsh -File .\diag\research.ps1                 # reuse the live server
#   pwsh -File .\diag\research.ps1 -Fresh         # restart the one on this port first
#   pwsh -File .\diag\research.ps1 -Check         # say what it would do, run nothing
#   pwsh -File .\diag\research.ps1 -Model gemma4:12b -MaxSeconds 240
#
# It used to kill every pwsh whose command line named poweragent.ps1 and start its
# own on 7796. That killed the live :7795 (and overwrote jobs\server.port, so the
# watcher followed the wrong port); a diagnostics run must never do that. -Fresh
# stops only the process listening on the port, which is the watcher's own rule.
param(
    [string]$Model = 'gemma4:12b',
    [int]$MaxSeconds = 300,
    [int]$Port = 7795,
    [switch]$Fresh,
    [switch]$Check
)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
Set-Location $root

function Test-Up([int]$P) {
    try { $r = Invoke-WebRequest ("http://127.0.0.1:$P/api/version") -UseBasicParsing -TimeoutSec 4; return $r.StatusCode -eq 200 } catch { return $false }
}

$token = ''
try { $token = [string](Get-Content (Join-Path $root 'ollamamon.settings.json') -Raw | ConvertFrom-Json).auth.token } catch { }
$headers = @{ Authorization = 'Bearer ' + $token }

$started = $false
if ($Fresh) {
    # HttpListener's TCP listener belongs to System (pid 4), so the port owner is not
    # the app. jobs\server.json names the process the app actually runs in.
    $appPid = 0
    try { $appPid = [int](Get-Content (Join-Path $root 'jobs\server.json') -Raw | ConvertFrom-Json).pid } catch { }
    if ($appPid -gt 4 -and (Get-Process -Id $appPid -ErrorAction SilentlyContinue)) {
        Write-Host ('stopping the dashboard on port ' + $Port + ' (pid ' + $appPid + ')')
        Stop-Process -Id $appPid -Force -ErrorAction SilentlyContinue
    } else {
        $listener = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($listener -and [int]$listener.OwningProcess -gt 4) {
            Write-Host ('stopping the listener on port ' + $Port + ' (pid ' + $listener.OwningProcess + ')')
            Stop-Process -Id $listener.OwningProcess -Force -ErrorAction SilentlyContinue
        }
    }
    for ($i = 0; $i -lt 40; $i++) { Start-Sleep -Milliseconds 500; if (-not (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)) { break } }
}

if (-not (Test-Up $Port)) {
    if ($Check) { Write-Host ('would start poweragent.ps1 on port ' + $Port); exit 0 }
    Write-Host ('starting poweragent.ps1 on port ' + $Port)
    Start-Process -FilePath 'C:\Program Files\PowerShell\7\pwsh.exe' -ArgumentList @(
        '-NoProfile', '-File', (Join-Path $root 'poweragent.ps1'), '-Port', "$Port", '-StrictPort', '-BindAddress', '0.0.0.0'
    ) -WorkingDirectory $root -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $root 'jobs\research-server.log') `
        -RedirectStandardError (Join-Path $root 'jobs\research-server.err') | Out-Null
    $started = $true
    for ($i = 0; $i -lt 60; $i++) { Start-Sleep -Seconds 2; if (Test-Up $Port) { break } }
    if (-not (Test-Up $Port)) { throw ('the dashboard did not come up on port ' + $Port + ' - see jobs\research-server.err') }
} else {
    Write-Host ('using the live dashboard on port ' + $Port)
}
if ($Check) { Write-Host 'ready (no job started)'; exit 0 }

$body = @{
    objective   = 'Search the web for beer label design tips for homebrewers, open the best page, and give me three concrete tips from it.'
    model       = $Model
    engine      = 'ollama'
    maxSteps    = 8
    maxSeconds  = $MaxSeconds
    autoApprove = $true
    secondEngine = 'copilot'
    secondModel  = 'copilot'
    secondMode   = 'verify'
    project      = 'research-test'
} | ConvertTo-Json -Compress

$job = Invoke-RestMethod ("http://127.0.0.1:$Port/api/agent/jobs") -Method Post -Headers $headers -Body $body -ContentType 'application/json' -TimeoutSec 20
"started $($job.id)"
$id = $job.id

$deadline = (Get-Date).AddSeconds($MaxSeconds + 40)
do {
    Start-Sleep -Seconds 5
    $j = (Invoke-RestMethod ("http://127.0.0.1:$Port/api/agent/jobs/$id") -Headers $headers -TimeoutSec 20).job
} while ($j.status -in @('queued', 'running', 'waiting_approval') -and (Get-Date) -lt $deadline)

Start-Sleep -Seconds 10
$j = (Invoke-RestMethod ("http://127.0.0.1:$Port/api/agent/jobs/$id") -Headers $headers -TimeoutSec 20).job
"job=$($j.status) steps=$($j.step)/$($j.maxSteps) why=$($j.finishWhy) elapsed=$([int]$j.elapsed)"
"offload=$($j.offload) verdict=[$($j.secondOpinion.verdict)] issues=[$($j.secondOpinion.issues)]"
'--- steps ---'
@($j.steps) | ForEach-Object {
    if ($_.tool) {
        "  [$($_.tool)] " + (([string]$_.result) -replace "\r?\n", ' | ').Substring(0, [Math]::Min(80, ([string]$_.result).Length))
    } elseif ($_.text) {
        "  [$($_.kind)] " + (([string]$_.text) -replace "\r?\n", ' ').Substring(0, [Math]::Min(160, ([string]$_.text).Length))
    }
}
'--- answer ---'
(@($j.steps) | Where-Object { $_.kind -eq 'assistant' -and $_.text } | Select-Object -Last 1).text
