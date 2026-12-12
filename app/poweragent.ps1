#Requires -Version 7.0
<#
.SYNOPSIS
    Real-time dashboard for a local Ollama server, written in PowerShell.

.DESCRIPTION
    Serves a single-page dashboard (ui.html) on http://127.0.0.1:7795 and also
    acts as a transparent proxy for /api/* and /v1/*, so the dashboard can show
    the current prompt, thinking and output text as it is generated.

    Metrics come from the ollama server log, nvidia-smi, Win32 performance
    counters and a few /api calls. Nothing is written to Ollama.

.PARAMETER Port
    Dashboard port. Default 7795, so it can run beside the older monitors (the
    Python one on 7788 and the PowerShell one on 7790) without any of them
    needing to be reconfigured. If that port is busy the app walks up to the
    next free one and prints which it used.

.PARAMETER StrictPort
    Fail if the requested port is busy, instead of choosing the next free one.
    Used by test-agent.ps1, which wants a predictable URL.

.PARAMETER BindAddress
    Interface to listen on. Default 127.0.0.1. Use 0.0.0.0 to share on the LAN
    (needs a one-off admin URL reservation: netsh http add urlacl ...).

.PARAMETER Open
    Open the dashboard in the default browser after starting.

.PARAMETER Ollama
    Ollama base URL. Default: $env:OLLAMA_HOST, else http://127.0.0.1:11434.

.PARAMETER Log
    Path to the ollama server.log. Default: $env:LOCALAPPDATA\Ollama\server.log.

.PARAMETER MaxRunspaces
    Ceiling on concurrent request handlers. Every open dashboard tab keeps one
    runspace busy for the life of its /events stream, so this needs headroom.

.EXAMPLE
    pwsh -File .\poweragent.ps1

.EXAMPLE
    pwsh -File .\poweragent.ps1 -Port 7796 -Open
#>
[CmdletBinding()]
param(
    [int]$Port = 7795,
    [string]$BindAddress = '127.0.0.1',
    [switch]$Open,
    [string]$Ollama = $env:OLLAMA_HOST,
    [string]$Log = $env:OLLAMA_LOG,
    [int]$MaxRunspaces = 32,
    [switch]$Auth,
    [string]$Token = '',
    [switch]$StrictPort,
    [switch]$VerboseLog
)

$ErrorActionPreference = 'Stop'
# Remembered before the loop below walks upwards looking for a free port.
$script:RequestedPort = $Port

# V2: Linux compatibility shims must load before the modules that use them.
$compatPath = Join-Path $PSScriptRoot 'linux-compat.psm1'
if (Test-Path -LiteralPath $compatPath) {
    Import-Module $compatPath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

$modulePath = Join-Path $PSScriptRoot 'poweragent.psm1'
if (-not (Test-Path -LiteralPath $modulePath)) {
    Write-Host " poweragent.psm1 is missing next to this script." -ForegroundColor Red
    exit 1
}
Import-Module $modulePath -Force -WarningAction SilentlyContinue

# The entry script writes its own log, so it needs the rotating writer directly
# (a module's imports are not re-exported to its caller).
$logsModulePath = Join-Path $PSScriptRoot 'logs.psm1'
if (Test-Path -LiteralPath $logsModulePath) {
    Import-Module $logsModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

# Server-side diagnostics. Handlers run in separate runspaces, where Write-Host
# goes nowhere useful, so anything that fails is appended here as well.
$handlerLog = Join-Path $env:TEMP 'ollamamonitor.log'

function Write-MonitorLog {
    param([string]$Message)
    try {
        $line = '{0}  {1}' -f (Get-Date).ToString('HH:mm:ss'), $Message
        # Same rotation as the audit log: this file is the only record of a
        # handler that threw, and it used to grow forever in %TEMP%.
        Write-RotatingLog -Path $handlerLog -Text $line -MaxBytes 5MB -Keep 3
    } catch { }
}

if (-not $Ollama) { $Ollama = 'http://127.0.0.1:11434' }
$ollamaHost = ConvertTo-OllamaHost $Ollama
if (-not $Log) { $Log = Get-DefaultLogPath }

$S = New-MonitorState -LogPath $Log -OllamaHost $ollamaHost
# The page compares this on every tick. Without it an open tab keeps running the
# UI it loaded, so a deploy looks like "the change did not happen" until a hard
# refresh. A change shows a Reload button instead.
try { $S.UiStamp = [string](Get-Item -LiteralPath (Join-Path $PSScriptRoot 'ui.html')).LastWriteTimeUtc.Ticks } catch { $S.UiStamp = '' }
# The agent's terminal tools talk to this server over loopback, so the port has to
# be discoverable from a job runspace: one small file, rewritten on every start.
# POWERAGENT_PORT_FILE lets the self-test point this at its own temp folder -
# without it, running the tests on :7791 rewrote the LIVE instance's port file and
# every terminal/mud tool then dialled the dead scratch port.
try {
    $portFile = Join-Path $PSScriptRoot 'jobs\server.port'
    if ($env:POWERAGENT_PORT_FILE) { $portFile = [string]$env:POWERAGENT_PORT_FILE }
    [System.IO.File]::WriteAllText($portFile, ([string]$Port), (New-Object System.Text.UTF8Encoding($false)))

    # Who is this process? Two sessions share one listener, and when somebody
    # bounces it the other one needs to know what happened without reading the
    # process table. Rewritten on every start, never read by the server itself.
    try {
        $who = [pscustomobject]@{
            pid     = $PID
            port    = [int]$Port
            started = (Get-Date).ToString('o')
            startedLocal = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            entry   = $PSCommandPath
            parent  = $(try { (Get-CimInstance Win32_Process -Filter ("ProcessId=$PID")).ParentProcessId } catch { 0 })
            user    = [string]$env:USERNAME
            host    = [string]$env:COMPUTERNAME
            psver   = [string]$PSVersionTable.PSVersion
        } | ConvertTo-Json -Compress
        $whoFile = Join-Path (Split-Path -Parent $portFile) 'server.json'
        [System.IO.File]::WriteAllText($whoFile, [string]$who, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
} catch { }
$S.ModulePath = $modulePath

# The agent half: job store, tool policy and approval gate. The workspace is
# the only place its file tools can reach.
$agentModulePath = Join-Path $PSScriptRoot 'agent-core.psm1'
$workspaceDir = Join-Path $PSScriptRoot 'workspace'
$agentState = $null
$agentLine = 'agent     : not available (agent-core.psm1 missing)'
if (Test-Path -LiteralPath $agentModulePath) {
    Import-Module $agentModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
    $agentState = New-AgentState -Root $PSScriptRoot -Workspace $workspaceDir ${env:POWERAGENT_JOBS_DIR}
    # The agent needs to read its settings from inside a
    # runspace. A holder that shares the config hashtable, not the whole state:
    # no cycle, and Set-ConfigValues mutates the same object in place.
    $agentState.Settings = [pscustomobject]@{ Config = $S.Config; Engines = $S.Engines }
    # The monitor state, so a run's own model calls can be counted. The agent calls
    # the engine directly (not through this app's /v1 proxy), which is why the LLM
    # tab used to show an empty page while runs were burning tokens: only the
    # proxy was instrumented. Same object, no copy, no cycle in the JSON views.
    $agentState.Monitor = $S
    $S.Agent = $agentState
    $S.AgentModulePath = $agentModulePath

    # The run list comes from the SQLite store, not from loading every transcript.
    # Repair-JobIndex creates the rows that are missing, marks runs a killed
    # process left "running" as stopped, and drops rows whose file is gone.
    $restored = 0
    try { $restored = Repair-JobIndex $agentState } catch { }
    try { [void](Import-AgentPlugins $agentState) } catch { }

    # Settings must be applied, not just written: this call was missing, so
    # yolo / watch / hosts / profile silently reset on every restart.
    try { [void](Import-MonitorSettings $S) } catch { }

    # Auto-detected features. Enabling one imports its code and adds its tools,
    # so this must run after settings (which hold the toggles).
    try { [void](Import-EnabledFeatures $S) } catch { }

    # A module that owns a child process (the TLS proxy) asks for a boot start
    # with "startFunction": in its manifest. Generic on purpose: the next
    # app-store app should not have to edit this file.
    try {
        # features.psm1 is only imported inside Import-EnabledFeatures' scope,
        # so Get-FeatureManifests/Get-FeatureEnabled were not visible here and
        # the whole boot loop failed silently. Import it in this scope.
        Import-Module (Join-Path $PSScriptRoot 'features.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue
        foreach ($fm in @(Get-FeatureManifests)) {
            if (-not $fm.startFunction) { continue }
            if (-not (Get-FeatureEnabled $S $fm)) { Write-Host ('   boot skip disabled: ' + $fm.name) -ForegroundColor DarkGray; continue }
            $fmod = Get-Module -Name $fm.name -ErrorAction SilentlyContinue | Select-Object -Last 1
            if (-not $fmod -and $fm.modulePath -and (Test-Path -LiteralPath $fm.modulePath)) {
                # Store apps are not imported until first use, so their boot
                # hook never ran (AgentLink discovery, Curiosity watcher).
                try { $fmod = Import-Module $fm.modulePath -Force -DisableNameChecking -PassThru -ErrorAction Stop } catch { }
            }
            if (-not $fmod) { Write-Host ('   boot skip no module: ' + $fm.name) -ForegroundColor Yellow; continue }
            try {
                & $fmod { param($state, $fn) & (Get-Command $fn -ErrorAction Stop) $state } $S $fm.startFunction | Out-Null
                Write-Host ('   boot: ' + $fm.name + ' ' + $fm.startFunction) -ForegroundColor DarkGray
            } catch {
                Write-Host ('   boot FAILED: ' + $fm.name + ' ' + $fm.startFunction + ' - ' + $_.Exception.Message) -ForegroundColor Yellow
            }
        }
    } catch {
        Write-Host ('   boot loop FAILED: ' + $_.Exception.Message) -ForegroundColor Yellow
    }
    # An app that owns state outside its folder (a routine, a sidecar) reconciles
    # it at boot with "syncFunction": this is what makes a fresh install create
    # its own routine instead of shipping a schedules.json somebody has to edit.
    try { [void](Invoke-FeatureSync $S) } catch { }
    # Python apps are child processes, so they start after the toggles are read
    # and stop in the shutdown block below. An app whose dependencies are missing
    # is skipped with a log line rather than installed behind the operator's back.
    try {
        $pyStarted = @(Start-EnabledPythonApps $S)
        foreach ($p in $pyStarted) { if ($p.ok) { Write-Host ('   python app: ' + $p.name + ' on ' + $p.port) -ForegroundColor DarkGray } }
        # The feature import above ran before the apps were up, so a papy app's
        # GET /tools could not be read and its tools were missing from the list. One
        # more pass now that they are answering: cheap (the schemas are cached), and
        # it is the difference between a ported app having tools and appearing to
        # have lost them.
        if (@($pyStarted | Where-Object { $_.ok }).Count) {
            try { [void](Import-EnabledFeatures $S) } catch { }
        }
    } catch {
        # A silent catch here would hide the only clue that an app did not start.
        try { Write-FeatureLog ('python apps: ' + $_.Exception.Message) } catch { }
    }
    $agentLine = 'agent     : workspace ' + $workspaceDir +
        $(if ($restored -gt 0) { "  ($restored run(s) restored)" } else { '' })
}

# How much reaches the terminal. The setting is the normal control; -VerboseLog
# forces debug for one run, which is what you want when something is wrong and
# you have not opened Settings yet.
$consoleLevel = 1
try {
    # Read the value directly: the settings hashtable is right here, and this
    # script is outside the module that owns Get-ConfigValue.
    #
    # Set the variable the logger reads rather than calling Set-ConsoleLevel.
    # Importing agent-core (which imports logs.psm1 with -Force) unbinds that
    # module's functions from THIS scope - proven with a two-line test, and the
    # reason a "not recognized" error appeared at startup.
    $wanted = 'info'
    if ($S.Config -and $S.Config.ContainsKey('logs.console')) { $wanted = [string]$S.Config['logs.console'] }
    if ($VerboseLog) { $wanted = 'debug' }
    switch ($wanted) {
        'quiet' { $consoleLevel = 0 }
        'debug' { $consoleLevel = 2 }
        default { $consoleLevel = 1 }
    }
    $env:POWERAGENT_CONSOLE_LEVEL = [string]$consoleLevel
} catch { }

# ---- auth --------------------------------------------------------------
# Loopback stays open unless -Auth is passed. Anything else requires a token,
# because this exposes an unguarded shell.
$loopback = $BindAddress -in @('127.0.0.1', 'localhost', '::1')
if ($Token) { $S.Token = $Token }
$S.AuthRequired = (-not $loopback) -or [bool]$Auth
# Recorded so Settings > Security can say what this instance is bound to instead
# of showing a blank (the property was read there but never set).
$S.BindAddress = [string]$BindAddress
if ($S.AuthRequired -and -not $S.Token) {
    $S.Token = [guid]::NewGuid().ToString('N').Substring(0, 16)
    try { Save-MonitorSettings $S } catch { }
}

# First reads so the first page load is already populated.
try { Update-OllamaVersion $S } catch { }
try { Update-OllamaTags $S } catch { }
try { Update-OllamaPs $S } catch { }

$gpuLine = 'no GPU data (nvidia-smi not found)'
try {
    $found = @(Get-NvidiaSample)
    if ($found.Count -gt 0) {
        $gpuLine = ('{0} · {1:N0} MiB' -f $found[0].name, $found[0].mem_total)
    }
} catch { }

# One pool for the two background loops and all request handlers, so a long
# streamed completion never blocks the dashboard.
#
# No InitialSessionState: this build has no CreateRunspacePool(min, max, iss)
# overload, and seeding modules through an ISS is the fragile part anyway. Every
# unit of work instead imports the module inside its own runspace, guarded by
# Get-Command, so resolution can never differ per runspace.
$pool = [runspacefactory]::CreateRunspacePool(4, [math]::Max(8, $MaxRunspaces))
$pool.Open()
$S.Pool = $pool

# Prove, before serving anything, that a pool runspace can both resolve the
# handler and bind its parameters. A handler that cannot does not error in the
# accept loop - it dies quietly inside the pool and the client waits forever,
# which is exactly how the first version of this script appeared to hang.
$probe = [powershell]::Create()
$probe.RunspacePool = $pool
[void]$probe.AddScript({
    param($ModulePath)
    if (-not (Get-Command Invoke-HttpRequest -CommandType Function -ErrorAction SilentlyContinue)) {
        Import-Module -Name $ModulePath -Force -ErrorAction Stop
    }
    $cmd = Get-Command Invoke-HttpRequest -CommandType Function -ErrorAction Stop
    [pscustomobject]@{
        Name       = $cmd.Name
        Source     = $cmd.Source
        HasContext = $cmd.Parameters.ContainsKey('Context')
        HasState   = $cmd.Parameters.ContainsKey('State')
    }
}, $true).AddArgument($modulePath)

$probeResult = $null
try {
    $probeOutput = $probe.Invoke()
    if ($probeOutput -and $probeOutput.Count -gt 0) { $probeResult = $probeOutput[0] }
} catch {
    Write-Host ''
    Write-Host ' runspace probe failed' -ForegroundColor Red
    Write-Host ('   ' + $_.Exception.Message) -ForegroundColor DarkGray
} finally {
    try { $probe.Dispose() } catch { }
}

if (-not $probeResult -or -not $probeResult.HasContext -or -not $probeResult.HasState) {
    Write-Host ''
    if (-not $probeResult) {
        Write-Host ' Invoke-HttpRequest is not reachable inside the runspace pool.' -ForegroundColor Red
    } else {
        Write-Host ' Invoke-HttpRequest does not accept -Context / -State.' -ForegroundColor Red
        Write-Host ('   found parameters: ' + (($probeResult | Out-String).Trim())) -ForegroundColor DarkGray
    }
    Write-Host ' Every request would be accepted and never answered, so the monitor is' -ForegroundColor Red
    Write-Host ' refusing to start. Keep poweragent.ps1, poweragent.psm1 and' -ForegroundColor Red
    Write-Host ' ui.html together in the same folder, from the same download.' -ForegroundColor Red
    Write-MonitorLog 'startup aborted: handler probe failed'
    try { $pool.Close() } catch { }
    try { $pool.Dispose() } catch { }
    exit 1
}

# What each background loop runs. Same import guard as the request handlers, so
# a pool runspace never depends on the launching session having imported
# anything.
$workerScript = {
    param($ModulePath, $Command, $State, $LogPath)

    function Write-WorkerLog {
        param([string]$Text)
        try {
            [System.IO.File]::AppendAllText($LogPath,
                ('{0}  {1}{2}' -f (Get-Date).ToString('HH:mm:ss'), $Text, [Environment]::NewLine))
        } catch { }
    }

    try {
        Import-Module -Name $ModulePath -Force -ErrorAction Stop
        & $Command -S $State
    } catch {
        Write-WorkerLog ($Command + ' stopped: ' + $_.Exception.Message)
    }
}

$workers = @()
foreach ($workerCommand in @('Start-SamplerLoop', 'Start-LogTailLoop')) {
    $worker = [powershell]::Create()
    $worker.RunspacePool = $pool
    [void]$worker.AddScript($workerScript, $true).
        AddArgument($modulePath).
        AddArgument($workerCommand).
        AddArgument($S).
        AddArgument($handlerLog)
    $handle = $worker.BeginInvoke()
    $workers += @{ PowerShell = $worker; Handle = $handle; Name = $workerCommand }
}

$prefixHost = $BindAddress
if ($prefixHost -in @('0.0.0.0', '*', '+', '')) { $prefixHost = '+' }

$listener = [System.Net.HttpListener]::new()
$started = $false

# A second copy of the app must never sit there refusing to start because an
# older one owns the port. Try the requested port, then walk upwards. -StrictPort
# keeps the old behaviour for scripts and for test-agent.ps1.
foreach ($tryPort in @($Port) + @(if (-not $StrictPort) { ($Port + 1)..($Port + 20) } else { @() })) {
    $Port = $tryPort
    $prefix = 'http://{0}:{1}/' -f $prefixHost, $Port
    $url = 'http://{0}:{1}' -f $(if ($prefixHost -eq '+') { '127.0.0.1' } else { $prefixHost }), $Port
    $listener = [System.Net.HttpListener]::new()
    $listener.Prefixes.Add($prefix)
    try {
        $listener.Start()
        $started = $true
        break
    } catch {
        $lastError = $_
        try { $listener.Close() } catch { }
    }
}

if (-not $started) {
    Write-Host ''
    Write-Host " cannot listen on $prefix" -ForegroundColor Red
    Write-Host "   $($lastError.Exception.Message)" -ForegroundColor DarkGray
    if ($prefixHost -eq '+' -and $IsWindows) {
        Write-Host ''
        Write-Host ' Listening on all interfaces needs a one-off URL reservation (as admin):' -ForegroundColor Yellow
        Write-Host "   netsh http add urlacl url=http://+:$Port/ user=$env:USERNAME" -ForegroundColor Yellow
    } elseif ($lastError.Exception.Message -match 'denied|in use|conflict') {
        Write-Host ' Tried ports ' + $Port + ' upwards; all were taken or blocked.' -ForegroundColor Yellow
        Write-Host ' Close the other copy, or pass -Port <number>.' -ForegroundColor Yellow
    }
    foreach ($worker in $workers) { try { $worker.PowerShell.Stop() } catch { } }
    try { $pool.Close() } catch { }
    try { $pool.Dispose() } catch { }
    try { $listener.Close() } catch { }
    exit 1
}
if ($Port -ne $script:RequestedPort) {
    Write-Host "  port $($script:RequestedPort) was busy; using $Port" -ForegroundColor Yellow
    # The port file was written before the bind, with the port we *asked* for.
    # Anything that reads it (the terminal tools, spawn_agents, test-agent) would
    # dial a port nobody is listening on, so restate it now that we know.
    try {
        $portFile = Join-Path $PSScriptRoot 'jobs\server.port'
        if ($env:POWERAGENT_PORT_FILE) { $portFile = [string]$env:POWERAGENT_PORT_FILE }
        [System.IO.File]::WriteAllText($portFile, ([string]$Port), (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

Write-Host ''
Write-Host (' ' + ('-' * 68)) -ForegroundColor DarkGray
Write-Host '  POWERAGENT' -ForegroundColor Cyan
Write-Host (' ' + ('-' * 68)) -ForegroundColor DarkGray
Write-Host ('  dashboard : ' + $url) -ForegroundColor White
if ($S.AuthRequired) {
    Write-Host ('  auth      : ON — token ' + $S.Token) -ForegroundColor Yellow
    Write-Host '              open the dashboard, it will ask for that token once' -ForegroundColor DarkGray
} else {
    Write-Host '  auth      : off (loopback only)' -ForegroundColor DarkGray
}
Write-Host ('  ollama    : ' + $ollamaHost + '  (' + $(if ($S.OllamaOk) { $S.Version } else { 'unreachable' }) + ')')
Write-Host ('  log       : ' + $Log + $(if ($S.LogPresent) { '' } else { '  [MISSING]' }))
Write-Host ('  gpu       : ' + $gpuLine)
Write-Host ('  ' + $agentLine) -ForegroundColor DarkGray
Write-Host (' ' + ('-' * 68)) -ForegroundColor DarkGray
Write-Host '  Point a client at the dashboard to see live prompt/output text:'
Write-Host ('    native      OLLAMA_HOST=' + $url)
Write-Host ('    openai      ' + $url + '/v1')
Write-Host '  Traffic sent straight to 11434 still fills every counter and chart,'
Write-Host '  it just cannot show text.  Ctrl+C stops the monitor.'
Write-Host ('  handler log : ' + $handlerLog) -ForegroundColor DarkGray
Write-Host ''

if ($Open) {
    try { Start-Process $url } catch { }
}

# What every request handler runspace executes. The module is imported inside
# the runspace if it is not already there, so correctness does not depend on
# InitialSessionState having done it, and every exit path ends the response.
$dispatchScript = {
    param($Context, $State, $ModulePath, $LogPath, $ConsoleLevel)

    $ctx = $Context
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $reqMethod = ''
    $reqPath = ''
    try { $reqMethod = [string]$ctx.Request.HttpMethod; $reqPath = [string]$ctx.Request.Url.AbsolutePath } catch { }

    function Write-HandlerLog {
        param([string]$Text)
        try {
            [System.IO.File]::AppendAllText($LogPath,
                ('{0}  {1}{2}' -f (Get-Date).ToString('HH:mm:ss'), $Text, [Environment]::NewLine))
        } catch { }
    }

    function Write-RequestLine {
        # One line per request at debug, so the terminal shows what the page is
        # doing without opening a log. Handlers live in other runspaces, where
        # Write-Host is lost, so this writes to the process console directly.
        param([int]$Status, [bool]$Failed)
        try {
            $ms = [int]$clock.ElapsedMilliseconds
            if (-not $Failed -and $ConsoleLevel -lt 2) { return }
            [Console]::WriteLine(('{0}  {1,-6} {2,-44} {3,6}ms  {4}{5}' -f
                (Get-Date).ToString('HH:mm:ss'), $reqMethod, $reqPath, $ms,
                $(if ($Status -gt 0) { $Status } else { '-' }),
                $(if ($Failed) { '  FAILED' } else { '' })))
        } catch { }
    }

    $logged = $false
    try {
        if (-not (Get-Command Invoke-HttpRequest -CommandType Function -ErrorAction SilentlyContinue)) {
            Import-Module -Name $ModulePath -Force -ErrorAction Stop
        }
        Invoke-HttpRequest -Context $Context -State $State
    } catch {
        Write-HandlerLog ('handler failed on ' + $ctx.Request.Url.AbsolutePath + ': ' + $_.Exception.Message)
        if ($_.ScriptStackTrace) { Write-HandlerLog ('  ' + $_.ScriptStackTrace) }
        try {
            $bytes = [System.Text.Encoding]::UTF8.GetBytes('handler failed: ' + $_.Exception.Message)
            $ctx.Response.StatusCode = 500
            $ctx.Response.ContentType = 'text/plain; charset=utf-8'
            $ctx.Response.ContentLength64 = $bytes.Length
            $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
        } catch {
            # headers already on the wire - reset the socket rather than hang
            try { $ctx.Response.Abort() } catch { }
            Write-RequestLine 500 $true
            $logged = $true
            return
        }
        Write-RequestLine 500 $true
        $logged = $true
    } finally {
        if (-not $logged) {
            $status = 0
            try { $status = [int]$ctx.Response.StatusCode } catch { }
            Write-RequestLine $status $false
        }
        try { $ctx.Response.Close() } catch { }
    }
}

# A wedged handler must not hold a runspace for ever. /events is exempt: it is
# a stream that stays open on purpose, and aborting it only costs the browser
# one automatic reconnect.
$handlerTimeoutSec = 1800

$pending = [System.Collections.Generic.List[object]]::new()

function Invoke-Reap {
    param([System.Collections.Generic.List[object]]$Queue)

    for ($i = $Queue.Count - 1; $i -ge 0; $i--) {
        $entry = $Queue[$i]

        if ($entry.Handle.IsCompleted) {
            try { [void]$entry.PowerShell.EndInvoke($entry.Handle) }
            catch { Write-MonitorLog ('handler threw on ' + $entry.Path + ': ' + $_.Exception.Message) }
            try { $entry.PowerShell.Dispose() } catch { }
            $Queue.RemoveAt($i)
            continue
        }

        if ($entry.Path -ne '/events' -and
            (([datetime]::UtcNow - $entry.Started).TotalSeconds -gt $handlerTimeoutSec)) {
            Write-MonitorLog ('handler timeout after {0}s on {1} - aborting' -f $handlerTimeoutSec, $entry.Path)
            try { $entry.Context.Response.Abort() } catch { }
            try { $entry.PowerShell.Stop() } catch { }
            try { $entry.PowerShell.Dispose() } catch { }
            $Queue.RemoveAt($i)
        }
    }
}

Write-MonitorLog ('monitor started on ' + $url)

try {
    while ($true) {
        # One client abandoning a request can fault the wait. That is one client
        # leaving, not a reason to take every other session down with it, so a
        # listener-level fault is retried instead of unwinding the loop. Before
        # this, a single aborted connection exited the accept loop, the finally
        # block closed the listener, and the process ended: the dashboard looked
        # alive (the pwsh process existed) but nothing was listening until the
        # watcher restarted it up to a minute later. The tablet saw 502s.
        try {
            # Wait on the accept task in short slices so finished handlers are
            # reaped while the dashboard is idle, and Ctrl+C stays responsive.
            $task = $listener.GetContextAsync()
            while (-not $task.Wait(400)) { Invoke-Reap $pending }
            $ctx = $task.GetAwaiter().GetResult()
        } catch [System.Management.Automation.PipelineStoppedException] {
            throw
        } catch {
            $fault = $_.Exception
            if ($fault -is [System.AggregateException] -and $fault.InnerException) {
                $fault = $fault.InnerException
            }
            if ($fault -is [System.Net.HttpListenerException]) {
                Write-MonitorLog ('accept: ' + $fault.Message + ' - continuing')
                Start-Sleep -Milliseconds 50
                continue
            }
            # Anything else means the listener itself is unusable: rethrow so
            # the finally block does its shutdown honestly.
            throw
        }

        $handler = [powershell]::Create()
        $handler.RunspacePool = $pool
        [void]$handler.AddScript($dispatchScript, $true).
            AddArgument($ctx).
            AddArgument($S).
            AddArgument($modulePath).
            AddArgument($handlerLog).
            AddArgument($consoleLevel)

        try {
            $handle = $handler.BeginInvoke()
            $pending.Add([pscustomobject]@{
                PowerShell = $handler
                Handle     = $handle
                Context    = $ctx
                Path       = $ctx.Request.Url.AbsolutePath
                Started    = [datetime]::UtcNow
            })
        } catch {
            # The pool refused the work: answer here, on the accept thread, so
            # the client gets a 500 instead of waiting for a response forever.
            Write-MonitorLog ('dispatch failed: ' + $_.Exception.Message)
            try {
                $raw = [System.Text.Encoding]::UTF8.GetBytes('{"error":"request dispatch failed"}')
                $ctx.Response.StatusCode = 500
                $ctx.Response.ContentType = 'application/json; charset=utf-8'
                $ctx.Response.ContentLength64 = $raw.Length
                $ctx.Response.OutputStream.Write($raw, 0, $raw.Length)
            } catch {
                try { $ctx.Response.Abort() } catch { }
            } finally {
                try { $ctx.Response.Close() } catch { }
            }
            try { $handler.Dispose() } catch { }
        }

        Invoke-Reap $pending
    }
} catch [System.Management.Automation.PipelineStoppedException] {
    # Ctrl+C
} catch {
    if ($_.Exception -isnot [System.Net.HttpListenerException]) {
        Write-MonitorLog ('server error: ' + $_.Exception.Message)
    }
} finally {
    try { $listener.Stop() } catch { }
    try { $listener.Close() } catch { }

    foreach ($entry in $pending) {
        # Never EndInvoke here: an open /events stream would block shutdown
        # for ever. Abort the response, then stop the pipeline.
        try { $entry.Context.Response.Abort() } catch { }
        try { $entry.PowerShell.Stop() } catch { }
        try { $entry.PowerShell.Dispose() } catch { }
    }
    $pending.Clear()

    foreach ($worker in $workers) {
        try { $worker.PowerShell.Stop() } catch { }
        try { $worker.PowerShell.Dispose() } catch { }
    }

    try { $pool.Close() } catch { }
    try { $pool.Dispose() } catch { }

    # Children started by this process are this process's responsibility. A
    # bridge left running after the dashboard exits is a stray listener that
    # the next start has to work around.
    try { [void](Stop-CopilotBridge $S $PSScriptRoot) } catch { }

    # Python apps are children of this process for the same reason: one left
    # running would hold its port and answer with stale code next time.
    try { [void](Stop-EnabledPythonApps $S) } catch { }

    # Same rule for the agent's browser: state.json names a pid only when this
    # app started that Edge, so closing it here cannot kill someone else's.
    try {
        $browserState = Join-Path $PSScriptRoot 'workspace\.browser\state.json'
        if (Test-Path -LiteralPath $browserState) {
            $bs = Get-Content -LiteralPath $browserState -Raw | ConvertFrom-Json
            if ($bs -and $bs.pid) { Stop-Process -Id ([int]$bs.pid) -Force -ErrorAction SilentlyContinue }
            Remove-Item -LiteralPath $browserState -Force -ErrorAction SilentlyContinue
        }
    } catch { }

    Write-MonitorLog 'monitor stopped'
    Write-Host ' monitor stopped.' -ForegroundColor DarkGray
}
