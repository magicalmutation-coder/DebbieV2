# build-runtime.ps1
#
# Build a self-contained Copilot bridge runtime in vendor\python\, so the app
# needs NO Python installed on the machine.
#
#   pwsh -File .\build-runtime.ps1            # build if missing
#   pwsh -File .\build-runtime.ps1 -Force     # rebuild from scratch
#   pwsh -File .\build-runtime.ps1 -Check     # report only, change nothing
#
# What it produces: python.org's *embeddable* Python for Windows (a plain folder,
# no installer, no registry, no PATH entry), with the bridge's runtime packages
# installed into its own Lib\site-packages. vendor\python\python.exe is then a
# normal interpreter that Resolve-BridgePython prefers, and bridges\copilot
# runs from it unchanged.
#
# This is the honest answer to "can it run without Python": no Python has to be
# installed, updated or on PATH. A Python interpreter still does the Microsoft
# protocol, but it travels with the app, like sqlite3.exe does.
#
# vendor\python\ is git-ignored (it is ~60 MB of third-party binaries) and is
# included in the package only by `portable.ps1 -SelfContained`, which
# build-package.ps1 exposes as a second zip.

param(
    [switch]$Force,
    [switch]$Check,
    [string]$PythonVersion = '3.13.18'
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$dest = Join-Path $root 'vendor\python'
$exe = Join-Path $dest 'python.exe'
$runtimeReq = Join-Path $root 'bridges\copilot\requirements-runtime.txt'

function Step { param([string]$m) Write-Host ("  " + $m) -ForegroundColor Cyan }
function Ok { param([string]$m) Write-Host ("  ok   " + $m) -ForegroundColor Green }
function Warn { param([string]$m) Write-Host ("  !    " + $m) -ForegroundColor Yellow }

function Test-BundledRuntime {
    # The four imports that make the bridge work. If these pass, the runtime is
    # usable whether or not the version string matches what was built.
    param([string]$PythonExe)

    if (-not (Test-Path -LiteralPath $PythonExe)) { return $false }
    $probe = & $PythonExe -c "import fastapi, uvicorn, curl_cffi, playwright" 2>&1
    return ($LASTEXITCODE -eq 0)
}

function Test-UrlExists {
    param([string]$Url)

    try {
        $h = Invoke-WebRequest -Uri $Url -Method Head -UseBasicParsing -TimeoutSec 20
        return ([int]$h.StatusCode -eq 200)
    } catch { return $false }
}

function Find-EmbedZip {
    # python.org does not publish the embeddable build for every patch release -
    # 3.13.18 exists as source but has no -embed-amd64.zip yet. A pinned URL is
    # therefore a build that stops working on its own; walk down from the
    # preferred patch instead, and only fail if none of them exist.
    param([string]$Preferred)

    $versions = @($Preferred)
    if ($Preferred -match '^(\d+\.\d+)\.(\d+)$') {
        $minor = $Matches[1]
        $patch = [int]$Matches[2]
        for ($i = $patch - 1; $i -ge [Math]::Max(0, $patch - 8); $i--) { $versions += ($minor + '.' + $i) }
    }
    foreach ($v in ($versions | Select-Object -Unique)) {
        $u = "https://www.python.org/ftp/python/$v/python-$v-embed-amd64.zip"
        if (Test-UrlExists $u) { return [pscustomobject]@{ version = $v; url = $u } }
    }
    return $null
}

if ($Check) {
    Write-Host ''
    Write-Host ' bundled bridge runtime' -ForegroundColor White
    Write-Host ' ------------------------------------------------------------'
    if (-not (Test-Path -LiteralPath $exe)) {
        Warn "not built: $exe does not exist"
        Warn ' build it with: pwsh -File .\build-runtime.ps1'
        exit 1
    }
    $size = [math]::Round(((Get-ChildItem -LiteralPath $dest -Recurse -File | Measure-Object -Property Length -Sum).Sum / 1MB), 1)
    Ok ("python: " + $exe)
    Ok ("size:   " + $size + " MB")
    if (Test-BundledRuntime $exe) { Ok 'imports: fastapi, uvicorn, curl_cffi, playwright' }
    else { Warn 'the runtime exists but its packages are incomplete - rebuild with -Force'; exit 1 }
    $ver = (& $exe -c "import sys; print(sys.version.split()[0])" 2>&1)
    Ok ("version: " + [string]$ver)
    exit 0
}

if ((Test-BundledRuntime $exe) -and -not $Force) {
    Write-Host ("  bundled runtime already usable: " + $exe) -ForegroundColor Green
    Write-Host '  (use -Force to rebuild it)' -ForegroundColor DarkGray
    exit 0
}

Write-Host ''
Write-Host ' building the bundled bridge runtime' -ForegroundColor White
Write-Host ' ------------------------------------------------------------'

if (-not (Test-Path -LiteralPath $runtimeReq)) { throw "missing $runtimeReq" }

Step "finding an embeddable python near $PythonVersion"
$embed = Find-EmbedZip $PythonVersion
if (-not $embed) { throw "no python $PythonVersion embeddable build on python.org (tried the 8 patches below it)" }
$PythonVersion = $embed.version
$embedUrl = $embed.url
$pth = Join-Path $dest ('python' + ($PythonVersion.Split('.')[0..1] -join '') + '._pth')
Ok ($PythonVersion + '  ' + $embedUrl)

$tmp = Join-Path $env:TEMP ('pa-python-' + $PythonVersion)
$zip = $tmp + '.zip'
Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Path $tmp -Force | Out-Null

Step "downloading python $PythonVersion (embeddable, about 11 MB)"
Invoke-WebRequest -Uri $embedUrl -OutFile $zip -UseBasicParsing -TimeoutSec 600
Ok ("downloaded " + [math]::Round((Get-Item -LiteralPath $zip).Length / 1MB, 1) + " MB")

Step 'unpacking'
Expand-Archive -LiteralPath $zip -DestinationPath $tmp -Force
if ($Force -and (Test-Path -LiteralPath $dest)) { Remove-Item -LiteralPath $dest -Recurse -Force }
New-Item -ItemType Directory -Path $dest -Force | Out-Null
Copy-Item -Path (Join-Path $tmp '*') -Destination $dest -Recurse -Force
Ok $dest

# The embeddable build ships a ._pth file that disables site-packages entirely.
# Without these two lines pip installs nothing the interpreter can import.
Step 'enabling site-packages in the ._pth'
if (-not (Test-Path -LiteralPath $pth)) {
    $candidate = Get-ChildItem -LiteralPath $dest -Filter 'python*._pth' -File | Select-Object -First 1
    if (-not $candidate) { throw 'no python*._pth in the embeddable download' }
    $pth = $candidate.FullName
}
$siteDir = Join-Path $dest 'Lib\site-packages'
New-Item -ItemType Directory -Path $siteDir -Force | Out-Null
# Compute the zip name first. A comma list that starts with a + expression is
# concatenated into ONE string (`'python' + $x + '.zip', '.', ...` joined with
# spaces), which writes a ._pth of a single line and the interpreter cannot
# import encodings at all.
$zipName = 'python' + ($PythonVersion.Split('.')[0..1] -join '') + '.zip'
$lines = @($zipName, '.', 'Lib\site-packages', 'import site')
if (@($lines).Count -ne 4) { throw 'the ._pth content was flattened into one string' }
[System.IO.File]::WriteAllText($pth, (($lines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
Ok (Split-Path $pth -Leaf)

Step 'installing pip into the runtime'
$getPip = Join-Path $tmp 'get-pip.py'
Invoke-WebRequest -Uri 'https://bootstrap.pypa.io/get-pip.py' -OutFile $getPip -UseBasicParsing -TimeoutSec 300
& $exe $getPip --no-warn-script-location --no-cache-dir
if ($LASTEXITCODE -ne 0) { throw 'get-pip.py failed' }
Ok 'pip'

Step 'installing the bridge packages (this is the slow part)'
& $exe -m pip install --no-warn-script-location --no-cache-dir -r $runtimeReq
if ($LASTEXITCODE -ne 0) { throw 'pip install of the runtime requirements failed' }

# pip, its cache and every __pycache__ are build tools, not runtime. Dropping
# them saves ~15 MB and nothing at runtime imports them; a rebuild reinstalls
# pip with get-pip.py anyway.
Step 'removing build-only weight (pip, caches)'
$siteDir = Join-Path $dest 'Lib\site-packages'
foreach ($name in @('pip', 'setuptools', 'pkg_resources', '_distutils_hack')) {
    Get-ChildItem -LiteralPath $siteDir -Directory -Filter $name -ErrorAction SilentlyContinue |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
}
Get-ChildItem -LiteralPath $siteDir -Directory -Filter 'pip-*.dist-info' -ErrorAction SilentlyContinue |
    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
Get-ChildItem -LiteralPath $dest -Recurse -Directory -Filter '__pycache__' -ErrorAction SilentlyContinue |
    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
Ok 'trimmed'

Write-Host ''
if (-not (Test-BundledRuntime $exe)) {
    throw 'the runtime was built but the four imports still fail'
}
$size = [math]::Round(((Get-ChildItem -LiteralPath $dest -Recurse -File | Measure-Object -Property Length -Sum).Sum / 1MB), 1)
Ok ("runtime ready: " + $exe + "  (" + $size + " MB)")
Write-Host '  Next: pwsh -File .\build-package.ps1 -SelfContained   (ships it)' -ForegroundColor DarkGray

Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
