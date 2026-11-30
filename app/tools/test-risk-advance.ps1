$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\..\modules\risk\risk.psm1" -Force -DisableNameChecking

function Show($label, $state) {
    $p = $state.pendingAdvance
    Write-Output ("{0}: alaska {1} (owner {2}), alberta {3} (owner {4}), pending {5}" -f `
        $label, $state.territories.alaska.armies, $state.territories.alaska.owner,
        $state.territories.alberta.armies, $state.territories.alberta.owner,
        $(if ($p) { "advance 1..$($p.max) into $($p.to)" } else { 'none' }))
}

$s = New-GameState -Seats 2
$s.phase = 'attack'
$s.territories.alaska = [pscustomobject]@{ owner = 0; armies = 12 }
$s.territories.alberta = [pscustomobject]@{ owner = 1; armies = 1 }
Show 'initial' $s

# Roll until alaska takes alberta (1 defender army, so one won round is enough).
$cap = $null
for ($i = 1; $i -le 20 -and -not $cap; $i++) {
    $r = Apply-Move -State $s -Seat 0 -Move 'attack alaska alberta 3'
    $s = $r.state
    if ($s.pendingAdvance) { $cap = $r }
}
if (-not $cap) { throw 'never captured - the dice are having a laugh' }
Write-Output ('captured: ' + $cap.note)
Show 'after capture' $s

# Nothing else is legal until the advance is answered.
try { $null = Apply-Move -State $s -Seat 0 -Move 'end'; throw 'BUG: end was allowed with an empty captured territory' }
catch { Write-Output ('end refused: ' + $_.Exception.Message) }
try { $null = Apply-Move -State $s -Seat 0 -Move 'attack alaska alberta 3'; throw 'BUG: attack allowed before advancing' }
catch { Write-Output ('attack refused: ' + $_.Exception.Message) }

$legal = @(Get-LegalMoves -State $s -Seat 0)
Write-Output ('legal while pending: ' + (($legal | ForEach-Object { $_.id }) -join ', '))

$adv = Apply-Move -State $s -Seat 0 -Move 'advance 3'
Write-Output ('advance: ' + $adv.note)
Show 'after advance' $adv.state
if ($adv.state.pendingAdvance) { throw 'BUG: pendingAdvance survived the advance' }
if ($adv.state.territories.alberta.armies -ne 3) { throw 'BUG: advance did not set the garrison' }
if ($adv.state.territories.alberta.owner -ne 0) { throw 'BUG: advance did not keep ownership' }

# Overshooting is refused.
try { $null = Apply-Move -State $s -Seat 0 -Move ('advance ' + 99); throw 'BUG: 99 armies accepted' }
catch { Write-Output ('too many refused: ' + $_.Exception.Message) }

# Partial deploy, which the page now asks for.
$d = New-GameState -Seats 2
$d.phase = 'deploy'
$d.territories.alaska = [pscustomobject]@{ owner = 0; armies = 1 }
$d.reserves = @(7, 7)
$r = Apply-Move -State $d -Seat 0 -Move 'deploy alaska 3'
Write-Output ('partial deploy: ' + $r.note + ' | alaska ' + $r.state.territories.alaska.armies + ' | reserves left ' + $r.state.reserves[0] + ' | phase ' + $r.state.phase)
if ($r.state.reserves[0] -ne 4) { throw 'BUG: reserves not reduced by 3' }
if ($r.state.phase -ne 'deploy') { throw 'BUG: phase left deploy while reserves remained' }
$r2 = Apply-Move -State $r.state -Seat 0 -Move 'deploy alaska all'
Write-Output ('rest of the reserves: ' + $r2.note + ' | phase ' + $r2.state.phase + ' | reserves ' + $r2.state.reserves[0])
if ($r2.state.phase -ne 'attack') { throw 'BUG: phase did not move to attack with no reserves left' }

Write-Output 'PASS'
