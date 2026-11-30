# tools\test-chess.ps1
#
# Three things a chess pack can get wrong without failing to move a piece:
# checkmate must be recognised, a move that exposes the king must be refused, and
# castling and en passant must actually move the other piece. All three are checked
# here, plus the starting move count and a state that survives JSON.
# Run: pwsh -File .\tools\test-chess.ps1

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$mod = Import-Module (Join-Path $root 'modules\chess\chess.psm1') -Force -PassThru -DisableNameChecking -WarningAction SilentlyContinue
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host ('  ok   ' + $Name) -ForegroundColor DarkGreen }
    else { Write-Host ('  FAIL ' + $Name + ' ' + $Detail) -ForegroundColor Red; $script:fail++ }
}
function Snap($s) { $s | ConvertTo-Json -Depth 12 | ConvertFrom-Json }
function Play([string[]]$Moves) {
    $s = Snap (New-GameState -Seats @([pscustomobject]@{ i = 0 }, [pscustomobject]@{ i = 1 }))
    $notes = @()
    foreach ($mv in $Moves) {
        $r = Apply-Move -State $s -Seat ([int]$s.turn) -Move $mv
        $notes += [string]$r.note
        $s = Snap $r.state
    }
    return [pscustomobject]@{ state = $s; notes = $notes }
}

& $mod {
    $start = Snap (New-GameState -Seats @([pscustomobject]@{ i = 0 }, [pscustomobject]@{ i = 1 }))
    Check 'white has twenty moves at the start' (@(Get-LegalMoves -State $start -Seat 0).Count -eq 20) ('got ' + @(Get-LegalMoves -State $start -Seat 0).Count)
    Check 'black has twenty moves at the start' (@(Get-LegalMoves -State $start -Seat 1).Count -eq 20)
    Check 'no winner yet' ($null -eq (Get-Winner -State $start))

    $fool = Play @('f2f3', 'e7e5', 'g2g4', 'd8h4')
    Check "fool's mate is called checkmate" ($fool.notes[-1] -match 'checkmate') ($fool.notes[-1])
    $w = Get-Winner -State $fool.state
    Check "fool's mate is a win for seat 2" ($w -and $w.result -eq 'win' -and [int]$w.seat -eq 1)

    $castle = Play @('e2e4', 'e7e5', 'g1f3', 'b8c6', 'f1c4', 'f8c5', 'e1g1')
    Check 'castling is played' ($castle.notes[-1] -match 'castles') ($castle.notes[-1])
    Check 'the king is on g1' ([string]$castle.state.board[62] -ceq 'K')
    Check 'the rook is on f1' ([string]$castle.state.board[61] -ceq 'R')
    Check 'white has no castling rights left' (-not ([string]$castle.state.castling).Contains('K'))

    $ep = Play @('e2e4', 'a7a6', 'e4e5', 'd7d5', 'e5d6')
    Check 'en passant is captured' ($ep.notes[-1] -match 'e5-d6')
    Check 'the captured pawn is gone from d5' ([string]$ep.state.board[35] -eq '')

    # Pinned piece: a king on e1, a white knight on e2 and a black rook on e8 means
    # the knight may not move at all.
    $pin = Snap (New-GameState -Seats @([pscustomobject]@{ i = 0 }, [pscustomobject]@{ i = 1 }))
    $b = @()
    foreach ($x in $pin.board) { $b += [string]$x }
    for ($i = 0; $i -lt 64; $i++) { $b[$i] = '' }
    $b[60] = 'K'   # e1
    $b[52] = 'N'   # e2
    $b[4] = 'r'    # e8
    $b[7] = 'k'    # h8
    $pin.board = [object[]]$b
    $pin.castling = ''
    $ids = @(Get-LegalMoves -State $pin -Seat 0 | ForEach-Object { $_.id })
    Check 'a pinned knight may not move' (-not ($ids -contains 'e2c3')) ('legal: ' + ($ids -join ','))
    try { Apply-Move -State $pin -Seat 0 -Move 'e2c3'; Check 'refuses a move that exposes the king' $false }
    catch { Check 'refuses a move that exposes the king' ($_.Exception.Message -match 'check') }

    try { Apply-Move -State $start -Seat 0 -Move 'e2e5'; Check 'refuses a teleporting pawn' $false }
    catch { Check 'refuses a teleporting pawn' $true }

    $board = @(Get-Board -State $start -Seat 0)
    Check 'board is one panel of 64 cells' ($board.Count -eq 1 -and @($board[0].cells).Count -eq 64)
    Check 'every cell names its square for the two-click board' (@($board[0].cells | Where-Object { $_.square }).Count -eq 64)
    $ids = @(Get-LegalMoves -State $start -Seat 0 | ForEach-Object { $_.id })
    Check 'the legal list carries a clickable e2e4' ($ids -contains 'e2e4')
}

if ($fail) { Write-Host ('FAIL (' + $fail + ')') -ForegroundColor Red; exit 1 }
Write-Host 'PASS' -ForegroundColor Green
