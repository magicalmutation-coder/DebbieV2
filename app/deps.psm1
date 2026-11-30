# deps.psm1
#
# What this machine has, and what it is missing.
#
# One report, three consumers: `deps.ps1 -Check` prints it, `install.ps1 -Deps`
# installs what it names, and Settings > Dependencies renders it with a button per
# row. It lives in a module rather than inside the script so the panel cannot drift
# from the installer - the thing that made this worth doing was that the app had no
# way to tell you a dependency was missing until something failed at the moment you
# used it.

function Find-DepTool {
    param([string]$Name, [string[]]$Fallbacks = @())
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($f in $Fallbacks) {
        if ($f -and (Test-Path -LiteralPath $f)) { return $f }
    }
    return ''
}

function Get-DependencyReport {
    # -Root is the app folder: the venvs, vendor\sqlite and media\piper-voices are
    # all relative to it. Returns one object per component, with `install` naming
    # the action a button should take.
    param([string]$Root)

    if (-not $Root) { $Root = (Get-Location).Path }
    $deps = @()

    # ---- required: the app cannot work without them -----------------------
    $deps += [pscustomobject]@{
        name = 'pwsh'; label = 'PowerShell 7'
        detail = 'the app is written in it'
        required = $true; found = (Find-DepTool 'pwsh' @())
        install = 'winget:Microsoft.PowerShell'; size = '~100 MB'
        note = 'install.cmd and start-agent.cmd both refuse to run without it'
    }
    # Ollama counts as present when something is *serving* on 11434, not only when
    # the exe is on PATH: the tester box runs a build the usual folders do not
    # contain, and the app only needs the server. Without this the guided install
    # offered to install a second Ollama next to a working one.
    $ollamaFound = Find-DepTool 'ollama' @((Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe'))
    if (-not $ollamaFound) {
        try {
            $listening = Get-NetTCPConnection -LocalPort 11434 -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($listening) {
                $owner = Get-Process -Id $listening.OwningProcess -ErrorAction SilentlyContinue
                $ollamaFound = $(if ($owner -and $owner.Path) { [string]$owner.Path } else { 'serving on 11434' })
            }
        } catch { }
    }
    $deps += [pscustomobject]@{
        name = 'ollama'; label = 'Ollama'
        detail = 'the local model server the agent talks to'
        required = $true; found = $ollamaFound
        install = 'winget:Ollama.Ollama'; size = '~700 MB + models'
        note = 'any OpenAI-compatible server works instead; point Settings > Engines at it'
    }
    $deps += [pscustomobject]@{
        name = 'sqlite'; label = 'SQLite command line'
        detail = 'the run store, memories, the WhatsApp archive'
        required = $true; found = (Find-DepTool 'sqlite3' @((Join-Path $Root 'vendor\sqlite\sqlite3.exe')))
        install = 'sqlite-zip'; size = '~2 MB'
        note = 'without it the app falls back to reading transcripts, and memory is off'
    }

    # ---- optional: each unlocks something ---------------------------------
    $deps += [pscustomobject]@{
        name = 'python'; label = 'Python 3'
        detail = 'the Copilot bridge, the WhatsApp bridge, Piper'
        required = $false
        # A per-user install (python.org's own installer, the winget fallback in
        # deps.ps1) is on the user PATH but invisible to a terminal that was
        # already open, so look in Programs\Python as well as PATH.
        found = (Find-DepTool 'python' @(
            @(Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Programs\Python') -Directory -Filter 'Python3*' -ErrorAction SilentlyContinue |
                Sort-Object Name -Descending |
                ForEach-Object { Join-Path $_.FullName 'python.exe' } |
                Where-Object { Test-Path -LiteralPath $_ }) + @((Find-DepTool 'py' @()))))
        install = 'winget:Python.Python.3.12'; size = '~60 MB'
        note = 'nothing else in the app needs Python'
    }
    $deps += [pscustomobject]@{
        name = 'git'; label = 'Git'
        detail = 'history, and the in-container sync on another machine'
        required = $false; found = (Find-DepTool 'git' @())
        install = 'winget:Git.Git'; size = '~60 MB'
        note = 'the run store does not need it'
    }
    $deps += [pscustomobject]@{
        name = 'ffmpeg'; label = 'ffmpeg'
        detail = 'Piper WAV to the OGG/Opus a phone plays as a voice note'
        required = $false; found = (Find-DepTool 'ffmpeg' @((Join-Path $Root 'vendor\ffmpeg\ffmpeg.exe')))
        install = 'winget:Gyan.FFmpeg'; size = '~120 MB'
        note = 'speech still works without it; only WhatsApp voice notes need it'
    }
    $deps += [pscustomobject]@{
        name = 'edge'; label = 'Microsoft Edge'
        detail = 'the browser tools (browser_open, screenshot)'
        required = $false
        found = (@(
            (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe'),
            (Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\msedge.exe'),
            (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\Application\msedge.exe')
        ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1)
        install = 'winget:Microsoft.Edge'; size = '~180 MB'
        note = 'ships with Windows; only a stripped image is missing it'
    }

    # ---- the app's own optional runtimes ---------------------------------
    $piperVenv = Join-Path $Root '.venv-piper\Scripts\python.exe'
    $voiceDir = Join-Path $Root 'media\piper-voices'
    $voiceCount = 0
    if (Test-Path -LiteralPath $voiceDir) {
        $voiceCount = @(Get-ChildItem -LiteralPath $voiceDir -Filter '*.onnx' -File -ErrorAction SilentlyContinue).Count
    }
    $piperFound = ''
    if ((Test-Path -LiteralPath $piperVenv) -and $voiceCount -gt 0) { $piperFound = ('piper + ' + $voiceCount + ' voice(s)') }
    elseif (Test-Path -LiteralPath $piperVenv) { $piperFound = 'piper, no voices' }
    $deps += [pscustomobject]@{
        name = 'piper'; label = 'Piper speech'
        detail = 'local neural voices for the crew'
        required = $false; found = $piperFound
        install = 'install-ps1:-Voice'; size = '~170 MB (runtime + 2 voices)'
        note = 'without it Settings > Voice falls back to the robotic Windows voices'
    }

    $copilotVenv = Join-Path $Root 'bridges\copilot\.venv\Scripts\python.exe'
    $copilotFound = ''
    if (Test-Path -LiteralPath $copilotVenv) {
        $copilotFound = $(if (Test-Path -LiteralPath (Join-Path $Root 'bridges\copilot\session\token.json')) { 'bridge, signed in' } else { 'bridge, sign in needed' })
    } else {
        # The bridge does not have to live inside the app: this machine runs the
        # separate Windows-Copilot-API and points the app's MCP at it. Reporting
        # that as missing would be wrong, and would push someone into a needless
        # 120MB venv.
        foreach ($alt in @(
                (Join-Path $env:USERPROFILE 'Windows-Copilot-API\app.py'),
                (Join-Path $env:USERPROFILE 'Windows-Copilot-API\start-copilot.bat'))) {
            if ($alt -and (Test-Path -LiteralPath $alt)) { $copilotFound = ('external bridge: ' + (Split-Path -Parent $alt)); break }
        }
    }
    $deps += [pscustomobject]@{
        name = 'copilot-bridge'; label = 'Copilot bridge'
        detail = 'ask_copilot, and the free image generation'
        required = $false; found = $copilotFound
        install = 'install-ps1:-Bridge'; size = '~120 MB'
        note = 'the venv is machine-specific; the session is a live Microsoft token and never travels'
    }

    $waVenv = Join-Path $Root 'bridges\whatsapp\.venv\Scripts\python.exe'
    $waFound = ''
    if (Test-Path -LiteralPath $waVenv) {
        $waFound = $(if (Test-Path -LiteralPath (Join-Path $Root 'bridges\whatsapp\session')) { 'bridge, phone linked' } else { 'bridge, scan the QR' })
    }
    $deps += [pscustomobject]@{
        name = 'whatsapp-bridge'; label = 'WhatsApp bridge'
        detail = 'read chats, draft replies, voice notes'
        required = $false; found = $waFound
        install = 'install-ps1:-Bridge'; size = '~150 MB'
        note = 'link a phone from the /whatsapp page once; the linked session never travels'
    }

    # `present` is derived, never typed: one place decides what "installed" means,
    # and the panel and the installer both read it. Add-Member rather than assigning,
    # because a pscustomobject from a literal has no `present` property to set.
    return @($deps | ForEach-Object {
        $_.found = [string]$_.found
        $_ | Add-Member -NotePropertyName present -NotePropertyValue ([bool]([string]$_.found)) -Force
        $_
    })
}

function Get-DependencyInstallPlan {
    # What a button press actually runs, as an argument list. The UI never builds a
    # command line: it names the component and this decides, so a name from a browser
    # cannot become an arbitrary command.
    param([string]$Root, [string]$Name)

    if (-not $Root) { $Root = (Get-Location).Path }
    $item = @(Get-DependencyReport -Root $Root | Where-Object { $_.name -eq $Name }) | Select-Object -First 1
    if (-not $item) { return $null }
    if (-not $item.install) { return $null }

    if ($item.install -like 'winget:*') {
        $id = $item.install.Substring('winget:'.Length)
        return [pscustomobject]@{
            file = 'winget'
            args = @('install', '--id', $id, '--accept-package-agreements', '--accept-source-agreements', '--silent')
            label = $item.label
        }
    }
    if ($item.install -eq 'sqlite-zip') {
        return [pscustomobject]@{
            file = 'pwsh'
            # Itself, with -Only: one component at a time, so a button for SQLite
            # does not quietly install everything else that is missing.
            args = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $Root 'deps.ps1'), '-Install', '-Only', 'sqlite', '-Yes')
            label = $item.label
        }
    }
    if ($item.install -like 'install-ps1:*') {
        $sw = $item.install.Substring('install-ps1:'.Length)
        $args = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $Root 'install.ps1'), $sw)
        if ($sw -eq '-Bridge') { $args += '-Yes' }
        return [pscustomobject]@{ file = 'pwsh'; args = $args; label = $item.label }
    }
    return $null
}

Export-ModuleMember -Function @('Get-DependencyReport', 'Get-DependencyInstallPlan', 'Find-DepTool')
