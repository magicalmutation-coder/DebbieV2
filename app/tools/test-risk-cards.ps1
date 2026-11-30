$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$rk = Import-Module (Join-Path $root 'modules\risk\risk.psm1') -Force -PassThru -DisableNameChecking

function Call($fn, $params) {
    return (& $rk { param($f, $p) & (Get-Command $f -CommandType Function -ErrorAction Stop) @p } $fn $params)
}
function Assert($what, $ok) { if (-not $ok) { throw ('FAIL: ' + $what) }; Write-Output ('  ok  ' + $what) }

$terrs = @(Call 'Get-RiskMap' @{}).territories.Keys | Sort-Object
function TypeOf($card) { return (Call 'Get-RiskCardType' @{ Card = $card }) }

# Three of one symbol: the sorted list cycles infantry/cavalry/artillery, so
# index i, i+3 and i+6 share a symbol.
$sameType = @($terrs[0], $terrs[3], $terrs[6])
Assert ('the three sample cards share a symbol (' + (TypeOf $sameType[0]) + ')') ((TypeOf $sameType[0]) -eq (TypeOf $sameType[1]) -and (TypeOf $sameType[1]) -eq (TypeOf $sameType[2]))

# --- a fresh game has a full deck and empty hands --------------------------
$g = Call 'New-GameState' @{ Seats = @(1, 2, 3) }
Assert ('deck starts at 44 cards (' + @($g.deck).Count + ')') (@($g.deck).Count -eq 44)
Assert 'no cards in hand' (@($g.hands[0]).Count -eq 0 -and @($g.hands[2]).Count -eq 0)
Assert 'trades start at zero' ([int]$g.trades -eq 0)
Assert 'the deck has two wilds' (@(@($g.deck) | Where-Object { $_ -eq 'wild' }).Count -eq 2)

# --- a set trades for armies in the deploy phase --------------------------
$g.phase = 'deploy'
$g.reserves = @(5, 5, 5)
$g.hands[0] = $sameType
$legal = @(Call 'Get-LegalMoves' @{ State = $g; Seat = 0 })
Assert 'the set is offered as a trade' (@($legal | Where-Object { $_.id -like 'trade *' }).Count -ge 1)
$r = Call 'Apply-Move' @{ State = $g; Seat = 0; Move = 'trade 1 2 3' }
Assert ('first trade is worth 4 armies (' + $r.note + ')') ([int]$r.state.reserves[0] -eq 9)
Assert 'hand is empty after trading' (@($r.state.hands[0]).Count -eq 0)
Assert 'the cards went to the discards' (@($r.state.discards).Count -eq 3)
Assert 'the trade counter went up' ([int]$r.state.trades -eq 1)

# --- the second set is worth 6 ------------------------------------------
$r.state.hands[0] = $sameType
$r2 = Call 'Apply-Move' @{ State = $r.state; Seat = 0; Move = 'trade 1 2 3' }
Assert ('second trade is worth 6 armies (' + $r2.note + ')') ([int]$r2.state.reserves[0] -eq 15)

# --- a wild completes any set, and a bad set is refused -------------------
$r2.state.hands[0] = @('wild', $sameType[0], $sameType[1])
$r3 = Call 'Apply-Move' @{ State = $r2.state; Seat = 0; Move = 'trade 1 2 3' }
Assert ('wild plus a pair trades (' + $r3.note + ')') ([int]$r3.state.reserves[0] -eq 15 + 8)
$bad = @($terrs[0], $terrs[1], $terrs[3])
Assert ('three mixed cards are not a set (' + ((TypeOf $bad[0]) + '/' + (TypeOf $bad[1]) + '/' + (TypeOf $bad[2])) + ')') (-not (Call 'Test-RiskCardSet' @{ Cards = $bad }))
$r3.state.hands[0] = $bad
try { $null = Call 'Apply-Move' @{ State = $r3.state; Seat = 0; Move = 'trade 1 2 3' }; throw 'BUG: a mixed set was accepted' }
catch { Write-Output ('  ok  mixed set refused: ' + $_.Exception.Message) }

# --- trading a territory you hold pays +2 there ---------------------------
$own = $terrs[0]
$r3.state.hands[0] = $sameType
$r3.state.territories.$own.owner = 0
$r3.state.territories.$own.armies = 1
$armiesBefore = [int]$r3.state.territories.$own.armies
$r4 = Call 'Apply-Move' @{ State = $r3.state; Seat = 0; Move = 'trade 1 2 3' }
Assert ('the held territory got its +2 (' + $r4.note + ')') ([int]$r4.state.territories.$own.armies -eq $armiesBefore + 2)

# --- a card is drawn at the end of a turn that took ground ----------------
$e = Call 'New-GameState' @{ Seats = @(1, 2) }
$e.phase = 'attack'
$e.captured = $true
$e.deck = @('alaska', 'peru')
$e.hands[0] = @()
$e.reserves = @(0, 0)
$e.territories.alaska.owner = 0
$e.territories.alberta.owner = 0
$e.territories.alberta.armies = 3
$e2 = Call 'Apply-Move' @{ State = $e; Seat = 0; Move = 'end' }   # attack -> fortify
$e3 = Call 'Apply-Move' @{ State = $e2.state; Seat = 0; Move = 'fortify alberta alaska 1' }
Assert ('a capture draws a card (' + $e3.note + ')') (@($e3.state.hands[0]).Count -eq 1)
Assert ('the deck shrank (' + @($e3.state.deck).Count + ')') (@($e3.state.deck).Count -eq 1)

# --- no capture, no card --------------------------------------------------
$n = Call 'New-GameState' @{ Seats = @(1, 2) }
$n.phase = 'fortify'
$n.captured = $false
$n.deck = @('alaska')
$n.hands[0] = @()
$n.reserves = @(0, 0)
$n.territories.alaska.owner = 0
$n.territories.alberta.owner = 0
$n.territories.alberta.armies = 3
$n2 = Call 'Apply-Move' @{ State = $n; Seat = 0; Move = 'fortify alberta alaska 1' }
Assert 'no capture means no card' (@($n2.state.hands[0]).Count -eq 0)

# --- an empty deck reshuffles the discards --------------------------------
$q = Call 'New-GameState' @{ Seats = @(1, 2) }
$q.phase = 'fortify'
$q.captured = $true
$q.deck = @()
$q.discards = @('alaska', 'peru')
$q.hands[0] = @()
$q.reserves = @(0, 0)
$q.territories.alaska.owner = 0
$q.territories.alberta.owner = 0
$q.territories.alberta.armies = 3
$q2 = Call 'Apply-Move' @{ State = $q; Seat = 0; Move = 'fortify alberta alaska 1' }
Assert ('the discards came back as a deck (' + @($q2.state.deck).Count + ' left)') (@($q2.state.deck).Count -eq 1)
Assert 'a card was still drawn' (@($q2.state.hands[0]).Count -eq 1)

Write-Output 'PASS'
