# modules\battleships\battleships.psm1
#
# Battleships for two seats: a 10x10 sea, five ships each, one shot per turn.
# The pack places the fleets at the start so there is no setup turn to get
# wrong, and it never trusts a shot it did not offer: Apply-Move re-checks the
# cell is in range and has not been fired at already.
#
#   New-GameState -Seats            start state, both fleets placed
#   Get-LegalMoves -State -Seat     every cell that seat has not fired at
#   Apply-Move -State -Seat -Move   fire, work out hit/sunk, return the state
#   Get-SeatView -State -Seat       own fleet and own results, plus a suggested shot
#   Get-Board -State -Seat          two grids for the page (own fleet, own shots)
#   Get-Winner -State               when one fleet is entirely sunk
#   Get-Metrics -State              shots, hits, ships left - for the charts
#
# Hidden information: the state holds both fleets, because a referee has to know
# where the ships are. The *page* draws only the reader's fleet and their own
# results, so a guest cannot see the opponent's layout by looking at the board.

$script:ShipTable = @(
    @{ name = 'carrier'; size = 5 }
    @{ name = 'battleship'; size = 4 }
    @{ name = 'cruiser'; size = 3 }
    @{ name = 'submarine'; size = 3 }
    @{ name = 'destroyer'; size = 2 }
)

function Get-BsCellName {
    param([int]$Col, [int]$Row)
    return ([string][char](65 + $Col) + [string]($Row + 1))
}

function Get-BsCellIndex {
    # 'c4' -> @{ col = 2; row = 3 }, or $null when it is not a cell on this sea.
    param([string]$Name, [int]$Size)
    $m = [regex]::Match(([string]$Name).Trim().ToUpperInvariant(), '^([A-J])(10|[1-9])$')
    if (-not $m.Success) { return $null }
    $col = [int][char]$m.Groups[1].Value - 65
    $row = [int]$m.Groups[2].Value - 1
    if ($col -lt 0 -or $col -ge $Size -or $row -lt 0 -or $row -ge $Size) { return $null }
    return [pscustomobject]@{ col = $col; row = $row }
}

function Get-BsFleet {
    # Random, non-overlapping placement with a one-cell gap, which is what makes a
    # game readable rather than a knot of touching ships.
    param([int]$Seat, [int]$Size, $Random)

    $taken = @{}
    $ships = @()
    foreach ($def in $script:ShipTable) {
        $placed = $false
        for ($try = 0; $try -lt 400 -and -not $placed; $try++) {
            $horizontal = ($Random.Next(0, 2) -eq 0)
            $len = [int]$def.size
            $maxCol = $(if ($horizontal) { $Size - $len } else { $Size - 1 })
            $maxRow = $(if ($horizontal) { $Size - 1 } else { $Size - $len })
            $col = $Random.Next(0, $maxCol + 1)
            $row = $Random.Next(0, $maxRow + 1)
            $cells = @()
            $ok = $true
            for ($i = 0; $i -lt $len; $i++) {
                $c = $(if ($horizontal) { $col + $i } else { $col })
                $r = $(if ($horizontal) { $row } else { $row + $i })
                $cells += (Get-BsCellName -Col $c -Row $r)
            }
            foreach ($cell in $cells) {
                $p = Get-BsCellIndex -Name $cell -Size $Size
                for ($dc = -1; $dc -le 1 -and $ok; $dc++) {
                    for ($dr = -1; $dr -le 1 -and $ok; $dr++) {
                        $key = ([string]($p.col + $dc) + ',' + [string]($p.row + $dr))
                        if ($taken.ContainsKey($key)) { $ok = $false }
                    }
                }
            }
            if (-not $ok) { continue }
            foreach ($cell in $cells) {
                $p = Get-BsCellIndex -Name $cell -Size $Size
                $taken[([string]$p.col + ',' + [string]$p.row)] = $true
            }
            $ships += [pscustomobject]@{ seat = $Seat; name = [string]$def.name; size = $len; cells = [object[]]$cells; sunk = $false }
            $placed = $true
        }
        if (-not $placed) { throw ('could not place the ' + $def.name + ' - the sea is too crowded') }
    }
    return @($ships)
}

function New-GameState {
    param($Seats)

    $n = @($Seats).Count
    if ($n -ne 2) { throw 'battleships is a two-seat game' }
    $rnd = [Random]::new()
    $ships = @()
    $ships += Get-BsFleet -Seat 0 -Size 10 -Random $rnd
    $ships += Get-BsFleet -Seat 1 -Size 10 -Random $rnd

    return [pscustomobject]@{
        size   = 10
        players = $n
        ships  = [object[]]$ships
        shots  = @()
        winner = -1
        last   = $null
    }
}

function Get-BsShotsBy {
    # The shots a seat has fired, as lower-case cell names.
    param($State, [int]$Seat)
    return @(@($State.shots) | Where-Object { $_ -and [int]$_.by -eq $Seat } | ForEach-Object { ([string]$_.at).ToLowerInvariant() })
}

function Get-BsHitsOn {
    # The cells of a seat's fleet that an attacker has hit.
    param($State, [int]$Seat, [int]$Attacker)
    $fired = @{}
    foreach ($s in @($State.shots)) {
        if ($s -and [int]$s.by -eq $Attacker) { $fired[([string]$s.at).ToLowerInvariant()] = [bool]$s.hit }
    }
    $hits = @{}
    foreach ($ship in @($State.ships)) {
        if (-not $ship -or [int]$ship.seat -ne $Seat) { continue }
        foreach ($cell in @($ship.cells)) {
            if ($fired.ContainsKey(([string]$cell).ToLowerInvariant())) { $hits[([string]$cell).ToLowerInvariant()] = $true }
        }
    }
    return $hits
}

function Get-LegalMoves {
    param($State, [int]$Seat)

    $fired = @{}
    foreach ($cell in (Get-BsShotsBy -State $State -Seat $Seat)) { $fired[$cell] = $true }
    $size = [int]$State.size
    $out = @()
    for ($r = 0; $r -lt $size; $r++) {
        for ($c = 0; $c -lt $size; $c++) {
            $name = (Get-BsCellName -Col $c -Row $r).ToLowerInvariant()
            if ($fired.ContainsKey($name)) { continue }
            $out += [pscustomobject]@{ id = ('fire ' + $name); label = ('fire at ' + $name.ToUpperInvariant()) }
        }
    }
    return @($out)
}

function Get-BsRecommendation {
    # A hunt/target hint so a model does not have to be good at battleships. It is
    # advice in the seat view, never a rule: Apply-Move still accepts any legal cell.
    param($State, [int]$Seat)

    $size = [int]$State.size
    $fired = @{}
    foreach ($cell in (Get-BsShotsBy -State $State -Seat $Seat)) { $fired[$cell] = $true }
    $unknown = @()
    for ($r = 0; $r -lt $size; $r++) {
        for ($c = 0; $c -lt $size; $c++) {
            $name = (Get-BsCellName -Col $c -Row $r).ToLowerInvariant()
            if (-not $fired.ContainsKey($name)) { $unknown += [pscustomobject]@{ name = $name; col = $c; row = $r } }
        }
    }
    if (-not $unknown.Count) { return '' }
    $defender = 1 - $Seat
    $hits = Get-BsHitsOn -State $State -Seat $defender -Attacker $Seat
    $targets = @()
    foreach ($hit in @($hits.Keys)) {
        $p = Get-BsCellIndex -Name $hit -Size $size
        foreach ($d in @(@(-1, 0), @(1, 0), @(0, -1), @(0, 1))) {
            $c = $p.col + $d[0]
            $r = $p.row + $d[1]
            if ($c -lt 0 -or $c -ge $size -or $r -lt 0 -or $r -ge $size) { continue }
            $name = (Get-BsCellName -Col $c -Row $r).ToLowerInvariant()
            if ($fired.ContainsKey($name)) { continue }
            $targets += $name
        }
    }
    if ($targets.Count) {
        # Prefer a cell next to two hits: that is the middle of a ship, not its end.
        $best = $targets[0]
        $bestScore = -1
        foreach ($t in @($targets | Select-Object -Unique)) {
            $p = Get-BsCellIndex -Name $t -Size $size
            $score = 0
            foreach ($d in @(@(-1, 0), @(1, 0), @(0, -1), @(0, 1))) {
                $c = $p.col + $d[0]
                $r = $p.row + $d[1]
                if ($c -lt 0 -or $c -ge $size -or $r -lt 0 -or $r -ge $size) { continue }
                if ($hits.ContainsKey((Get-BsCellName -Col $c -Row $r).ToLowerInvariant())) { $score++ }
            }
            if ($score -gt $bestScore) { $bestScore = $score; $best = $t }
        }
        return $best
    }
    # Hunting: a checkerboard covers the sea with the fewest shots, because the
    # smallest ship is two cells long.
    foreach ($cell in @($unknown | Where-Object { (($_.col + $_.row) % 2) -eq 0 })) { return $cell.name }
    return $unknown[0].name
}

function Apply-Move {
    param($State, [int]$Seat, [string]$Move)

    $raw = ([string]$Move).Trim().ToLowerInvariant() -replace '\s+', ' '
    $parts = $raw.Split(' ')
    if ($parts.Count -ne 2 -or $parts[0] -ne 'fire') { throw ('a move is: fire <cell>, for example "fire c4", not "' + $Move + '"') }
    $name = $parts[1].ToLowerInvariant()
    $size = [int]$State.size
    if (-not (Get-BsCellIndex -Name $name -Size $size)) { throw ('"' + $parts[1] + '" is not a cell on this sea - the columns are A to J and the rows 1 to 10') }

    foreach ($s in @($State.shots)) {
        if ($s -and [int]$s.by -eq $Seat -and ([string]$s.at).ToLowerInvariant() -eq $name) {
            throw ('you already fired at ' + $name.ToUpperInvariant() + ' - pick a cell you have not tried')
        }
    }

    $defender = 1 - $Seat
    $hitShip = $null
    foreach ($ship in @($State.ships)) {
        if (-not $ship -or [int]$ship.seat -ne $defender) { continue }
        foreach ($cell in @($ship.cells)) {
            if (([string]$cell).ToLowerInvariant() -eq $name) { $hitShip = $ship; break }
        }
        if ($hitShip) { break }
    }

    $shots = @(@($State.shots) | ForEach-Object { $_ })
    $shots += [pscustomobject]@{ by = $Seat; at = $name; hit = [bool]$hitShip }

    # Recompute sunk flags for that defender. A ship is sunk when every one of its
    # cells is in this attacker's shots.
    $ships = @()
    $sunkNow = $null
    foreach ($ship in @($State.ships)) {
        $copy = [pscustomobject]@{
            seat = [int]$ship.seat; name = [string]$ship.name; size = [int]$ship.size
            cells = [object[]]@($ship.cells); sunk = [bool]$ship.sunk
        }
        if ([int]$ship.seat -eq $defender) {
            $fired = @{}
            foreach ($s in $shots) { if ([int]$s.by -eq $Seat) { $fired[([string]$s.at).ToLowerInvariant()] = $true } }
            $all = $true
            foreach ($cell in @($ship.cells)) { if (-not $fired.ContainsKey(([string]$cell).ToLowerInvariant())) { $all = $false } }
            if ($all -and -not [bool]$ship.sunk) { $sunkNow = [string]$ship.name }
            $copy.sunk = $all
        }
        $ships += $copy
    }

    # A fleet is gone when all its ships are sunk.
    $left = @($ships | Where-Object { [int]$_.seat -eq $defender -and -not [bool]$_.sunk })
    $winner = $(if ($left.Count -eq 0) { $Seat } else { -1 })

    $note = $(if ($sunkNow) { 'sank the ' + $sunkNow } elseif ($hitShip) { 'hit' } else { 'miss' })
    $state = [pscustomobject]@{
        size    = $size
        players = [int]$State.players
        ships   = [object[]]$ships
        shots   = [object[]]$shots
        winner  = $winner
        last    = [pscustomobject]@{ seat = $Seat; at = $name; hit = [bool]$hitShip; sunk = $sunkNow }
    }
    return @{ state = $state; note = ($note + ' at ' + $name.ToUpperInvariant()); turnDone = $true }
}

function Get-SeatView {
    param($State, [int]$Seat)

    $defender = 1 - $Seat
    $mine = @($State.ships | Where-Object { [int]$_.seat -eq $Seat })
    $theirs = @($State.ships | Where-Object { [int]$_.seat -eq $defender })
    $myShots = Get-BsShotsBy -State $State -Seat $Seat
    $hitsOnMe = Get-BsHitsOn -State $State -Seat $Seat -Attacker $defender
    $left = @($theirs | Where-Object { -not [bool]$_.sunk }).Count
    $myLeft = @($mine | Where-Object { -not [bool]$_.sunk }).Count

    $lines = @()
    $lines += ('you are seat ' + ($Seat + 1) + ', firing at seat ' + ($defender + 1))
    $lines += ('your ships afloat: ' + $myLeft + ' of ' + $mine.Count + '; their ships afloat: ' + $left + ' of ' + $theirs.Count)
    $lines += ('your fleet: ' + (($mine | ForEach-Object { $_.name + ' (' + (($_.cells | ForEach-Object { ([string]$_).ToUpperInvariant() }) -join ' ') + ')' }) -join '; '))
    foreach ($ship in $mine) {
        $hurt = @($ship.cells | Where-Object { $hitsOnMe.ContainsKey(([string]$_).ToLowerInvariant()) })
        if ($hurt.Count -and -not [bool]$ship.sunk) { $lines += ('  ' + $ship.name + ' has ' + $hurt.Count + ' hit(s)') }
        if ([bool]$ship.sunk) { $lines += ('  ' + $ship.name + ' is sunk') }
    }
    $hitList = @()
    foreach ($s in @($State.shots)) {
        if ($s -and [int]$s.by -eq $Seat -and [bool]$s.hit) { $hitList += ([string]$s.at).ToUpperInvariant() }
    }
    $lines += ('your hits so far: ' + $(if ($hitList.Count) { $hitList -join ', ' } else { 'none' }))
    $lines += ('shots fired by you: ' + $myShots.Count + ' of ' + ([int]$State.size * [int]$State.size))
    $suggest = Get-BsRecommendation -State $State -Seat $Seat
    if ($suggest) { $lines += ('suggested shot: fire ' + $suggest + '  (advice only - any unfired cell is legal)') }
    return ($lines -join "`n")
}

function Get-Board {
    # Two panels: the reader's own sea, and the sea as their shots have revealed
    # it. Cells the reader may fire at carry the move id, and only on their turn.
    param($State, [int]$Seat)

    $size = [int]$State.size
    $defender = 1 - $Seat
    $myShots = @{}
    foreach ($s in @($State.shots)) {
        if ($s -and [int]$s.by -eq $Seat) { $myShots[([string]$s.at).ToLowerInvariant()] = [bool]$s.hit }
    }
    $hitsOnMe = Get-BsHitsOn -State $State -Seat $Seat -Attacker $defender
    $myCells = @{}
    $myShipCells = @{}
    foreach ($ship in @($State.ships)) {
        if (-not $ship -or [int]$ship.seat -ne $Seat) { continue }
        foreach ($cell in @($ship.cells)) {
            $k = ([string]$cell).ToLowerInvariant()
            $myCells[$k] = $true
            $myShipCells[$k] = [string]$ship.name
        }
    }
    $theirShipCells = @{}
    foreach ($ship in @($State.ships)) {
        if (-not $ship -or [int]$ship.seat -ne $defender) { continue }
        foreach ($cell in @($ship.cells)) { $theirShipCells[([string]$cell).ToLowerInvariant()] = $ship }
    }

    $turn = (@($State.shots).Count % 2)
    $mine = @()
    $theirs = @()
    for ($r = 0; $r -lt $size; $r++) {
        for ($c = 0; $c -lt $size; $c++) {
            $name = (Get-BsCellName -Col $c -Row $r).ToLowerInvariant()
            $text = ' '
            $cls = ''
            if ($myCells.ContainsKey($name)) { $text = '#'; $cls = 'own' }
            if ($hitsOnMe.ContainsKey($name)) { $text = 'X'; $cls = 'hit' }
            $mine += [pscustomobject]@{ text = $text; cls = $cls; title = ($name.ToUpperInvariant()) }

            $text2 = '.'
            $cls2 = ''
            $move2 = ''
            if ($myShots.ContainsKey($name)) {
                if ($myShots[$name]) {
                    $text2 = 'X'
                    $cls2 = 'hit'
                    $ship2 = $theirShipCells[$name]
                    if ($ship2 -and [bool]$ship2.sunk) { $cls2 = 'sunk' }
                } else {
                    $text2 = 'o'; $cls2 = 'miss'
                }
            } elseif ($turn -eq $Seat) {
                $cls2 = 'aim'
                $move2 = ('fire ' + $name)
            }
            $theirs += [pscustomobject]@{ text = $text2; cls = $cls2; move = $move2; title = ($name.ToUpperInvariant()) }
        }
    }

    return @(
        @{ kind = 'grid'; title = 'your fleet'; cols = $size; rows = $size; cells = @($mine) }
        @{ kind = 'grid'; title = 'your shots'; cols = $size; rows = $size; cells = @($theirs) }
    )
}

function Get-GuestState {
    # Your fleet, plus the wrecks everyone can see. An enemy ship that is still
    # afloat is removed, so its cells are not in the guest's copy of the state.
    param($State, [int]$Seat)

    $s = $State | ConvertTo-Json -Depth 14 | ConvertFrom-Json
    $s.ships = @(@($s.ships) | Where-Object { $_ -and ([int]$_.seat -eq $Seat -or [bool]$_.sunk) })
    return $s
}

function Get-Winner {
    param($State)

    if ([int]$State.winner -ge 0) { return [pscustomobject]@{ result = 'win'; seat = [int]$State.winner } }
    return $null
}

function Get-Metrics {
    param($State)

    $out = @()
    for ($i = 0; $i -lt [int]$State.players; $i++) {
        $mine = @($State.shots | Where-Object { $_ -and [int]$_.by -eq $i })
        $hits = @($mine | Where-Object { [bool]$_.hit })
        $afloat = @($State.ships | Where-Object { [int]$_.seat -eq $i -and -not [bool]$_.sunk })
        $out += [pscustomobject]@{ seat = $i; shots = $mine.Count; hits = $hits.Count; shipsLeft = $afloat.Count }
    }
    return @($out)
}

Export-ModuleMember -Function @(
    'New-GameState', 'Get-LegalMoves', 'Apply-Move', 'Get-SeatView', 'Get-Board', 'Get-GuestState', 'Get-Winner', 'Get-Metrics'
)
