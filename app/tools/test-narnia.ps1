# tools\test-narnia.ps1
#
# The Campaign of Narnia pack, checked where a grand-strategy pack usually breaks:
# the deal and the capitals, a capture (including the stronghold's two extra losses
# and a fallen capital), the reinforcement arithmetic, the referee refusing illegal
# moves, and a seat reaching 30 victory points.
# Run: pwsh -File .\tools\test-narnia.ps1

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$mod = Import-Module (Join-Path $root 'modules\narnia\narnia.psm1') -Force -PassThru -DisableNameChecking -WarningAction SilentlyContinue
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host ('  ok   ' + $Name) -ForegroundColor DarkGreen }
    else { Write-Host ('  FAIL ' + $Name + ' ' + $Detail) -ForegroundColor Red; $script:fail++ }
}
function Snap($s) { $s | ConvertTo-Json -Depth 14 | ConvertFrom-Json }
function Seats([int]$n) { @(0..($n - 1) | ForEach-Object { [pscustomobject]@{ i = $_ } }) }
function Set-Terr($s, $id, $armies, $owner) {
    $t = @($s.territories | Where-Object { $_.id -eq $id })[0]
    $t.armies = $armies
    if ($null -ne $owner) { $t.owner = $owner }
    $s.territories = @(@($s.territories) | ForEach-Object { if ($_.id -eq $id) { $t } else { $_ } })
    return $s
}

& $mod {
    $s = Snap (New-GameState -Seats (Seats 2))
    Check 'two seats, 32 territories dealt' (@($s.territories).Count -eq 32 -and @($s.seats).Count -eq 2)
    Check 'nobody owns nothing' (@($s.territories | Where-Object { $_.owner -lt 0 }).Count -eq 0)
    Check 'each seat starts with a quest, an objective and an artefact' (
        @($s.seats | Where-Object { -not $_.quest -or -not $_.objective -or @($_.artefacts).Count -lt 1 }).Count -eq 0)
    Check 'the first faction is the Narnian Kingdom' ([string]$s.seats[0].faction -eq 'NARNIA')

    # Setup: each seat picks a capital; the second choice ends setup.
    $cap0 = @($s.territories | Where-Object { $_.owner -eq 0 })[0].id
    $r = Apply-Move -State $s -Seat 0 -Move ('capital ' + $cap0)
    Check 'a seat can choose its capital' ($r.state.seats[0].capital -eq $cap0)
    $s = Snap $r.state
    $cap1 = @($s.territories | Where-Object { $_.owner -eq 1 })[0].id
    $r = Apply-Move -State $s -Seat 1 -Move ('capital ' + $cap1)
    Check 'setup ends once every capital is chosen' ([string]$r.state.phase -eq 'reinforce')
    $s = Snap (Start-Turn -State (Snap $r.state) -Seat 0)
    Check 'the first round starts with reinforcements' ([int]$s.round -eq 1 -and [int]$s.reserves -gt 0) ('reserves ' + $s.reserves)

    # A targeted event (earthquake, rebellion) blocks the turn until it is answered.
    if ($s.pendingEvent) {
        $ev = @(Get-LegalMoves -State $s -Seat 0)[0].id
        $s = Snap (Apply-Move -State $s -Seat 0 -Move $ev).state
    }
    Check 'the event is resolved before the turn continues' ($null -eq $s.pendingEvent)

    # Placement spends the reserve and adds the armies.
    $before = [int](@($s.territories | Where-Object { $_.id -eq $cap0 })[0].armies)
    $r = Apply-Move -State $s -Seat 0 -Move ('place ' + $cap0 + ' 2')
    Check 'placing two armies spends two' ([int]$r.state.reserves -eq [int]$s.reserves - 2)
    Check 'placing two armies adds two' ([int](@($r.state.territories | Where-Object { $_.id -eq $cap0 })[0].armies) -eq $before + 2)
    try { Apply-Move -State $r.state -Seat 0 -Move ('place ' + $cap0 + ' 99'); Check 'it cannot place more than the reserve' $false }
    catch { Check 'it cannot place more than the reserve' $true }

    # A capture, on a pair that really is adjacent.
    $s = Snap $r.state
    $s.reserves = 0
    $pair = $null
    foreach ($t in @($s.territories | Where-Object { $_.owner -eq 0 })) {
        foreach ($nid in (Get-NNeighbours ([string]$t.id))) {
            $n = @($s.territories | Where-Object { $_.id -eq $nid })[0]
            if ($n -and [int]$n.owner -eq 1) { $pair = @([string]$t.id, [string]$nid); break }
        }
        if ($pair) { break }
    }
    $from = @($s.territories | Where-Object { $_.id -eq $pair[0] })[0]
    $to = @($s.territories | Where-Object { $_.id -eq $pair[1] })[0]
    $s = Set-Terr $s $from.id 20 0
    $s = Set-Terr $s $to.id 1 1
    $s.territories = @(@($s.territories) | ForEach-Object {
            if ($_.id -eq $to.id) { $_.stronghold = $true }
            $_
        })
    $r = Apply-Move -State $s -Seat 0 -Move ('attack ' + $from.id + ' ' + $to.id)
    Check 'a battle resolves and reports its dice' ([string]$r.note -match 'dice') $r.note
    # Keep attacking until the single defender is gone (a capital's +2 to its dice
    # can make it take more than one round), then advance.
    $guard = 0
    while (-not $r.state.pendingAdvance -and $guard -lt 20) {
        $r = Apply-Move -State $r.state -Seat 0 -Move ('attack ' + $from.id + ' ' + $to.id)
        $guard++
    }
    Check 'an overwhelming force captures a stronghold' ([bool]$r.state.pendingAdvance) $r.note
    $armiesBefore = [int](@($r.state.territories | Where-Object { $_.id -eq $from.id })[0].armies)
    $r2 = Apply-Move -State $r.state -Seat 0 -Move 'advance 3'
    $after = @($r2.state.territories | Where-Object { $_.id -eq $to.id })[0]
    Check 'the captured territory changes hands' ([int]$after.owner -eq 0)
    Check 'the stronghold costs two more armies than were advanced' (
        [int](@($r2.state.territories | Where-Object { $_.id -eq $from.id })[0].armies) -eq $armiesBefore - 3 - 2) ('before ' + $armiesBefore)
    Check 'advancing is not a whole turn' ($r2.turnDone -eq $false)

    # A capital falling costs its owner 5 VP and leaves them without a capital.
    $s = Snap $r2.state
    $s.seats[1].penaltyVP = 0
    $s.seats[1].capital = $to.id
    $s.territories = @(@($s.territories) | ForEach-Object {
            if ($_.id -eq $to.id) { $_.capital = 1 }
            $_
        })
    $s = Set-Terr $s $to.id 1 0
    $s = Set-Terr $s $from.id 20 0
    $s = Set-Terr $s $to.id 1 1
    $r = Apply-Move -State $s -Seat 0 -Move ('attack ' + $from.id + ' ' + $to.id)
    $guard = 0
    while (-not $r.state.pendingAdvance -and $guard -lt 12) {
        $r = Apply-Move -State $r.state -Seat 0 -Move ('attack ' + $from.id + ' ' + $to.id); $guard++
    }
    $r = Apply-Move -State $r.state -Seat 0 -Move 'advance 3'
    Check 'a fallen capital clears the seat capital' ([string]$r.state.seats[1].capital -eq '')
    Check 'a fallen capital costs 5 VP' ([int]$r.state.seats[1].penaltyVP -eq 5)

    # The referee must refuse nonsense.
    $one = Snap (New-GameState -Seats (Seats 2))
    $one.seats[0].capital = 'CAIR_PARAVEL'; $one.seats[1].capital = 'TASHBAAN'
    $one.phase = 'reinforce'
    $one = Snap (Start-Turn -State $one -Seat 0)
    $one.reserves = 0
    try { Apply-Move -State $one -Seat 0 -Move 'attack CAIR_PARAVEL TASHBAAN'; Check 'it refuses an attack that is not adjacent' $false }
    catch { Check 'it refuses an attack that is not adjacent' $true }
    try { Apply-Move -State $one -Seat 0 -Move 'attack CAIR_PARAVEL CAIR_PARAVEL'; Check 'it refuses an attack on itself' $false }
    catch { Check 'it refuses an attack on itself' $true }
    try { Apply-Move -State $one -Seat 0 -Move 'advance 1'; Check 'it refuses an advance with no capture' $false }
    catch { Check 'it refuses an advance with no capture' $true }
    try { Apply-Move -State $one -Seat 0 -Move 'freeze TASHBAAN'; Check 'only the White Witch may freeze' $false }
    catch { Check 'only the White Witch may freeze' $true }

    # Victory points: 30 wins.
    $s = Snap $one
    $s.reserves = 0
    if ($s.pendingEvent) {
        $ev = @(Get-LegalMoves -State $s -Seat 0)[0].id
        $s = Snap (Apply-Move -State $s -Seat 0 -Move $ev).state
        $s.reserves = 0
    }
    $s.seats[0].bonusVP = 30
    $r = Apply-Move -State $s -Seat 0 -Move 'end'
    $w = Get-Winner -State $r.state
    Check 'thirty victory points wins the game' ($w -and [int]$w.seat -eq 0) (($w | ConvertTo-Json -Compress))

    # The board: one map panel, one node per territory, edges, and clickable nodes.
    $bs = Snap $one
    $bs.reserves = 5
    $b = @(Get-Board -State $bs -Seat 0)
    Check 'the board is one map panel' ($b.Count -eq 1 -and [string]$b[0].kind -eq 'map')
    Check 'the map has a node per territory' (@($b[0].nodes).Count -eq 32)
    Check 'the map has edges and names its squares' (@($b[0].edges).Count -gt 20 -and @($b[0].nodes | Where-Object { $_.square }).Count -eq 32)
    Check 'placement is one click on an owned territory' (@($b[0].nodes | Where-Object { $_.move -like 'place *' }).Count -gt 0)
}

if ($fail) { Write-Host ('FAIL (' + $fail + ')') -ForegroundColor Red; exit 1 }
Write-Host 'PASS' -ForegroundColor Green
