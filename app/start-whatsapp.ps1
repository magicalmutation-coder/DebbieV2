# start-whatsapp.ps1
#
# Start the WhatsApp bridge if it is not already listening. Safe to run on a timer,
# from a scheduled task at logon, or by hand: it checks the port first and exits.
#
# The bridge is deliberately independent of the dashboard. A linked device must keep
# receiving messages when no page is open, and the dashboard is not running after a
# reboot until someone starts it - so login is the right time to bring the bridge back.
#
#   pwsh -File .\start-whatsapp.ps1
#   pwsh -File .\start-whatsapp.ps1 -Port 8121      # override the setting

param(
    [int]$Port = 0,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$bridgeRoot = Join-Path $root 'bridges\whatsapp'
$python = Join-Path $bridgeRoot '.venv\Scripts\python.exe'
if (-not (Test-Path -LiteralPath $python)) {
    # V2 (Linux): a POSIX venv puts the interpreter under bin/.
    $alt = Join-Path $bridgeRoot '.venv/bin/python'
    if (Test-Path -LiteralPath $alt) { $python = $alt }
}
$scriptPath = Join-Path $bridgeRoot 'app.py'
$jobs = Join-Path $root 'jobs'
$log = Join-Path $jobs 'whatsapp-bridge.log'
$err = $log + '.err'
$autostartLog = Join-Path $jobs 'whatsapp-autostart.log'

if (-not (Test-Path -LiteralPath $jobs)) { New-Item -ItemType Directory -Path $jobs -Force | Out-Null }

function Write-AutostartLog {
    param([string]$Line)
    # Small, bounded, and never a bare AppendAllText on an unbounded file: this runs at
    # every logon for years.
    try {
        $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        if ((Test-Path -LiteralPath $autostartLog) -and ((Get-Item -LiteralPath $autostartLog).Length -gt 512KB)) {
            Move-Item -LiteralPath $autostartLog -Destination ($autostartLog + '.1') -Force
        }
        [System.IO.File]::AppendAllText($autostartLog, ($stamp + '  ' + $Line + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
    if (-not $Quiet) { Write-Host $Line }
}

function Read-Setting {
    param([string]$Key, $Default)
    $file = Join-Path $root 'ollamamon.settings.json'
    if (-not (Test-Path -LiteralPath $file)) { return $Default }
    try {
        $doc = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
        $cfg = $doc.config
        if ($cfg -and $cfg.PSObject.Properties.Name -contains $Key) {
            $v = $cfg.$Key
            if ($null -ne $v -and [string]$v -ne '') { return $v }
        }
    } catch { }
    return $Default
}

if ($Port -le 0) {
    try { $Port = [int](Read-Setting 'wa.port' 8120) } catch { $Port = 8120 }
}
if ($Port -lt 1024 -or $Port -gt 65535) { $Port = 8120 }

$autostart = $true
try { $autostart = [bool](Read-Setting 'wa.autostart' $true) } catch { }
if (-not $autostart) {
    Write-AutostartLog 'wa.autostart is off - not starting the bridge'
    exit 0
}

# Already up? Then there is nothing to do, and no second client on the same session.
$listener = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
if ($listener) {
    Write-AutostartLog ('bridge already listening on ' + $Port + ' (pid ' + $listener.OwningProcess + ')')
    exit 0
}

if (-not (Test-Path -LiteralPath $python)) {
    Write-AutostartLog ('not starting: the bridge venv is missing at ' + $python + ' - run bridges\whatsapp\setup.ps1')
    exit 1
}
if (-not (Test-Path -LiteralPath $scriptPath)) {
    Write-AutostartLog ('not starting: ' + $scriptPath + ' is missing')
    exit 1
}
if (-not (Test-Path -LiteralPath (Join-Path $bridgeRoot 'session\device'))) {
    Write-AutostartLog 'starting the bridge with no linked device - scan the QR from /whatsapp'
}

# neonize prints its own QR; a redirected cp1252 pipe kills the connect thread.
$env:PYTHONIOENCODING = 'utf-8'
$env:PYTHONUTF8 = '1'
# Voice notes are transcribed locally unless wa.transcribe is turned off.
$bridgeArgs = @($scriptPath, '--port', [string]$Port)
try {
    $transcribe = Read-Setting 'wa.transcribe' $true
    if (-not [bool]$transcribe) { $bridgeArgs += '--no-transcribe' }
} catch { }

try {
    $proc = Start-Process -FilePath $python `
        -ArgumentList $bridgeArgs `
        -WorkingDirectory $bridgeRoot -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput $log -RedirectStandardError $err
} catch {
    Write-AutostartLog ('could not start the bridge: ' + $_.Exception.Message)
    exit 1
} finally {
    Remove-Item Env:\PYTHONIOENCODING -ErrorAction SilentlyContinue
    Remove-Item Env:\PYTHONUTF8 -ErrorAction SilentlyContinue
}

# Wait for /health, then record the pid that owns the port (the venv python can hand
# off to the base interpreter, so the launcher is not the listener).
$ok = $false
for ($i = 0; $i -lt 40; $i++) {
    Start-Sleep -Milliseconds 500
    try {
        $h = Invoke-RestMethod -Uri ('http://127.0.0.1:' + $Port + '/health') -TimeoutSec 3
        if ($h.ok) { $ok = $true; break }
    } catch { }
    if ($proc.HasExited) { break }
}
if (-not $ok) {
    $tail = ''
    try { $tail = (Get-Content -LiteralPath $err -Tail 3 -ErrorAction SilentlyContinue) -join ' / ' } catch { }
    Write-AutostartLog ('the bridge did not answer on port ' + $Port + $(if ($tail) { ': ' + $tail } else { '' }))
    exit 1
}
$listenPid = $proc.Id
try {
    $l = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($l) { $listenPid = [int]$l.OwningProcess }
} catch { }
try { [System.IO.File]::WriteAllText((Join-Path $jobs 'whatsapp-bridge.pid'), [string]$listenPid, (New-Object System.Text.UTF8Encoding($false))) } catch { }
Write-AutostartLog ('bridge started on port ' + $Port + ' (pid ' + $listenPid + ')')
exit 0
