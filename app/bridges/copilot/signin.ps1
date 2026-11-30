# bridges\copilot\signin.ps1
#
# The interactive Microsoft sign-in, in a window that stays open long enough to
# be read when it fails.
#
# Why this file exists: poweragent used to run `python -m copilot login` in a
# fresh console with its output thrown away. Any failure - no venv, the wrong
# python, no browser for Playwright to drive - exited in well under a second and
# the window vanished with the reason inside it. That is unfixable from the
# dashboard, so it is fixed here:
#
#   * every step is printed, and the same text goes to session\signin.log
#   * the outcome is written to session\signin-state.json, so Settings can show
#     the last attempt (and its error) after the window has closed
#   * a failure leaves the window open with "press Enter to close"
#
# Usage:
#   pwsh -File .\signin.ps1           # sign in (opens an Edge window)
#   pwsh -File .\signin.ps1 -Check    # report what is missing, change nothing
#   pwsh -File .\signin.ps1 -NoWait   # do not block at the end (automation)
#
# The dashboard launches this; it is also safe to run by hand when the button is
# the thing that is broken.

param(
    [switch]$Check,
    [switch]$NoWait,
    [string]$Python = ''
)

$ErrorActionPreference = 'Continue'
$here = $PSScriptRoot
$sessionDir = Join-Path $here 'session'
if (-not (Test-Path -LiteralPath $sessionDir)) {
    New-Item -ItemType Directory -Path $sessionDir -Force | Out-Null
}
$logPath = Join-Path $sessionDir 'signin.log'
$statePath = Join-Path $sessionDir 'signin-state.json'
$tokenPath = Join-Path $sessionDir 'token.json'

# A sign-in log is append-only across attempts, but not allowed to grow forever.
if ((Test-Path -LiteralPath $logPath) -and (Get-Item -LiteralPath $logPath).Length -gt 1MB) {
    try { Remove-Item -LiteralPath $logPath -Force } catch { }
}

function Write-SigninState {
    param([hashtable]$Data)

    try {
        $json = $Data | ConvertTo-Json -Depth 4 -Compress
        [System.IO.File]::WriteAllText($statePath, $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function Write-Line {
    # Console + file, so the window and the dashboard see the same thing.
    param([string]$Text, [string]$Colour = 'Gray')

    Write-Host $Text -ForegroundColor $Colour
    try {
        [System.IO.File]::AppendAllText($logPath, ('{0}  {1}{2}' -f (Get-Date).ToString('s'), $Text, [Environment]::NewLine))
    } catch { }
}

function Find-Python {
    # Same order as Resolve-BridgePython in bridges.psm1: explicit, then the
    # bridge's venv, then real installations, then PATH. The venv first is what
    # makes this work on a machine that has never had the dependencies globally.
    $candidates = @()
    if ($Python) { $candidates += $Python }
    if ($IsWindows) {
        # The shipped runtime first: a self-contained package must not depend on
        # whatever python happens to be on PATH (or on there being one at all).
        $candidates += (Join-Path (Split-Path (Split-Path $here -Parent) -Parent) 'vendor\python\python.exe')
        $candidates += (Join-Path $here '.venv\Scripts\python.exe')
        if ($env:LOCALAPPDATA) {
            foreach ($v in @('313', '312', '311')) {
                $candidates += (Join-Path $env:LOCALAPPDATA ('Programs\Python\Python' + $v + '\python.exe'))
                $candidates += ('C:\Python' + $v + '\python.exe')
            }
        }
    }
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    }
    # V2 (Linux): the container's python is just on PATH.
    foreach ($name in @('python3', 'python')) {
        $cmd = Get-Command $name -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    }
    return ''
}

function Find-Edge {
    if (-not $IsWindows) { return '' }
    $dirs = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA)
    foreach ($dir in $dirs) {
        if (-not $dir) { continue }
        $p = Join-Path $dir 'Microsoft\Edge\Application\msedge.exe'
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return ''
}

function Find-PlaywrightChromium {
    # Linux: Playwright keeps browsers under PLAYWRIGHT_BROWSERS_PATH.
    $roots = @()
    if ($env:PLAYWRIGHT_BROWSERS_PATH) { $roots += $env:PLAYWRIGHT_BROWSERS_PATH }
    if ($env:LOCALAPPDATA) { $roots += (Join-Path $env:LOCALAPPDATA 'ms-playwright') }
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        $hit = @(Get-ChildItem -LiteralPath $root -Directory -Filter 'chromium-*' -ErrorAction SilentlyContinue |
                 Sort-Object Name -Descending | Select-Object -First 1)
        if ($hit.Count) { return $hit[0].FullName }
    }
    return ''
}

$startedAt = [double][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$pythonPath = Find-Python
$edge = Find-Edge
$chromium = Find-PlaywrightChromium
$channelChoice = [string]$env:COPILOT_BROWSER_CHANNEL
if (-not $channelChoice) { $channelChoice = $(if ($edge) { 'msedge' } elseif ($chromium) { 'bundled' } else { 'none' }) }

Write-Host ''
Write-Line 'Copilot bridge sign-in' 'White'
Write-Line ('  python : ' + $(if ($pythonPath) { $pythonPath } else { '(not found)' }))
Write-Line ('  browser: ' + $(if ($channelChoice -eq 'msedge') { 'Edge - ' + $edge } elseif ($edge) { 'bundled Chromium (Edge available)' } elseif ($chromium) { 'bundled Chromium - ' + $chromium } else { '(none found)' }))
Write-Line ''

$state = @{
    startedAt  = $startedAt
    finishedAt = 0
    ok         = $false
    exit       = $null
    pid        = $PID
    python     = [string]$pythonPath
    browser    = [string]$channelChoice
    message    = 'starting'
    log        = $logPath
}
if (-not $Check) { Write-SigninState $state }

function Stop-WithReason {
    param([string]$Message, [string[]]$Hints = @(), [int]$Code = 1)

    Write-Line ''
    Write-Line $Message 'Red'
    foreach ($h in $Hints) { Write-Line ('  ' + $h) 'Yellow' }
    $state.finishedAt = [double][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $state.ok = $false
    $state.exit = $Code
    $state.message = $Message
    Write-SigninState $state
    if (-not $NoWait) { [void](Read-Host 'Press Enter to close') }
    exit $Code
}

if (-not $pythonPath) {
    Stop-WithReason 'No python found, so the bridge cannot be started here.' @(
        'Install it the supported way:',
        '    pwsh -File .\install.ps1 -Deps -Bridge',
        'or point Settings > Copilot at an existing python.exe.'
    ) 2
}

if ($Check) {
    Write-Line 'Checking the bridge dependencies...'
    $probe = & $pythonPath -c "import playwright, curl_cffi, fastapi, uvicorn" 2>&1
    $probeText = (@($probe) | ForEach-Object { [string]$_ }) -join "`n"
    # Exit code, not a printed marker: a traceback quotes the command, so
    # matching on its text is a check that passes when it failed.
    if ($LASTEXITCODE -ne 0) {
        Write-Line '  python is present but its bridge packages are not.' 'Red'
        Write-Line ('  ' + $probeText.Trim()) 'DarkGray'
        Write-Line '  Fix: pwsh -File .\setup.ps1   (creates .venv and installs requirements)' 'Yellow'
        if (-not $NoWait) { [void](Read-Host 'Press Enter to close') }
        exit 3
    }
    Write-Line '  python packages: ok' 'Green'
    if ($edge) { Write-Line '  sign-in browser: Edge (nothing to download)' 'Green' }
    elseif ($chromium) { Write-Line '  sign-in browser: Playwright Chromium' 'Green' }
    else {
        Write-Line '  sign-in browser: NONE - install Edge, or run:' 'Red'
        Write-Line ('    "' + $pythonPath + '" -m playwright install chromium') 'Yellow'
    }
    if (Test-Path -LiteralPath $tokenPath) { Write-Line '  session token: present' 'Green' }
    else { Write-Line '  session token: missing (that is what sign-in creates)' 'Yellow' }
    if (-not $NoWait) { [void](Read-Host 'Press Enter to close') }
    exit 0
}

# The packages are the other half of "it flashed and vanished": a python without
# playwright/curl_cffi raises ImportError before any browser is involved.
$probe = & $pythonPath -c "import playwright, curl_cffi" 2>&1
$probeText = (@($probe) | ForEach-Object { [string]$_ }) -join "`n"
if ($LASTEXITCODE -ne 0) {
    $lastLine = @($probeText -split "`r?`n" | Where-Object { $_.Trim() })[-1]
    Stop-WithReason ("This python cannot run the bridge: " + $lastLine) @(
        'It is missing the bridge packages. Install them into the bridge venv:',
        '    pwsh -File .\setup.ps1',
        'or all of it, from the app folder:',
        '    pwsh -File .\install.ps1 -Deps -Bridge'
    ) 4
}

if (-not $edge -and -not $chromium -and $channelChoice -ne 'msedge') {
    Stop-WithReason 'No browser is available for the sign-in window.' @(
        'Install Microsoft Edge (it is part of Windows), or run:',
        ('    "' + $pythonPath + '" -m playwright install chromium')
    ) 5
}

Write-Line 'Opening a browser window. Sign in with your Microsoft account,' 'Cyan'
Write-Line "and choose 'Yes' if asked to stay signed in. It finishes by itself." 'Cyan'
Write-Line ''

Push-Location $here
$exit = 1
try {
    # login.py, not `-m copilot login`: an embeddable Python (vendor\python) does
    # not put the current directory on sys.path, so -m cannot find the package on
    # a self-contained install. login.py inserts its own directory, which works
    # for every interpreter. The -m form remains the fallback for an older copy.
    $loginScript = Join-Path $here 'login.py'
    if (Test-Path -LiteralPath $loginScript) {
        & $pythonPath $loginScript 2>&1 | ForEach-Object {
            $line = [string]$_
            Write-Line $line 'Gray'
        }
    } else {
        & $pythonPath -m copilot login 2>&1 | ForEach-Object {
            $line = [string]$_
            Write-Line $line 'Gray'
        }
    }
    $exit = [int]$LASTEXITCODE
} catch {
    Write-Line ('The sign-in process could not run: ' + $_.Exception.Message) 'Red'
    $exit = 1
} finally {
    Pop-Location
}

# The verdict comes from the artefact, not the exit code: the login only writes
# token.json when it actually captured a chat token.
$ok = $false
$ageMinutes = -1
if (Test-Path -LiteralPath $tokenPath) {
    $ageMinutes = [math]::Round(((Get-Date) - (Get-Item -LiteralPath $tokenPath).LastWriteTime).TotalMinutes, 1)
    $ok = ($ageMinutes -ge 0 -and $ageMinutes -le 10)
}

Write-Line ''
if ($ok) {
    Write-Line ('Signed in. Token saved ' + $ageMinutes + ' minute(s) ago:') 'Green'
    Write-Line ('  ' + $tokenPath) 'DarkGray'
    Write-Line 'Go back to Settings > Copilot, press start, then test.' 'Green'
} else {
    Write-Line 'Sign-in did not produce a token.' 'Red'
    Write-Line 'The browser window closed before copilot.com issued its chat token.' 'Yellow'
    Write-Line ('Full trace: ' + $logPath) 'DarkGray'
    Write-Line ('Browser trace: ' + (Join-Path $sessionDir 'login.log')) 'DarkGray'
}

$state.finishedAt = [double][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$state.ok = $ok
$state.exit = $exit
$state.message = $(if ($ok) { 'signed in' } else { 'no token captured' })
$state.python = [string]$pythonPath
$state.browser = [string]$channelChoice
Write-SigninState $state

if (-not $ok -and -not $NoWait) { [void](Read-Host 'Press Enter to close') }
if ($ok) { exit 0 } else { exit 1 }
