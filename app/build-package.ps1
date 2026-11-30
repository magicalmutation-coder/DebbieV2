# build-package.ps1
#
# Make a deployable package: the app, without secrets, with a version stamp and
# a manifest of what is inside. This is what gets carried to another machine,
# and it is the thing the house rule asks for after a change that adds a
# dependency, folder or setting.
#
#   pwsh -File .\build-package.ps1
#   pwsh -File .\build-package.ps1 -OutDir D:\drop -SkipTests
#   pwsh -File .\build-package.ps1 -SelfContained   # ships vendor\python too (no Python needed)
#
# Output: dist\poweragent-<version>-<yyyyMMdd-HHmm>.zip
#   (-selfcontained is inserted before the date for the bundled-runtime build)

param(
    [string]$OutDir = (Join-Path $PSScriptRoot 'dist'),
    [switch]$SkipTests,
    [switch]$SelfContained,
    # Passed through to portable.ps1: modules to leave out of the zip. The store
    # mirror uses it so Dawn and the unfinished games never enter a public package.
    [string]$ExcludeModules = ''
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$pwsh = (Get-Process -Id $PID).Path
if (-not $pwsh) { $pwsh = 'pwsh' }

function Step([string]$Text) { Write-Host "  $Text" -ForegroundColor Cyan }
function Ok([string]$Text)   { Write-Host "  ok   $Text" -ForegroundColor Green }
function Warn([string]$Text) { Write-Host "  warn $Text" -ForegroundColor Yellow }

# --- version ----------------------------------------------------------------
$version = '0.0.0'
try {
    $git = Get-Command git -ErrorAction SilentlyContinue
    if ($git) {
        $sha = (& git -C $root rev-parse --short HEAD 2>$null)
        $tag = (& git -C $root describe --tags --always 2>$null)
        if ($tag) { $version = [string]$tag }
        elseif ($sha) { $version = [string]$sha }
    }
} catch { }
if ($version -like '*fatal*' -or -not $version) { $version = 'dev' }

# --- checks -----------------------------------------------------------------
Write-Host ''
Write-Host " POWERAGENT - build package ($version)" -ForegroundColor White

$problems = @()
foreach ($f in @('poweragent.ps1', 'poweragent.psm1', 'ui.html', 'install.ps1', 'deps.ps1', 'portable.ps1', 'assets\theme.css', 'assets\wizard-avatar.svg')) {
    if (-not (Test-Path -LiteralPath (Join-Path $root $f))) { $problems += "missing $f" }
}
if (-not (Test-Path -LiteralPath (Join-Path $root 'ui.html'))) { $problems += 'ui.html is missing' }
if ($problems.Count) {
    $problems | ForEach-Object { Warn $_ }
    throw 'the package would be incomplete'
}
$avSample = Join-Path $root 'assets\elf.svg'
if (-not (Test-Path -LiteralPath $avSample)) { $problems += 'missing avatar svg set (assets\\elf.svg)' }
Ok 'files present'

# The zip is built from the WORKING TREE, not from HEAD. On a shared checkout
# that matters: an uncommitted edit from another session would ship, and the
# version stamp would name a commit that does not contain it.
if ($git) {
    $dirty = @(& git -C $root status --porcelain 2>$null | Where-Object { $_ })
    if ($dirty.Count) {
        Warn ("packaging a dirty tree - " + $dirty.Count + " uncommitted change(s) will be included:")
        $dirty | Select-Object -First 6 | ForEach-Object { Warn ('  ' + $_) }
        Warn '  commit them first if the zip is going to another machine.'
    }
}

if (-not $SkipTests) {
    Step 'running the self-test (it starts its own instance on 7791)'
    $out = & $pwsh -NoProfile -File (Join-Path $root 'test-agent.ps1') 2>&1
    $text = ($out | Out-String)
    if ($text -match 'all checks passed') { Ok 'self-test passed' }
    else {
        $text -split "`n" | Where-Object { $_ -match 'FAIL' } | Select-Object -First 5 | ForEach-Object { Warn $_.Trim() }
        throw 'self-test failed - not packaging a broken build'
    }
}

# --- stamp + export ---------------------------------------------------------
$stamp = [pscustomobject]@{
    version    = $version
    built      = (Get-Date).ToString('s')
    powershell = $PSVersionTable.PSVersion.ToString()
    files      = 0
}
$stampPath = Join-Path $root 'VERSION.json'
try {
    ConvertTo-Json -InputObject $stamp -Depth 3 | Set-Content -LiteralPath $stampPath -Encoding utf8 -ErrorAction Stop
} catch { }

if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
$suffix = $(if ($SelfContained) { '-selfcontained' } else { '' })
$zip = Join-Path $OutDir ('poweragent-' + ($version -replace '[^\w.-]', '-') + $suffix + '-' + (Get-Date).ToString('yyyyMMdd-HHmm') + '.zip')

if ($SelfContained) {
    $runtime = Join-Path $root 'vendor\python\python.exe'
    if (-not (Test-Path -LiteralPath $runtime)) {
        Warn 'vendor\python is missing, so this cannot be self-contained.'
        Warn ' Build it first: pwsh -File .\build-runtime.ps1'
        throw 'no bundled runtime to ship'
    }
    $rbytes = (Get-ChildItem -LiteralPath (Join-Path $root 'vendor\python') -Recurse -File | Measure-Object -Property Length -Sum).Sum
    Ok ('bundled runtime: ' + [math]::Round($rbytes / 1MB, 1) + ' MB - the other machine needs no Python')
}

Step 'packing (portable.ps1 decides what is safe to include)'
if ($SelfContained) {
    & $pwsh -NoProfile -File (Join-Path $root 'portable.ps1') -Export $zip -Force -SelfContained -ExcludeModules $ExcludeModules
} else {
    & $pwsh -NoProfile -File (Join-Path $root 'portable.ps1') -Export $zip -Force -ExcludeModules $ExcludeModules
}

Remove-Item -LiteralPath $stampPath -Force -ErrorAction SilentlyContinue

if (-not (Test-Path -LiteralPath $zip)) { throw 'the package was not created' }
$size = [math]::Round((Get-Item -LiteralPath $zip).Length / 1MB, 2)
Ok "package: $zip ($size MB)"

# ---- sign it ---------------------------------------------------------------
# A hash proves the bytes; a signature proves who wrote them. The key is generated
# once on this machine and never travels (it is git-ignored and excluded from the
# package), so a machine that already has the key can tell a real build from a
# modified archive.
try {
    $keyFile = Join-Path $root 'packaging.key'
    if (-not (Test-Path -LiteralPath $keyFile)) {
        $bytes = New-Object byte[] 32
        [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
        $keyText = [Convert]::ToBase64String($bytes)
        $keyText | Set-Content -LiteralPath $keyFile -Encoding UTF8 -NoNewline
        Step ('created a signing key: ' + $keyFile + ' - keep it, it does not travel')
    }
    $key = [Convert]::FromBase64String((Get-Content -LiteralPath $keyFile -Raw).Trim())
    $hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
    ($hash + '  ' + (Split-Path -Leaf $zip)) | Set-Content -LiteralPath ($zip + '.sha256') -Encoding UTF8
    $hmac = New-Object System.Security.Cryptography.HMACSHA256(,$key)
    $sig = [Convert]::ToBase64String($hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($hash)))
    $hmac.Dispose()
    $sig | Set-Content -LiteralPath ($zip + '.sig') -Encoding UTF8 -NoNewline
    Ok ('signed: ' + (Split-Path -Leaf ($zip + '.sha256')) + ' + .sig')
} catch {
    Warn ('could not sign the package: ' + $_.Exception.Message)
}
Write-Host ''
Write-Host ' On the other machine:' -ForegroundColor Gray
Write-Host '   Expand-Archive <zip> -DestinationPath D:\apps\poweragent' -ForegroundColor Gray
Write-Host '   double-click install.cmd             # checks and installs what is missing' -ForegroundColor Gray
Write-Host '   double-click start-agent.cmd         # runs it and opens the dashboard' -ForegroundColor Gray
Write-Host '   (or from a terminal: pwsh -File .\install.ps1 -Check, then -Deps -Bridge)' -ForegroundColor Gray
Write-Host '   want the crew to speak?  pwsh -File .\install.ps1 -Voice' -ForegroundColor Gray
Write-Host '   anything still missing is listed in Settings > Dependencies, with an install button' -ForegroundColor Gray
