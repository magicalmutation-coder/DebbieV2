# app/tools/test-live.ps1
#
# The live contract test: what the page depends on, checked against a running
# server. Unit tests cover the parts; this covers the thing the operator sees -
# routes that answer, a stream that stays small, a run that opens, the games and
# the front door telling the truth.
#
#   pwsh -File app/tools/test-live.ps1 -Token <bearer token>
#   pwsh -File app/tools/test-live.ps1 -Base http://127.0.0.1:7795 -Token ...
#
# Exit code 0 means every check passed. A failing check prints what it got.

param(
    [string]$Base = 'http://127.0.0.1:7795',
    [string]$Token = '',
    [int]$TimeoutSec = 30
)

$ErrorActionPreference = 'Continue'
$script:pass = 0
$script:fail = 0
$script:sink = [System.IO.Path]::GetTempFileName()

function CURL {
    # curl.exe on Windows, curl elsewhere. A single place so every check uses the
    # same transport (Invoke-WebRequest buffers SSE and cannot read one frame).
    if ($script:curlExe) { return $script:curlExe }
    foreach ($name in @('curl.exe', 'curl')) {
        $c = Get-Command $name -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($c) { $script:curlExe = $c.Source; return $script:curlExe }
    }
    throw 'curl is not available'
}

function Invoke-Curl {
    param([string]$Path, [string[]]$Extra = @(), [switch]$Discard)
    $cargs = @('-s', '-S', '--max-time', [string]$TimeoutSec) + $Extra
    if ($Token) { $cargs += @('-H', "Authorization: Bearer $Token") }
    if ($Discard) { $cargs += @('-o', $script:sink) }
    $cargs += ($Base + $Path)
    return (& (CURL) @cargs 2>&1 | Out-String)
}

function Get-Raw { param([string]$Path, [string[]]$Extra = @())
    return (Invoke-Curl $Path $Extra)
}

function Get-Status { param([string]$Path)
    $out = Invoke-Curl $Path @('-w', '%{http_code}') -Discard
    return (($out -replace '[^0-9]', ''))
}

function Get-Size { param([string]$Path, [string[]]$Extra = @())
    $out = Invoke-Curl $Path (@('-w', '%{size_download}') + $Extra) -Discard
    $n = 0
    [void][int]::TryParse(($out -replace '[^0-9]', ''), [ref]$n)
    return $n
}

function Check {
    param([string]$Name, [scriptblock]$Body)
    try {
        $r = & $Body
        if ($r -eq $true) { $script:pass++; Write-Host ('  PASS  ' + $Name) -ForegroundColor Green }
        elseif ($r -is [string]) { $script:fail++; Write-Host ('  FAIL  ' + $Name + ' - ' + $r) -ForegroundColor Red }
        else { $script:fail++; Write-Host ('  FAIL  ' + $Name) -ForegroundColor Red }
    } catch {
        $script:fail++
        Write-Host ('  FAIL  ' + $Name + ' - ' + $_.Exception.Message) -ForegroundColor Red
    }
}

function AsJson { param([string]$Text)
    try { return ($Text | ConvertFrom-Json) } catch { return $null }
}

Write-Host ''
Write-Host ('live contract: ' + $Base) -ForegroundColor Cyan

# ---------------------------------------------------------------- the page ---
Check 'the dashboard page is served' {
    $s = Get-Status '/'
    if ($s -ne '200') { return ('status ' + $s) }
    $true
}

Check 'the page is gzipped when the client asks' {
    $raw = Get-Size '/'
    $gz  = Get-Size '/' @('-H', 'Accept-Encoding: gzip')
    if ($raw -le 0) { return 'could not measure the page size' }
    if ($gz -le 0 -or $gz -ge $raw) { return ('not compressed: raw=' + $raw + ' gzip=' + $gz) }
    $true
}

# ---------------------------------------------------------------- the stream ---
Check 'the event stream opens with an init frame' {
    $text = Get-Raw '/events' @('-N', '--max-time', '4')
    if ($text -notmatch '(?m)^data:\s*\{') { return 'no data frame' }
    $o = $null
    foreach ($line in ($text -split "`n")) {
        if ($line -like 'data:*') { $o = AsJson ($line -replace '^data:\s*', ''); break }
    }
    if (-not $o) { return 'first frame is not JSON' }
    if ($o.kind -ne 'init') { return ('kind=' + $o.kind) }
    if (-not $o.state) { return 'no state' }
    if (-not $o.state.agent) { return 'no agent block in init' }
    if (-not $o.state.engines) { return 'no engines block in init' }
    $true
}

Check 'a steady tick is small (the big blocks are sent on change)' {
    $text = Get-Raw '/events' @('-N', '--max-time', '4')
    $frames = @([regex]::Matches($text, '(?m)^data:\s*(\{.*)$'))
    if ($frames.Count -lt 2) { return ('only ' + $frames.Count + ' frame(s)') }
    $sizes = @()
    for ($i = 1; $i -lt $frames.Count; $i++) { $sizes += $frames[$i].Groups[1].Value.Length }
    $big = @($sizes | Where-Object { $_ -gt 8000 })
    if ($big.Count) { return ('tick frames still carry ' + ($big -join ',') + ' bytes') }
    $true
}

# ----------------------------------------------------------------- the runs ---
$agent = $null
Check '/api/agent lists runs' {
    $script:agent = AsJson (Get-Raw '/api/agent')
    if (-not $script:agent -or -not $script:agent.ok) { return 'not ok' }
    if ($null -eq $script:agent.jobs) { return 'no jobs array' }
    $true
}

Check 'every listed run can be opened' {
    $bad = @()
    foreach ($j in @($script:agent.jobs | Select-Object -First 12)) {
        $o = AsJson (Get-Raw ('/api/agent/jobs/' + [uri]::EscapeDataString([string]$j.id)))
        if (-not $o -or -not $o.ok) { $bad += [string]$j.id }
    }
    if ($bad.Count) { return ('could not open: ' + ($bad -join ', ')) }
    $true
}

Check 'routines are one per name' {
    $o = AsJson (Get-Raw '/api/agent/routines')
    if (-not $o -or -not $o.ok) { return 'not ok' }
    $names = @($o.routines | ForEach-Object { [string]$_.name })
    if ($names.Count -eq 0) { return 'no routines' }
    $dupes = @($names | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
    if ($dupes.Count) { return ('duplicate names: ' + ($dupes -join ', ')) }
    $true
}

Check 'no scheduled run is filed as unsorted' {
    $loose = @($script:agent.jobs | Where-Object { [string]$_.schedule -and -not [string]$_.project })
    if ($loose.Count) { return ('scheduled but unsorted: ' + (($loose | ForEach-Object { $_.id }) -join ', ')) }
    $true
}

Check 'projects include Automated' {
    $lib = AsJson (Get-Raw '/api/agent/library')
    if (-not $lib -or -not $lib.ok) { return 'library not ok' }
    $names = @($lib.projects | ForEach-Object { [string]$_.name })
    if ($names -notcontains 'Automated') { return ('projects: ' + ($names -join ', ')) }
    $true
}

# ---------------------------------------------------------------- the games ---
Check 'live games answers with names' {
    $o = AsJson (Get-Raw '/api/modules/games/live')
    if (-not $o -or -not $o.ok) { return 'not ok' }
    if ($null -eq $o.live) { return 'no live count' }
    foreach ($g in @($o.games)) {
        if (-not $g.title) { return ('a live game has no title: ' + ($g | ConvertTo-Json -Compress)) }
    }
    $true
}

Check 'the games pause switch answers' {
    $o = AsJson (Get-Raw '/api/modules/games/power')
    if (-not $o -or -not $o.ok) { return 'not ok' }
    if ($null -eq $o.paused) { return 'no paused flag' }
    $true
}

# ------------------------------------------------------------ the front door ---
Check 'the HTTPS page reports the real Caddy' {
    $o = AsJson (Get-Raw '/api/modules/tls/status')
    if (-not $o -or -not $o.ok) { return 'not ok' }
    if (-not $o.installed) { return ('Caddy not found at ' + $o.exe) }
    if (-not $o.running) { return 'front door not running' }
    $true
}

# ------------------------------------------------------------------ the rest ---
foreach ($p in @('/api/tools', '/api/apps', '/api/settings', '/api/models', '/starlanes', '/games', '/taptap')) {
    $one = $p
    Check ('200 for ' + $one) {
        $s = Get-Status $one
        if ($s -ne '200') { return ('status ' + $s) }
        $true
    }
}

Check 'the update check no longer claims its script is missing' {
    $o = AsJson (Get-Raw '/api/update')
    if (-not $o) { return 'not JSON' }
    if ($o.ok -eq $false -and [string]$o.error -match 'is missing from this checkout') { return ('still missing: ' + $o.error) }
    $true
}

try { Remove-Item -LiteralPath $script:sink -Force -ErrorAction SilentlyContinue } catch { }

Write-Host ''
if ($script:fail) { Write-Host ('  ' + $script:pass + ' passed, ' + $script:fail + ' FAILED') -ForegroundColor Red }
else { Write-Host ('  ' + $script:pass + ' passed, 0 failed') -ForegroundColor Green }
exit $(if ($script:fail) { 1 } else { 0 })
