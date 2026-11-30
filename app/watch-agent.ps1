# watch-agent.ps1 - keeps the dashboard alive.
#
# One hidden process that runs all session: every EverySec seconds it asks the
# dashboard for its version, and if nothing answers - and no poweragent process is
# already starting - it starts poweragent.ps1 detached and logs it. It never kills
# anything, so deliberate restarts and the other OpenCode session's work are safe.
#
# To pause the watcher for maintenance, create jobs\watch-agent.pause; delete it to
# resume. Register it once so it survives reboots:
#
#   schtasks /create /tn "PowerAgent watcher" /sc onlogon `
#     /tr "pwsh -WindowStyle Hidden -File D:\ocg\poweragent\scripts\watch-agent.ps1" /f
#
param(
    [int]$Port = 7795,
    [int]$EverySec = 60,
    [switch]$Once
)

$ErrorActionPreference = 'Continue'
$root = $PSScriptRoot
if (Test-Path (Join-Path $root 'logs.psm1')) {
    Import-Module (Join-Path $root 'logs.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue
}
function Write-WatchLog {
    param([string]$Text)
    $line = ((Get-Date).ToString('s') + '  ' + $Text)
    try {
        if (Get-Command Write-RotatingLog -ErrorAction SilentlyContinue) {
            Write-RotatingLog -Path (Join-Path $root 'jobs\watch-agent.log') -Text $line -MaxBytes (256KB) -Keep 3
        } else {
            [System.IO.File]::AppendAllText((Join-Path $root 'jobs\watch-agent.log'), ($line + "`r`n"), [System.Text.UTF8Encoding]::new($false))
        }
    } catch { }
    Write-Host $line
}

function Test-AgentUp {
    param([int]$OnPort = 0)
    $p = $(if ($OnPort -gt 0) { $OnPort } else { $Port })
    try {
        $r = Invoke-WebRequest ('http://127.0.0.1:' + $p + '/api/version') -UseBasicParsing -TimeoutSec 4
        return ($r.StatusCode -eq 200)
    } catch { return $false }
}

function Get-PortFileValue {
    # poweragent.ps1 writes jobs\server.port on every start, and it may have bound a
    # different port than the one asked for. Reading it is how the watcher follows a
    # fallback instead of hammering the port it wanted.
    $pf = Join-Path $root 'jobs\server.port'
    if (-not (Test-Path -LiteralPath $pf)) { return 0 }
    try {
        $v = [int]((Get-Content -LiteralPath $pf -Raw).Trim())
        if ($v -gt 1024 -and $v -lt 65536) { return $v }
    } catch { }
    return 0
}

function Test-PortReserved {
    # Windows reserves blocks of ports for VMs and containers (netsh says which).
    # A reserved port refuses to bind with "Access is denied", which is not a busy
    # port and will never free up until the reservation does - so asking the same
    # port again every minute is pointless.
    param([int]$P)
    try {
        foreach ($line in @(& netsh int ipv4 show excludedportrange protocol=tcp 2>$null)) {
            if ($line -match '^\s*(\d+)\s+(\d+)\s*$') {
                $a = [int]$Matches[1]
                $b = [int]$Matches[2]
                if ($P -ge $a -and $P -le $b) { return $true }
            }
        }
    } catch { }
    return $false
}

function Get-BindablePort {
    # The asked-for port if it is usable, else the next usable one. Reserved and
    # already-listening ports are skipped; anything else is fair game.
    param([int]$Wanted)
    for ($p = $Wanted; $p -lt ($Wanted + 20) -and $p -lt 65536; $p++) {
        if (Test-PortReserved $p) { continue }
        $busy = $false
        try { $busy = [bool](Get-NetTCPConnection -State Listen -LocalPort $p -ErrorAction SilentlyContinue) } catch { $busy = $false }
        if (-not $busy) { return $p }
    }
    return $Wanted
}

function Test-AgentStarting {
    # A poweragent.ps1 process that exists but does not answer yet is one that is
    # still loading - starting a second would fight it over the port.
    #
    # The age limit matters: "poweragent.ps1" also appears in another session's
    # shell, in test harnesses and in editors. Treating any such process as a
    # starting agent made the watcher wait for ever while nothing was listening.
    # A real startup is a child that appeared in the last two minutes.
    $cutoff = (Get-Date).AddSeconds(-120)
    $recent = @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match 'poweragent\.ps1' -and $_.CreationDate -gt $cutoff }).Count
    return ($recent -gt 0)
}

function Get-ServedPort {
    # What tailscale serve currently forwards the tailnet name to.
    try {
        foreach ($line in @(& tailscale serve status 2>$null)) {
            if ($line -match 'proxy\s+http://127\.0\.0\.1:(\d+)') { return [int]$Matches[1] }
        }
    } catch { }
    return 0
}

function Sync-ServePort {
    # The tailnet name is the address every client uses. If the agent fell back to
    # another port (a reserved or busy one - see Get-BindablePort), the front door
    # must follow it, or the dashboard is fine on the box and 502 for every remote
    # client, which is exactly how the tablet looked earlier tonight. Moving
    # serve is safe and idempotent: `tailscale serve --bg <port>` re-points "/".
    param([int]$LivePort)
    if ($LivePort -le 0) { return }
    $served = Get-ServedPort
    if ($served -eq $LivePort) { return }
    $ts = Get-Command tailscale -ErrorAction SilentlyContinue
    if (-not $ts) { return }
    & $ts.Source serve --bg "$LivePort" *> $null
    if ($LASTEXITCODE -eq 0) {
        Write-WatchLog ('tailscale serve -> 127.0.0.1:' + $LivePort + ' (was ' + $served + ')')
    } else {
        Write-WatchLog ('could not point tailscale serve at port ' + $LivePort + ' (exit ' + $LASTEXITCODE + ')')
    }
}

function Start-Agent {
    $exe = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
    if (-not $exe) { $exe = 'C:\Program Files\PowerShell\7\pwsh.exe' }
    $bindPort = Get-BindablePort $Port
    if ($bindPort -ne $Port) {
        Write-WatchLog ('port ' + $Port + ' is reserved by Windows or already taken - using ' + $bindPort)
        $script:Port = $bindPort
    }
    # Listening on all interfaces needs a one-off URL reservation (netsh http add
    # urlacl), which is an admin action. Without it HttpListener throws "Access is
    # denied" and the dashboard never comes up - so only ask for 0.0.0.0 when the
    # reservation for this exact port exists; otherwise stay on loopback, which
    # never needs one.
    $bind = '0.0.0.0'
    try {
        $want = 'http://+:' + $bindPort + '/'
        $acl = @(& netsh http show urlacl 2>$null)
        $has = @($acl | Where-Object { $_ -match [regex]::Escape($want) }).Count -gt 0
        if (-not $has) {
            $bind = '127.0.0.1'
            Write-WatchLog ('no urlacl for ' + $want + ' - binding loopback only (netsh http add urlacl url=' + $want + ' user=' + $env:USERNAME + ' as admin to share it on the LAN)')
        }
    } catch { $bind = '127.0.0.1' }
    # Its output is kept, not discarded: a start that dies five seconds later leaves
    # nothing to read otherwise, and "started" in this log with a dead dashboard is
    # the least useful pair of facts there is.
    $outLog = Join-Path $root 'jobs\agent-out.log'
    $errLog = Join-Path $root 'jobs\agent-err.log'
    Start-Process -FilePath $exe -WindowStyle Hidden -RedirectStandardOutput $outLog -RedirectStandardError $errLog -ArgumentList @(
        '-NoProfile', '-File', (Join-Path $root 'poweragent.ps1'), '-Port', "$bindPort", '-StrictPort',
        # Bound to the LAN when allowed so another machine can join a table.
        # Loopback stays open locally; anything else needs the token.
        '-BindAddress', $bind
    )
    Write-WatchLog ('started poweragent.ps1 on port ' + $bindPort + ' (' + $bind + ')')
}

$pauseFile = Join-Path $root 'jobs\watch-agent.pause'

# "A process exists" is not the same as "an agent is starting". Anything with
# poweragent.ps1 in its command line counts - including another session's shell,
# a test harness, or a copy that failed to bind and is exiting. That made the
# watcher wait for ever while nothing was listening, and the dashboard stayed
# down. Two consecutive "not answering" checks is a minute of silence: start one
# anyway. -StrictPort means a real owner of the port makes it exit harmlessly.
$notAnswering = 0

$pauseLogged = $false
do {
    if (Test-Path -LiteralPath $pauseFile) {
        # Paused, not stopped: the file used to end this loop, so a test that paused
        # the watcher also removed the supervision for good - the dashboard then died
        # once and stayed dead. It now waits here, and picks up where it left off.
        if (-not $pauseLogged) {
            Write-WatchLog 'paused (jobs\watch-agent.pause exists) - alive, but not watching until it is removed'
            $pauseLogged = $true
        }
        if ($Once) { break }
        Start-Sleep -Seconds ([math]::Max(5, $EverySec))
        continue
    }
    if ($pauseLogged) {
        Write-WatchLog 'resumed (jobs\watch-agent.pause removed)'
        $pauseLogged = $false
    }
    # Follow the instance that is actually running. A start may have fallen back to
    # another port (a reserved or busy one), and jobs\server.port is what it wrote -
    # probing the port we wanted would report "down" while the dashboard was up.
    $live = Get-PortFileValue
    if ($live -gt 0 -and $live -ne $Port -and (Test-AgentUp -OnPort $live)) {
        Write-WatchLog ('following the live dashboard on port ' + $live + ' (asked for ' + $Port + ')')
        $Port = $live
    }
    # Auto-update. Fetch is cheap and safe; the pull only happens on a clean tree.
    # A pulled build is a *pending restart*, done below only when nothing is
    # running - a pull must never kill a turn in flight.
    if (-not $Once) {
        $updater = Join-Path $root 'scripts\update-agent.ps1'
        if (Test-Path -LiteralPath $updater) {
            try { & $updater -Root $root | Out-Null } catch { Write-WatchLog ('update check failed: ' + $_.Exception.Message) }
        }
    }
    $pendingFile = Join-Path $root 'jobs\update-pending.json'
    if (Test-Path -LiteralPath $pendingFile) {
        $busy = $false
        try {
            $jobs = Invoke-RestMethod ('http://127.0.0.1:' + $Port + '/api/agent/jobs') -TimeoutSec 8
            $busy = @($jobs.jobs | Where-Object { $_.status -in @('running', 'queued', 'waiting_approval') }).Count -gt 0
        } catch { }
        if (-not $busy) {
            # Only this watcher's own instance. Matching any poweragent.ps1 killed
            # a self-test mid-run and a second dashboard on another port, every time
            # an update was pulled (2026-11-29: a test instance on 7900 died about a
            # minute after it started, repeatedly). The port in the launch
            # arguments is the only thing that names an instance - the listening
            # socket belongs to HTTP.sys.
            $mine = @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'" -ErrorAction SilentlyContinue |
                Where-Object { $_.CommandLine -match 'poweragent\.ps1' -and $_.CommandLine -match ('-Port\s+' + [regex]::Escape([string]$Port) + '(\s|$)') })
            $running = $mine
            if (-not $mine.Count) {
                # Nothing carries this port in its arguments (it was started by hand),
                # so fall back to the old match - but say so, because that is the
                # broad stop that has surprised us before.
                $running = @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'" -ErrorAction SilentlyContinue |
                    Where-Object { $_.CommandLine -match 'poweragent\.ps1' })
                if ($running.Count) { Write-WatchLog ('no instance names port ' + $Port + ' - stopping every poweragent process instead') }
            }
            foreach ($p in $running) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
            Remove-Item -LiteralPath $pendingFile -Force -ErrorAction SilentlyContinue
            Write-WatchLog ('restarted for a pulled update (' + $running.Count + ' process(es) stopped; the next check starts the new build)')
        } else {
            Write-WatchLog 'update pulled, waiting for the running job to finish before restarting'
        }
    }

    if (Test-AgentUp) {
        $notAnswering = 0
        # Keep the tailnet front door on the port that actually answered.
        Sync-ServePort $Port
        Write-Host ((Get-Date).ToString('s') + '  agent is up on port ' + $Port)
    } elseif ((Test-AgentStarting) -and ($notAnswering -lt 2)) {
        $notAnswering++
        Write-WatchLog ('agent process exists but is not answering yet - giving it time to load (' + $notAnswering + '/2)')
    } else {
        if ($notAnswering -ge 2) {
            Write-WatchLog 'no answer after two checks - starting one anyway'
        } else {
            Write-WatchLog ('agent is down on port ' + $Port + ' - starting it')
        }
        $notAnswering = 0
        Start-Agent
        # give the new process time to load its modules before judging it again
        Start-Sleep -Seconds 20
    }
    if ($Once) { break }
    Start-Sleep -Seconds $EverySec
} while ($true)
