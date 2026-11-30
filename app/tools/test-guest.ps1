# tools\test-guest.ps1
#
# The guest client's contract: /play works without an account, the PWA files are
# public, the host-only routes are not, a seat key opens exactly one table and the
# state is redacted for that seat, and a wrong key does not.
#
# The checks must come from a **non-loopback** address, because loopback is the host.
#   pwsh -File .\tools\test-guest.ps1 -Base http://192.168.123.132:7795
#   pwsh -File .\tools\test-guest.ps1 -Base https://agent.example.com -Table 32
param(
    [string]$Base = 'http://192.168.123.132:7795',
    # 0 means "the newest live table": a hard-coded id rots the moment a table is
    # removed, and the test then fails for a reason that has nothing to do with the
    # guest client.
    [int]$Table = 0,
    [switch]$Flood
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host ('  ok   ' + $Name) -ForegroundColor DarkGreen }
    else { Write-Host ('  FAIL ' + $Name + ' ' + $Detail) -ForegroundColor Red; $script:fail++ }
}
function Code([string]$Url) {
    try {
        $r = Invoke-WebRequest $Url -UseBasicParsing -TimeoutSec 20 -MaximumRedirection 0 -ErrorAction Stop
        return [int]$r.StatusCode
    } catch {
        $resp = $_.Exception.Response
        if ($resp) { return [int]$resp.StatusCode }
        return 0
    }
}
function Json([string]$Url) {
    try { return Invoke-RestMethod $Url -TimeoutSec 25 } catch { return $null }
}

$token = ''
try { $token = [string](Get-Content (Join-Path $root 'ollamamon.settings.json') -Raw | ConvertFrom-Json).auth.token } catch { }
$hostHeaders = @{ Authorization = 'Bearer ' + $token }
$hostBase = 'http://127.0.0.1:7795'

if (-not $Table) {
    $list = @((Invoke-RestMethod ($hostBase + '/api/modules/games') -Headers $hostHeaders -TimeoutSec 30).games)
    $pick = @($list | Where-Object { [string]$_.status -eq 'live' })[0]
    if (-not $pick) { Write-Host '  no live table to test against - open one first' -ForegroundColor Red; exit 1 }
    $Table = [int]$pick.id
    Write-Host ('  note testing against table #' + $Table + ' (' + [string]$pick.title + ')') -ForegroundColor DarkGray
}

Check 'the base is not loopback (loopback is the host)' ($Base -notmatch '127\.0\.0\.1|localhost')
Check '/play redirects to /play/' ((Code ($Base + '/play')) -eq 302) ('got ' + (Code ($Base + '/play')))
Check '/play/ is the guest page' ((Code ($Base + '/play/')) -eq 200)
Check 'the manifest is public' ((Code ($Base + '/play/manifest.webmanifest')) -eq 200)
Check 'the service worker is public' ((Code ($Base + '/play/sw.js')) -eq 200)
Check 'the icon is public' ((Code ($Base + '/play/icon-192.png')) -eq 200)
Check 'the shared theme is public' ((Code ($Base + '/assets/theme.css')) -eq 200)
Check 'the QR library is public' ((Code ($Base + '/assets/qrcode.js')) -eq 200)

Check 'the table list is host only' ((Code ($Base + '/api/modules/games')) -eq 403)
Check 'invite links are host only' ((Code ($Base + '/api/modules/games/links?id=' + $Table)) -eq 403)
Check 'state without a key is refused' ((Code ($Base + '/api/modules/games/state?id=' + $Table)) -eq 403)
Check 'state with a wrong key is refused' ((Code ($Base + '/api/modules/games/state?id=' + $Table + '&key=notarealkey')) -eq 403)

$links = $null
try { $links = Invoke-RestMethod ($hostBase + '/api/modules/games/links?id=' + $Table) -Headers $hostHeaders -TimeoutSec 25 } catch { }
$seat = @($links.links)[0]
Check 'the host can mint a seat link' ($null -ne $seat -and [string]$seat.key -ne '')
if (-not $seat) { Write-Host ('FAIL (' + $fail + ')') -ForegroundColor Red; exit 1 }

$g = Json ($Base + '/api/modules/games/state?id=' + $Table + '&key=' + $seat.key)
Check 'a valid key opens the table' ($null -ne $g -and $g.ok -ne $false)
Check 'the key resolves one seat' ($null -ne $g.mySeat -and [int]$g.mySeat.i -eq [int]$seat.seat)
Check 'the table is the one the key belongs to' ([int]$g.id -eq $Table)
if ($g.pack -eq 'nonsense' -or $g.pack -eq 'uno' -or $g.pack -eq 'risk') {
    $counts = @($g.state.hands | ForEach-Object { @($_).Count })
    if ($g.pack -eq 'nonsense') { $counts = @($g.state.seats | ForEach-Object { @($_.hand).Count }) }
    $others = 0
    for ($i = 0; $i -lt $counts.Count; $i++) { if ($i -ne [int]$seat.seat) { $others += [int]$counts[$i] } }
    Check 'other hands are redacted' ($others -eq 0) ('counts ' + ($counts -join ','))
    Check 'the draw pile is hidden' (@($g.state.deck).Count -eq 0)
}
if ($g.pack -eq 'narnia') {
    $leak = @($g.state.seats | Where-Object { [int]$_.i -ne [int]$seat.seat -and ([string]$_.objective -or $_.quest) }).Count
    Check 'other quests and objectives are redacted' ($leak -eq 0)
}
if ($g.pack -eq 'battleships') {
    $enemy = @($g.state.ships | Where-Object { [int]$_.seat -ne [int]$seat.seat -and -not [bool]$_.sunk }).Count
    Check 'the enemy fleet is redacted' ($enemy -eq 0)
}
$foreignContacts = @($g.seats | Where-Object { [int]$_.i -ne [int]$seat.seat -and [string]$_.contact }).Count
Check 'other players'' phone numbers are blank' ($foreignContacts -eq 0)

if ([int]$g.turn -ne [int]$seat.seat) {
    # The seat-to-move's legal list is that player's hand in a card game; a guest
    # off turn must not be handed it.
    Check 'a guest off turn is offered no moves' (@($g.legal).Count -eq 0) ('legal ' + @($g.legal).Count)
    $seatInView = [regex]::Match([string]$g.board, 'seat (\d+)')
    if ($seatInView.Success) {
        Check 'the text view is the guest''s own seat' ([int]$seatInView.Groups[1].Value -eq ([int]$seat.seat + 1)) ('view says seat ' + $seatInView.Groups[1].Value)
    }
}

# A move that the rules refuse still proves the key passed the gate: the answer is a
# rules error (400), not the 403 a stranger gets.
$bad = $null
try {
    $bad = Invoke-RestMethod ($Base + '/api/modules/games/move') -Method Post -ContentType 'application/json' `
        -Body (@{ id = $Table; move = '__not_a_move__'; key = $seat.key } | ConvertTo-Json -Compress) -TimeoutSec 25
} catch {
    $resp = $_.Exception.Response
    if ($resp) { Check 'a key may reach the referee (which refuses the move)' ([int]$resp.StatusCode -eq 400) ('got ' + [int]$resp.StatusCode) }
    else { Check 'a key may reach the referee (which refuses the move)' $false $_.Exception.Message }
}
if ($bad -ne $null) { Check 'a key may reach the referee (which refuses the move)' ($bad.ok -eq $false) }

$chat = $null
$probe = 'guest test ' + (Get-Date).ToString('HHmmss')
try {
    $chat = Invoke-RestMethod ($Base + '/api/modules/games/chat') -Method Post -ContentType 'application/json' `
        -Body (@{ id = $Table; text = $probe; key = $seat.key } | ConvertTo-Json -Compress) -TimeoutSec 25
} catch { }
Check 'a seated guest can speak' ($null -ne $chat -and $chat.ok -eq $true -and @($chat.chat | Where-Object { $_.text -eq $probe }).Count -eq 1)

# -Flood is off by default: 125 requests take a few seconds, and they fill the
# address bucket for a minute. It proves the 429 exists rather than trusting the code.
if ($Flood) {
    $fake = 'flood' + (Get-Random -Minimum 100000 -Maximum 999999)
    $codes = @()
    for ($i = 0; $i -lt 125; $i++) { $codes += (Code ($Base + '/api/modules/games/state?id=' + $Table + '&key=' + $fake)) }
    $limited = @($codes | Where-Object { $_ -eq 429 }).Count
    Check 'the guest endpoints are rate limited' ($limited -gt 0) (($codes | Group-Object | ForEach-Object { $_.Name + ' x' + $_.Count }) -join ', ')
}

if ($fail) { Write-Host ('FAIL (' + $fail + ')') -ForegroundColor Red; exit 1 }
Write-Host 'PASS' -ForegroundColor Green
