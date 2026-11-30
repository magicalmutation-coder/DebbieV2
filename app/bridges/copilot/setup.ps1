# bridges\copilot\setup.ps1
#
# One-time setup for the vendored Copilot bridge: a private virtual
# environment, the dependencies, and a check for a session token.
#
# It deliberately does not sign in. Microsoft's login is a browser flow with
# MFA; automating it here would be a worse experience than running the one
# command that already exists.
#
#   pwsh -File .\bridges\copilot\setup.ps1
#   pwsh -File .\bridges\copilot\setup.ps1 -SignIn     # runs `python -m copilot login`

param(
    [switch]$SignIn,
    [string]$Python = 'python',
    [string]$FromSession = ''
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$venv = Join-Path $here '.venv'
$venvPython = Join-Path $venv 'Scripts\python.exe'
$appRoot = Split-Path (Split-Path $here -Parent) -Parent
$bundledPython = Join-Path $appRoot 'vendor\python\python.exe'

function Find-Python {
    foreach ($candidate in @($Python, 'python', 'py')) {
        $cmd = Get-Command $candidate -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    }
    return ''
}

# The self-contained package ships its own interpreter, so there is nothing to
# create and nothing to install. This is the whole point of vendor\python: the
# operator never sees Python at all.
if (Test-Path -LiteralPath $bundledPython) {
    Write-Host " using the bundled runtime: $bundledPython" -ForegroundColor Green
    $probe = & $bundledPython -c "import fastapi, uvicorn, curl_cffi, playwright" 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Host ' the bundled runtime is present but incomplete - rebuild it:' -ForegroundColor Red
        Write-Host '   pwsh -File .\build-runtime.ps1 -Force' -ForegroundColor Yellow
        exit 1
    }
    Write-Host ' bundled runtime imports ok - no venv needed' -ForegroundColor DarkGray
    $venvPython = $bundledPython
} else {

if (-not (Test-Path -LiteralPath $venvPython)) {
    $py = Find-Python
    if (-not $py) {
        Write-Host ' Python is not on PATH. Install it, or pass -Python <path to python.exe>.' -ForegroundColor Red
        Write-Host '   winget install --id Python.Python.3.12' -ForegroundColor Yellow
        exit 1
    }
    Write-Host " creating $venv" -ForegroundColor Cyan
    & $py -m venv $venv
    if ($LASTEXITCODE -ne 0) { Write-Host ' could not create the venv' -ForegroundColor Red; exit 1 }
}

Write-Host ' installing requirements' -ForegroundColor Cyan
& $venvPython -m pip install --upgrade pip | Out-Null
& $venvPython -m pip install -r (Join-Path $here 'requirements.txt')
if ($LASTEXITCODE -ne 0) { Write-Host ' pip install failed - read the output above' -ForegroundColor Red; exit 1 }

}

# The sign-in needs a browser to drive. Edge is part of Windows and Playwright can
# use it (channel="msedge"), so the ~150 MB `playwright install chromium` download
# is only needed when Edge is absent. Skipping it is what makes a fresh machine
# sign in at all: nothing used to install the browser, so the login window closed
# before it could appear.
$edge = @(
    (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe'),
    (Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\msedge.exe'),
    (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\Application\msedge.exe')
) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1

if ($edge) {
    Write-Host " sign-in browser: Edge ($edge)" -ForegroundColor Green
} else {
    Write-Host ' Edge not found - installing Playwright''s own Chromium (one-time, about 150 MB)' -ForegroundColor Cyan
    & $venvPython -m playwright install chromium
    if ($LASTEXITCODE -ne 0) {
        Write-Host ' the browser download failed. Install Edge, or run this again with a network.' -ForegroundColor Yellow
    }
}

# A session token is what makes the bridge useful; without it /v1/models fails
# with "Not signed in". If another folder already has one, -FromSession copies it
# so a machine that is already signed in does not have to sign in again. It is a
# parameter, not a hard-coded path: a path that only exists on the machine this
# was written on is not a feature.
$tokenPath = Join-Path $here 'session\token.json'
if ($FromSession) {
    $src = Join-Path $FromSession 'token.json'
    if (Test-Path -LiteralPath $src) {
        New-Item -ItemType Directory -Path (Join-Path $here 'session') -Force | Out-Null
        Copy-Item -LiteralPath $src -Destination $tokenPath -Force
        Write-Host " copied the session from $FromSession" -ForegroundColor Cyan
    } else {
        Write-Host " no token.json in $FromSession" -ForegroundColor Yellow
    }
}

if (Test-Path -LiteralPath $tokenPath) {
    Write-Host " session token found: $tokenPath" -ForegroundColor Green
    Write-Host ' restart the bridge from Settings > Copilot if it was already running.' -ForegroundColor DarkGray
} else {
    Write-Host ' no session token yet - the bridge reports "Not signed in" until you sign in once:' -ForegroundColor Yellow
    Write-Host '   press "sign in" in Settings > Copilot, or run:' -ForegroundColor Yellow
    Write-Host "   pwsh -File `"$here\signin.ps1`"" -ForegroundColor Yellow
}

if ($SignIn) {
    Write-Host ' opening the sign-in flow (an Edge window will appear)' -ForegroundColor Cyan
    & (Join-Path $here 'signin.ps1') -NoWait
    if ($LASTEXITCODE -ne 0) {
        Write-Host ' sign-in did not finish - the reason is in session\signin.log' -ForegroundColor Yellow
    } else {
        Write-Host ' signed in.' -ForegroundColor Green
    }
}

Write-Host ''
Write-Host ' done. In poweragent: Settings > Copilot > Enabled + Start with the dashboard.' -ForegroundColor Green
Write-Host "  python for the bridge: $venvPython" -ForegroundColor DarkGray
