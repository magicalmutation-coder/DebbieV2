# modules\nim\nim.psm1
#
# A deliberately tiny Game House pack: three piles (3, 4, 5), take 1-3 stones
# from one pile, and whoever takes the last stone wins. It exists as the worked
# example in docs\ADDING_GAMES.md, so it is written to be read: every function the
# contract asks for, nothing else, no hidden information.
#
#   New-GameState -Seats            start state
#   Get-LegalMoves -State -Seat     the moves that seat may make right now
#   Apply-Move -State -Seat -Move   apply one legal move, return the new state
#   Get-SeatView -State -Seat       what that seat sees (Nim: everything)
#   Get-Winner -State               $null while undecided, else win/draw
#   Get-Metrics -State              optional: numbers for the chart panel

function New-GameState {
    param($Seats)

    $n = @($Seats).Count
    $taken = @()
    for ($i = 0; $i -lt $n; $i++) { $taken += 0 }

    return [pscustomobject]@{
        piles   = @(3, 4, 5)
        players = $n
        taken   = $taken
        winner  = -1
        last    = $null
    }
}

function Get-LegalMoves {
    param($State, [int]$Seat)

    $out = @()
    for ($p = 0; $p -lt @($State.piles).Count; $p++) {
        $left = [int]$State.piles[$p]
        for ($n = 1; $n -le [math]::Min(3, $left); $n++) {
            $out += [pscustomobject]@{ id = ('take ' + ($p + 1) + ' ' + $n); label = ('take ' + $n + ' from pile ' + ($p + 1)) }
        }
    }
    return @($out)
}

function Apply-Move {
    param($State, [int]$Seat, [string]$Move)

    $raw = ([string]$Move).Trim().ToLowerInvariant() -replace '\s+', ' '
    $parts = $raw.Split(' ')
    if ($parts[0] -ne 'take' -or $parts.Count -lt 3) { throw ('a move is: take <pile 1-3> <stones 1-3>, not "' + $Move + '"') }

    $pile = 0
    $n = 0
    if (-not [int]::TryParse($parts[1], [ref]$pile)) { throw 'the pile is a number: 1, 2 or 3' }
    if (-not [int]::TryParse($parts[2], [ref]$n)) { throw 'the count is a number: 1 to 3' }
    if ($pile -lt 1 -or $pile -gt @($State.piles).Count) { throw ('there is no pile ' + $pile) }
    $left = [int]$State.piles[$pile - 1]
    if ($left -le 0) { throw ('pile ' + $pile + ' is empty') }
    if ($n -lt 1 -or $n -gt 3) { throw 'take between 1 and 3 stones' }
    if ($n -gt $left) { throw ('pile ' + $pile + ' only has ' + $left + ' stones') }

    # Copy, never mutate: the move log and the referee may still read the old state.
    $piles = @($State.piles | ForEach-Object { [int]$_ })
    $taken = @($State.taken | ForEach-Object { [int]$_ })
    $piles[$pile - 1] = $left - $n
    $taken[$Seat] = [int]$taken[$Seat] + $n

    $empty = $true
    foreach ($p in $piles) { if ([int]$p -gt 0) { $empty = $false } }

    $s = [pscustomobject]@{
        piles   = $piles
        players = [int]$State.players
        taken   = $taken
        winner  = $(if ($empty) { $Seat } else { -1 })
        last    = [pscustomobject]@{ seat = $Seat; pile = $pile; stones = $n }
    }
    # One stone-take is a whole turn, so the host can move straight on.
    return @{ state = $s; note = ('took ' + $n + ' from pile ' + $pile); turnDone = $true }
}

function Get-SeatView {
    param($State, [int]$Seat)

    $lines = @()
    $piles = @($State.piles)
    $lines += ('piles: ' + (($piles | ForEach-Object { [string]$_ }) -join ' | ') +
        '  (take 1-3 from one pile; the last stone wins)')
    $lines += ('your stones: ' + [int]$State.taken[$Seat])
    if ($State.last) {
        $lines += ('last move: seat ' + ([int]$State.last.seat + 1) + ' took ' + [int]$State.last.stones +
            ' from pile ' + [int]$State.last.pile)
    }
    return ($lines -join "`n")
}

function Get-Winner {
    param($State)

    if ((@($State.piles) | Measure-Object -Sum).Sum -eq 0 -or [int]$State.winner -ge 0) {
        return [pscustomobject]@{ result = 'win'; seat = [int]$State.winner }
    }
    return $null
}

function Get-Metrics {
    # Two numbers per seat for the chart panel: stones taken, and piles left
    # (which lets a chart show the board emptying).
    param($State)

    $left = (@($State.piles) | Measure-Object -Sum).Sum
    $out = @()
    for ($i = 0; $i -lt [int]$State.players; $i++) {
        $out += [pscustomobject]@{ seat = $i; stones = [int]$State.taken[$i]; remaining = [int]$left }
    }
    return @($out)
}

Export-ModuleMember -Function @(
    'New-GameState', 'Get-LegalMoves', 'Apply-Move', 'Get-SeatView', 'Get-Winner', 'Get-Metrics'
)
