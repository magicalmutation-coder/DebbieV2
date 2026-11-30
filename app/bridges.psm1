# bridges.psm1
#
# Child processes that poweragent manages as if they were part of it.
#
# A "bridge" here is a small local server that gives poweragent a capability it
# cannot have in PowerShell alone. The first one is Copilot: Microsoft's
# endpoint is not OpenAI-compatible and needs a signed-in browser session, so a
# Python process (vendored in bridges\copilot) does the protocol work and
# exposes /v1/chat/completions. poweragent starts it, watches it, and stops it
# with the dashboard, so there is one thing to launch and one place to look.
#
# Rules:
#   * never start a second copy - probe the port first
#   * log to jobs\bridge.log, because a detached child has no console
#   * a bridge that fails to start must not take the dashboard down: it is an
#     engine that reports an error, not a crash

function Resolve-BridgePython {
    # Which python runs the bridge.
    #
    # Order matters, and machine-specific beats nothing: the settings override is
    # only used while that file still exists. The settings file does not travel
    # between machines, and a path copied from one machine is worse than no
    # setting at all - it is the reason "sign in" can fail here and work there.
    param($S, [string]$Root = $PSScriptRoot)

    # V2 (Linux): one python on PATH; the per-user Windows installs do not exist.
    if (-not $IsWindows) {
        foreach ($name in @('python3', 'python')) {
            $c = Get-Command $name -ErrorAction SilentlyContinue
            if ($c -and $c.Source) { return $c.Source }
        }
        return ''
    }
    $candidates = @()
    if ($S -and $S.Copilot -and $S.Copilot.Python) { $candidates += [string]$S.Copilot.Python }
    # The shipped runtime wins over anything installed: it is the version the
    # bridge was tested with, it needs no PATH entry, and it cannot be broken by
    # a system Python upgrade. Only an explicit setting beats it.
    $candidates += (Join-Path $Root 'vendor\python\python.exe')
    $bridgeRoot = Get-CopilotBridgeRoot $Root
    $candidates += (Join-Path $bridgeRoot '.venv\Scripts\python.exe')
    foreach ($v in @('313', '312', '311')) {
        $candidates += (Join-Path $env:LOCALAPPDATA ('Programs\Python\Python' + $v + '\python.exe'))
        $candidates += ('C:\Python' + $v + '\python.exe')
    }
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    }
    # Last resort: PATH. This is also the Windows Store alias, which exists but
    # has no bridge dependencies - the sign-in script says so if that is chosen.
    $cmd = Get-Command python -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return ''
}

function Get-BridgeBrowserInfo {
    # Which browser the sign-in can actually open. Edge is part of Windows, so it
    # is the normal answer; Playwright's own Chromium is the fallback and used to
    # be the only option (and was never installed - hence the vanishing window).
    if (-not $IsWindows) {
        $chromium = ''
        $root = if ($env:PLAYWRIGHT_BROWSERS_PATH) { [string]$env:PLAYWRIGHT_BROWSERS_PATH } else { '/ms-playwright' }
        if (Test-Path -LiteralPath $root) {
            $hit = @(Get-ChildItem -LiteralPath $root -Directory -Filter 'chromium-*' -ErrorAction SilentlyContinue |
                     Sort-Object Name -Descending | Select-Object -First 1)
            if ($hit.Count) { $chromium = $hit[0].FullName }
        }
        return [pscustomobject]@{
            channel  = $(if ($chromium) { 'bundled' } else { '' })
            edge     = ''
            chromium = $chromium
        }
    }

    $edge = ''
    foreach ($p in @(
        (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe'),
        (Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\msedge.exe'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\Application\msedge.exe')
    )) {
        if ($p -and (Test-Path -LiteralPath $p)) { $edge = $p; break }
    }

    $chromium = ''
    $root = Join-Path $env:LOCALAPPDATA 'ms-playwright'
    if (Test-Path -LiteralPath $root) {
        $hit = @(Get-ChildItem -LiteralPath $root -Directory -Filter 'chromium-*' -ErrorAction SilentlyContinue |
                 Sort-Object Name -Descending | Select-Object -First 1)
        if ($hit.Count) { $chromium = $hit[0].FullName }
    }

    $channel = ''
    if ($edge) { $channel = 'msedge' } elseif ($chromium) { $channel = 'bundled' }
    return [pscustomobject]@{
        channel  = $channel
        edge     = $edge
        chromium = $chromium
    }
}

function Read-BridgeSigninState {
    # The last sign-in attempt, written by bridges\copilot\signin.ps1. Settings
    # shows this instead of leaving a console window to flash and vanish: a
    # failed sign-in has to leave a reason behind.
    param([string]$Root = $PSScriptRoot)

    $path = Join-Path (Get-CopilotBridgeRoot $Root) 'session\signin-state.json'
    $state = [ordered]@{
        startedAt  = 0
        finishedAt = 0
        ok         = $false
        exit       = $null
        pid        = 0
        running    = $false
        python     = ''
        browser    = ''
        message    = ''
        log        = ''
    }
    if (-not (Test-Path -LiteralPath $path)) { return [pscustomobject]$state }
    try {
        $o = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json
        $state.startedAt = [double]$o.startedAt
        $state.finishedAt = [double]$o.finishedAt
        $state.ok = [bool]$o.ok
        $state.exit = $o.exit
        $state.pid = [int]$o.pid
        $state.python = [string]$o.python
        $state.browser = [string]$o.browser
        $state.message = [string]$o.message
        $state.log = [string]$o.log
    } catch { }

    # Running = started, not finished, and its process is still there.
    if ($state.startedAt -gt 0 -and $state.finishedAt -eq 0 -and $state.pid) {
        $state.running = [bool](Get-Process -Id ([int]$state.pid) -ErrorAction SilentlyContinue)
    }

    # A token written after the attempt started means a *later* sign-in succeeded
    # (setup.ps1, or `python -m copilot login` by hand). The token is the truth;
    # an older recorded failure is history, not status.
    if ($state.startedAt -gt 0) {
        try {
            $token = Join-Path (Get-CopilotBridgeRoot $Root) 'session\token.json'
            if (Test-Path -LiteralPath $token) {
                $tokenAt = ([DateTimeOffset](Get-Item -LiteralPath $token).LastWriteTimeUtc).ToUnixTimeSeconds()
                if ($tokenAt -gt $state.startedAt) {
                    $state.ok = $true
                    $state.message = 'signed in'
                    # Report when the evidence happened, not when the failed
                    # attempt did: the page shows this timestamp next to "signed in".
                    $state.finishedAt = $tokenAt
                }
            }
        } catch { }
    }
    return [pscustomobject]$state
}

function Clear-CopilotSession {
    # Forget the signed-in account: the cached token, the session cookies and the
    # browser profile. This is what "switch account" needs - anything less and
    # copilot.com silently resumes the previous user, which reads as "it will not
    # let me sign in as someone else".
    #
    # The profile is also machine-bound: Chromium cookies are encrypted with the
    # DPAPI key of the machine that made them, so a profile copied from another
    # computer can never sign in here. Deleting it is a repair, not just a reset.
    param([string]$Root = $PSScriptRoot)

    $session = Join-Path (Get-CopilotBridgeRoot $Root) 'session'
    $removed = @()
    foreach ($name in @('token.json', 'session_cookies.json')) {
        $path = Join-Path $session $name
        if (Test-Path -LiteralPath $path) {
            try { Remove-Item -LiteralPath $path -Force -ErrorAction Stop; $removed += $name } catch { }
        }
    }
    $profile = Join-Path $session 'profile'
    if (Test-Path -LiteralPath $profile) {
        try { Remove-Item -LiteralPath $profile -Recurse -Force -ErrorAction Stop; $removed += 'profile' } catch { }
    }
    Write-BridgeLog $Root ('copilot session cleared: ' + ($removed -join ', '))
    Write-BridgeConsole ('copilot  session cleared (' + ($removed -join ', ') + ')')
    return [object[]]$removed
}

function Get-CopilotBridgeRoot {
    param([string]$Root = $PSScriptRoot)
    return (Join-Path $Root 'bridges\copilot')
}

function Get-BridgeLogPath {
    param([string]$Root = $PSScriptRoot)
    $dir = Join-Path $Root 'jobs'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return (Join-Path $dir 'bridge.log')
}

function Write-BridgeLog {
    param([string]$Root, [string]$Message)

    try {
        $path = Get-BridgeLogPath $Root
        $line = '{0}  {1}' -f (Get-Date).ToString('s'), $Message
        if (Get-Command Write-RotatingLog -CommandType Function -ErrorAction SilentlyContinue) {
            Write-RotatingLog -Path $path -Text $line -MaxBytes 2MB -Keep 3
        } else {
            [System.IO.File]::AppendAllText($path, $line + [Environment]::NewLine)
        }
    } catch { }
}

function Write-BridgeConsole {
    # Bridge lifecycle on the terminal. Level 1 (info) is enough: a start, a
    # stop, and a failure are the three things you want to see scroll past.
    param([string]$Text)

    $level = 1
    $raw = $env:POWERAGENT_CONSOLE_LEVEL
    if ($raw) {
        $n = 0
        if ([int]::TryParse($raw, [ref]$n)) { $level = $n }
    }
    if ($level -lt 1) { return }
    try { [Console]::WriteLine(('{0}  {1}' -f (Get-Date).ToString('HH:mm:ss'), $Text)) } catch { }
}

function Test-BridgePort {
    # True when something is already listening. Used to refuse a second copy
    # and to tell "starting" from "up".
    param([int]$Port)

    try {
        $c = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
        return [bool]$c
    } catch {
        try {
            $t = Test-NetConnection -ComputerName '127.0.0.1' -Port $Port -InformationLevel Quiet -WarningAction SilentlyContinue
            return [bool]$t
        } catch { return $false }
    }
}

function Invoke-BridgeHttp {
    # GET a URL and return the parsed body, or $null. Never throws.
    param([string]$Url, [int]$TimeoutSec = 4)

    try {
        $r = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec $TimeoutSec -SkipHttpErrorCheck
        if ($r.StatusCode -ge 400) { return $null }
        return ($r.Content | ConvertFrom-Json)
    } catch { return $null }
}

function Get-CopilotBridgeState {
    # What the dashboard and the settings tab report: enabled, running, port,
    # and the last error. Cheap: one HTTP probe and one process lookup.
    param($S)

    $port = 8099
    try { if ($S.Copilot -and $S.Copilot.Port) { $port = [int]$S.Copilot.Port } } catch { }
    $status = [ordered]@{
        enabled    = [bool]$(if ($S.Copilot) { $S.Copilot.Enabled } else { $false })
        autoStart  = [bool]$(if ($S.Copilot) { $S.Copilot.AutoStart } else { $false })
        port       = $port
        url        = "http://127.0.0.1:$port"
        running    = $false
        models     = 0
        error      = ''
        pid        = 0
        # Which python would run it, and which browser the sign-in can open.
        # "sign in did nothing" used to be unanswerable from the dashboard.
        python     = ''
        browser    = ''
        signin     = $null
    }

    if ($S.Copilot -and $S.Copilot.ProcessId) {
        try {
            $p = Get-Process -Id ([int]$S.Copilot.ProcessId) -ErrorAction Stop
            $status.pid = [int]$p.Id
        } catch { $S.Copilot.ProcessId = 0 }
    }

    # The bridge signs itself in with a Microsoft session token, not an API key.
    # Report it, because "no session" and "not running" look identical from the
    # outside and want different fixes.
    $status['session'] = $false
    $status['sessionAt'] = 0
    $status['expiresAt'] = 0
    # Which account, roughly. The token stores an anchor of the form
    # "Oid:<oid>@<tenant>" - no email - but the tenant separates a personal
    # Microsoft account from a work/school one, and that is the difference
    # between "sign-in failed" and "this organisation does not licence Copilot".
    $status['accountKind'] = ''
    $status['tenant'] = ''
    $status['oid'] = ''
    try {
        $token = Join-Path (Get-CopilotBridgeRoot) 'session\token.json'
        if (Test-Path -LiteralPath $token) {
            $status.session = $true
            $status.sessionAt = ([DateTimeOffset](Get-Item -LiteralPath $token).LastWriteTimeUtc).ToUnixTimeSeconds()
            try {
                $t = Get-Content -LiteralPath $token -Raw | ConvertFrom-Json
                if ($t.expires_at) { $status.expiresAt = [double]$t.expires_at }
                if ($t.oid) { $status.oid = ([string]$t.oid).Substring(0, [Math]::Min(8, ([string]$t.oid).Length)) }
                $anchor = [string]$t.anchor
                if ($anchor -match '@(.+)$') {
                    $tenant = $Matches[1]
                    $status.tenant = $tenant
                    if ($tenant -eq '9188040d-6c67-4c5b-b112-36a304b66dad') { $status.accountKind = 'personal' }
                    else { $status.accountKind = 'work' }
                }
            } catch { }
        }
    } catch { }

    try { $status.python = (Resolve-BridgePython $S) } catch { }
    try {
        $info = Get-BridgeBrowserInfo
        $status.browser = $info.channel
    } catch { }
    try { $status.signin = (Read-BridgeSigninState) } catch { }

    $listening = Test-BridgePort $port
    $owners = @()
    if ($listening) { try { $owners = @(Get-BridgePortOwner $port) } catch { } }
    if ($listening -and $owners.Count) {
        $status.running = $true
        $status.pid = [int]$owners[0]
        $models = Invoke-BridgeHttp ("http://127.0.0.1:$port/v1/models")
        if ($models -and $models.data) { $status.models = @($models.data).Count }
    } elseif ($listening) {
        # Something answers on the port, but it is not the Copilot bridge.
        # Reporting it as "running" would send every Copilot call to a stranger.
        $status.running = $false
        $status.error = ("port " + $port + " is in use by another process - pick another Bridge port in Settings > Copilot")
    } elseif ($S.Copilot -and $S.Copilot.LastError) {
        $status.error = [string]$S.Copilot.LastError
    }
    return [pscustomobject]$status
}

function Update-CopilotEngineModels {
    # Fill the engine's model list from the bridge. The generic poller only
    # knows the two local engines, so without this the picker would show
    # "copilot" with no models even while the bridge is answering.
    param($S, [int]$WaitSeconds = 0)

    if (-not $S.Engines -or -not $S.Engines.ContainsKey('copilot')) { return 0 }
    $port = 8099
    try { if ($S.Copilot -and $S.Copilot.Port) { $port = [int]$S.Copilot.Port } } catch { }
    $url = "http://127.0.0.1:$port/v1/models"

    $deadline = (Get-Date).AddSeconds([Math]::Max(0, $WaitSeconds))
    $data = $null
    do {
        $data = Invoke-BridgeHttp $url 6
        if ($data -and $data.data) { break }
        if (-not $WaitSeconds) { break }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)

    if (-not $data -or -not $data.data) { return 0 }
    $list = @()
    foreach ($m in @($data.data)) {
        $id = [string]$m.id
        if (-not $id) { continue }
        $list += [pscustomobject]@{
            name      = $id
            params    = ''
            quant     = ''
            family    = 'copilot'
            size_vram = $null
            size      = $null
        }
    }

    # This module is a sibling of poweragent.psm1, so Enter-StateLock is not
    # visible here; take the same lock directly.
    [System.Threading.Monitor]::Enter($S.Lock)
    try {
        $e = $S.Engines['copilot']
        $e.installed = [object[]]$list
        $e.models = [object[]]$list
        $e.ok = $true
        $e.error = ''
    } finally { [System.Threading.Monitor]::Exit($S.Lock) }
    return $list.Count
}

function Start-CopilotBridge {
    # Start bridges\copilot\app.py in the background.
    #
    # Python: the settings value wins, else bridges\copilot\.venv\Scripts\python.exe,
    # else "python" on PATH. The vendored bridge has its own requirements, so a
    # venv beside it is the normal setup (bridges\copilot\setup.ps1 makes one).
    #
    # Start-Process with file redirection, not ProcessStartInfo: a child whose
    # stdout is a pipe must be drained on a runspace that exists, and an event
    # handler scriptblock has none. Two log files are simpler and never block.
    param($S, [string]$Root = $PSScriptRoot)

    if (-not $S.Copilot) { $S.Copilot = @{} }

    $bridgeRoot = Get-CopilotBridgeRoot $Root
    $app = Join-Path $bridgeRoot 'app.py'
    if (-not (Test-Path -LiteralPath $app)) {
        $S.Copilot.LastError = "the Copilot bridge is not installed: $app is missing"
        return $false
    }

    # Without a session the bridge does not fail - it opens a browser sign-in
    # and waits, which looks exactly like "started, never listens". Refuse here
    # and say what to do instead: the button in Settings, not a command line.
    $token = Join-Path $bridgeRoot 'session\token.json'
    if (-not (Test-Path -LiteralPath $token)) {
        $S.Copilot.LastError = 'the Copilot bridge has no Microsoft session yet: open Settings > Copilot and press "sign in" (a browser sign-in cannot be automated)'
        return $false
    }

    $port = 8099
    if ($S.Copilot.Port) { $port = [int]$S.Copilot.Port }
    if (Test-BridgePort $port) {
        # Already up (another dashboard, or a manual start). Adopt it only if it
        # is the Copilot bridge: adopting a stranger would report "running" and
        # send every Copilot call to whatever else owns the port.
        if (@(Get-BridgePortOwner $port).Count) {
            $S.Copilot.Running = $true
            $S.Copilot.LastError = ''
            return $true
        }
        $S.Copilot.Running = $false
        $S.Copilot.LastError = ("port " + $port + " is already in use by another process - pick another Bridge port in Settings > Copilot")
        return $false
    }

    $python = Resolve-BridgePython $S $Root
    if (-not $python) {
        $S.Copilot.LastError = 'no python found for the Copilot bridge: run install.ps1 -Bridge, or set the python path in Settings > Copilot'
        return $false
    }
    if ($python -ne 'python' -and -not (Test-Path -LiteralPath $python)) {
        $S.Copilot.LastError = "python not found at $python - run install.ps1 -Bridge, or set it in Settings > Copilot"
        return $false
    }

    $logDir = Join-Path $Root 'jobs'
    if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
    $outLog = Join-Path $logDir 'copilot-bridge.log'
    $errLog = Join-Path $logDir 'copilot-bridge.err.log'

    # The child inherits the environment, so set it here and put it back after.
    $oldTui = $env:COPILOT_TUI
    $oldPort = $env:PORT
    $oldHost = $env:HOST
    try {
        $env:COPILOT_TUI = '0'
        $env:PORT = [string]$port
        $env:HOST = '127.0.0.1'
        $proc = Start-Process -FilePath $python -ArgumentList ('"' + $app + '"') `
            -WorkingDirectory $bridgeRoot -WindowStyle Hidden -PassThru `
            -RedirectStandardOutput $outLog -RedirectStandardError $errLog
        $S.Copilot.ProcessId = [int]$proc.Id
        $S.Copilot.Running = $true
        $S.Copilot.LastError = ''
        Write-BridgeLog $Root ("copilot bridge started: pid $($proc.Id) on port $port with $python")
        Write-BridgeConsole ("copilot  running on port " + $port + "  pid " + $proc.Id)
        # Give it a few seconds to bind, then fill the engine's model list so
        # the picker is useful without waiting for a manual refresh.
        try { [void](Update-CopilotEngineModels $S 10) } catch { }
        return $true
    } catch {
        $S.Copilot.Running = $false
        $S.Copilot.LastError = 'could not start the Copilot bridge: ' + $_.Exception.Message
        Write-BridgeLog $Root $S.Copilot.LastError
        Write-BridgeConsole ("copilot  failed to start: " + $S.Copilot.LastError)
        return $false
    } finally {
        $env:COPILOT_TUI = $oldTui
        $env:PORT = $oldPort
        $env:HOST = $oldHost
    }
}

function Stop-CopilotBridge {
    param($S, [string]$Root = $PSScriptRoot)

    if (-not $S.Copilot) { return $false }
    $pid_ = [int]$S.Copilot.ProcessId
    if ($pid_ -gt 0) {
        try { Stop-Process -Id $pid_ -Force -ErrorAction Stop } catch { }
        Write-BridgeLog $Root ("copilot bridge stopped: pid $pid_")
        Write-BridgeConsole ("copilot  stopped  pid " + $pid_)
    }
    $S.Copilot.ProcessId = 0
    $S.Copilot.Running = $false
    return $true
}

function Get-BridgePortOwner {
    # The pid(s) listening on a port whose command line is the Copilot bridge.
    # One predicate for both jobs below: adopting a bridge this process did not
    # start, and stopping one safely. A stranger on the port never matches.
    param([int]$Port)

    $out = @()
    try {
        $pids = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty OwningProcess -Unique)
    } catch { return @() }
    foreach ($procId in $pids) {
        try {
            $p = Get-CimInstance Win32_Process -Filter ("ProcessId=$procId") -ErrorAction Stop
            $cmd = [string]$p.CommandLine
            if ($cmd -match '(?i)copilot' -and $cmd -match '(?i)app\.py|bridges') { $out += $procId }
        } catch { }
    }
    return @($out)
}

function Stop-BridgeOnPort {
    # The tracked pid is only one way a bridge is running: start-copilot.bat, an
    # earlier dashboard, or a manual `python app.py` can own the port.
    param([int]$Port)

    $stopped = $false
    foreach ($procId in @(Get-BridgePortOwner $Port)) {
        try {
            Stop-Process -Id $procId -Force -ErrorAction Stop
            $stopped = $true
        } catch { }
    }
    return $stopped
}

function Register-CopilotEngine {
    # Make the bridge visible as an OpenAI-compatible engine, so the model
    # picker, the agent and the proxy all work without a special case. No API
    # key: it is a loopback server that does the auth itself.
    param($S, [string]$Root = $PSScriptRoot)

    if (-not $S.Copilot -or -not $S.Copilot.Enabled) { return $false }
    $port = 8099
    if ($S.Copilot.Port) { $port = [int]$S.Copilot.Port }
    $url = "http://127.0.0.1:$port/v1"

    [System.Threading.Monitor]::Enter($S.Lock)
    try {
        $existing = $S.Engines['copilot']
        if ($existing) {
            $existing.host = $url
            $existing.kind = 'openai'
            $existing.label = 'Copilot'
        } else {
            $S.Engines['copilot'] = @{
                label     = 'Copilot'
                host      = $url
                kind      = 'openai'
                apiKey    = ''
                ok        = $false
                version   = ''
                error     = ''
                models    = [object[]]@()
                installed = [object[]]@()
            }
        }
        $S.EnginesAt = 0.0
    } finally { [System.Threading.Monitor]::Exit($S.Lock) }
    return $true
}

Export-ModuleMember -Function @(
    'Get-CopilotBridgeRoot', 'Get-CopilotBridgeState', 'Start-CopilotBridge',
    'Stop-CopilotBridge', 'Stop-BridgeOnPort', 'Register-CopilotEngine', 'Test-BridgePort', 'Write-BridgeLog',
    'Update-CopilotEngineModels', 'Resolve-BridgePython', 'Get-BridgeBrowserInfo',
    'Read-BridgeSigninState', 'Clear-CopilotSession'
)
