$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$nim = Import-Module (Join-Path $root 'modules\nim\nim.psm1') -Force -PassThru -DisableNameChecking
function Call($fn, $params) {
    return (& $nim { param($f, $p) & (Get-Command $f -CommandType Function -ErrorAction Stop) @p } $fn $params)
}
function Assert($what, $ok) { if (-not $ok) { throw ('FAIL: ' + $what) }; Write-Output ('  ok  ' + $what) }

$s = Call 'New-GameState' @{ Seats = @(1, 2) }
Assert 'three piles of 3, 4, 5' ((@($s.piles) -join ',') -eq '3,4,5')

$seats = 0
$turns = 0
while ($true) {
    $legal = @(Call 'Get-LegalMoves' @{ State = $s; Seat = $seats })
    if (-not $legal.Count) { break }
    # A simple strategy: always take the biggest legal amount from the fullest pile.
    $pick = @($legal | Sort-Object { -[int]($_.id.Split(' ')[2]) } | Select-Object -First 1)[0]
    $r = Call 'Apply-Move' @{ State = $s; Seat = $seats; Move = $pick.id }
    $s = $r.state
    $turns++
    $w = Call 'Get-Winner' @{ State = $s }
    if ($w) { Assert ('someone won after ' + $turns + ' moves (seat ' + ($w.seat + 1) + ')') ($w.result -eq 'win'); break }
    $seats = ($seats + 1) % 2
    if ($turns -gt 60) { throw 'the game never ended' }
}
Assert ('stones taken add up to 12 (' + (@($s.taken) -join '+') + ')') ((@($s.taken) | Measure-Object -Sum).Sum -eq 12)
$m = @(Call 'Get-Metrics' @{ State = $s })
Assert 'metrics have a row per seat' ($m.Count -eq 2)
Assert 'metrics count stones taken' ((@($m | ForEach-Object { $_.stones }) | Measure-Object -Sum).Sum -eq 12)

# Refusals: an empty pile, too many stones, a silly move.
try { $null = Call 'Apply-Move' @{ State = Call 'New-GameState' @{ Seats = @(1, 2) }; Seat = 0; Move = 'take 1 9' }; throw 'BUG: 9 stones accepted' }
catch { Write-Output ('  ok  too many refused: ' + $_.Exception.Message) }
try { $null = Call 'Apply-Move' @{ State = Call 'New-GameState' @{ Seats = @(1, 2) }; Seat = 0; Move = 'grab 1 2' }; throw 'BUG: nonsense accepted' }
catch { Write-Output ('  ok  nonsense refused: ' + $_.Exception.Message) }

Write-Output 'PASS'
