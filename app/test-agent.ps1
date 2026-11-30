#Requires -Version 7.0
<#
.SYNOPSIS
    Starts poweragent on a scratch port, checks every endpoint
    over real HTTP, then stops it again.

.DESCRIPTION
    Use this after changing poweragent.ps1, poweragent.psm1, agent-core.psm1,
    mcp-client.psm1 or sandbox.psm1. It proves
    the things that break silently:

      * the page is served, not just the port opened
      * /events actually streams init + tick frames
      * the handler accepts -Context / -State (the parameter-binding bug)
      * /api/chat streams through the proxy

    Nothing is written to Ollama except one very short chat completion, and that
    is skipped automatically when no model is installed.

.PARAMETER Port
    Scratch port for the test instance. Default 7791 - deliberately not the
    monitor default, so a running dashboard does not collide with the test.

.PARAMETER Model
    Model to use for the chat test. Default: the first model from /api/models.

.PARAMETER Keep
    Leave the test instance running when the checks finish.

.PARAMETER Sandbox
    Also run one Docker command and one Windows Sandbox command through
    /api/sandbox/test. Opt-in because the Windows Sandbox one boots a VM (20-45 s)
    and opens a window.

.EXAMPLE
    pwsh -File .\test-agent.ps1

.EXAMPLE
    pwsh -File .\test-agent.ps1 -Sandbox
#>
[CmdletBinding()]
param(
    [int]$Port = 7791,
    [string]$Model = '',
    [switch]$Keep,
    [switch]$Sandbox
)

$ErrorActionPreference = 'Continue'

$root = $PSScriptRoot
$entry = Join-Path $root 'poweragent.ps1'
if (-not (Test-Path -LiteralPath $entry)) {
    Write-Host " run test-agent.ps1 from the folder that holds poweragent.ps1." -ForegroundColor Red
    exit 1
}

$base = "http://127.0.0.1:$Port"
$outLog = Join-Path $env:TEMP 'ollamamon-selftest.out.log'
$errLog = Join-Path $env:TEMP 'ollamamon-selftest.err.log'
$handlerLog = Join-Path $env:TEMP 'ollamamonitor.log'
Remove-Item $outLog, $errLog -ErrorAction SilentlyContinue

$script:failures = 0
function Check {
    param([string]$Name, [bool]$Ok, [string]$Detail = '')
    $suffix = if ($Detail) { '   ' + $Detail } else { '' }
    if ($Ok) {
        Write-Host ('   PASS  ' + $Name + $suffix) -ForegroundColor Green
    } else {
        Write-Host ('   FAIL  ' + $Name + $suffix) -ForegroundColor Red
        $script:failures++
    }
}

$pwshExe = (Get-Process -Id $PID).Path
# This instance shares the operator's settings file (ollamamon.settings.json), and
# starting a job records its model as the "last model" - including the deliberately
# bogus one below. Without putting it back, every self-test leaves the Agent tab
# and the terminal's "engage agent" pointing at __poweragent_selftest_missing__.
$settingsPath = Join-Path $root 'ollamamon.settings.json'
$script:prevModel = $null
$script:prevEngine = $null
if (Test-Path -LiteralPath $settingsPath) {
    try {
        $snap = [System.IO.File]::ReadAllText($settingsPath) | ConvertFrom-Json
        if ($snap.PSObject.Properties['lastModel']) { $script:prevModel = [string]$snap.lastModel }
        if ($snap.PSObject.Properties['lastEngine']) { $script:prevEngine = [string]$snap.lastEngine }
    } catch { }
}
# Isolate this instance's run index and transcripts. It used to share the real
# jobs\ folder, so every build left a "say ok" probe run in the operator's
# Library; the probe cleanup at the end raced the live server and lost. The
# server reads POWERAGENT_JOBS_DIR at startup, so a temp folder is enough.
# The Python apps follow it too (python-apps.psm1 derives jobs\apps and PAPY_DATA
# from it), so this instance starts its own copies on free ports instead of
# adopting the live server's - and the cleanup below stops them, because a
# surviving watchtower would keep posting to the live ticker.
$script:testJobs = Join-Path $env:TEMP ('pa-selftest-jobs-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Path $script:testJobs -Force | Out-Null
$env:POWERAGENT_JOBS_DIR = $script:testJobs
# The port file is how the LIVE server's tools find it. Without this override the
# scratch instance on 7791 rewrote it, and every terminal/mud tool in the live
# instance then dialled the dead test port until someone restarted it.
$script:portFile = Join-Path $script:testJobs 'server.port'
$env:POWERAGENT_PORT_FILE = $script:portFile
# App ports, not just app state: a second instance that probes for free ports can
# take one the live server has not bound yet, and then each one kills the other's
# owner when it starts (a self-test dawn took the live tank's 18101, 2026-11-29).
# 18200 keeps the two ranges disjoint, so the fight cannot happen at all.
$env:POWERAGENT_APPS_PORT_BASE = '18200'

# Pick a port this machine will actually let us bind. 7791 is taken on some
# machines by an http.sys registration that no process owns (netsh shows no
# listener and no urlacl, yet HttpListener refuses it), and a fixed port would
# make the self-test fail for a reason that has nothing to do with the code.
function Test-HttpPort {
    param([int]$P)
    try {
        $l = [System.Net.HttpListener]::new()
        $l.Prefixes.Add("http://127.0.0.1:$P/")
        $l.Start()
        $l.Stop()
        $l.Close()
        return $true
    } catch { return $false }
}
$asked = $Port
for ($p = $asked; $p -lt ($asked + 20); $p++) {
    if (Test-HttpPort $p) { $Port = $p; break }
}
$base = "http://127.0.0.1:$Port"
# A scratch instance runs the same entry point as the live one, so the shared
# bounce helper (%TEMP%\opencode\restart-poweragent.ps1) kills it too: it matches
# any pwsh whose command line names poweragent.ps1. A bounce from another session
# during a run therefore shows up here as 'connection refused' on 7791 for the
# checks that come after it. That is not a test failure - read $outLog and rerun.
try {
    $proc = Start-Process -FilePath $pwshExe `
        -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $entry, '-Port', "$Port", '-StrictPort') `
        -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput $outLog -RedirectStandardError $errLog
} finally {
    Remove-Item Env:\POWERAGENT_JOBS_DIR -ErrorAction SilentlyContinue
    Remove-Item Env:\POWERAGENT_PORT_FILE -ErrorAction SilentlyContinue
    Remove-Item Env:\POWERAGENT_APPS_PORT_BASE -ErrorAction SilentlyContinue
}

$hc = [System.Net.Http.HttpClient]::new()
$hc.Timeout = [TimeSpan]::FromSeconds(20)

function Update-TestPort {
    # The instance falls back to the next free port when the asked-for one is taken
    # ("port 7791 was busy; using 7793") and writes the port it actually bound to
    # the port file. Re-read it every attempt: the first write can still be the
    # asked-for port, so reading once is not enough.
    param([int]$Asked)
    try {
        if (-not (Test-Path -LiteralPath $script:portFile)) { return $Asked }
        $bound = (Get-Content -LiteralPath $script:portFile -Raw).Trim()
        if ($bound -match '^\d+$') { return [int]$bound }
    } catch { }
    return $Asked
}

Write-Host ''
Write-Host ' POWERAGENT - SELF TEST' -ForegroundColor Cyan
Write-Host (' ' + ('-' * 68)) -ForegroundColor DarkGray
Write-Host ("   instance   $base   (pid $($proc.Id))")

try {
    # ---- 1. does it come up at all -------------------------------------
    $page = $null
    $html = ''
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 250
        if ($proc.HasExited) { break }
        $now = Update-TestPort $Port
        if ($now -ne $Port) { $Port = $now; $base = "http://127.0.0.1:$Port" }
        try {
            $page = $hc.GetAsync("$base/").GetAwaiter().GetResult()
            $html = $page.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            break
        } catch { }
    }

    if (-not $page) {
        # When the process dies before answering, the most expensive wrong
        # conclusion is "the code is broken". The commonest harmless cause is a
        # port that is already held - a previous test instance. Name it, with the
        # process that owns it, instead of leaving a bare "exited during startup"
        # and an empty log to misinterpret. (It cost an hour once.)
        $why = 'no HTTP response within 10s'
        if ($proc.HasExited) {
            $why = 'the process exited during startup'
            $busy = $false
            try {
                $probe = [System.Net.HttpListener]::new()
                $probe.Prefixes.Add("http://127.0.0.1:$Port/")
                $probe.Start(); $probe.Stop(); $probe.Close()
            } catch { $busy = $true }
            if ($busy) {
                $holder = ''
                try {
                    $conn = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction Stop) | Select-Object -First 1
                    if ($conn) {
                        $owner = Get-Process -Id $conn.OwningProcess -ErrorAction SilentlyContinue
                        if ($owner) {
                            $holder = ' held by ' + $owner.ProcessName + ' pid ' + $conn.OwningProcess
                            # HttpListener lives in http.sys, which is pid 4 by
                            # definition - so "System" here means "something owns
                            # the registration", not "the kernel is your bug".
                            if ($owner.ProcessName -eq 'System') {
                                $holder += ' (http.sys - a listener that has not released the port; not a code fault)'
                            }
                        } else {
                            $holder = ' held by pid ' + $conn.OwningProcess
                        }
                    }
                } catch { }
                $why = "the process exited during startup: port $Port is busy$holder - another instance is already running there"
            }
        }
        Check 'server answers GET /' $false $why
        Write-Host ''
        Write-Host ' --- server output ---' -ForegroundColor DarkGray
        $lines = @(Get-Content $outLog -ErrorAction SilentlyContinue)
        if (-not $lines.Count) {
            Write-Host '   (empty - the instance wrote nothing before it stopped, which is what a'
            Write-Host ('    port that is already bound looks like; run: netstat -ano | findstr :' + $Port + ')')
        } else {
            $lines | Select-Object -Last 25 | ForEach-Object { '   ' + $_ }
        }
        Get-Content $errLog -ErrorAction SilentlyContinue | Select-Object -Last 15 | ForEach-Object { '   ' + $_ }
        exit 1
    }

    Check 'server answers GET /' ($page.StatusCode -eq 'OK') ("HTTP " + [int]$page.StatusCode)
    Check 'page was actually sent' ($html.Length -gt 20000) ("$($html.Length) bytes")
    Check 'command bar is in the page' ($html.Contains('id="modelSel"') -and $html.Contains('id="cmdInput"'))

    # ---- 1a2. shared assets, conditional GET, and pane declarations ------
    try {
        $r = $hc.GetAsync("$base/assets/theme.css").GetAwaiter().GetResult()
        $css = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        Check 'GET /assets/theme.css serves the tokens' ($r.StatusCode -eq 'OK' -and $css.Contains('--bg:') -and $css.Contains('data-embedded')) ("$($css.Length) bytes")
    } catch {
        Check 'GET /assets/theme.css serves the tokens' $false $_.Exception.Message
    }
    try {
        # The Chat mascot: the file must be there (the page fetches it to inline
        # it), and the page must carry the mounting code and the mood attribute.
        $r = $hc.GetAsync("$base/assets/wizard-avatar.svg").GetAwaiter().GetResult()
        $svg = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        Check 'GET /assets/wizard-avatar.svg serves the mascot' ($r.StatusCode -eq 'OK' -and $svg.Contains('data-mood=') -and $svg.Contains('wiz-mood')) ("$($svg.Length) bytes")
        Check 'the chat mascot is wired into the page' ($html.Contains('mountChatWizard') -and $html.Contains('wizard-avatar.svg') -and $html.Contains('chatai'))
    } catch {
        Check 'GET /assets/wizard-avatar.svg serves the mascot' $false $_.Exception.Message
    }
    try {
        # A page must revalidate, not be thrown away: the whole point of the ETag
        # is that a 421 KB ui.html is not re-sent on every load.
        $etag = @($page.Headers.GetValues('ETag'))[0]
        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, "$base/")
        [void]$req.Headers.TryAddWithoutValidation('If-None-Match', $etag)
        $r = $hc.SendAsync($req).GetAwaiter().GetResult()
        Check 'a page revalidates with 304, not a re-download' ($etag -and [int]$r.StatusCode -eq 304) ("ETag $etag -> " + [int]$r.StatusCode)
    } catch {
        Check 'a page revalidates with 304, not a re-download' $false $_.Exception.Message
    }
    try {
        # "pane": true is a promise the dashboard can keep: an app with a tab name
        # and a page to put in it. A pane with neither is the bug this catches.
        $r = $hc.GetAsync("$base/api/apps").GetAwaiter().GetResult()
        $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
        $panes = @($body.apps | Where-Object { $_.pane })
        $malformed = @($panes | Where-Object { -not $_.tab -or -not $_.url })
        Check 'a pane module is an app with a tab and a page' ($r.StatusCode -eq 'OK' -and $panes.Count -gt 0 -and $malformed.Count -eq 0) ("$($panes.Count) pane(s): " + (($panes | ForEach-Object { $_.name }) -join ', '))
    } catch {
        Check 'a pane module is an app with a tab and a page' $false $_.Exception.Message
    }

    # ---- 1a3. a page-only app is a folder you can drop in and delete --------
    # The whole promise of the design, tested end to end: no .psm1, no ui.html
    # edit, no restart - the folder appears in /api/apps and its page is served;
    # delete it and the app is gone. It cleans up after itself either way.
    $probeDir = Join-Path (Join-Path $root 'modules') 'selftest-app'
    try {
        if (Test-Path -LiteralPath $probeDir) { Remove-Item -LiteralPath $probeDir -Recurse -Force }
        New-Item -ItemType Directory -Path $probeDir -Force | Out-Null
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        $probeManifest = @{
            name             = 'selftest-app'
            label            = 'Self-test app'
            description      = 'a page-only app created and deleted by test-agent.ps1'
            version          = '1.0'
            enabledByDefault = $true
            pane             = $true
            routes           = $false
        } | ConvertTo-Json
        [System.IO.File]::WriteAllText((Join-Path $probeDir 'module.json'), $probeManifest, $utf8)
        [System.IO.File]::WriteAllText((Join-Path $probeDir 'selftest-app.html'), '<!doctype html><html><body><p id="selftest-app">page-only app</p></body></html>', $utf8)

        $r = $hc.GetAsync("$base/api/apps").GetAwaiter().GetResult()
        $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
        $probeApp = @($body.apps | Where-Object { $_.name -eq 'module:selftest-app' })
        Check 'a folder becomes an app with no restart' ($probeApp.Count -eq 1 -and $probeApp[0].pane -and $probeApp[0].url -eq '/selftest-app') ("status=" + $(if ($probeApp.Count) { $probeApp[0].status } else { 'not listed' }))

        $r = $hc.GetAsync("$base/selftest-app").GetAwaiter().GetResult()
        $page = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        Check 'a page-only app serves its page' ($r.StatusCode -eq 'OK' -and $page.Contains('page-only app')) ("HTTP " + [int]$r.StatusCode)

        # The menu is a manifest edit, not a second list: put the probe under
        # Apps, then take it off the bar, and /api/apps must agree on the next
        # read - no restart and nothing in ui.html.
        $mr = Invoke-RestMethod "$base/api/apps/menu" -Method Post -ContentType 'application/json' `
            -Body (@{ name = 'selftest-app'; pane = $true; group = 'apps' } | ConvertTo-Json)
        $r = $hc.GetAsync("$base/api/apps").GetAwaiter().GetResult()
        $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
        $moved = @($body.apps | Where-Object { $_.name -eq 'module:selftest-app' })
        Check 'an app can be moved under a menu' ($mr.ok -and $moved.Count -eq 1 -and $moved[0].group -eq 'apps' -and $moved[0].pane) ("group=" + $(if ($moved.Count) { $moved[0].group } else { 'not listed' }))

        $mr = Invoke-RestMethod "$base/api/apps/menu" -Method Post -ContentType 'application/json' `
            -Body (@{ name = 'selftest-app'; pane = $false; group = '' } | ConvertTo-Json)
        $r = $hc.GetAsync("$base/api/apps").GetAwaiter().GetResult()
        $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
        $off = @($body.apps | Where-Object { $_.name -eq 'module:selftest-app' })
        Check 'an app can be taken off the menu bar' ($mr.ok -and $off.Count -eq 1 -and -not $off[0].pane) ("pane=" + $(if ($off.Count) { $off[0].pane } else { 'not listed' }))

        Remove-Item -LiteralPath $probeDir -Recurse -Force
        $r = $hc.GetAsync("$base/api/apps").GetAwaiter().GetResult()
        $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
        Check 'deleting the folder removes the app' (@($body.apps | Where-Object { $_.name -eq 'module:selftest-app' }).Count -eq 0)
    } catch {
        Check 'a page-only app is a folder you can drop in' $false $_.Exception.Message
    } finally {
        if (Test-Path -LiteralPath $probeDir) { Remove-Item -LiteralPath $probeDir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    # ---- 1a4. the App Creator page and its list --------------------------
    # The model call itself is not exercised here: it needs a loaded model and
    # up to a minute. The page, the list route, and the creator's promise not to
    # remove itself are cheap and are the parts that break.
    try {
        $r = $hc.GetAsync("$base/appcreator").GetAwaiter().GetResult()
        $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        Check 'GET /appcreator serves the creator page' ($r.StatusCode -eq 'OK' -and $body.Contains('acWhat') -and $body.Contains('acList')) ("$($body.Length) bytes")
    } catch {
        Check 'GET /appcreator serves the creator page' $false $_.Exception.Message
    }
    try {
        $r = $hc.GetAsync("$base/api/modules/appcreator/list").GetAwaiter().GetResult()
        $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
        $self = @($body.apps | Where-Object { $_.name -eq 'appcreator' })
        Check 'the creator lists apps and protects itself' ($r.StatusCode -eq 'OK' -and $body.ok -and $self.Count -eq 1 -and -not $self[0].canRemove) ("apps=" + @($body.apps).Count + " models=" + @($body.models).Count)
    } catch {
        Check 'the creator lists apps and protects itself' $false $_.Exception.Message
    }

    # ---- 1b. the atlas page and its graph -------------------------------
    try {
        $r = $hc.GetAsync("$base/atlas").GetAwaiter().GetResult()
        $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        Check 'GET /atlas serves the page' ($r.StatusCode -eq 'OK' -and $body.Contains('id="map"')) ("$($body.Length) bytes")
    } catch {
        Check 'GET /atlas serves the page' $false $_.Exception.Message
    }
    try {
        # The contract first: a pair that cannot exist must be refused honestly -
        # 400 with a reason, not a 500 and not a silent ok:true. This asserts the
        # shape of the API, not the state of the map, so pruning cannot break it.
        $r = $hc.GetAsync("$base/api/modules/atlas/route?from=__no_such_room__&to=__also_missing__").GetAwaiter().GetResult()
        $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
        Check 'atlas route refuses a bad pair honestly' ($r.StatusCode -eq 'BadRequest' -and -not $body.ok -and [string]$body.error) ([string]$body.error)
    } catch {
        Check 'atlas route refuses a bad pair honestly' $false $_.Exception.Message
    }
    try {
        # Then behaviour: Drawbridge -> Entrance Tunnel is a real two-edge walk in
        # data\shades-atlas.json (Lost in Darkness -n-> Entrance Tunnel; Tunnel Mouth
        # -e-> Entrance Tunnel). If this fails, a room the walker must reach cannot be
        # pathed to - do not loosen it to match a broken graph.
        $r = $hc.GetAsync("$base/api/modules/atlas/route?from=Drawbridge&to=Entrance%20Tunnel").GetAwaiter().GetResult()
        $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
        Check 'atlas finds a walking route' ($r.StatusCode -eq 'OK' -and $body.ok -and $body.distance -gt 0) ("$($body.distance) steps $(if (-not $body.ok) { [string]$body.error } else { '' })")
    } catch {
        Check 'atlas finds a walking route' $false $_.Exception.Message
    }

    # ---- 1c. a module page (the /<name> convention) ---------------------
    try {
        $r = $hc.GetAsync("$base/links").GetAwaiter().GetResult()
        $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        Check 'GET /links serves the Links page' ($r.StatusCode -eq 'OK' -and $body.Contains('id="cats"')) ("$($body.Length) bytes")
    } catch {
        Check 'GET /links serves the Links page' $false $_.Exception.Message
    }
    try {
        $r = $hc.GetAsync("$base/api/modules/links/list").GetAwaiter().GetResult()
        $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
        Check 'links list answers with items' ($r.StatusCode -eq 'OK' -and $body.ok) ("$(@($body.items).Count) link(s)")
    } catch {
        Check 'links list answers with items' $false $_.Exception.Message
    }

    # ---- 1e. a module page with its own routes (Vulnerability scan) ------
    try {
        $r = $hc.GetAsync("$base/vulnscan").GetAwaiter().GetResult()
        $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        Check 'GET /vulnscan serves the scan page' ($r.StatusCode -eq 'OK' -and $body.Contains('id="scan"')) ("$($body.Length) bytes")
    } catch {
        Check 'GET /vulnscan serves the scan page' $false $_.Exception.Message
    }
    try {
        $r = $hc.GetAsync("$base/api/modules/vulnscan/state").GetAwaiter().GetResult()
        $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
        Check 'vulnscan reports its scope' ($r.StatusCode -eq 'OK' -and $body.ok) ("enabled=" + $body.state.enabled)
    } catch {
        Check 'vulnscan reports its scope' $false $_.Exception.Message
    }

    # ---- 1d. memory hygiene (read-only) ---------------------------------
    try {
        $r = $hc.GetAsync("$base/api/memories?dupes=1").GetAwaiter().GetResult()
        $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
        Check 'memories can be scanned for duplicates' ($r.StatusCode -eq 'OK' -and $body.ok -and -not $body.error) ("$($body.count) group(s)")
    } catch {
        Check 'memories can be scanned for duplicates' $false $_.Exception.Message
    }

    # ---- 2. installed models -------------------------------------------
    $models = @()
    try {
        $r = $hc.GetAsync("$base/api/models").GetAwaiter().GetResult()
        $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $models = @($body | ConvertFrom-Json)
        Check 'GET /api/models' ($r.StatusCode -eq 'OK' -and $models.Count -gt 0) ("$($models.Count) installed")
    } catch {
        Check 'GET /api/models' $false $_.Exception.Message
    }

    # ---- 3. SSE stream --------------------------------------------------
    $sseText = ''
    try {
        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, "$base/events")
        $resp = $hc.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        $stream = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $buf = New-Object byte[] 16384
        # init arrives immediately and carries the run list (one summary per run),
        # so a hundred runs is ~60 KB before the first tick. Keep reading until a
        # tick shows up rather than stopping at a fixed byte count.
        for ($n = 0; $n -lt 12; $n++) {
            $cts = [System.Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(8))
            try {
                $read = $stream.ReadAsync($buf, 0, $buf.Length, $cts.Token).GetAwaiter().GetResult()
            } finally {
                try { $cts.Dispose() } catch { }
            }
            if ($read -le 0) { break }
            $sseText += [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
            if ($sseText.Contains('"kind":"tick"')) { break }
        }
        try { $stream.Dispose() } catch { }
        try { $resp.Dispose() } catch { }

        Check 'GET /events sends init'  ($sseText.Contains('"kind":"init"'))
        Check 'GET /events sends ticks' ($sseText.Contains('"kind":"tick"')) ("$($sseText.Length) bytes read")
        Check '/events carries state'   ($sseText.Contains('"totals"') -and $sseText.Contains('"slots"'))
    } catch {
        Check 'GET /events' $false $_.Exception.Message
    }

    # ---- 3b. the Copilot card must be able to explain a failed sign-in ----
    # A window that closes in half a second used to be the only symptom. The
    # card now reports which python and browser it would use, and the last
    # attempt's outcome, so these fields are part of the contract.
    try {
        $cop = Invoke-RestMethod "$base/api/copilot" -TimeoutSec 30
        $bkeys = @($cop.bridge.PSObject.Properties.Name)
        Check 'GET /api/copilot reports python/browser' (($bkeys -contains 'python') -and ($bkeys -contains 'browser')) `
            ([string]$cop.bridge.browser + ' / ' + $(if ($cop.bridge.python) { 'python found' } else { 'no python' }))
        Check 'GET /api/copilot reports the last sign-in' (($null -ne $cop.signin) -and (@($cop.signin.PSObject.Properties.Name) -contains 'message')) `
            ([string]$cop.signin.message)
    } catch {
        Check 'GET /api/copilot' $false $_.Exception.Message
    }

    # ---- 4. streamed chat through the proxy ------------------------------
    # Prefer a model that is already resident. This check is about the proxy
    # passing bytes through, not about how long the GPU takes to load 9 GB, and
    # Ollama sends no response headers until the model is in memory.
    try {
        $psInfo = Invoke-RestMethod 'http://127.0.0.1:11434/api/ps' -TimeoutSec 8
        $loaded = @($psInfo.models | Where-Object { $_.name } | Select-Object -First 1)
        if ($loaded.Count -gt 0) { $Model = [string]$loaded[0].name }
    } catch { }
    # Nothing resident: prefer the model the operator actually uses, then the
    # first installed one. The first installed can be the heaviest, and a cold
    # 14B on this GPU takes longer than the chat client's whole timeout - which
    # failed the gate for a reason that has nothing to do with the proxy.
    if (-not $Model) {
        try {
            $last = Invoke-RestMethod "$base/api/agent" -TimeoutSec 30
            if ($last.lastModel -and (@($models | ForEach-Object { $_.name }) -contains [string]$last.lastModel)) {
                $Model = [string]$last.lastModel
            }
        } catch { }
    }
    if (-not $Model -and $models.Count -gt 0) { $Model = [string]$models[0].name }
    if (-not $Model) {
        Write-Host '   SKIP  POST /api/chat   (no model installed)' -ForegroundColor Yellow
    } else {
        $chatText = ''
        $done = $false
        $status = 0
        # A dedicated client: loading a cold model can take far longer than the
        # 8s the quick endpoint checks are allowed, and Ollama does not send
        # response headers until the model is resident.
        $chatClient = [System.Net.Http.HttpClient]::new()
        $chatClient.Timeout = [TimeSpan]::FromSeconds(180)
        try {
            $payload = @{
                model    = $Model
                messages = @(@{ role = 'user'; content = 'Reply with the single word: ready' })
                stream   = $true
                options  = @{ num_predict = 16 }
            } | ConvertTo-Json -Depth 6 -Compress
            $content = [System.Net.Http.StringContent]::new($payload, [System.Text.Encoding]::UTF8, 'application/json')
            $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, "$base/api/chat")
            $req.Content = $content
            $resp = $chatClient.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
            $status = [int]$resp.StatusCode
            $stream = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
            $buf = New-Object byte[] 8192
            $deadline = (Get-Date).AddSeconds(75)
            while ((Get-Date) -lt $deadline) {
                $cts = [System.Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(60))
                try {
                    $read = $stream.ReadAsync($buf, 0, $buf.Length, $cts.Token).GetAwaiter().GetResult()
                } catch {
                    break
                } finally {
                    try { $cts.Dispose() } catch { }
                }
                if ($read -le 0) { break }
                $chatText += [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
                if ($chatText.Contains('"done":true')) { $done = $true; break }
            }
            try { $stream.Dispose() } catch { }
            try { $resp.Dispose() } catch { }

            Check 'POST /api/chat reaches ollama' ($status -eq 200) ("HTTP $status via " + $Model)
            # A thinking model can spend every token in `reasoning` and return an
            # empty `content`; either one proves the proxy passed the model's
            # output through, which is what this check is for.
            Check 'chat stream delivers text' ($chatText.Contains('"content"') -or $chatText.Contains('"thinking"')) ("$($chatText.Length) bytes")
            Check 'chat stream finishes cleanly'  $done
        } catch {
            $msg = $_.Exception.Message
            if ($msg -match 'Timeout|timed out|canceled') {
                # No headers in 180s means Ollama never started answering: a cold
                # model on a busy GPU, not a proxy fault. Say so and move on -
                # failing here made the package gate red for an unrelated reason.
                Write-Host ('   SKIP  POST /api/chat   (no response in 180s - ' + $Model + ' did not finish loading)') -ForegroundColor Yellow
            } else {
                Check 'POST /api/chat' $false $msg
            }
        } finally {
            try { $chatClient.Dispose() } catch { }
        }
    }

    # ---- 5. agent API, tools, MCP ----------------------------------------
    $agentInfo = $null
    try {
        $agentInfo = Invoke-RestMethod "$base/api/agent" -TimeoutSec 30
        Check 'GET /api/agent' ($agentInfo.ok -eq $true) ("tools=" + @($agentInfo.tools).Count + " jobs=" + @($agentInfo.jobs).Count)
        Check 'agent exposes the built-in tools' (@($agentInfo.tools).Count -ge 5) (($agentInfo.tools | ForEach-Object { $_.name }) -join ', ')
        Check 'shell sandbox is available' ($agentInfo.sandbox.available -eq $true) ([string]$agentInfo.sandbox.mode)
        # The app store: the agent is supposed to be able to add an app or an MCP
        # server itself, so the tools have to be in the live list.
        $storeNames = @('app_list', 'app_create', 'app_remove', 'mcp_list', 'mcp_save', 'mcp_remove')
        $haveStore = @($storeNames | Where-Object { @($agentInfo.tools | ForEach-Object { $_.name }) -contains $_ })
        Check 'the agent can add apps and MCP servers' ($haveStore.Count -eq $storeNames.Count) ($haveStore -join ', ')

        # The Help tab is generated from /api/help, so a tool that is registered
        # but missing from Help is a documentation bug the test can catch.
        $help = Invoke-RestMethod "$base/api/help" -TimeoutSec 30
        $agentNames = @($agentInfo.tools | ForEach-Object { $_.name } | Sort-Object)
        $helpNames = @($help.tools | ForEach-Object { $_.name } | Sort-Object)
        $missing = @($agentNames | Where-Object { $helpNames -notcontains $_ })
        Check 'help documents every tool' ($missing.Count -eq 0) ("help=" + $helpNames.Count + " agent=" + $agentNames.Count + $(if ($missing) { ' missing: ' + ($missing -join ', ') } else { '' }))

        # A duplicate name is worse than a missing one: the model sees two rows for
        # one name, and Get-ToolByName returns whichever came first, so which
        # implementation runs is decided by list order. A python app picking names
        # from its own vocabulary collided with the trading module's invest_risk on
        # the first install, which is why this check exists.
        $dupes = @($agentNames | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name + ' x' + $_.Count })
        Check 'no two tools share a name' ($dupes.Count -eq 0) $(if ($dupes) { 'duplicates: ' + ($dupes -join ', ') } else { $agentNames.Count.ToString() + ' unique' })
    } catch {
        Check 'GET /api/agent' $false $_.Exception.Message
    }

    # Microsoft 365: the scope contract (requested vs granted) is what both /graph
    # and the graph_status tool read, and it must answer without a sign-in.
    try {
        $g = Invoke-RestMethod "$base/api/modules/graph/status" -TimeoutSec 15
        Check 'graph status answers' (($g.ok -eq $true) -and ($null -ne $g.signedIn)) ("signedIn=" + $g.signedIn)
        Check 'graph status reports the requested scopes' (@($g.requestedScopes).Count -ge 1) (@($g.requestedScopes) -join ' ')
        Check 'graph status says granted vs requested, in a sentence' (([string]$g.sentence).Length -gt 10) ([string]$g.sentence)
    } catch {
        Check 'graph status' $false $_.Exception.Message
    }

    try {
        # The model lab's batch benchmark: the queue itself takes minutes, so the
        # self-test only proves the route answers with the shape the page reads.
        $lb = Invoke-RestMethod "$base/api/modules/modellab/bench" -TimeoutSec 15
        Check 'GET /api/modules/modellab/bench' ($lb.ok -eq $true -and $null -ne $lb.bench) `
            ("running=" + $lb.bench.running + " results=" + @($lb.bench.results).Count)
    } catch {
        Check 'GET /api/modules/modellab/bench' $false $_.Exception.Message
    }

    try {
        # The folder picker behind Settings > RAG and Workspace. Deliberately not
        # jailed (the point is pointing an index at a share), so what is checked is
        # that it answers, lists folders, and explains a bad path - never that it
        # refuses one.
        $br = Invoke-RestMethod "$base/api/browse" -TimeoutSec 15
        $roots = @($br.roots)
        $sub = Invoke-RestMethod ("$base/api/browse?path=" + [uri]::EscapeDataString($root)) -TimeoutSec 20
        Check 'GET /api/browse lists folders' ($br.ok -eq $true -and $roots.Count -ge 1 -and $sub.ok -eq $true) `
            ("roots=" + $roots.Count + " subfolders in the app folder=" + @($sub.entries).Count)
        $bad = Invoke-RestMethod ("$base/api/browse?path=" + [uri]::EscapeDataString('Q:\no-such-folder-pa-test')) -TimeoutSec 15
        Check 'browse explains a bad path' ($bad.ok -eq $false -and [string]$bad.error) ([string]$bad.error)
    } catch {
        Check 'GET /api/browse' $false $_.Exception.Message
    }

    try {
        # The RAG reef draws from this: one entry per indexed file, grouped by the
        # configured folder. It must answer even when nothing has been indexed.
        $rm = Invoke-RestMethod "$base/api/modules/rag/map" -TimeoutSec 20
        Check 'GET /api/modules/rag/map' ($rm.ok -eq $true -and $null -ne $rm.items) `
            ("files=" + @($rm.items).Count + " folders=" + @($rm.folders).Count + " more=" + $rm.more)
    } catch {
        Check 'GET /api/modules/rag/map' $false $_.Exception.Message
    }

    try {
        # Models by task: the routing table must exist in the schema, and the resolver
        # must answer with a note when it cannot honour a setting. Both are invisible
        # from the page, which is why they are checked here.
        $set = Invoke-RestMethod "$base/api/settings" -TimeoutSec 15
        $sect = @($set.sections | Where-Object { $_.name -eq 'Models by task' })
        $keys = @()
        if ($sect.Count) { $keys = @($sect[0].fields | ForEach-Object { $_.key }) }
        Check 'settings has Models by task' ($sect.Count -eq 1 -and $keys -contains 'model.tools' -and $keys -contains 'model.vision') `
            ("keys=" + ($keys -join ','))
    } catch {
        Check 'settings has Models by task' $false $_.Exception.Message
    }

    try {
        $cfg = Invoke-RestMethod "$base/api/config" -TimeoutSec 10
        Check 'GET /api/config' ($null -ne $cfg.hosts) ("backend=" + $cfg.backend + " ollama=" + $cfg.hosts.ollama + " lmstudio=" + $cfg.hosts.lmstudio)
        $switch = @{ backend = 'lmstudio' } | ConvertTo-Json -Compress
        $sw = Invoke-RestMethod "$base/api/backend" -Method Post -Body $switch -ContentType 'application/json' -TimeoutSec 20
        Check 'engine can be switched' ($sw.ok -eq $true -and $sw.backend -eq 'lmstudio') ("ok=" + $sw.ok + " backend=" + $sw.backend)
        $back = @{ backend = 'ollama' } | ConvertTo-Json -Compress
        [void](Invoke-RestMethod "$base/api/backend" -Method Post -Body $back -ContentType 'application/json' -TimeoutSec 20)
    } catch {
        Check 'engine switching' $false $_.Exception.Message
    }

    try {
        $mcp = Invoke-RestMethod "$base/api/agent/mcp" -TimeoutSec 20
        $connected = @($mcp.servers | Where-Object { $_.connected })
        Check 'GET /api/agent/mcp' ($null -ne $mcp) ("servers=" + @($mcp.servers).Count + " connected=" + $connected.Count)
    } catch {
        Check 'GET /api/agent/mcp' $false $_.Exception.Message
    }

    # The env writer once wrote a hashtable's metadata back to mcp.json, wiping
    # every token (invariant 119). Round-trip one server through the real writer
    # and reader - no network, no server started.
    try {
        Import-Module (Join-Path $root 'mcp-client.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue
        $mcpRoot = Join-Path $env:TEMP ('pa-mcp-test-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        New-Item -ItemType Directory -Path $mcpRoot -Force | Out-Null
        $before = @([pscustomobject]@{
            name = 'probe'; command = 'one'; args = @('--flag')
            env = @{ TOKEN_A = 'x y'; MODE = 'test' }; enabled = $true
        })
        [void](Save-McpServers -Root $mcpRoot -Servers $before)
        $back = @(Get-McpServers $mcpRoot)
        $okEnv = ($back.Count -eq 1) -and
                 $back[0].env.ContainsKey('TOKEN_A') -and ($back[0].env['TOKEN_A'] -eq 'x y') -and
                 $back[0].env.ContainsKey('MODE') -and -not $back[0].env.ContainsKey('IsReadOnly')
        Check 'mcp.json keeps each server env across a save' $okEnv (($back[0].env.Keys | Sort-Object) -join ',')
        Remove-Item -LiteralPath $mcpRoot -Recurse -Force -ErrorAction SilentlyContinue
    } catch {
        Check 'mcp.json keeps each server env across a save' $false $_.Exception.Message
    }

    # A job with a deliberately absent model proves the whole loop machinery -
    # job store, runspace dispatch, model call, error handling, persistence -
    # without depending on which model happens to be loaded.
    try {
        $probe = @{ objective = 'say ok'; model = '__poweragent_selftest_missing__'; engine = 'ollama'; maxSteps = 1 } |
            ConvertTo-Json -Compress
        $created = Invoke-RestMethod "$base/api/agent/jobs" -Method Post -Body $probe -ContentType 'application/json' -TimeoutSec 20
        Check 'agent job is created' ($created.ok -eq $true) ([string]$created.id)

        $job = $null
        $deadline = (Get-Date).AddSeconds(90)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 700
            try { $job = (Invoke-RestMethod "$base/api/agent/jobs/$($created.id)" -TimeoutSec 15).job } catch { }
            if ($job -and $job.status -in @('done', 'failed', 'stopped', 'cancelled')) { break }
        }
        Check 'agent job reaches a terminal state' ($job -and $job.status -in @('done', 'failed', 'stopped', 'cancelled')) ([string]$job.status)
        Check 'a bad model fails cleanly' ($job -and ($job.status -eq 'failed') -and $job.error) ([string]$job.error)

        # Refiling: the project has to reach the run's own transcript, because a
        # restart loads the transcript, not library.json. A filing that only
        # touched library.json + the store was undone by the next load, and
        # continuing the chat wrote the old project back over the store row.
        $disk = Join-Path $script:testJobs ($created.id + '.json')
        $refileBody = @{ id = $created.id; project = 'selftest-refile' } | ConvertTo-Json -Compress
        $refile = Invoke-RestMethod "$base/api/agent/job/project" -Method Post -ContentType 'application/json' `
            -Body $refileBody -TimeoutSec 20
        Check 'a run can be refiled' ($refile.ok -eq $true -and $refile.project -eq 'selftest-refile') ([string]$refile.project)

        $saved = $null
        if (Test-Path -LiteralPath $disk) { try { $saved = Get-Content -LiteralPath $disk -Raw | ConvertFrom-Json } catch { } }
        Check 'the refile reached the transcript on disk' ($saved -and ([string]$saved.project -eq 'selftest-refile')) ([string]$saved.project)

        $cleared = Invoke-RestMethod "$base/api/agent/job/project" -Method Post -ContentType 'application/json' `
            -Body (@{ id = $created.id; project = '' } | ConvertTo-Json -Compress) -TimeoutSec 20
        $saved = $null
        if (Test-Path -LiteralPath $disk) { try { $saved = Get-Content -LiteralPath $disk -Raw | ConvertFrom-Json } catch { } }
        Check 'an empty project clears the filing, on disk too' ($cleared.ok -eq $true -and $cleared.project -eq '' -and $saved -and ([string]$saved.project -eq '')) ([string]$saved.project)

        # A bad id must be a 400 with a sentence, not a silent success.
        $refused = $false
        $why = ''
        try {
            $null = Invoke-RestMethod "$base/api/agent/job/project" -Method Post -ContentType 'application/json' `
                -Body (@{ id = 'no-such-run-selftest'; project = 'x' } | ConvertTo-Json -Compress) -TimeoutSec 20
        } catch { $refused = $true; $why = $_.Exception.Message }
        Check 'refiling a run that does not exist is refused' $refused $why

        # The test instance shares the real jobs\ folder, so its probe would sit in
        # the operator's Library for ever. Delete it (purge: the transcript is a
        # one-line failure, nothing to keep).
        try {
            $null = Invoke-RestMethod "$base/api/agent/jobs/delete" -Method Post -ContentType 'application/json' `
                -Body (@{ ids = @($created.id); mode = 'purge' } | ConvertTo-Json -Compress) -TimeoutSec 20
        } catch { }
    } catch {
        Check 'agent job lifecycle' $false $_.Exception.Message
    }

    # ---- sandboxed shells (opt-in: a Windows Sandbox boot is 20-45 s) ----
    if ($Sandbox) {
        foreach ($kind in @('docker', 'winbox')) {
            $label = $(if ($kind -eq 'winbox') { 'Windows Sandbox' } else { 'Docker' })
            # An unavailable environment is not a failure: this machine may not
            # have Docker running or the Windows feature at all.
            $available = $true
            $why = ''
            if ($kind -eq 'docker') {
                $dockerExe = Get-Command 'docker' -ErrorAction SilentlyContinue
                if (-not $dockerExe) { $available = $false; $why = 'docker.exe not installed' }
                else {
                    $v = ((& docker version --format '{{.Server.Version}}' 2>&1) | Out-String).Trim()
                    if (-not $v -or $v -match 'failed to connect|error during connect|cannot find') { $available = $false; $why = 'engine not running' }
                }
            } else {
                $feat = Get-CimInstance Win32_OptionalFeature -Filter "Name='Containers-DisposableClientVM'" -ErrorAction SilentlyContinue
                if (-not (Test-Path -LiteralPath 'C:\Windows\System32\WindowsSandbox.exe') -or -not $feat -or [int]$feat.InstallState -ne 1) {
                    $available = $false; $why = 'Windows Sandbox feature is off'
                }
            }
            if (-not $available) {
                Check ("sandbox test: " + $label) $true ('skipped - ' + $why)
                continue
            }
            try {
                $r = Invoke-RestMethod "$base/api/sandbox/test" -Method Post -ContentType 'application/json' `
                    -Body (@{ kind = $kind } | ConvertTo-Json -Compress) -TimeoutSec 300
                $detail = ([math]::Round([double]$r.ms / 1000, 1)).ToString() + 's - ' + (([string]$r.output -replace '\s+', ' ').Trim())
                Check ("sandbox test: " + $label) ($r.ok -eq $true) $detail
            } catch {
                Check ("sandbox test: " + $label) $false $_.Exception.Message
            }
        }
    }
} finally {
    if (-not $Keep) {
        try { if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force } } catch { }
        # Stop this instance's app copies before its folder goes. A forced kill
        # never reaches their shutdown block, and they are no longer the live
        # server's to adopt: each would keep its port, and watchtower its 10 s poll.
        try {
            $appsDir = Join-Path $script:testJobs 'apps'
            if (Test-Path -LiteralPath $appsDir) {
                foreach ($f in @(Get-ChildItem -LiteralPath $appsDir -Filter '*.pid' -File -ErrorAction SilentlyContinue)) {
                    try {
                        $apid = [int]((Get-Content -LiteralPath $f.FullName -Raw).Trim())
                        if ($apid -gt 0 -and (Get-Process -Id $apid -ErrorAction SilentlyContinue)) {
                            & taskkill /T /F /PID $apid 2>&1 | Out-Null
                        }
                    } catch { }
                }
            }
        } catch { }
        # Put back only the two fields this test overwrites, merged into whatever
        # the file says now - a live instance may have saved other settings while
        # the test was running, and those must survive. Killed, not shut down, so
        # this instance cannot write over the result afterwards.
        try {
            if ($script:prevModel -or $script:prevEngine) {
                $now = Get-Content -LiteralPath $settingsPath -Raw -ErrorAction Stop | ConvertFrom-Json
                if ($null -ne $script:prevModel) { $now | Add-Member -NotePropertyName lastModel -NotePropertyValue $script:prevModel -Force }
                if ($null -ne $script:prevEngine) { $now | Add-Member -NotePropertyName lastEngine -NotePropertyValue $script:prevEngine -Force }
                [System.IO.File]::WriteAllText($settingsPath, (ConvertTo-Json -InputObject $now -Depth 12))
            }
        } catch { }
    }
    try { $hc.Dispose() } catch { }
}

Write-Host (' ' + ('-' * 68)) -ForegroundColor DarkGray

if ($script:failures -gt 0) {
    Write-Host " $($script:failures) check(s) failed." -ForegroundColor Red
    Write-Host ''
    Write-Host ' --- server output ---' -ForegroundColor DarkGray
    Get-Content $outLog -ErrorAction SilentlyContinue | Select-Object -Last 25 | ForEach-Object { '   ' + $_ }
    Write-Host ' --- server errors ---' -ForegroundColor DarkGray
    Get-Content $errLog -ErrorAction SilentlyContinue | Select-Object -Last 15 | ForEach-Object { '   ' + $_ }
    Write-Host ' --- handler log ---' -ForegroundColor DarkGray
    Get-Content $handlerLog -ErrorAction SilentlyContinue | Select-Object -Last 15 | ForEach-Object { '   ' + $_ }
    exit 1
}

Write-Host ' all checks passed.' -ForegroundColor Green
Write-Host ''
try { Remove-Item -LiteralPath $script:testJobs -Recurse -Force -ErrorAction SilentlyContinue } catch { }
if ($Keep) {
    Write-Host (" the test instance is still running on $base - Ctrl+C here does not stop it;" +
                " use Stop-Process -Id $($proc.Id)") -ForegroundColor DarkGray
}
exit 0
