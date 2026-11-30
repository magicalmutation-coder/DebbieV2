$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent

# Each pack exports the same six/seven names, so the module object is the only
# thing that says which pack a call means. Asking for `Apply-Move` after three
# imports gets the last one - the same trap that made a shared rules.psm1 swap
# one pack for another.
$c4 = Import-Module (Join-Path $root 'modules\connect4\connect4.psm1') -Force -PassThru -DisableNameChecking
$yz = Import-Module (Join-Path $root 'modules\yahtzee\yahtzee.psm1') -Force -PassThru -DisableNameChecking
$rk = Import-Module (Join-Path $root 'modules\risk\risk.psm1') -Force -PassThru -DisableNameChecking

function Call($mod, $fn, $params) {
    return (& $mod { param($f, $p) & (Get-Command $f -CommandType Function -ErrorAction Stop) @p } $fn $params)
}
function Assert($what, $ok) {
    if (-not $ok) { throw ('FAIL: ' + $what) }
    Write-Output ('  ok  ' + $what)
}
function Seat($rows, $i) { return @($rows) | Where-Object { [int]$_.seat -eq $i } | Select-Object -First 1 }

# --- connect4: disc counts follow the board --------------------------------
$c = Call $c4 'New-GameState' @{ Seats = @(1, 2) }
$r = Call $c4 'Apply-Move' @{ State = $c; Seat = 0; Move = 'col1' }
$m = @(Call $c4 'Get-Metrics' @{ State = $r.state })
Assert ('connect4 returns a row per seat (' + $m.Count + ')') ($m.Count -eq 2)
Assert 'connect4: seat 0 has one disc' ([int](Seat $m 0).discs -eq 1)
Assert 'connect4: seat 1 has none' ([int](Seat $m 1).discs -eq 0)

# --- yahtzee: score, boxes and upper progress ------------------------------
$y = Call $yz 'New-GameState' @{ Seats = @(1, 2) }
$sum = (@($y.dice) | Measure-Object -Sum).Sum
$sixes = (@($y.dice) | Where-Object { $_ -eq 6 } | Measure-Object).Count * 6
$r = Call $yz 'Apply-Move' @{ State = $y; Seat = 0; Move = 'score chance' }
$m = @(Call $yz 'Get-Metrics' @{ State = $r.state })
Assert 'yahtzee: score is the hand total' ([int](Seat $m 0).score -eq [int]$sum)
Assert 'yahtzee: one box filled' ([int](Seat $m 0).boxes -eq 1)
Assert 'yahtzee: the other seat is untouched' (([int](Seat $m 1).score -eq 0) -and ([int](Seat $m 1).boxes -eq 0))
$r2 = Call $yz 'Apply-Move' @{ State = $r.state; Seat = 0; Move = 'score sixes' }
$m2 = @(Call $yz 'Get-Metrics' @{ State = $r2.state })
Assert ('yahtzee: upper section tracks the sixes (' + [int](Seat $m2 0).upper + ' vs ' + $sixes + ')') ([int](Seat $m2 0).upper -eq [int]$sixes)

# --- risk: territories and armies, counted once ----------------------------
$k = Call $rk 'New-GameState' @{ Seats = @(1, 2, 3) }
$mk = @(Call $rk 'Get-Metrics' @{ State = $k })
$terr = ($mk | Measure-Object -Property territories -Sum).Sum
Assert ('risk: every territory is counted once (' + $terr + ')') ($terr -eq 42)
Assert 'risk: seat rows carry armies' ($null -ne (Seat $mk 0).armies)

Write-Output 'PASS'
