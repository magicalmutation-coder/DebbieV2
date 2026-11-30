# portable.ps1
#
# Build a zip of this app that is safe to carry to another machine, or unpack
# one there.
#
#   pwsh -File .\portable.ps1 -Export D:\drop\poweragent.zip
#   pwsh -File .\portable.ps1 -Export D:\drop\poweragent.zip -IncludeHistory -IncludeWorkspace
#   pwsh -File .\portable.ps1 -Import D:\drop\poweragent.zip -Destination D:\apps\poweragent
#
# What is NEVER included, by design: the settings file (API keys, mail
# passwords, auth token), mcp.json, creds.env and the Copilot session. Those are
# per-machine secrets; the new machine makes its own with install.ps1 and the
# Settings tab.
#
# The data folders are opt-in because they are yours, not the app's:
#   -IncludeHistory    jobs\      run transcripts, audit log, library
#   -IncludeWorkspace  workspace\ files the agent made, including .trash
#   -IncludeNotes      notes\     the notebook

param(
    [string]$Export = '',
    [string]$Import = '',
    [string]$Destination = '',
    [switch]$IncludeHistory,
    [switch]$IncludeWorkspace,
    [switch]$IncludeNotes,
    [switch]$SelfContained,
    # Folders under modules\ to leave out of this package, comma separated. Used by
    # scripts\mirror-app-to-store.ps1 so an app that must not be published (Dawn) is
    # never inside a package that goes to a public store, without editing this file.
    [string]$ExcludeModules = '',
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot

# ---- what travels ------------------------------------------------------------
# Code and docs: everything a fresh checkout needs, discovered rather than
# hardcoded so a new module or plugin is carried automatically.
$includeDirs = @('assets', 'diag', 'core', 'agent', 'modules', 'plugins', 'docs', 'skills', 'bridges\copilot', 'bridges\whatsapp', 'vendor', 'data')
$includeRootExt = @('.ps1', '.psm1', '.psd1', '.html', '.md', '.cmd', '.json', '.py', '.tcss', '.txt', '.yaml', '.yml', '.js', '.css',
    # assets\ is filtered by the same list, so an image or font missing here is
    # silently dropped from every package (assets\wizard-avatar.svg was).
    '.svg', '.png', '.jpg', '.jpeg', '.gif', '.webp', '.bmp', '.avif', '.ico', '.woff', '.woff2', '.ttf', '.otf', '.wasm', '.map', '.webmanifest')

# Never.
$neverNames = @('ollamamon.settings.json', 'mcp.json', 'creds.env', '.env', 'schedules.json', 'eval-results.json', 'triggers.json', 'links.json')
# Matching is substring-based, so these must not name a folder that also exists
# under modules\: '\notes\' matched '\modules\notes\' and silently kept the whole
# notebook module out of every package. The runtime folders (jobs, workspace,
# notes) are handled by the anchored opt-in checks in Test-Allowed instead.
$neverPaths = @('\.git\', '\bridges\copilot\session\', '\bridges\copilot\.venv\', '\bridges\whatsapp\session\', '\bridges\whatsapp\.venv\', '\__pycache__\', '\.trash\')
# A python app's own venv (`modules\<name>\.venv`, created by the Install press)
# is hundreds of megabytes and tied to the building machine's interpreter. The
# target presses Install and builds its own.
$neverPaths += '\modules\*\.venv\'
# The TLS app downloads Caddy into modules\tls\bin and keeps its ACME account
# key and certificates in modules\tls\data. Neither is source; the target
# presses Install and gets its own.
$neverPaths += @('\modules\tls\bin\', '\modules\tls\data\')
# The bridges' own data and caches. A WhatsApp session is a live linked device: it
# can read and send as that account, so it must never travel.
$neverUnder = @('\bridges\copilot\session\', '\bridges\copilot\.venv\', '\bridges\copilot\__pycache__\',
                '\bridges\whatsapp\session\', '\bridges\whatsapp\.venv\', '\bridges\whatsapp\__pycache__\')

# The Piper runtime and its voices (Settings > Voice). 500 MB of ONNX models and a
# Python venv are installed on the machine that speaks, not shipped: a package
# that carried them would be half a gigabyte and still wrong for the next CPU.
$neverUnder += @('\media\piper-voices\', '\media\tts\', '\.venv-piper\')
$neverPaths += @('\.venv-piper\', '\voice-agents.json', '\crew.json', '\users.json', '\packaging.key')

# data\ is included for the small seed files a module may need, but the store
# checkouts, the operator's menus and the crawler's own maps are not the app:
# a store checkout carries other people's packages and this machine's store
# config, and the crawler data belongs to the session that made it.
$neverPaths += @('\data\store\', '\data\menus.json', '\data\matrix.json', '\data\shades-')

# The bundled Python runtime (vendor\python, built by build-runtime.ps1) is
# 150+ MB of third-party binaries. It travels only when -SelfContained is asked
# for, which is the difference between the 2 MB package and the one that needs
# no Python installed on the other machine.
if (-not $SelfContained) { $neverPaths += '\vendor\python\' }

# Modules this package must not carry (a public store must never contain Dawn, or
# a game that is not finished). Applied to the export only; an import is unchanged.
foreach ($x in @($ExcludeModules -split ',')) {
    $n = $x.Trim()
    if ($n) { $neverPaths += ('\modules\' + $n + '\') }
}

function Test-Allowed {
    param([string]$FullPath)

    $rel = $FullPath.Substring($root.Length)
    if (-not $rel.StartsWith('\')) { $rel = '\' + $rel }
    $name = Split-Path $FullPath -Leaf

    if ($neverNames -contains $name) { return $false }
    foreach ($p in $neverPaths) { if ($rel -like ('*' + $p + '*')) { return $false } }

    # Data folders are opt-in.
    if ($rel -like '\jobs\*') { return [bool]$IncludeHistory }
    if ($rel -like '\workspace\*') { return [bool]$IncludeWorkspace }
    if ($rel -like '\notes\*') { return [bool]$IncludeNotes }

    return $true
}

function Get-CodeFiles {
    $files = @()

    foreach ($f in @(Get-ChildItem -LiteralPath $root -File | Where-Object { $_.Extension -in $includeRootExt -or $_.Name -eq '.gitignore' })) {
        if (Test-Allowed $f.FullName) { $files += $f.FullName }
    }

    foreach ($d in $includeDirs) {
        $dir = Join-Path $root $d
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in @(Get-ChildItem -LiteralPath $dir -Recurse -File -ErrorAction SilentlyContinue)) {
            # The bundled runtime is a real Python installation: .dll, .pyd, .zip,
            # .pth and .pyc are all load-bearing. Extension filtering (below) is
            # for source, and would ship a broken interpreter.
            $isRuntimeFile = ($SelfContained -and $f.FullName -like (Join-Path $root 'vendor\python\*'))
            if ($isRuntimeFile) {
                if (Test-Allowed $f.FullName) { $files += $f.FullName }
                continue
            }
            # .exe only under vendor\: tools we ship on purpose (sqlite3.exe). The
            # rest of the app is source, so a stray binary is not carried.
            $isVendoredTool = ($f.Extension -eq '.exe' -and $f.FullName -like (Join-Path $root 'vendor\*'))
            if ($f.Extension -in $includeRootExt -or $f.Name -in @('module.json', 'plugin.json', 'requirements.txt') -or $isVendoredTool) {
                if (Test-Allowed $f.FullName) { $files += $f.FullName }
            }
        }
    }

    return @($files | Sort-Object -Unique)
}

function New-PortableExport {
    param([string]$Path)

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $files = Get-CodeFiles

    # data folders, when asked for
    if ($IncludeHistory) {
        $files += @(Get-ChildItem -LiteralPath (Join-Path $root 'jobs') -Recurse -File -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -notmatch '\\checkpoints\\' } | ForEach-Object { $_.FullName })
    }
    if ($IncludeWorkspace) {
        $files += @(Get-ChildItem -LiteralPath (Join-Path $root 'workspace') -Recurse -File -ErrorAction SilentlyContinue |
            ForEach-Object { $_.FullName })
    }
    if ($IncludeNotes) {
        $files += @(Get-ChildItem -LiteralPath (Join-Path $root 'notes') -Recurse -File -ErrorAction SilentlyContinue |
            ForEach-Object { $_.FullName })
    }

    if (-not $files.Count) { throw 'nothing to export' }

    $parent = Split-Path $Path -Parent
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    if ((Test-Path -LiteralPath $Path) -and -not $Force) { throw "$Path exists - pass -Force to overwrite" }
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }

    $zip = [System.IO.Compression.ZipFile]::Open($Path, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($f in $files) {
            if (-not (Test-Path -LiteralPath $f)) { continue }
            if (-not (Test-Allowed $f)) { continue }
            $entryName = ($f.Substring($root.Length).TrimStart('\') -replace '\\', '/')
            [void][System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $f, $entryName, [System.IO.Compression.CompressionLevel]::Optimal)
        }
    } finally { $zip.Dispose() }

    $size = [math]::Round((Get-Item -LiteralPath $Path).Length / 1MB, 2)
    "exported $($files.Count) file(s) to $Path ($size MB)"
    "  history:  " + $(if ($IncludeHistory) { 'included' } else { 'NOT included (-IncludeHistory)' })
    "  workspace:" + $(if ($IncludeWorkspace) { ' included' } else { ' NOT included (-IncludeWorkspace)' })
    "  notes:    " + $(if ($IncludeNotes) { 'included' } else { 'NOT included (-IncludeNotes)' })
    ''
    'left out on purpose: ollamamon.settings.json, mcp.json, creds.env, bridges\copilot\session, .venv, .git'
}

function New-PortableImport {
    param([string]$Path, [string]$Target)

    if (-not (Test-Path -LiteralPath $Path)) { throw "no such archive: $Path" }
    if (-not $Target) { $Target = $root }
    if (-not (Test-Path -LiteralPath $Target)) { New-Item -ItemType Directory -Path $Target -Force | Out-Null }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::OpenRead($Path)
    $written = 0
    $refused = @()
    try {
        foreach ($e in $zip.Entries) {
            if (-not $e.Name) { continue }
            $dest = Join-Path $Target $e.FullName
            $leaf = Split-Path $dest -Leaf

            # A pack from another machine must never drop secrets onto this one.
            if ($neverNames -contains $leaf) { $refused += $e.FullName; continue }

            $dir = Split-Path $dest -Parent
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            if ((Test-Path -LiteralPath $dest) -and -not $Force) { $refused += $e.FullName; continue }

            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($e, $dest, $true)
            $written++
        }
    } finally { $zip.Dispose() }

    "imported $written file(s) into $Target"
    if ($refused.Count) {
        "skipped $($refused.Count) existing file(s) - pass -Force to overwrite:"
        $refused | Select-Object -First 10 | ForEach-Object { "  $_" }
    }
    ''
    'next: pwsh -File .\install.ps1   (then Settings for engines and keys)'
}

if ($Export) { New-PortableExport $Export; return }
if ($Import) { New-PortableImport $Import $Destination; return }

Write-Host 'portable.ps1 - carry this app to another machine without its secrets'
Write-Host ''
Write-Host '  pwsh -File .\portable.ps1 -Export D:\drop\poweragent.zip'
Write-Host '  pwsh -File .\portable.ps1 -Export D:\drop\poweragent.zip -IncludeHistory -IncludeWorkspace -IncludeNotes'
Write-Host '  pwsh -File .\portable.ps1 -Import D:\drop\poweragent.zip -Destination D:\apps\poweragent'
Write-Host ''
Write-Host 'Secrets (settings, mcp.json, creds.env, Copilot session) are never exported or imported.'
