# tools\test-identity.ps1
#
# The invite that proves a person, not just a link. An invite carries a *ticket*,
# the guest asks for a code, the code goes to the seat's phone or email (or the
# host reads it out when neither is set up), and only then does the server mint a
# pa_guest session that names the person. With it the guest sees their own tables
# and their own seat; without it the table is closed.
#
# Run: pwsh -File .\tools\test-identity.ps1
param(
    [string]$HostBase = 'http://127.0.0.1:7795',
    [string]$Base = 'http://192.168.123.132:7795'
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
function Post([string]$Url, $Body, $Session = $null, $Headers = $null) {
    $p = @{ Uri = $Url; Method = 'Post'; ContentType = 'application/json'; Body = ($Body | ConvertTo-Json -Depth 6 -Compress); TimeoutSec = 60; UseBasicParsing = $true }
    if ($Session) { $p['WebSession'] = $Session }
    if ($Headers) { $p['Headers'] = $Headers }
    return Invoke-WebRequest @p
}
function PostJson([string]$Url, $Body, $Session = $null, $Headers = $null) {
    try { return ((Post $Url $Body $Session $Headers).Content | ConvertFrom-Json) }
    catch {
        $r = $_.Exception.Response
        $code = $(if ($r) { [int]$r.StatusCode } else { 0 })
        # PowerShell 7 keeps the error body here; the stream is gone by now.
        $text = [string]$_.ErrorDetails.Message
        if (-not $text) { $text = $_.Exception.Message }
        return [pscustomobject]@{ ok = $false; error = $text; status = $code }
    }
}

# A table of two people with no phone and no email: the honest hard case, where the
# host has to read the code out. Nothing is sent anywhere by this test.
$created = PostJson ($HostBase + '/api/modules/games/create') @{
    pack = 'nonsense'; title = 'identity test'; seats = @(
        @{ kind = 'human'; who = 'Identity A'; name = 'Identity A' },
        @{ kind = 'human'; who = 'Identity B'; name = 'Identity B' })
} $null $hostHeaders
Check 'a table is opened for the test' ($created.ok -eq $true) ([string]$created.error)
if (-not $created.ok) { Write-Host 'FAIL' -ForegroundColor Red; exit 1 }
$table = [int]$created.id

try {
    $links = Invoke-RestMethod ($HostBase + '/api/modules/games/links?id=' + $table) -Headers $hostHeaders -TimeoutSec 30
    $a = @($links.links)[0]
    $b = @($links.links)[1]
    Check 'every human seat has a ticket' ([bool]$a.ticket -and ([string]$a.ticket).Length -ge 12)
    Check 'the key is still there for a direct link' ([bool]$a.key)
    Check 'a seat with no contact says so' ($a.phone -eq '' -and $a.email -eq '')

    $claim = Invoke-RestMethod ($Base + '/api/modules/games/claim?t=' + $a.ticket) -TimeoutSec 30
    Check 'the ticket names one seat and one table' ($claim.ok -eq $true -and [int]$claim.table -eq $table -and [int]$claim.seat -eq 0)
    Check 'the claim screen knows a code is needed' ($claim.code -eq $true)
    Check 'no delivery channel is offered for a contactless seat' (@($claim.channels).Count -eq 0)

    $bad = PostJson ($Base + '/api/modules/games/claim') @{ t = 'notarealticket1234' }
    Check 'a nonsense ticket is refused' ($bad.ok -eq $false -and [int]$bad.status -eq 404) ([string]$bad.status)

    # The host asks for a code; with no transport the digits come back to the host.
    $sent = PostJson ($Base + '/api/modules/games/claim') @{ t = $a.ticket } $null $hostHeaders
    $code = [string]$sent.code
    Check 'the host can get a code to read out' ($sent.ok -eq $true -and $code -match '^\d{6}$') ([string]$sent.error)
    Check 'it says the seat has no address' ($sent.channel -eq 'read')

    $pending = Invoke-RestMethod ($HostBase + '/api/modules/games/claims?id=' + $table) -Headers $hostHeaders -TimeoutSec 30
    Check 'the host sees the pending code' (@($pending.claims | Where-Object { [string]$_.code -eq $code }).Count -eq 1)
    $guestTry = PostJson ($Base + '/api/modules/games/claims?id=' + $table) @{}
    Check 'a guest cannot read the codes' ($guestTry.ok -eq $false) ([string]$guestTry.status)

    $wrong = PostJson ($Base + '/api/modules/games/claim') @{ t = $a.ticket; code = '000000' }
    Check 'a wrong code is refused' ($wrong.ok -eq $false -and [string]$wrong.error -match 'not right') ([string]$wrong.error)

    $ws = New-Object Microsoft.PowerShell.Commands.WebRequestSession
    $good = PostJson ($Base + '/api/modules/games/claim') @{ t = $a.ticket; code = $code } $ws
    Check 'the right code verifies the browser' ($good.ok -eq $true -and $good.verified -eq $true) ([string]$good.error)
    $cookie = [string]($ws.Cookies.GetAllCookies() | ForEach-Object { $_.Name + '@' + $_.Path + '@' + $_.HttpOnly } )
    Check 'the session cookie is HttpOnly and games-only' ($cookie -match 'pa_guest@/api/modules/games@True') $cookie

    $again = PostJson ($Base + '/api/modules/games/claim') @{ t = $a.ticket; code = $code }
    Check 'a code cannot be replayed' ($again.ok -eq $false) ([string]$again.error)

    $lobby = Invoke-RestMethod ($Base + '/api/modules/games/guest') -WebSession $ws -TimeoutSec 30
    Check 'the lobby lists the tables this person holds' (@($lobby.seats | Where-Object { [int]$_.id -eq $table }).Count -eq 1)
    Check 'and it says which seat is theirs' (@($lobby.seats | Where-Object { [int]$_.id -eq $table -and [int]$_.seat -eq 0 }).Count -eq 1)
    Check 'their turn is marked' (@($lobby.seats | Where-Object { [int]$_.id -eq $table -and $_.myTurn -eq $true }).Count -eq 1)

    $anon = $null
    try { Invoke-RestMethod ($Base + '/api/modules/games/guest') -TimeoutSec 20 | Out-Null } catch { $anon = [int]$_.Exception.Response.StatusCode }
    Check 'the lobby is closed without a session' ($anon -eq 403) ([string]$anon)

    $closed = $null
    try { Invoke-RestMethod ($Base + '/api/modules/games/state?id=' + $table) -TimeoutSec 20 | Out-Null } catch { $closed = [int]$_.Exception.Response.StatusCode }
    Check 'the table is closed without a session or a key' ($closed -eq 403) ([string]$closed)

    $state = Invoke-RestMethod ($Base + '/api/modules/games/state?id=' + $table) -WebSession $ws -TimeoutSec 30
    Check 'the session sees its own seat' ($state.mySeat -and [int]$state.mySeat.i -eq 0) ('mySeat=' + [string]$state.mySeat)
    Check 'and is told it is not the host' ($state.host -eq $false) ('host=' + [string]$state.host)
    Check 'and may move' (@($state.legal).Count -gt 0) ('legal=' + @($state.legal).Count)
    $hands = @($state.state.seats | ForEach-Object { @($_.hand).Count })
    Check 'the other seat''s hand is redacted' (@($hands)[1] -eq 0 -or @($hands)[1] -eq $null) ('hands=' + ($hands -join ','))

    $firstMove = [string](@($state.legal)[0])
    $move = PostJson ($Base + '/api/modules/games/move') @{ id = $table; move = $firstMove } $ws
    Check 'the session can play its seat' ($move.ok -eq $true) ([string]$move.error)

    # A verified person is still only their own seat: a table they hold no seat at
    # stays closed, which is the difference between "signed in" and "signed in here".
    $other = PostJson ($HostBase + '/api/modules/games/create') @{
        pack = 'nonsense'; title = 'identity test (not theirs)'; seats = @(
            @{ kind = 'human'; who = 'Someone Else'; name = 'Someone Else' },
            @{ kind = 'human'; who = 'Someone Else'; name = 'Another'; email = 'nobody@example.invalid' })
    } $null $hostHeaders
    $otherTable = [int]$other.id
    try {
        $intruder = $null
        try { Invoke-RestMethod ($Base + '/api/modules/games/state?id=' + $otherTable) -WebSession $ws -TimeoutSec 20 | Out-Null } catch { $intruder = [int]$_.Exception.Response.StatusCode }
        Check 'a verified guest cannot open a table they do not sit at' ($intruder -eq 403) ([string]$intruder)
        $lob2 = Invoke-RestMethod ($Base + '/api/modules/games/guest') -WebSession $ws -TimeoutSec 30
        Check 'and it is not in their lobby' (@($lob2.seats | Where-Object { [int]$_.id -eq $otherTable }).Count -eq 0)

        # A seat that does have an email is offered email - the claim screen must not
        # offer WhatsApp it cannot send.
        $olinks = Invoke-RestMethod ($HostBase + '/api/modules/games/links?id=' + $otherTable) -Headers $hostHeaders -TimeoutSec 30
        $oe = @($olinks.links | Where-Object { [int]$_.seat -eq 1 })[0]
        $oclaim = Invoke-RestMethod ($Base + '/api/modules/games/claim?t=' + $oe.ticket) -TimeoutSec 30
        Check 'a seat with an email offers email only' ((@($oclaim.channels) -join ',') -eq 'email') ((@($oclaim.channels) -join ','))
    } finally {
        try { Invoke-RestMethod ($HostBase + '/api/modules/games/delete') -Method Post -Headers $hostHeaders -ContentType 'application/json' -Body (@{ id = $otherTable } | ConvertTo-Json -Compress) -TimeoutSec 30 | Out-Null } catch { }
    }

    # The older door still works: the seat's key opens its table with no code.
    $keyState = Invoke-RestMethod ($Base + '/api/modules/games/state?id=' + $table + '&key=' + $b.key) -TimeoutSec 30
    Check 'a direct key link still opens its seat' ($keyState.mySeat -and [int]$keyState.mySeat.i -eq 1)

    # Signing out forgets this browser.
    Invoke-RestMethod ($Base + '/api/modules/games/guest') -Method Delete -WebSession $ws -TimeoutSec 30 | Out-Null
    $after = $null
    try { Invoke-RestMethod ($Base + '/api/modules/games/guest') -WebSession $ws -TimeoutSec 20 | Out-Null } catch { $after = [int]$_.Exception.Response.StatusCode }
    Check 'signing out closes the lobby' ($after -eq 403) ([string]$after)
} finally {
    try { Invoke-RestMethod ($HostBase + '/api/modules/games/delete') -Method Post -Headers $hostHeaders -ContentType 'application/json' -Body (@{ id = $table } | ConvertTo-Json -Compress) -TimeoutSec 30 | Out-Null } catch { }
}

if ($fail) { Write-Host ('FAIL (' + $fail + ')') -ForegroundColor Red; exit 1 }
Write-Host 'PASS' -ForegroundColor Green
