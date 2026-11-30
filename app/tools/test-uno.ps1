# tools\test-uno.ps1
#
# The risky parts of Uno are the turn-order effects, because the host owns the turn
# order: a skip, a reverse (which plays again with two players) and a +2 all have to
# come back as an explicit nextSeat. This checks each of those, that a draw makes the
# same seat move again when the card is playable, and that a whole game finishes.
# Run: pwsh -File .\tools\test-uno.ps1

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$mod = Import-Module (Join-Path $root 'modules\uno\uno.psm1') -Force -PassThru -DisableNameChecking -WarningAction SilentlyContinue
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host ('  ok   ' + $Name) -ForegroundColor DarkGreen }
    else { Write-Host ('  FAIL ' + $Name + ' ' + $Detail) -ForegroundColor Red; $script:fail++ }
}
function Snap($s) { $s | ConvertTo-Json -Depth 12 | ConvertFrom-Json }

& $mod {
    function Seats([int]$n) { @(0..($n - 1) | ForEach-Object { [pscustomobject]@{ i = $_ } }) }
    function SetHand($s, $seat, $cards) {
        $hands = @()
        for ($i = 0; $i -lt [int]$s.players; $i++) { $hands += , @(@($s.hands)[$i]) }
        $hands[$seat] = @($cards)
        $s.hands = [object[]]$hands
        return $s
    }

    $s = Snap (New-GameState -Seats (Seats 4))
    Check 'four hands of seven' ((((@($s.hands)) | ForEach-Object { @($_).Count }) -join ',') -eq '7,7,7,7')
    Check 'the deck has 108 - 28 - 1 cards' (@($s.deck).Count -eq 79) ('got ' + @($s.deck).Count)
    Check 'the top card is coloured' ([string]$s.colour -ne '')

    $skip = SetHand (Snap (New-GameState -Seats (Seats 2))) 0 @('red:skip', 'blue:5')
    $skip.colour = 'red'; $skip.discard = @('red:4')
    $r = Apply-Move -State $skip -Seat 0 -Move 'play red:skip'
    Check 'a skip with two players plays again' ([int]$r.nextSeat -eq 0) ('got ' + $r.nextSeat)

    $rev = SetHand (Snap (New-GameState -Seats (Seats 4))) 1 @('red:reverse', 'blue:5')
    $rev.colour = 'red'; $rev.discard = @('red:4')
    $r = Apply-Move -State $rev -Seat 1 -Move 'play red:reverse'
    Check 'a reverse turns the direction round' ([int]$r.state.dir -eq -1)
    Check 'a reverse hands the move backwards' ([int]$r.nextSeat -eq 0) ('got ' + $r.nextSeat)

    $d2 = SetHand (Snap (New-GameState -Seats (Seats 3))) 0 @('red:draw2', 'blue:5')
    $d2.colour = 'red'; $d2.discard = @('red:4')
    $before = @(@($d2.hands)[1]).Count
    $r = Apply-Move -State $d2 -Seat 0 -Move 'play red:draw2'
    Check 'a +2 gives the next seat two cards' (@(@($r.state.hands)[1]).Count -eq $before + 2)
    Check 'a +2 skips that seat' ([int]$r.nextSeat -eq 2) ('got ' + $r.nextSeat)

    $w4 = SetHand (Snap (New-GameState -Seats (Seats 2))) 0 @('wild4', 'blue:5')
    $w4.colour = 'red'; $w4.discard = @('red:4')
    try { Apply-Move -State $w4 -Seat 0 -Move 'play wild4'; Check 'a wild needs a colour' $false }
    catch { Check 'a wild needs a colour' ($_.Exception.Message -match 'colour') }
    $r = Apply-Move -State $w4 -Seat 0 -Move 'play wild4 green'
    Check 'a wild sets the colour' ([string]$r.state.colour -eq 'green')
    Check 'a +4 gives the next seat four cards' (@(@($r.state.hands)[1]).Count -eq 11)

    # Draw: if the card drawn can be played the same seat moves again, which is
    # turnDone = false, and only that card (or pass) is legal afterwards.
    $draw = Snap (New-GameState -Seats (Seats 2))
    $draw.colour = 'red'; $draw.discard = @('red:4')
    $draw.deck = @('red:9', 'blue:2', 'green:3')
    $r = Apply-Move -State $draw -Seat 0 -Move 'draw'
    Check 'a playable draw keeps the seat' ([bool]$r.turnDone -eq $false)
    $after = Snap $r.state
    $ids = @(Get-LegalMoves -State $after -Seat 0 | ForEach-Object { $_.id })
    Check 'after that draw only the card or pass is legal' (($ids -contains 'play red:9') -and ($ids -contains 'pass') -and ($ids -contains 'draw' -eq $false)) ('legal: ' + ($ids -join ','))

    # A whole game, with the naive policy the host would see from a model.
    $ok = 0
    for ($g = 0; $g -lt 3; $g++) {
        $s = Snap (New-GameState -Seats (Seats 4))
        $seat = 0; $n = 0
        while ($null -eq (Get-Winner -State $s) -and $n -lt 1500) {
            $legal = @(Get-LegalMoves -State $s -Seat $seat)
            if (-not $legal.Count) { break }
            $play = @($legal | Where-Object { $_.id -like 'play *' })
            $move = if ($play.Count) { $play[0].id } elseif (@($legal | Where-Object { $_.id -eq 'pass' }).Count) { 'pass' } else { 'draw' }
            $r = Apply-Move -State $s -Seat $seat -Move $move
            $s = Snap $r.state
            $n++
            if (-not $r.turnDone) { continue }
            $seat = $(if ($null -ne $r.nextSeat) { [int]$r.nextSeat } else { ($seat + 1) % 4 })
        }
        if ($null -ne (Get-Winner -State $s)) { $ok++ }
    }
    Check 'three whole games finish' ($ok -eq 3) ('finished ' + $ok + ' of 3')

    $b = @(Get-Board -State $s -Seat 0)
    Check 'the board is two card panels' ($b.Count -eq 2 -and $b[0].kind -eq 'cards' -and $b[1].kind -eq 'cards')
}

if ($fail) { Write-Host ('FAIL (' + $fail + ')') -ForegroundColor Red; exit 1 }
Write-Host 'PASS' -ForegroundColor Green
