# tools\test-hostkey.ps1
#
# The games-only host credential: a tablet presents the key once and gets a
# pa_games cookie scoped to /api/modules/games; with it the games API treats it as
# the host (list, links, unredacted state) and nothing else on the origin sees it.
# A wrong key is refused, and clearing the key ends the cookie's power.
# Run: pwsh -File .\tools\test-hostkey.ps1
param(
    [string]$HostBase = 'http://127.0.0.1:7795',
    [string]$Base = 'http://192.168.123.132:7795',
    # 0 means "the newest live table": a fixed id stops existing and the test then
    # fails for a reason that has nothing to do with the host key.
    [int]$Table = 0
)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host ('  ok   ' + $Name) -ForegroundColor DarkGreen }
    else { Write-Host ('  FAIL ' + $Name + ' ' + $Detail) -ForegroundColor Red; $script:fail++ }
}
$token = [string](Get-Content (Join-Path $root 'ollamamon.settings.json') -Raw | ConvertFrom-Json).auth.token
$hostHeaders = @{ Authorization = 'Bearer ' + $token }
if (-not $Table) {
    $list = @((Invoke-RestMethod ($HostBase + '/api/modules/games') -Headers $hostHeaders -TimeoutSec 30).games)
    $pick = @($list | Where-Object { [string]$_.status -eq 'live' })[0]
    if (-not $pick) { Write-Host '  no live table to test against - open one first' -ForegroundColor Red; exit 1 }
    $Table = [int]$pick.id
    Write-Host ('  note testing against table #' + $Table + ' (' + [string]$pick.title + ')') -ForegroundColor DarkGray
}
function JsonPost([string]$Url, $Body, $Session = $null, $Headers = $null) {
    $p = @{ Uri = $Url; Method = 'Post'; ContentType = 'application/json'; Body = $Body; TimeoutSec = 30; UseBasicParsing = $true }
    if ($Session) { $p['WebSession'] = $Session }
    if ($Headers) { $p['Headers'] = $Headers }
    return Invoke-WebRequest @p
}

$current = Invoke-RestMethod ($HostBase + '/api/modules/games/host') -Headers $hostHeaders -TimeoutSec 30
$created = $false
if (-not $current.configured) {
    $created = $true
    $current = Invoke-RestMethod ($HostBase + '/api/modules/games/host') -Method Post -Headers $hostHeaders -ContentType 'application/json' -Body '{}' -TimeoutSec 30
}
Check 'a games host key exists' ([bool]$current.token -and ([string]$current.token).Length -ge 16)
$key = [string]$current.token

# A tablet provisioning itself: no session, only the key.
$ws = New-Object Microsoft.PowerShell.Commands.WebRequestSession
$prov = JsonPost ($Base + '/api/modules/games/host') (@{ token = $key } | ConvertTo-Json -Compress) $ws
$cookie = [string]$prov.Headers['Set-Cookie']
Check 'the key provisions a cookie' ([int]$prov.StatusCode -eq 200 -and $cookie -match 'pa_games=')
Check 'the cookie is games-only' ($cookie -match 'Path=/api/modules/games' -and $cookie -match 'HttpOnly')
Check 'the cookie is not Secure on plain LAN' ($Base -like 'https://*' -or $cookie -notmatch 'Secure')

try {
    $list = Invoke-RestMethod ($Base + '/api/modules/games') -WebSession $ws -TimeoutSec 30
    Check 'the cookie can list the tables' ($list.ok -eq $true)
} catch { Check 'the cookie can list the tables' $false $_.Exception.Message }

try {
    $state = Invoke-RestMethod ($Base + '/api/modules/games/state?id=' + $Table) -WebSession $ws -TimeoutSec 30
    Check 'the cookie sees the unredacted state' ($null -eq $state.mySeat -and @($state.legal).Count -gt 0 -and @($state.state.seats | Where-Object { @($_.hand).Count -gt 0 }).Count -gt 0)
} catch { Check 'the cookie sees the unredacted state' $false $_.Exception.Message }

try {
    $links = Invoke-RestMethod ($Base + '/api/modules/games/links?id=' + $Table) -WebSession $ws -TimeoutSec 30
    Check 'the cookie can read the invite links' (@($links.links).Count -gt 0)
} catch { Check 'the cookie can read the invite links' $false $_.Exception.Message }

$bad = New-Object Microsoft.PowerShell.Commands.WebRequestSession
try {
    JsonPost ($Base + '/api/modules/games/host') (@{ token = 'wrong_key_1234567890' } | ConvertTo-Json -Compress) $bad | Out-Null
    Check 'a wrong key is refused' $false
} catch {
    $resp = $_.Exception.Response
    Check 'a wrong key is refused' ($resp -and [int]$resp.StatusCode -eq 403) $(if ($resp) { [int]$resp.StatusCode } else { $_.Exception.Message })
}

if ($created) {
    Invoke-RestMethod ($HostBase + '/api/modules/games/host') -Method Delete -Headers $hostHeaders -TimeoutSec 30 | Out-Null
    try {
        Invoke-RestMethod ($Base + '/api/modules/games') -WebSession $ws -TimeoutSec 20 | Out-Null
        Check 'clearing the key ends the cookie''s power' $false
    } catch {
        $resp = $_.Exception.Response
        Check 'clearing the key ends the cookie''s power' ($resp -and [int]$resp.StatusCode -eq 403) $(if ($resp) { [int]$resp.StatusCode } else { $_.Exception.Message })
    }
} else {
    Write-Host '  note a host key was already configured; left in place' -ForegroundColor DarkGray
}

if ($fail) { Write-Host ('FAIL (' + $fail + ')') -ForegroundColor Red; exit 1 }
Write-Host 'PASS' -ForegroundColor Green
