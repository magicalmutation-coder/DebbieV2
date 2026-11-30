# python-apps.psm1
#
# A Python app is a module folder with a manifest that says so:
#
#   modules\dawn\module.json   { "runtime": "python", "entry": "app.py",
#                                "health": "/api/health", "pane": true }
#   modules\dawn\app.py        the app
#   modules\dawn\requirements.txt   optional third-party packages
#
# The dashboard runs it as a managed child on loopback, proxies it under
# /api/py/<name>/ so the authenticated origin, cookies, HTTPS and Tailscale all
# keep working, and stops it when the dashboard stops. Nothing here invents a
# second lifecycle: the shape is copied from bridges.psm1 (pid file, log, port
# probe, health poll) and modules\whatsapp (venv, stale-listener clearing).
#
# Two interpreters, deliberately:
#   * vendor\python (3.13, no pip, no venv) runs a stdlib-only app with zero
#     install steps. A visualiser that only reads JSON belongs here.
#   * a real Python with venv+pip (the Store build, or Programs\Python) hosts a
#     .venv inside the app folder for anything with requirements.txt. The
#     install is an explicit button, never a silent network call at boot.

$script:PyAppRoot = $PSScriptRoot
$script:PyAppPortBase = 18100
$script:PyAppError = ''

# A module sees only the commands imported into its own session state, so a
# global Import-Module elsewhere is not enough: without this, Get-FeatureManifests
# and Test-BridgePort are "not recognized" here and every app silently looks
# absent. No -Force: these are already loaded by bootstrap and re-executing them
# would reset their state.
foreach ($dep in @('features.psm1', 'bridges.psm1', 'logs.psm1', 'http.psm1')) {
    $depPath = Join-Path $PSScriptRoot $dep
    if (Test-Path -LiteralPath $depPath) {
        try { Import-Module $depPath -DisableNameChecking -WarningAction SilentlyContinue } catch { }
    }
}

function Get-PyJobsDir {
    # The dashboard's jobs folder: run index, transcripts, and app data (PAPY_DATA).
    # POWERAGENT_JOBS_DIR is the one isolation knob; reading it here as well as in
    # the server means an isolated instance does not write into the live folder's
    # app data either (a second watchtower polling and posting to the live ticker
    # was the visible symptom).
    $dir = [string]$env:POWERAGENT_JOBS_DIR
    if (-not $dir) { $dir = Join-Path $script:PyAppRoot 'jobs' }
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return $dir
}

function Get-PyAppsDir {
    # Port, pid, log and state files live here, so whoever owns this folder owns the
    # apps. It used to be the repo's jobs\apps unconditionally, and the self-test
    # instance - which isolates its run index with POWERAGENT_JOBS_DIR - therefore
    # adopted the live server's nine apps: it boot-scanned, killed and restarted each
    # one, rewrote every pid/port file, and left its own lines in the live app logs
    # (2026-11-29, 17:21). Deriving the folder from the same isolation knob means an
    # isolated instance starts its own copies on free ports instead.
    # POWERAGENT_APPS_DIR overrides both, for a caller that wants one without the other.
    $dir = [string]$env:POWERAGENT_APPS_DIR
    if (-not $dir) { $dir = Join-Path (Get-PyJobsDir) 'apps' }
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return $dir
}

function Get-PyAppPidPath {
    param([string]$Name)
    return (Join-Path (Get-PyAppsDir) ($Name + '.pid'))
}

function Get-PyAppLogPath {
    param([string]$Name)
    return (Join-Path (Get-PyAppsDir) ($Name + '.log'))
}

function Get-PyAppStreamPaths {
    # The child's own stdout/stderr go to their own files. Sending them to the
    # lifecycle log is a bug: Start-Process truncates its redirect target, so the
    # "starting" line written just before it vanished and every diagnosis began
    # with an empty log.
    param([string]$Name)
    $log = Get-PyAppLogPath $Name
    return [pscustomobject]@{ out = ($log + '.out'); err = ($log + '.err') }
}

function Get-PyAppPortPath {
    param([string]$Name)
    return (Join-Path (Get-PyAppsDir) ($Name + '.port'))
}

function Get-PyAppStatePath {
    param([string]$Name)
    return (Join-Path (Get-PyAppsDir) ($Name + '.state.json'))
}

function Write-PyAppLog {
    param([string]$Name, [string]$Message)

    try {
        if (-not (Get-Command Write-RotatingLog -CommandType Function -ErrorAction SilentlyContinue)) {
            Import-Module (Join-Path $script:PyAppRoot 'logs.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue
        }
        $line = ('{0}  {1}' -f (Get-Date).ToString('s'), $Message)
        Write-RotatingLog -Path (Get-PyAppLogPath $Name) -Text $line -MaxBytes 2MB -Keep 2
    } catch { }
}

function Get-PyAppManifest {
    # The python apps, from the same registry everything else uses. Filtering on
    # runtime here means one list of folders and one parser, not a second scan.
    param([string]$Name)

    $out = @()
    foreach ($m in (Get-FeatureManifests)) {
        if ([string]$m.runtime -ne 'python') { continue }
        if ($Name -and $m.name -ne $Name.ToLowerInvariant()) { continue }
        $out += $m
    }
    return @($out)
}

function Resolve-PyAppHostPython {
    # A Python that can create a venv. vendor\python cannot (no venv module, no
    # pip), so it is never a candidate here - using it would produce a .venv
    # that cannot install anything and a confusing failure much later.
    param([string]$Root = $script:PyAppRoot)

    $candidates = @()
    if ($env:PA_PYTHON) { $candidates += $env:PA_PYTHON }
    if (-not $IsWindows) {
        # V2 (Linux): one interpreted python on PATH, no per-user installs.
        foreach ($name in @('python3', 'python')) {
            $c = Get-Command $name -ErrorAction SilentlyContinue
            if ($c -and $c.Source) { return $c.Source }
        }
        return ''
    }
    foreach ($v in @('314', '313', '312', '311')) {
        $candidates += (Join-Path $env:LOCALAPPDATA ('Programs\Python\Python' + $v + '\python.exe'))
        $candidates += ('C:\Python' + $v + '\python.exe')
    }
    $cmd = Get-Command python -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { $candidates += $cmd.Source }
    foreach ($c in $candidates) {
        if (-not $c) { continue }
        if ($c -match 'WindowsApps\\python\.exe$') {
            # The Store alias is a shim that works, but only once the package is
            # installed. Test it rather than trusting the path.
        }
        if (-not (Test-Path -LiteralPath $c)) { continue }
        try {
            $v = & $c -c "import sys,venv,ensurepip;print(sys.version_info[0])" 2>$null
            if ([string]$v -match '^3') { return $c }
        } catch { }
    }
    return ''
}

function Get-PyAppInterpreter {
    # What actually runs this app: its own venv, else the shipped runtime.
    param($Manifest)

    $venv = Join-Path $Manifest.folder '.venv\Scripts\python.exe'
    if (Test-Path -LiteralPath $venv) { return $venv }
    $vendor = Join-Path $script:PyAppRoot 'vendor\python\python.exe'
    if (Test-Path -LiteralPath $vendor) { return $vendor }
    $hostPy = Resolve-PyAppHostPython
    if ($hostPy) { return $hostPy }
    return ''
}

function Get-PyAppRequirementsPath {
    param($Manifest)
    return (Join-Path $Manifest.folder 'requirements.txt')
}

function Test-PyAppNeedsInstall {
    # True when the app has requirements and no venv that was built from them.
    param($Manifest)

    $req = Get-PyAppRequirementsPath $Manifest
    if (-not (Test-Path -LiteralPath $req)) { return $false }
    $text = ''
    try { $text = (Get-Content -LiteralPath $req -Raw).Trim() } catch { }
    if (-not $text) { return $false }
    return (-not (Test-Path -LiteralPath (Join-Path $Manifest.folder '.venv\Scripts\python.exe')))
}

function Test-PyPortClash {
    # Is this port already written down as another app's? A stale <name>.port that
    # names a port somebody else owns makes Get-PyAppPort hand out a duplicate, and
    # then two apps share one listener: the health probe of the second gets the
    # first's answer ("up"), and its GET /tools returns the first's tools, so the
    # registry shows one app's tools twice and the other's never.
    param([string]$Name, [int]$Port)

    if (-not $Name -or $Port -lt 1) { return $false }
    foreach ($other in @(Get-PyAppManifest)) {
        if (-not $other -or $other.name -eq $Name) { continue }
        $op = Get-PyAppPortPath $other.name
        if (-not (Test-Path -LiteralPath $op)) { continue }
        try {
            if ([int]((Get-Content -LiteralPath $op -Raw).Trim()) -eq $Port) { return $true }
        } catch { }
    }
    return $false
}

function Get-PyAppPort {
    # One port per app, chosen once and recorded in jobs\apps\<name>.port.
    #
    # The allocation has to be serialised: two apps starting together both found
    # 18100 free and both took it, so the second one killed the first's process
    # when it cleared a "stale listener". The mutex plus "a port another app has
    # already written down is not free" is what makes this safe.
    param($S, $Manifest)

    $path = Get-PyAppPortPath $Manifest.name
    if (Test-Path -LiteralPath $path) {
        try {
            $n = [int]((Get-Content -LiteralPath $path -Raw).Trim())
            if ($n -ge 1024 -and $n -le 65535 -and -not (Test-PyPortClash $Manifest.name $n)) { return $n }
        } catch { }
    }

    $mutex = $null
    $held = $false
    # Ports are per-instance too, for the same reason the folder is: a second
    # instance that probes for "free" ports can take one the live server has not
    # bound yet, and then each kills the other's owner when it starts (observed
    # 2026-11-29: a self-test dawn bound the live tank's 18101 during a boot).
    # A different base makes the two ranges disjoint, so there is nothing to race.
    $base = $script:PyAppPortBase
    try {
        $envBase = [int]$env:POWERAGENT_APPS_PORT_BASE
        if ($envBase -ge 1024 -and $envBase -le 60000) { $base = $envBase }
    } catch { }
    try {
        $mutex = New-Object System.Threading.Mutex($false, 'Local\PowerAgentPyPorts')
        try { $held = $mutex.WaitOne(5000) } catch { $held = $false }

        # Another runspace may have recorded one while we waited.
        if (Test-Path -LiteralPath $path) {
            try {
                $n = [int]((Get-Content -LiteralPath $path -Raw).Trim())
                if ($n -ge 1024 -and $n -le 65535 -and -not (Test-PyPortClash $Manifest.name $n)) { return $n }
            } catch { }
        }

        $taken = @{}
        foreach ($other in @(Get-PyAppManifest)) {
            if ($other.name -eq $Manifest.name) { continue }
            $op = Get-PyAppPortPath $other.name
            if (-not (Test-Path -LiteralPath $op)) { continue }
            try { $taken[[int]((Get-Content -LiteralPath $op -Raw).Trim())] = $true } catch { }
        }

        for ($i = 0; $i -lt 300; $i++) {
            $candidate = $base + $i
            if ($taken.ContainsKey($candidate)) { continue }
            if (Test-BridgePort $candidate) { continue }
            try { Set-Content -LiteralPath $path -Value ([string]$candidate) -Encoding ascii } catch { }
            return $candidate
        }
    } catch { } finally {
        if ($held -and $mutex) { try { $mutex.ReleaseMutex() } catch { } }
        if ($mutex) { try { $mutex.Dispose() } catch { } }
    }
    return $base
}

function Get-PyAppPid {
    param([string]$Name)

    $path = Get-PyAppPidPath $Name
    if (-not (Test-Path -LiteralPath $path)) { return 0 }
    try {
        $n = [int]((Get-Content -LiteralPath $path -Raw).Trim())
        $p = Get-Process -Id $n -ErrorAction SilentlyContinue
        if ($p) { return $n }
    } catch { }
    try { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue } catch { }
    return 0
}

function Invoke-PyAppHttp {
    # One call into a child app. Returns a small object rather than throwing, so
    # "not up yet" and "returned 500" are different answers.
    param([int]$Port, [string]$Path = '/', [int]$TimeoutSec = 4)

    $script:PyAppError = ''
    if ($Port -lt 1) { return $null }
    try {
        $u = ('http://127.0.0.1:{0}{1}' -f $Port, $Path)
        $r = Invoke-WebRequest -Uri $u -UseBasicParsing -TimeoutSec $TimeoutSec -ErrorAction Stop
        return [pscustomobject]@{ ok = $true; status = [int]$r.StatusCode; content = [string]$r.Content; type = [string]$r.Headers['Content-Type'] }
    } catch {
        $script:PyAppError = $_.Exception.Message
        return $null
    }
}

function Test-PyAppUp {
    param($Manifest, [int]$Port)

    if ($Port -lt 1) { return $false }
    $health = [string]$Manifest.health
    if (-not $health) { $health = '/' }
    if ($health -notmatch '^/') { $health = '/' + $health }
    $r = Invoke-PyAppHttp $Port $health 3
    if (-not ($r -and $r.status -ge 200 -and $r.status -lt 500)) { return $false }
    # An answer is not proof of identity. If the health payload names an app, it has
    # to be this one: a stale port file once gave invest-lab the same port as rss, so
    # its probe got rss's "ok" and its /tools returned rss's tools - one app's tools
    # listed twice, the other's missing entirely, with nothing in the log to say why.
    try {
        $doc = $r.content | ConvertFrom-Json
        if ($doc -and $doc.app -and ([string]$doc.app).Trim() -ne '') {
            # A compare copy (modules\daybook-py holding apps\daybook) reports the
            # app's own name, not the folder it was copied into; the manifest may say
            # which with "appName". Without that, every compare copy looks like a port
            # squatter and never starts.
            $expect = [string]$Manifest.name
            if ($Manifest.PSObject.Properties['appName'] -and [string]$Manifest.appName) { $expect = [string]$Manifest.appName }
            if (([string]$doc.app).Trim() -ne $expect) {
                $script:PyAppError = ('port ' + $Port + ' is answering as app "' + [string]$doc.app + '", not ' + $expect)
                return $false
            }
        }
    } catch { }
    return $true
}

function Get-PyAppState {
    # What Settings, the pane and the agent all read. `up` is a live probe, not a
    # pid: a process that is running but not answering is the failure that wastes
    # an afternoon, so it must not look healthy.
    param($S, $Manifest)

    $port = 0
    $portPath = Get-PyAppPortPath $Manifest.name
    if (Test-Path -LiteralPath $portPath) {
        try { $port = [int]((Get-Content -LiteralPath $portPath -Raw).Trim()) } catch { }
    }
    $pidN = Get-PyAppPid $Manifest.name
    $up = $false
    if ($port -gt 0) { $up = Test-PyAppUp $Manifest $port }
    $needs = Test-PyAppNeedsInstall $Manifest
    $interp = Get-PyAppInterpreter $Manifest

    return [pscustomobject]@{
        name        = $Manifest.name
        label       = $Manifest.label
        entry       = [string]$Manifest.entry
        folder      = $Manifest.folder
        port        = $port
        pid         = $pidN
        running     = ($pidN -gt 0)
        up          = $up
        interpreter = $interp
        requirements = (Test-Path -LiteralPath (Get-PyAppRequirementsPath $Manifest))
        needsInstall = $needs
        log         = (Get-PyAppLogPath $Manifest.name)
        logOut      = (Get-PyAppStreamPaths $Manifest.name).out
        logErr      = (Get-PyAppStreamPaths $Manifest.name).err
        error       = $script:PyAppError
    }
}

function Install-PyAppRequirements {
    # Explicit only. Creating a venv and pip-installing is a network install and
    # a few hundred megabytes; doing it on boot would be a silent download on
    # somebody else's machine.
    param($Manifest)

    $hostPy = Resolve-PyAppHostPython
    if (-not $hostPy) {
        return [pscustomobject]@{ ok = $false; error = 'no Python with venv/pip was found - install Python 3.12 or newer, or set PA_PYTHON to its python.exe' }
    }
    $req = Get-PyAppRequirementsPath $Manifest
    if (-not (Test-Path -LiteralPath $req)) {
        return [pscustomobject]@{ ok = $false; error = 'this app has no requirements.txt' }
    }
    $venv = Join-Path $Manifest.folder '.venv'
    if (-not (Test-Path -LiteralPath (Join-Path $venv 'Scripts\python.exe'))) {
        Write-PyAppLog $Manifest.name ('creating venv with ' + $hostPy)
        $out = & $hostPy -m venv $venv 2>&1
        if (-not (Test-Path -LiteralPath (Join-Path $venv 'Scripts\python.exe'))) {
            return [pscustomobject]@{ ok = $false; error = ('venv creation failed: ' + (($out | Select-Object -First 6) -join ' ')) }
        }
    }
    $py = Join-Path $venv 'Scripts\python.exe'
    Write-PyAppLog $Manifest.name 'pip install -r requirements.txt'
    $out = & $py -m pip install --disable-pip-version-check -r $req 2>&1
    $code = $LASTEXITCODE
    if ($code -ne 0) {
        return [pscustomobject]@{ ok = $false; error = ('pip install failed (exit ' + $code + '): ' + (($out | Select-Object -Last 8) -join ' ')) }
    }
    Write-PyAppLog $Manifest.name 'requirements installed'
    return [pscustomobject]@{ ok = $true; interpreter = $py }
}

function Stop-PyApp {
    param($Manifest)

    $name = $Manifest.name
    $pidN = Get-PyAppPid $name
    if ($pidN -gt 0) {
        # Kill the tree: a python app that starts a worker would otherwise leave
        # it listening after the parent goes, which is exactly the stale-listener
        # bug the WhatsApp bridge had to clear by hand.
        try { & taskkill /T /F /PID $pidN 2>&1 | Out-Null } catch { }
        try { Stop-Process -Id $pidN -Force -ErrorAction SilentlyContinue } catch { }
        Write-PyAppLog $name ('stopped pid ' + $pidN)
    }
    try { Remove-Item -LiteralPath (Get-PyAppPidPath $name) -Force -ErrorAction SilentlyContinue } catch { }
    [void](Stop-PyAppOrphans $Manifest)
    return [pscustomobject]@{ ok = $true; name = $name }
}

function Stop-PyAppOrphans {
    # A force-killed server (the restart helper uses Stop-Process -Force) never
    # reaches its shutdown block, so its python children survive. The next start
    # then finds an old listener that answers the health probe while the new
    # process fails to bind - two ports' worth of confusion, and the old child's
    # environment is the one still running.
    #
    # The claim has to be ownership, not resemblance. This used to kill every
    # process running the app's entry script whose parent was gone, and that
    # crossed instances: a self-test run left its own orphaned copies behind, and
    # the next run's sweep killed them - which was the live server's apps at that
    # moment, taking the dashboard's eight apps down (2026-11-29, 18:33). Pid and
    # port files are per-instance (Get-PyAppsDir), so the only processes this
    # instance may kill are the pid its pid file names and the one listening on
    # the port its port file names. Another instance's orphan is its own to stop.
    param($Manifest)

    $entry = [string]$Manifest.entry
    if (-not $entry) { $entry = 'app.py' }
    $needle = ''
    try {
        $needle = ([System.IO.Path]::GetFullPath((Join-Path $Manifest.folder $entry))).ToLowerInvariant()
    } catch { return 0 }
    if (-not $needle) { return 0 }

    $claimedPid = 0
    try {
        $pidPath = Get-PyAppPidPath $Manifest.name
        if (Test-Path -LiteralPath $pidPath) { $claimedPid = [int]((Get-Content -LiteralPath $pidPath -Raw).Trim()) }
    } catch { }
    $port = 0
    try {
        $portPath = Get-PyAppPortPath $Manifest.name
        if (Test-Path -LiteralPath $portPath) { $port = [int]((Get-Content -LiteralPath $portPath -Raw).Trim()) }
    } catch { }
    $portOwner = 0
    if ($port -gt 0) {
        try {
            foreach ($conn in @(Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)) {
                $portOwner = [int]$conn.OwningProcess
                break
            }
        } catch { }
    }
    if ($claimedPid -le 0 -and $portOwner -le 0) { return 0 }

    $killed = 0
    try {
        if (-not $IsWindows) {
            # V2 (Linux): find the same processes through /proc, kill with kill(1).
            foreach ($d in @(Get-ChildItem '/proc' -Directory -ErrorAction SilentlyContinue |
                             Where-Object { $_.Name -match '^\d+$' })) {
                $id = [int]$d.Name
                if ($id -ne $claimedPid -and $id -ne $portOwner) { continue }
                $cmd = ''
                try {
                    $cmd = ((Get-Content -LiteralPath ("/proc/$id/cmdline") -Raw -ErrorAction SilentlyContinue) -replace "`0", ' ')
                } catch { }
                if (-not $cmd) { continue }
                if (-not $cmd.ToLowerInvariant().Contains($needle)) { continue }
                try { & kill -9 $id 2>&1 | Out-Null; $killed++ } catch { }
            }
        } else {
            foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name = 'python.exe' OR Name = 'pythonw.exe'" -ErrorAction SilentlyContinue)) {
                $cmd = [string]$p.CommandLine
                if (-not $cmd) { continue }
                if (-not $cmd.ToLowerInvariant().Contains($needle)) { continue }
                $id = [int]$p.ProcessId
                if ($id -ne $claimedPid -and $id -ne $portOwner) { continue }
                try {
                    & taskkill /T /F /PID $id 2>&1 | Out-Null
                    $killed++
                } catch { }
            }
        }
    } catch { }
    if ($killed -gt 0) {
        Write-PyAppLog $Manifest.name ('cleared ' + $killed + ' orphaned process(es)')
        Start-Sleep -Milliseconds 400
    }
    return $killed
}

function Start-PyApp {
    param($S, $Manifest, [int]$WaitSeconds = 25)

    $name = $Manifest.name
    if ($Manifest.runtime -ne 'python') {
        return [pscustomobject]@{ ok = $false; error = 'not a python app' }
    }
    $entry = [string]$Manifest.entry
    if (-not $entry) { $entry = 'app.py' }
    $entryPath = Join-Path $Manifest.folder $entry
    if (-not (Test-Path -LiteralPath $entryPath)) {
        return [pscustomobject]@{ ok = $false; error = ('entry script is missing: ' + $entryPath) }
    }

    # Clear orphans from a force-killed previous server before trusting the pid
    # file or the port. Without this, an old child with an old environment keeps
    # answering and the new one never owns the socket.
    [void](Stop-PyAppOrphans $Manifest)

    $already = Get-PyAppPid $name
    if ($already -gt 0) {
        $portNow = 0
        $pp = Get-PyAppPortPath $name
        if (Test-Path -LiteralPath $pp) { try { $portNow = [int]((Get-Content -LiteralPath $pp -Raw).Trim()) } catch { } }
        if (Test-PyAppUp $Manifest $portNow) {
            return [pscustomobject]@{ ok = $true; already = $true; pid = $already; port = $portNow }
        }
        # Running but not answering: the only useful move is a restart.
        [void](Stop-PyApp $Manifest)
    }

    if (Test-PyAppNeedsInstall $Manifest) {
        return [pscustomobject]@{ ok = $false; needsInstall = $true; error = 'dependencies are not installed yet - press Install on the app' }
    }

    $py = Get-PyAppInterpreter $Manifest
    if (-not $py) {
        return [pscustomobject]@{ ok = $false; error = 'no Python interpreter was found (vendor\python and PATH are both missing)' }
    }

    $port = Get-PyAppPort $S $Manifest
    # A stale listener from an earlier start owns the port even with no pid file.
    if (Test-BridgePort $port) {
        try {
            foreach ($conn in @(Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)) {
                try { Stop-Process -Id $conn.OwningProcess -Force -ErrorAction SilentlyContinue } catch { }
            }
            Start-Sleep -Milliseconds 400
        } catch { }
    }

    $log = Get-PyAppLogPath $name
    $streams = Get-PyAppStreamPaths $name
    Write-PyAppLog $name ('starting ' + $py + ' ' + $entry + ' on port ' + $port)

    $args = @()
    # Always through parun.py: the shipped runtime's ._pth switches off
    # PYTHONPATH and the working directory, so an app could not import its own
    # modules or tools\paserve without it. A venv python gets the same launcher,
    # so both interpreters behave identically.
    $parun = Join-Path (Join-Path $script:PyAppRoot 'tools') 'parun.py'
    if (Test-Path -LiteralPath $parun) {
        $args += $parun
        $args += $entryPath
    } else {
        $args += $entry
    }
    foreach ($a in @($Manifest.args)) { if ($a) { $args += [string]$a } }
    # Passed by environment as well as arguments: a Flask app that reads PORT is
    # the common case, and it must not have to be edited to be an app.
    $env:PORT = [string]$port
    $env:PA_APP_PORT = [string]$port
    $env:PA_APP_NAME = $name
    $env:PA_APP_DATA = (Join-Path (Get-PyAppsDir) $name)
    # A papy app's state lives in the dashboard's jobs folder, named after the app,
    # so PAPY_DATA is that folder and a ported app keeps the exact files it had
    # (rss\feeds.json became jobs\feeds.json). PAPY_ROOT is the dashboard folder, for
    # the rare app that reads another app's state. See papy\docs\CONTRACT.md.
    # PAPY_PORT matters as much as the others: without it a papy app falls back to
    # 18000, binds a port the host is not probing, and the health check reports
    # "started but has not answered" while the app is running perfectly.
    $env:PAPY_DATA = (Get-PyJobsDir)
    $env:PAPY_ROOT = $script:PyAppRoot
    $env:PAPY_APP = $name
    $env:PAPY_PORT = [string]$port
    # An app may use the dashboard's own LLM as its default. This is not a
    # setting and not a secret: the app's page still owns its provider/model,
    # and an app with no LLM ignores these. Dawn seeds its settings from them,
    # so a fresh Install works instead of pointing at a Docker-only address.
    $env:PA_LLM_PROVIDER = 'ollama'
    $llmHost = 'http://127.0.0.1:11434'
    try {
        $h = [string]$S.Engines['ollama'].host
        if ($h) { $llmHost = $h }
    } catch { }
    $env:PA_LLM_BASE_URL = $llmHost
    $llmModel = ''
    try {
        if ($S -and $S.Config) {
            if ($S.Config -is [System.Collections.IDictionary] -and $S.Config.Contains('model.chat')) {
                $llmModel = [string]$S.Config['model.chat']
            } elseif ($S.Config.PSObject.Properties.Name -contains 'model.chat') {
                $llmModel = [string]$S.Config.'model.chat'
            }
        }
    } catch { }
    if (-not $llmModel) {
        # The config bag is not guaranteed to be filled at boot on every build;
        # the settings file is the same truth and is always there.
        try {
            $settingsPath = Join-Path $script:PyAppRoot 'ollamamon.settings.json'
            if (Test-Path -LiteralPath $settingsPath) {
                $doc = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json
                if ($doc.config) { $llmModel = [string]$doc.config.'model.chat' }
            }
        } catch { }
    }
    if ($llmModel) { $env:PA_LLM_MODEL = $llmModel }
    Write-PyAppLog $name ('llm default: ' + [string]$env:PA_LLM_PROVIDER + ' / ' + [string]$env:PA_LLM_MODEL + ' @ ' + [string]$env:PA_LLM_BASE_URL)
    # The proxy mount, so the app can be prefix-aware without knowing its own
    # name. tools\paserve.py is how a WSGI app applies it.
    $env:PA_APP_PREFIX = ('/api/py/' + $name)
    $toolsDir = Join-Path $script:PyAppRoot 'tools'
    if (Test-Path -LiteralPath $toolsDir) {
        $pyPathSep = if ($IsWindows) { ';' } else { ':' }
        $env:PYTHONPATH = $toolsDir + $(if ($env:PYTHONPATH) { $pyPathSep + $env:PYTHONPATH } else { '' })
    }
    if (-not (Test-Path -LiteralPath $env:PA_APP_DATA)) { New-Item -ItemType Directory -Path $env:PA_APP_DATA -Force | Out-Null }
    $env:PYTHONUNBUFFERED = '1'

    $proc = Start-Process -FilePath $py -ArgumentList $args -WorkingDirectory $Manifest.folder `
        -RedirectStandardOutput $streams.out -RedirectStandardError $streams.err -PassThru
    if (-not $proc) { return [pscustomobject]@{ ok = $false; error = 'the process did not start' } }
    try { Set-Content -LiteralPath (Get-PyAppPidPath $name) -Value ([string]$proc.Id) -Encoding ascii } catch { }

    for ($i = 0; $i -lt ($WaitSeconds * 2); $i++) {
        Start-Sleep -Milliseconds 500
        if ($proc.HasExited) {
            $tail = ''
            try { $tail = ((Get-Content -LiteralPath $streams.err -Tail 12 -ErrorAction SilentlyContinue) -join ' ') } catch { }
            if (-not $tail) { try { $tail = ((Get-Content -LiteralPath $streams.out -Tail 12 -ErrorAction SilentlyContinue) -join ' ') } catch { } }
            try { Remove-Item -LiteralPath (Get-PyAppPidPath $name) -Force -ErrorAction SilentlyContinue } catch { }
            return [pscustomobject]@{ ok = $false; error = ('the app exited at once: ' + $tail) }
        }
        if (Test-PyAppUp $Manifest $port) {
            Write-PyAppLog $name ('up on port ' + $port)
            return [pscustomobject]@{ ok = $true; pid = $proc.Id; port = $port; url = ('/api/py/' + $name + '/') }
        }
    }

    # Still alive but not answering. Leave it running: some apps take a minute to
    # warm up, and killing it would hide the log that says why.
    return [pscustomobject]@{ ok = $false; pid = $proc.Id; port = $port; starting = $true; error = 'started but has not answered its health check yet - see the app log' }
}

function Start-EnabledPythonApps {
    # Called once at dashboard start, after features are imported. An app that
    # needs installing is skipped with a log line, never silently installed.
    param($S)

    $started = @()
    $all = @(Get-PyAppManifest)
    Write-PyAppLog 'runtime' ('boot scan: ' + $all.Count + ' python app(s)')
    foreach ($m in $all) {
        $on = $false
        try { $on = [bool](Get-FeatureEnabled $S $m) } catch { Write-PyAppLog $m.name ('enabled check failed: ' + $_.Exception.Message) }
        if (-not $on) { continue }
        try {
            $r = Start-PyApp $S $m
            $started += [pscustomobject]@{ name = $m.name; ok = [bool]$r.ok; port = [int]$r.port; error = [string]$r.error }
            if (-not $r.ok -and $r.error) { Write-PyAppLog $m.name ('start skipped: ' + $r.error) }
        } catch {
            Write-PyAppLog $m.name ('start failed: ' + $_.Exception.Message)
            $started += [pscustomobject]@{ name = $m.name; ok = $false; port = 0; error = $_.Exception.Message }
        }
    }
    return @($started)
}

function Stop-EnabledPythonApps {
    param($S)

    foreach ($m in (Get-PyAppManifest)) {
        try { [void](Stop-PyApp $m) } catch { }
    }
    return $true
}

function Invoke-PyAppProxy {
    # /api/py/<name>/<rest> -> http://127.0.0.1:<port>/<rest>
    #
    # The child never sees the internet and the browser never leaves this origin,
    # so the session cookie, HSTS and the Tailscale certificate keep applying to
    # an app that knows nothing about any of them. Returns $true when it owned
    # the response.
    param($S, $Ctx, [string]$Path, [string]$Method, $Body)

    if ($Path -notmatch '^/api/py/([a-z0-9_-]+)(/.*)?$') { return $false }
    $name = $Matches[1]
    $rest = [string]$Matches[2]
    if (-not $rest) { $rest = '/' }

    $m = @(Get-PyAppManifest $name)
    if (-not $m.Count) {
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = ('no python app named ' + $name) }) 404
        return $true
    }
    $m = $m[0]

    $state = Get-PyAppState $S $m
    if (-not $state.up) {
        # One lazy start, because a dashboard restart and a first visit race and
        # "app not running" is not a useful answer to somebody who just clicked it.
        if (-not $state.needsInstall) { $r = Start-PyApp $S $m; $state = Get-PyAppState $S $m }
        if (-not $state.up) {
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok = $false
                error = $(if ($state.needsInstall) { 'this app needs its dependencies installed first' } else { 'the app is not answering' })
                needsInstall = [bool]$state.needsInstall
                log = $state.log
            }) 503
            return $true
        }
    }

    $port = $state.port
    $target = ('http://127.0.0.1:{0}{1}' -f $port, $rest)
    $query = ''
    try { $query = [string]$Ctx.Request.Url.Query } catch { }
    if ($query) { $target += $query }

    try {
        $req = [System.Net.HttpWebRequest]::Create($target)
        $req.Method = $Method
        $req.Timeout = 60000
        $req.ReadWriteTimeout = 60000
        $req.AllowAutoRedirect = $false
        # The child is on loopback and serves this machine only; forwarding the
        # browser's cookies would hand a session to an app that does not need it.
        $req.CookieContainer = New-Object System.Net.CookieContainer

        $inType = ''
        try { $inType = [string]$Ctx.Request.ContentType } catch { }
        if ($inType) { try { $req.ContentType = $inType } catch { } }
        try { $req.Accept = [string]$Ctx.Request.Headers['Accept'] } catch { }

        $bytes = $null
        if ($Body -ne $null -and $Method -ne 'GET' -and $Method -ne 'HEAD') {
            # Read-JsonBody already consumed the stream, so a parsed body is
            # re-serialised rather than re-read. Anything else (form posts,
            # uploads) is read raw here.
            $text = $Body
            if ($text -isnot [string]) { $text = ($Body | ConvertTo-Json -Depth 12 -Compress) }
            $bytes = [System.Text.Encoding]::UTF8.GetBytes([string]$text)
        } elseif ($Ctx.Request.HasEntityBody -and $Method -ne 'GET' -and $Method -ne 'HEAD') {
            $ms = New-Object System.IO.MemoryStream
            $Ctx.Request.InputStream.CopyTo($ms)
            $bytes = $ms.ToArray()
            $ms.Dispose()
        }

        if ($bytes -ne $null) {
            $req.ContentLength = $bytes.Length
            $st = $req.GetRequestStream()
            $st.Write($bytes, 0, $bytes.Length)
            $st.Close()
        }

        $resp = $req.GetResponse()
        $outType = [string]$resp.ContentType
        $outMs = New-Object System.IO.MemoryStream
        $resp.GetResponseStream().CopyTo($outMs)
        $outBytes = $outMs.ToArray()
        $outMs.Dispose()
        $status = [int]$resp.StatusCode
        try { $resp.Close() } catch { }

        $Ctx.Response.StatusCode = $status
        if ($outType) { $Ctx.Response.ContentType = $outType }
        $Ctx.Response.ContentLength64 = $outBytes.Length
        $Ctx.Response.Headers.Add('Cache-Control', 'no-store')
        if ($outBytes.Length -gt 0) { $Ctx.Response.OutputStream.Write($outBytes, 0, $outBytes.Length) }
        $Ctx.Response.OutputStream.Flush()
    } catch [System.Net.WebException] {
        $status = 502
        $msg = $_.Exception.Message
        $er = $_.Exception.Response
        if ($er) {
            try {
                $status = [int]$er.StatusCode
                $sr = New-Object System.IO.StreamReader($er.GetResponseStream())
                $msg = $sr.ReadToEnd()
                $sr.Close()
            } catch { }
        }
        try {
            $b = [System.Text.Encoding]::UTF8.GetBytes([string]$msg)
            $Ctx.Response.StatusCode = $status
            $Ctx.Response.ContentType = 'text/plain; charset=utf-8'
            $Ctx.Response.ContentLength64 = $b.Length
            $Ctx.Response.OutputStream.Write($b, 0, $b.Length)
        } catch { }
    } catch {
        try { Send-TextResponse $Ctx 502 'text/plain; charset=utf-8' ('proxy failed: ' + $_.Exception.Message) } catch { }
    } finally {
        try { $Ctx.Response.Close() } catch { }
    }
    return $true
}

function Invoke-PyAppJson {
    # One JSON call into a child app. Returns the parsed object, or an object with
    # ok=false and a sentence - "it is not up" and "it returned 500" must not look
    # the same to a caller.
    param([int]$Port, [string]$Path = '/', [string]$Method = 'GET', $Body = $null, [int]$TimeoutSec = 20)

    if ($Port -lt 1) { return [pscustomobject]@{ ok = $false; error = 'the app has no port' } }
    try {
        $p = @{
            Uri             = ('http://127.0.0.1:{0}{1}' -f $Port, $Path)
            Method          = $Method
            UseBasicParsing = $true
            TimeoutSec      = [Math]::Max(1, $TimeoutSec)
            ErrorAction     = 'Stop'
        }
        if ($Body -ne $null -and $Method -ne 'GET' -and $Method -ne 'HEAD') {
            $p.Body = ($Body | ConvertTo-Json -Depth 12 -Compress)
            $p.ContentType = 'application/json'
        }
        $r = Invoke-WebRequest @p
        if (-not $r.Content) { return [pscustomobject]@{ ok = $false; error = 'empty answer' } }
        return ($r.Content | ConvertFrom-Json)
    } catch {
        return [pscustomobject]@{ ok = $false; error = $_.Exception.Message }
    }
}

function Get-PyAppToolDefs {
    # A papy app owns its tools: GET /tools returns the descriptors a toolsFunction
    # would, POST /tool runs one. See papy\docs\CONTRACT.md.
    #
    # Cached for five minutes, because Get-AgentTools is built on every model turn
    # and a chatty turn must not become an HTTP round trip per step. The last good
    # list is kept when the app is stopped, so a bounce does not silently remove its
    # tools from the agent - calling one then says the app is down, which is true.
    param($S, $Manifest, [switch]$Force)

    $name = [string]$Manifest.name
    if (-not $name) { return @() }
    if ($S -and -not $S.PyAppTools) { $S.PyAppTools = @{} }
    $hit = $null
    try { if ($S -and $S.PyAppTools.ContainsKey($name)) { $hit = $S.PyAppTools[$name] } } catch { }
    $now = [double]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
    if ($hit -and -not $Force -and ($now - [double]$hit.at) -lt 300) { return @($hit.tools) }

    $state = Get-PyAppState $S $Manifest
    if (-not $state.up) { if ($hit) { return @($hit.tools) }; return @() }
    $r = Invoke-PyAppJson $state.port '/tools' 'GET' $null 10
    if (-not $r -or $r.ok -eq $false) { if ($hit) { return @($hit.tools) }; return @() }
    $list = @($r.tools | Where-Object { $_ -and $_.name })
    try { $S.PyAppTools[$name] = [pscustomobject]@{ at = $now; tools = [object[]]$list } } catch { }
    return @($list)
}

function Get-PyAppTools {
    # Every enabled python app's tools, in the same shape features.psm1 produces, so
    # the dispatcher, the policy gate and the tool budget need no special case.
    # `pythonApp` is what tells the dispatcher where to send the call.
    param($S)

    $out = @()
    foreach ($m in (Get-PyAppManifest)) {
        if ([string]$m.runtime -ne 'python') { continue }
        # A compare copy says "tools": false: it answers GET /tools, but its tools are
        # not collected. That is what makes "add beside, compare, swap" safe - the
        # second copy serves the routes without shadowing or duplicating a tool name.
        if ($m.PSObject.Properties['tools'] -and -not [bool]$m.tools) { continue }
        $on = $false
        try { $on = [bool](Get-FeatureEnabled $S $m) } catch { }
        if (-not $on) { continue }
        foreach ($t in @(Get-PyAppToolDefs $S $m)) {
            $out += [pscustomobject]@{
                name        = [string]$t.name
                policy      = $(if ($t.policy) { [string]$t.policy } else { 'ask' })
                description = [string]$t.description
                parameters  = $t.parameters
                handler     = ''
                pythonApp   = [string]$m.name
                plugin      = ('module:' + [string]$m.name)
                module      = [string]$m.name
            }
        }
    }
    return @($out)
}

function Invoke-PyAppTool {
    # POST /tool. A tool call is a reason to start the app, so this is the one place
    # that does not care whether it was already running.
    param($A, [string]$App, [string]$Tool, $ArgsObj)

    $m = @(Get-PyAppManifest $App)
    if (-not $m.Count) { return ('python app ' + $App + ' is not installed') }
    $m = $m[0]
    $state = Get-PyAppState $A $m
    if (-not $state.up) {
        if ($state.needsInstall) {
            return ('python app ' + $App + ' needs its dependencies installed first: open Apps > ' + $m.label + ' and press install')
        }
        try { [void](Start-PyApp $A $m) } catch { }
        $state = Get-PyAppState $A $m
        if (-not $state.up) {
            return ('python app ' + $App + ' did not start (' + $state.error + '). Log: ' + $state.logErr)
        }
    }
    $r = Invoke-PyAppJson $state.port '/tool' 'POST' @{ name = $Tool; args = $(if ($ArgsObj) { $ArgsObj } else { @{} }) } 120
    if (-not $r) { return ('python app ' + $App + ' did not answer') }
    if ($r.ok -eq $false) { return ([string]$r.error) }
    return [string]$r.result
}

function Invoke-PyAppModuleRoute {
    # /api/modules/<name>/* for a python app is its own HTTP server's /<rest>. That
    # keeps a module's route URLs identical when it moves from PowerShell to Python,
    # so no page and no tool has to change - the Reading card still asks for
    # /api/modules/rss/latest and does not know what answers it.
    param($S, $Ctx, [string]$Path, [string]$Method, $Body = $null)

    if ($Path -notmatch '^/api/modules/([a-z0-9_-]+)(/.*)?$') { return $false }
    $name = $Matches[1]
    $rest = [string]$Matches[2]
    if (-not $rest) { $rest = '/' }
    $m = @(Get-PyAppManifest $name)
    if (-not $m.Count) { return $false }
    $m = $m[0]
    if ([string]$m.runtime -ne 'python') { return $false }
    try {
        if (-not (Get-FeatureEnabled $S $m)) { return $false }
    } catch { return $false }
    # The /api/py proxy already forwards method, body, query string, status and
    # errors; this only rewrites which prefix reaches it.
    return (Invoke-PyAppProxy $S $Ctx ('/api/py/' + $name + $rest) $Method $Body)
}

Export-ModuleMember -Function @(
    'Get-PyAppsDir', 'Get-PyAppManifest', 'Resolve-PyAppHostPython', 'Get-PyAppInterpreter',
    'Test-PyAppNeedsInstall', 'Get-PyAppPort', 'Get-PyAppState', 'Install-PyAppRequirements',
    'Start-PyApp', 'Stop-PyApp', 'Start-EnabledPythonApps', 'Stop-EnabledPythonApps',
    'Invoke-PyAppProxy', 'Test-PyAppUp', 'Write-PyAppLog', 'Get-PyAppLogPath',
    'Invoke-PyAppJson', 'Get-PyAppToolDefs', 'Get-PyAppTools', 'Invoke-PyAppTool',
    'Invoke-PyAppModuleRoute'
)
