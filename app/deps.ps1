# deps.ps1
#
# What this machine has, and installs what is missing.
#
#   pwsh -File .\deps.ps1 -Check     # report, change nothing
#   pwsh -File .\deps.ps1 -Install   # install the missing required pieces
#   pwsh -File .\deps.ps1 -Install -Bridge   # and the bridge venvs
#
# The list itself lives in deps.psm1, because Settings > Dependencies renders the
# same list with a button per row: the panel must not be able to disagree with the
# installer about what is missing. This file is the terminal front end - printing,
# and the SQLite download, which is a pinned zip rather than a winget package.

param(
    [switch]$Check,
    [switch]$Install,
    [switch]$Bridge,
    [switch]$Yes,
    # Install exactly one component: that is what a Settings > Dependencies button
    # presses, so one row cannot drag every missing piece in with it.
    [string]$Only = ''
)

$ErrorActionPreference = 'Continue'
# A progress bar on every chunk is a visible slowdown on a big download, and these
# downloads run over WinRM on a busy machine: 119 MB of ffmpeg took long enough to
# look hung. Silence it once here rather than at each Invoke-WebRequest.
$ProgressPreference = 'SilentlyContinue'

# Pinned so two machines run the same SQLite. Bump both together; the page at
# https://www.sqlite.org/download.html lists the current tools zip.
$script:SqliteVersion = '3540100'
$script:SqliteUrl = "https://www.sqlite.org/2026/sqlite-tools-win-x64-$($script:SqliteVersion).zip"

function Ok([string]$Text)   { Write-Host "  ok   $Text" -ForegroundColor Green }
function Warn([string]$Text) { Write-Host "  warn $Text" -ForegroundColor Yellow }
function Step([string]$Text) { Write-Host "  $Text" -ForegroundColor Cyan }

$root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$depsModule = Join-Path $root 'deps.psm1'
if (-not (Test-Path -LiteralPath $depsModule)) {
    Warn 'deps.psm1 is missing - cannot report what this machine has'
    exit 1
}
Import-Module $depsModule -Force -DisableNameChecking -WarningAction SilentlyContinue

function Install-SqliteTools {
    # SQLite ships as a zip of command-line tools, not as a winget package we can
    # rely on, so fetch the pinned build and keep only sqlite3.exe.
    param([string]$Root)

    $zip = Join-Path $env:TEMP ('sqlite-tools-' + $script:SqliteVersion + '.zip')
    $dir = Join-Path $env:TEMP ('sqlite-tools-' + $script:SqliteVersion)
    try {
        Step "downloading SQLite tools $($script:SqliteVersion)"
        Invoke-WebRequest $script:SqliteUrl -OutFile $zip -UseBasicParsing -TimeoutSec 300
        Expand-Archive -LiteralPath $zip -DestinationPath $dir -Force
        $exe = Get-ChildItem -LiteralPath $dir -Recurse -Filter 'sqlite3.exe' -File | Select-Object -First 1
        if (-not $exe) { throw 'sqlite3.exe was not in the download' }
        $dst = Join-Path (Join-Path $Root 'vendor\sqlite')
        New-Item -ItemType Directory -Path $dst -Force | Out-Null
        Copy-Item -LiteralPath $exe.FullName -Destination (Join-Path $dst 'sqlite3.exe') -Force
        return (Join-Path $dst 'sqlite3.exe')
    } catch {
        Warn ('could not install SQLite: ' + $_.Exception.Message)
        return ''
    } finally {
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$deps = @(Get-DependencyReport -Root $root)
$missing = @()

function Install-WithoutWinget {
    # A machine with no winget - a stripped Windows image, a Server SKU without
    # App Installer - is still a machine that can run the app. Python and ffmpeg
    # publish stable download shapes, so fetch those directly; Git and Edge do
    # not, and saying so is better than half-installing them.
    param([string]$Name, [string]$Root)

    switch ($Name) {
        'python' {
            Step 'python.org: looking for the newest 3.12 build that ships a Windows installer'
            $listing = (Invoke-WebRequest 'https://www.python.org/ftp/python/' -UseBasicParsing -TimeoutSec 90).Content
            $vers = [regex]::Matches($listing, '(3\.12\.\d+)/') | ForEach-Object { $_.Groups[1].Value } |
                Sort-Object -Unique | Sort-Object { [version]$_ } -Descending | Select-Object -First 8
            # A security-only release is in the directory with source and no
            # Windows build (3.12.15 and 3.12.16 are), so the newest number alone
            # is not enough: look in each folder for the amd64 installer.
            $best = ''
            foreach ($v in $vers) {
                try {
                    $d = (Invoke-WebRequest "https://www.python.org/ftp/python/$v/" -UseBasicParsing -TimeoutSec 45).Content
                    if ($d -match ('python-' + [regex]::Escape($v) + '-amd64\.exe')) { $best = $v; break }
                } catch { }
            }
            if (-not $best) { throw 'no 3.12 build with a Windows installer at python.org' }
            $exe = Join-Path $env:TEMP ("python-$best-amd64.exe")
            Step "downloading Python $best"
            Invoke-WebRequest "https://www.python.org/ftp/python/$best/python-$best-amd64.exe" -OutFile $exe -UseBasicParsing -TimeoutSec 600
            Step 'installing Python for this user (no admin; adds it to PATH)'
            $p = Start-Process -FilePath $exe -ArgumentList '/quiet', 'InstallAllUsers=0', 'PrependPath=1', 'Include_pip=1', 'Include_launcher=1' -Wait -PassThru
            Remove-Item -LiteralPath $exe -Force -ErrorAction SilentlyContinue
            if ($p.ExitCode -ne 0) { throw ('python installer exited ' + $p.ExitCode) }
            return $true
        }
        'ffmpeg' {
            $zip = Join-Path $env:TEMP 'ffmpeg-essentials.zip'
            $dir = Join-Path $env:TEMP 'ffmpeg-essentials'
            Step 'downloading ffmpeg (gyan.dev essentials build)'
            Invoke-WebRequest 'https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip' -OutFile $zip -UseBasicParsing -TimeoutSec 600
            Expand-Archive -LiteralPath $zip -DestinationPath $dir -Force
            $exe = Get-ChildItem -LiteralPath $dir -Recurse -Filter 'ffmpeg.exe' -File | Select-Object -First 1
            if (-not $exe) { throw 'ffmpeg.exe was not in the archive' }
            $dst = Join-Path $Root 'vendor\ffmpeg'
            New-Item -ItemType Directory -Path $dst -Force | Out-Null
            Copy-Item -LiteralPath $exe.FullName -Destination (Join-Path $dst 'ffmpeg.exe') -Force
            # ffprobe sits beside it in the build; the log/TLS checks use it.
            $probe = Get-ChildItem -LiteralPath $exe.DirectoryName -Filter 'ffprobe.exe' -File -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($probe) { Copy-Item -LiteralPath $probe.FullName -Destination (Join-Path $dst 'ffprobe.exe') -Force }
            # The report looks in vendor\ffmpeg as well as PATH, so it stops saying
            # "missing" either way; the PATH entry is for the bridge child processes.
            $env:Path = $env:Path + ';' + $dst
            $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
            if (-not $userPath) { $userPath = '' }
            if ($userPath -notlike ('*' + $dst + '*')) {
                [Environment]::SetEnvironmentVariable('Path', ($userPath.TrimEnd(';') + ';' + $dst), 'User')
            }
            Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
            return $true
        }
        default { return $false }
    }
}

foreach ($d in $deps) {
    if ($d.present) {
        if ($d.name -ne 'git') { Ok ("{0}: {1}" -f $d.label, $d.found) }
        continue
    }
    if ($d.required) { Warn ("missing: {0}   ({1})" -f $d.label, $d.install) ; $missing += $d }
    else { Step ("optional, not installed: {0}   ({1})" -f $d.label, $d.install) }
}

# Optional runtimes are only installed when asked for, because each is a large
# download: -Bridge for the two bridge venvs, and Settings > Dependencies for one
# at a time.
$optional = @()
if ($Bridge) { $optional += @($deps | Where-Object { -not $_.present -and ($_.name -eq 'copilot-bridge' -or $_.name -eq 'whatsapp-bridge') }) }

if (-not $Install) {
    if ($missing.Count) { Step 'run deps.ps1 -Install to install the missing required pieces' }
    exit 0
}

$winget = Find-DepTool 'winget' @()
$targets = @()
if ($Only) {
    $targets = @($deps | Where-Object { $_.name -eq $Only })
} else {
    $targets = @($missing + $optional)
}
foreach ($d in $targets) {
    if ($d.present) { Ok ("{0} is already installed" -f $d.label); continue }
    $plan = Get-DependencyInstallPlan -Root $root -Name $d.name
    if (-not $plan) { Warn ("no automatic install for {0} - see its note" -f $d.label); continue }
    if ($d.name -eq 'sqlite') {
        $got = Install-SqliteTools -Root $root
        if ($got) { Ok ("SQLite installed: {0}" -f $got) }
        continue
    }
    if (-not $winget -and $plan.file -eq 'winget') {
        $got = $false
        $why = ''
        try { $got = Install-WithoutWinget -Name $d.name -Root $root }
        catch { $why = $_.Exception.Message }
        if ($got) { Ok ("{0} installed without winget" -f $d.label) }
        elseif ($why) { Warn ("could not install {0}: {1}" -f $d.label, $why) }
        else { Warn ("winget is not available here, and {0} has no direct download - install it by hand, then re-run -Check" -f $d.label) }
        continue
    }
    Step ("installing {0}   ({1})" -f $d.label, $d.install)
    $wingetArgs = @($plan.args)
    if ($Yes -and $plan.file -eq 'winget') { $wingetArgs += '--disable-interactivity' }
    & $plan.file @wingetArgs
    if ($LASTEXITCODE -eq 0) { Ok ("{0} installed" -f $d.label) } else { Warn ("{0} did not install (exit {1})" -f $d.label, $LASTEXITCODE) }
}

Step 're-checking'
# Python's installer and ffmpeg's zip both land on a PATH this process has not
# re-read: without this the re-check reports them missing right after installing.
$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
& $PSCommandPath -Check
