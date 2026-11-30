# tools\test-battleships.ps1
#
# Plays a whole game with a naive shooter, then asserts the arithmetic the chart
# and the winner depend on, and that the referee refuses a shot it should refuse.
# Run: pwsh -File .\tools\test-battleships.ps1

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$mod = Import-Module (Join-Path $root 'modules\battleships\battleships.psm1') -Force -PassThru -DisableNameChecking -WarningAction SilentlyContinue
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host ('  ok   ' + $Name) -ForegroundColor DarkGreen }
    else { Write-Host ('  FAIL ' + $Name + ' ' + $Detail) -ForegroundColor Red; $script:fail++ }
}
function Snap($s) { $s | ConvertTo-Json -Depth 12 | ConvertFrom-Json }

& $mod {
    $seats = @([pscustomobject]@{ i = 0 }, [pscustomobject]@{ i = 1 })
    $s = Snap (New-GameState -Seats $seats)
    Check 'starts with ten ships, five a side' (@($s.ships).Count -eq 10) ('got ' + @($s.ships).Count)
    Check 'starts with no shots' (@($s.shots).Count -eq 0)
    Check 'offers 100 legal shots' (@(Get-LegalMoves -State $s -Seat 0).Count -eq 100)

    try { Apply-Move -State $s -Seat 0 -Move 'fire z9'; Check 'refuses a cell off the sea' $false }
    catch { Check 'refuses a cell off the sea' $true }

    $seat = 0
    $n = 0
    while ($null -eq (Get-Winner -State $s) -and $n -lt 400) {
        $legal = @(Get-LegalMoves -State $s -Seat $seat)
        if (-not $legal.Count) { break }
        $r = Apply-Move -State $s -Seat $seat -Move $legal[0].id
        $s = Snap $r.state
        $n++
        $seat = 1 - $seat
    }
    Check 'the game reaches a winner' ($null -ne (Get-Winner -State $s)) ('after ' + $n + ' shots')

    # The winner is whoever's fleet is still afloat; the loser must have nothing left,
    # and the winner must have fired exactly one more shot than the loser.
    $w = Get-Winner -State $s
    $loser = 1 - [int]$w.seat
    $lm = @(Get-Metrics -State $s | Where-Object { [int]$_.seat -eq $loser })[0]
    Check 'the loser has no ships left' ([int]$lm.shipsLeft -eq 0) ('got ' + $lm.shipsLeft)
    $winShots = @($s.shots | Where-Object { [int]$_.by -eq [int]$w.seat }).Count
    $loseShots = @($s.shots | Where-Object { [int]$_.by -eq $loser }).Count
    Check 'the winner fired the last shot' ($winShots -eq $loseShots -or $winShots -eq $loseShots + 1) ("$winShots vs $loseShots")
    $board = @(Get-Board -State $s -Seat 1)
    Check 'board is two panels of 100 cells' ($board.Count -eq 2 -and @($board[0].cells).Count -eq 100 -and @($board[1].cells).Count -eq 100)

    # The referee must not accept a repeated shot, whatever the page offers.
    $one = Snap (New-GameState -Seats $seats)
    $r = Apply-Move -State $one -Seat 0 -Move 'fire a1'
    $one = Snap $r.state
    try { Apply-Move -State $one -Seat 0 -Move 'fire a1'; Check 'refuses the same cell twice' $false }
    catch { Check 'refuses the same cell twice' $true }
}

if ($fail) { Write-Host ('FAIL (' + $fail + ')') -ForegroundColor Red; exit 1 }
Write-Host 'PASS' -ForegroundColor Green
