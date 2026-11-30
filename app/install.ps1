#Requires -Version 7.0
<#
.SYNOPSIS
    First-run setup for poweragent / Omon on a fresh machine.

.DESCRIPTION
    Creates everything the app needs to start and nothing it should not:
    the folders, a settings file with sane defaults, and (optionally) the
    Copilot and WhatsApp bridges' Python environments.

    It never asks for a secret on the command line: API keys, SMTP passwords and
    the Copilot session are entered in the Settings tab (or by the bridge's own
    sign-in), which is also where they are stored.

.EXAMPLE
    pwsh -File .\install.ps1

.EXAMPLE
    pwsh -File .\install.ps1 -Check       # report missing dependencies, change nothing

.EXAMPLE
    pwsh -File .\install.ps1 -Deps        # install SQLite, Ollama and Python

.EXAMPLE
    pwsh -File .\install.ps1 -Bridge      # also set up the Copilot and WhatsApp bridge venvs

.EXAMPLE
    pwsh -File .\install.ps1 -Force       # rewrite the settings file with defaults

.EXAMPLE
    pwsh -File .\install.ps1 -Tools       # optional extras: pdftotext (poppler) and nuclei

.EXAMPLE
    pwsh -File .\install.ps1 -Autostart   # start the WhatsApp bridge at every logon

.EXAMPLE
    pwsh -File .\install.ps1 -Voice       # set up Piper speech (venv + two voices)
#>
param(
    [switch]$Bridge,
    [switch]$Deps,
    [switch]$Check,
    [switch]$Force,
    [switch]$Tools,
    [switch]$Autostart,
    [switch]$Voice,
    [switch]$Yes,
    [switch]$All
)

# -All is "everything": the dependencies, both bridges, the optional extras and
# Piper, with no prompts - the one-double-click install for a machine you trust.
if ($All) { $Deps = $true; $Bridge = $true; $Tools = $true; $Voice = $true; $Autostart = $true; $Yes = $true }

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot

function Step([string]$Text) { Write-Host "  $Text" -ForegroundColor Cyan }
function Ok([string]$Text)   { Write-Host "  ok   $Text" -ForegroundColor Green }
function Warn([string]$Text) { Write-Host "  warn $Text" -ForegroundColor Yellow }
function Bad([string]$Text)  { Write-Host "  fail $Text" -ForegroundColor Red }

function Get-CommandPath {
    param([string]$Name)
    $c = Get-Command $Name -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    return ''
}

function Install-WithWinget {
    # One dependency, installed the same way a person would. No silent flags:
    # the output is shown, because a half-installed runtime is worse than none.
    param([string]$Id, [string]$Label)

    $winget = Get-CommandPath 'winget'
    if (-not $winget) {
        Warn "winget is not available - install $Label by hand, then run this again"
        return $false
    }
    Step "installing $Label ($Id)"
    # Not $args: that is an automatic variable, and splatting it binds strangely.
    $wingetArgs = @('install', '--id', $Id, '--accept-package-agreements', '--accept-source-agreements', '--silent')
    if ($Yes) { $wingetArgs += '--disable-interactivity' }
    & $winget @wingetArgs
    return ($LASTEXITCODE -eq 0)
}

function Ask {
    # The guided installer's one question. Unattended (-Yes) takes the default
    # and never stops; a person at the keyboard gets the choice per component.
    param([string]$Question, [bool]$DefaultYes = $true)
    if ($Yes) { return $DefaultYes }
    $suffix = $(if ($DefaultYes) { '[Y/n]' } else { '[y/N]' })
    $answer = $null
    try { $answer = Read-Host ("  {0} {1}" -f $Question, $suffix) } catch { $answer = $null }
    if (-not $answer -or -not $answer.Trim()) { return $DefaultYes }
    return ($answer -match '^(y|yes)$')
}

Write-Host ''
Write-Host ' POWERAGENT / OMON - first run' -ForegroundColor White
Write-Host ' ------------------------------------------------------------' -ForegroundColor DarkGray

# --- 1. PowerShell -----------------------------------------------------------
if ($PSVersionTable.PSVersion.Major -lt 7) {
    Bad "PowerShell 7 is required (this is $($PSVersionTable.PSVersion))."
    Write-Host '   winget install --id Microsoft.PowerShell' -ForegroundColor Yellow
    exit 1
}
Ok "PowerShell $($PSVersionTable.PSVersion)"

if (-not (Test-Path -LiteralPath (Join-Path $root 'poweragent.psm1'))) {
    Bad 'poweragent.psm1 is missing - run this from the app folder.'
    exit 1
}

# --- 1a. the guided pass -----------------------------------------------------
# With no mode switches, a person is watching: show what the machine has, then
# ask about each missing piece in turn. The answers simply set the same switches
# an unattended run would pass, so there is one installer and one code path -
# the questions are the front end, not a second installer.
$depsScript = Join-Path $root 'deps.ps1'
$guided = -not ($Check -or $Deps -or $Bridge -or $Tools -or $Voice -or $Autostart -or $All)
if ($guided -and (Test-Path -LiteralPath $depsScript)) {
    Write-Host ''
    Step 'what this machine has:'
    Import-Module (Join-Path $root 'deps.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue
    $report = @(Get-DependencyReport -Root $root)
    foreach ($d in $report) {
        $mark = $(if ($d.present) { 'ok  ' } elseif ($d.required) { 'MISS' } else { ' opt' })
        $colour = $(if ($d.present) { 'Green' } elseif ($d.required) { 'Red' } else { 'Yellow' })
        $detail = $(if ($d.present) { $d.found } else { $d.detail })
        Write-Host ("  [{0}] {1}: {2}" -f $mark, $d.label, $detail) -ForegroundColor $colour
    }
    Write-Host ''
    if (-not (Get-CommandPath 'winget')) {
        Write-Host '  note: winget is not on this machine. Python and ffmpeg are fetched from' -ForegroundColor Yellow
        Write-Host '        python.org and gyan.dev instead; Git and Edge have no direct download.' -ForegroundColor Yellow
    }
    Step 'the missing pieces, one at a time (answer y or n; enter takes the default)'
    foreach ($d in $report) {
        if ($d.present) { continue }
        if (-not (Ask ("install $($d.label)?"))) { Write-Host ("  skipped {0}" -f $d.label); continue }
        switch ($d.name) {
            'copilot-bridge' { $Bridge = $true }
            'whatsapp-bridge' { $Bridge = $true }
            'piper' { $Voice = $true }
            default { & $depsScript -Install -Only $d.name -Yes }
        }
    }
    # winget may have put new runtimes on PATH for the first time this process
    # has seen them; re-read machine and user PATH so later steps can use them.
    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')

    # Tools that are not rows in the deps list: nmap, and the document/scanner pair.
    if (-not (Get-Command nmap.exe -ErrorAction SilentlyContinue)) {
        if (Ask 'install nmap? (netstack: real port scans)') { [void](Install-WithWinget 'Insecure.Nmap' 'Nmap') }
    }
    if (-not (Get-Command pdftotext.exe -ErrorAction SilentlyContinue) -or -not (Get-Command nuclei.exe -ErrorAction SilentlyContinue)) {
        if (Ask 'install the document/scanner tools? (pdftotext + nuclei, ~60 MB)') { $Tools = $true }
    }

    Write-Host ''
    Step 're-checking what is here now'
    & $depsScript -Check
    Write-Host ''
}

# --- 1b. dependencies (unattended path) --------------------------------------
# The app is PowerShell only; these are the things around it. deps.ps1 does
# the check and the install, so this file stays readable.
if (Test-Path -LiteralPath $depsScript) {
    if (-not $guided) { & $depsScript -Check:$Check -Install:$Deps -Bridge:$Bridge -Yes:$Yes }
} else {
    Warn 'deps.ps1 is missing - cannot check for Ollama or Python'
}

# --- 2. folders --------------------------------------------------------------
foreach ($dir in @('workspace', 'jobs', 'notes', 'inbox', 'docs')) {
    $path = Join-Path $root $dir
    if (-not (Test-Path -LiteralPath $path)) {
        New-Item -ItemType Directory -Path $path -Force | Out-Null
        Step "created $dir\"
    }
}
Ok 'folders'

# --- 3. settings -------------------------------------------------------------
$settingsPath = Join-Path $root 'ollamamon.settings.json'
$writeSettings = $Force -or -not (Test-Path -LiteralPath $settingsPath)
if ($writeSettings) {
    Step 'writing a default settings file'
    try {
        Import-Module (Join-Path $root 'poweragent.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue
        # agent-core is imported by poweragent.psm1 into its own scope, not here,
        # so import it directly for New-AgentState.
        Import-Module (Join-Path $root 'agent-core.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue
        $S = New-MonitorState -LogPath (Join-Path $env:LOCALAPPDATA 'Ollama\server.log') -OllamaHost 'http://127.0.0.1:11434'
        $S.Agent = New-AgentState -Root $root -Workspace (Join-Path $root 'workspace')
        # Save-MonitorSettings records the engine addresses and every config
        # default; that is the same file the Settings tab writes later.
        Save-MonitorSettings $S
        Ok "settings written to $settingsPath"
    } catch {
        Warn ('could not write settings: ' + $_.Exception.Message)
        Warn 'the app will create it on the first save instead'
    }
} else {
    Ok 'settings already present (use -Force to rewrite with defaults)'
}

# --- 4. a model server -------------------------------------------------------
$ollamaOk = $false
try {
    $v = Invoke-RestMethod 'http://127.0.0.1:11434/api/version' -TimeoutSec 3
    if ($v.version) { $ollamaOk = $true; Ok "Ollama $($v.version) on :11434" }
} catch { }
if (-not $ollamaOk) {
    Warn 'no Ollama on :11434 - the dashboard will show it offline until one runs'
    Warn '  install: winget install --id Ollama.Ollama   (or point Settings > Engines elsewhere)'
}

# --- 5. Copilot bridge (optional) -------------------------------------------
$bridgeRoot = Join-Path $root 'bridges\copilot'
if ($Bridge) {
    if (-not (Test-Path -LiteralPath (Join-Path $bridgeRoot 'setup.ps1'))) {
        Warn 'bridges\copilot is missing from this checkout; skipping'
    } else {
        Step 'setting up the Copilot bridge (venv + requirements)'
        & (Join-Path $bridgeRoot 'setup.ps1')
        if ($LASTEXITCODE -ne 0) { Warn 'the bridge setup did not finish - run it again on its own to see why' }
        elseif (Test-Path -LiteralPath (Join-Path $bridgeRoot 'session\token.json')) {
            Ok 'Copilot bridge ready and signed in - enable it in Settings > Copilot'
        } else {
            Ok 'Copilot bridge ready - enable it in Settings > Copilot and press sign in'
        }
    }
} else {
    $hasSession = Test-Path -LiteralPath (Join-Path $bridgeRoot 'session\token.json')
    if ($hasSession) { Ok 'Copilot bridge has a session already' }
    else { Step 'Copilot bridge is not set up yet (run install.ps1 -Bridge when you want it)' }
}

# --- 5c. WhatsApp bridge (optional) -----------------------------------------
# Its own venv, for the reason in bridges\whatsapp\setup.ps1: the vendored runtime has
# no pip, and Copilot's environment carries packages WhatsApp does not need.
$waRoot = Join-Path $root 'bridges\whatsapp'
if ($Bridge) {
    if (-not (Test-Path -LiteralPath (Join-Path $waRoot 'setup.ps1'))) {
        Warn 'bridges\whatsapp is missing from this checkout; skipping'
    } else {
        Step 'setting up the WhatsApp bridge (venv + requirements)'
        & (Join-Path $waRoot 'setup.ps1')
        if ($LASTEXITCODE -ne 0) { Warn 'the WhatsApp bridge setup did not finish - run it again on its own to see why' }
        else { Ok 'WhatsApp bridge ready - link a phone from the /whatsapp page' }
    }
} else {
    if (Test-Path -LiteralPath (Join-Path $waRoot '.venv\Scripts\python.exe')) {
        Ok 'WhatsApp bridge is already set up'
    } else {
        Step 'WhatsApp bridge is not set up yet (run install.ps1 -Bridge when you want it)'
    }
}

# --- 5c2. Piper speech (optional) -------------------------------------------
# Voice is a Python package plus one model file per voice, so it gets its own venv
# for the same reason the bridges do: nothing else in the app needs pip, and the
# vendored runtime has none. Settings > Voice can add more voices later; this just
# makes a fresh machine able to speak.
if ($Voice) {
    $voiceRoot = Join-Path $root '.venv-piper'
    $voicePy = Join-Path $voiceRoot 'Scripts\python.exe'
    $pythonExe = (Get-Command python -ErrorAction SilentlyContinue)
    if (-not $pythonExe) {
        Warn 'Python is not on PATH, so Piper cannot be installed (run install.ps1 -Deps first)'
    } else {
        if (-not (Test-Path -LiteralPath $voicePy)) {
            Step 'creating .venv-piper'
            & python -m venv $voiceRoot
        }
        if (Test-Path -LiteralPath $voicePy) {
            Step 'installing piper-tts (about 35MB)'
            & $voicePy -m pip install --disable-pip-version-check --quiet piper-tts
            $voiceDir = Join-Path $root 'media\piper-voices'
            if (-not (Test-Path -LiteralPath $voiceDir)) { New-Item -ItemType Directory -Path $voiceDir -Force | Out-Null }
            # Two voices, one of each gender, so a fresh install is not silent and
            # the per-agent voices have something to spread over.
            foreach ($v in @(
                    @{ id = 'en_GB-alan-medium'; repo = 'en/en_GB/alan/medium' },
                    @{ id = 'en_GB-cori-high';   repo = 'en/en_GB/cori/high' })) {
                $onnx = Join-Path $voiceDir ($v.id + '.onnx')
                if (Test-Path -LiteralPath $onnx) { Ok ("voice " + $v.id + " already installed"); continue }
                Step ("downloading voice " + $v.id)
                $baseUrl = 'https://huggingface.co/rhasspy/piper-voices/resolve/main/' + $v.repo + '/' + $v.id
                & curl.exe -L --fail --silent --show-error --max-time 600 -o $onnx ($baseUrl + '.onnx')
                & curl.exe -L --fail --silent --show-error --max-time 600 -o ($onnx + '.json') ($baseUrl + '.onnx.json')
                if (Test-Path -LiteralPath $onnx) { Ok ("voice " + $v.id + " ready") } else { Warn ("voice " + $v.id + " did not download") }
            }
            Ok 'Piper ready - set Settings > Voice > Speech engine to piper'
        } else {
            Warn 'the Piper venv could not be created'
        }
    }
} elseif (Test-Path -LiteralPath (Join-Path $root '.venv-piper\Scripts\python.exe')) {
    Ok 'Piper speech is already set up'
} else {
    Step 'Piper speech is not set up (run install.ps1 -Voice when you want the crew to talk)'
}

# --- 5d. WhatsApp at logon (optional) ---------------------------------------# A linked device must keep receiving when no page is open, and after a reboot nothing
# starts it. This is a per-user scheduled task, not a service: the bridge reads a
# session file in this checkout and is useless as SYSTEM.
if ($Autostart) {
    $auto = Join-Path $root 'autostart.ps1'
    if (Test-Path -LiteralPath $auto) {
        Step 'registering the WhatsApp bridge at logon'
        & $auto -Install
        if ($LASTEXITCODE -ne 0) { Warn 'the logon task could not be registered - run autostart.ps1 on its own to see why' }
    } else {
        Warn 'autostart.ps1 is missing from this checkout; skipping'
    }
}

# --- 5b. sandboxed shells (optional) ----------------------------------------
# Both are external to this app: shell_winbox needs a Windows feature and
# shell_sandbox needs Docker. Never enable or install either silently - one needs
# elevation and a reboot, the other is a large desktop application.
$sandboxFeature = $null
try { $sandboxFeature = Get-CimInstance Win32_OptionalFeature -Filter "Name='Containers-DisposableClientVM'" -ErrorAction Stop } catch { }
if ($sandboxFeature -and [int]$sandboxFeature.InstallState -eq 1) {
    Ok 'Windows Sandbox is enabled (shell_winbox)'
} else {
    Warn 'Windows Sandbox is off - shell_winbox will refuse until it is on'
    Warn '  in an ADMIN PowerShell, then reboot:'
    Warn '    Enable-WindowsOptionalFeature -Online -FeatureName Containers-DisposableClientVM -All'
}
$dockerExe = Get-Command 'docker' -ErrorAction SilentlyContinue
if (-not $dockerExe) {
    Warn 'Docker is not installed - shell_sandbox unavailable (the local shell still works)'
    Warn '  install: winget install --id Docker.DockerDesktop'
} else {
    $engine = ''
    try { $engine = ((& docker version --format '{{.Server.Version}}' 2>&1) | Out-String).Trim() } catch { }
    if ($engine -and $engine -notmatch 'failed to connect|error during connect|cannot find the file|not recognized') {
        Ok "Docker engine $engine (shell_sandbox)"
    } else {
        Warn 'Docker is installed but its engine is not answering - start Docker Desktop for shell_sandbox'
    }
}

# --- 5c. network tools (optional) -------------------------------------------
# The netstack module uses nmap when it is installed and built-ins otherwise
# (DNS, whois, TLS, HTTP HEAD, traceroute need nothing extra). Never install nmap
# silently; just say whether it is there and how to add it.
$nmapExe = Get-Command 'nmap.exe' -ErrorAction SilentlyContinue
if (-not $nmapExe) {
    foreach ($p in @('C:\Program Files (x86)\Nmap\nmap.exe', 'C:\Program Files\Nmap\nmap.exe')) {
        if (Test-Path -LiteralPath $p) { $nmapExe = [pscustomobject]@{ Source = $p }; break }
    }
}
if ($nmapExe) {
    $nmapVersion = ''
    try { $nmapVersion = ((& $nmapExe.Source --version 2>&1 | Select-Object -First 1) | Out-String).Trim() } catch { }
    Ok ('nmap ' + $nmapVersion + ' (netstack: nmap_scan)')
} else {
    Warn 'nmap is not installed - nmap_scan will say so (DNS, whois, TLS, traceroute still work)'
    Warn '  install: winget install --id Insecure.Nmap'
}

# --- 5d. document and template tools (optional) ------------------------------
# Neither is required. docs\ reads docx/xlsx/pptx with nothing extra; pdftotext
# makes PDFs work properly (the built-in extractor only handles simple ones).
# vulnscan uses nuclei only when the binary and the shipped starter templates
# are present.
function Find-ToolExe {
    param([string]$Name, [string[]]$Globs)

    $c = Get-Command $Name -ErrorAction SilentlyContinue
    if ($c -and $c.Source) { return $c.Source }
    foreach ($g in $Globs) {
        try {
            $hit = Get-ChildItem -Path $g -File -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($hit) { return $hit.FullName }
        } catch { }
    }
    return ''
}

$pdftotext = Find-ToolExe 'pdftotext.exe' @(
    (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages\*\poppler*\Library\bin\pdftotext.exe')
)
if ($pdftotext) {
    Ok "pdftotext present (doc_read: real PDFs) - $pdftotext"
} else {
    Warn 'pdftotext is not installed - doc_read still reads simple PDFs with its built-in extractor'
    Warn '  install: winget install --id oschwartz10612.Poppler   (or run install.ps1 -Tools)'
}

$nuclei = Find-ToolExe 'nuclei.exe' @(
    (Join-Path $env:LOCALAPPDATA 'Programs\nuclei\nuclei.exe')
)
$templates = Join-Path $root 'vendor\nuclei-templates'
if ($nuclei) {
    Ok "nuclei present (vulnscan templates) - $nuclei"
} else {
    Step 'nuclei is not installed - vuln_scan runs its built-in checks only (install.ps1 -Tools adds it)'
}
if (-not (Test-Path -LiteralPath $templates)) {
    Warn 'vendor\nuclei-templates is missing - nuclei would have nothing to run'
}

if ($Tools) {
    if (-not $pdftotext) {
        [void](Install-WithWinget 'oschwartz10612.Poppler' 'Poppler (pdftotext)')
    }
    if (-not $nuclei) {
        Step 'downloading nuclei (about 44 MB)'
        try {
            $rel = Invoke-RestMethod 'https://api.github.com/repos/projectdiscovery/nuclei/releases/latest' -TimeoutSec 30 -Headers @{ 'User-Agent' = 'poweragent-installer' }
            $asset = @($rel.assets) | Where-Object { $_.name -match 'windows_amd64\.zip$' } | Select-Object -First 1
            if (-not $asset) { throw 'no windows_amd64 asset in the latest release' }
            $dir = Join-Path $env:LOCALAPPDATA 'Programs\nuclei'
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            $zip = Join-Path $env:TEMP 'nuclei-install.zip'
            Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $zip -TimeoutSec 600 -UseBasicParsing
            Expand-Archive -LiteralPath $zip -DestinationPath $dir -Force
            Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
            Ok "nuclei installed to $dir"
        } catch {
            Warn ('nuclei download failed: ' + $_.Exception.Message)
            Warn '  download it by hand from github.com/projectdiscovery/nuclei/releases'
        }
    }
}

# --- 5e. where the models come from ------------------------------------------
# A first-run decision, not a later hunt through Settings: local, online or
# hybrid, and if online/hybrid which provider - then Models by task is filled
# from that provider's catalogue so the very first run has working seats.
# Skipped in unattended runs (-Yes/-All/-Check) so a scripted install stays quiet;
# re-runnable on its own at any time.
if ($guided -and -not $Yes -and (Test-Path -LiteralPath (Join-Path $root 'configure-models.ps1'))) {
    try { & (Join-Path $root 'configure-models.ps1') -Settings (Join-Path $root 'ollamamon.settings.json') } catch { Warn ('model setup skipped: ' + $_.Exception.Message) }
}

# --- 6. what is deliberately absent -----------------------------------------
Write-Host ''
Write-Host ' Not installed, on purpose:' -ForegroundColor DarkGray
foreach ($line in @(
    'ollamamon.settings.json holds every secret - it is created here, never committed',
    'mcp.json is only written when you add an MCP server in the MCP editor',
    'bridges\copilot\session\ is a live Microsoft session - sign in on this machine',
    'jobs\, workspace\ and notes\ are yours; they are git-ignored'
)) { Write-Host "   - $line" -ForegroundColor DarkGray }

Write-Host ''
Write-Host ' Next:' -ForegroundColor White
Write-Host '   start-agent.cmd                (double-click, or:)' -ForegroundColor Gray
Write-Host "   pwsh -File .\poweragent.ps1 -Open" -ForegroundColor Gray
Write-Host ''
Write-Host '   then Settings > Engines for the model address, and Apps > Help for everything else.' -ForegroundColor Gray
Write-Host ''
