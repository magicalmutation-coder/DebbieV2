# modules\risk\rules.psm1
#
# Risk for the Game House pack contract:
#   New-GameState -Seats            deal the map, place the starting armies
#   Start-Turn -State -Seat         hand the seat its phase and reserves
#   Get-LegalMoves -State -Seat     the moves that seat may make right now
#   Apply-Move -State -Seat -Move   apply one move; state/note/turnDone
#   Get-SeatView -State -Seat       what that seat sees on the table
#   Get-Winner -State               $null while undecided, else win/draw
#
# A turn is three phases: deploy everything, then as many attack rounds as you
# like, then one fortify. Each Apply-Move says whether the turn continues, so a
# bot plays its whole turn inside one run.
#
# Moves are small strings a small model can type:
#   deploy <territory> <n>|all      place reserves (the deploy phase)
#   attack <from> <to> <n>          one round of dice, n armies committed
#   fortify <from> <to> <n>         one adjacent move, ends the turn
#   end                             finish the current phase
#
# The map is the classic 42 with the standard adjacency and continent bonuses.

$script:RiskCache = $null

function Get-RiskMap {
    if ($script:RiskCache) { return $script:RiskCache }
    $territories = @{
        'alaska' = 'north-america'; 'northwest-territory' = 'north-america'
        'greenland' = 'north-america'; 'alberta' = 'north-america'
        'ontario' = 'north-america'; 'quebec' = 'north-america'
        'western-united-states' = 'north-america'; 'eastern-united-states' = 'north-america'
        'central-america' = 'north-america'
        'venezuela' = 'south-america'; 'peru' = 'south-america'
        'brazil' = 'south-america'; 'argentina' = 'south-america'
        'iceland' = 'europe'; 'scandinavia' = 'europe'
        'great-britain' = 'europe'; 'northern-europe' = 'europe'
        'western-europe' = 'europe'; 'southern-europe' = 'europe'
        'ukraine' = 'europe'
        'north-africa' = 'africa'; 'egypt' = 'africa'
        'east-africa' = 'africa'; 'central-africa' = 'africa'
        'south-africa' = 'africa'; 'madagascar' = 'africa'
        'ural' = 'asia'; 'siberia' = 'asia'
        'yakutsk' = 'asia'; 'kamchatka' = 'asia'
        'irkutsk' = 'asia'; 'mongolia' = 'asia'
        'japan' = 'asia'; 'afghanistan' = 'asia'
        'china' = 'asia'; 'middle-east' = 'asia'
        'india' = 'asia'; 'siam' = 'asia'
        'indonesia' = 'oceania'; 'new-guinea' = 'oceania'
        'western-australia' = 'oceania'; 'eastern-australia' = 'oceania'
    }
    $adjacency = @{
        'alaska' = @('northwest-territory', 'alberta', 'kamchatka')
        'northwest-territory' = @('alaska', 'alberta', 'ontario', 'greenland')
        'greenland' = @('northwest-territory', 'ontario', 'quebec', 'iceland')
        'alberta' = @('alaska', 'northwest-territory', 'ontario', 'western-united-states')
        'ontario' = @('northwest-territory', 'alberta', 'greenland', 'quebec', 'western-united-states', 'eastern-united-states')
        'quebec' = @('greenland', 'ontario', 'eastern-united-states')
        'western-united-states' = @('alberta', 'ontario', 'eastern-united-states', 'central-america')
        'eastern-united-states' = @('western-united-states', 'ontario', 'quebec', 'central-america')
        'central-america' = @('western-united-states', 'eastern-united-states', 'venezuela')
        'venezuela' = @('central-america', 'peru', 'brazil')
        'peru' = @('venezuela', 'brazil', 'argentina')
        'brazil' = @('venezuela', 'peru', 'argentina', 'north-africa')
        'argentina' = @('peru', 'brazil')
        'iceland' = @('greenland', 'great-britain', 'scandinavia')
        'scandinavia' = @('iceland', 'great-britain', 'northern-europe', 'ukraine')
        'great-britain' = @('iceland', 'scandinavia', 'northern-europe', 'western-europe')
        'northern-europe' = @('great-britain', 'scandinavia', 'ukraine', 'southern-europe', 'western-europe')
        'western-europe' = @('great-britain', 'northern-europe', 'southern-europe', 'north-africa')
        'southern-europe' = @('western-europe', 'northern-europe', 'ukraine', 'middle-east', 'egypt', 'north-africa')
        'ukraine' = @('scandinavia', 'northern-europe', 'southern-europe', 'middle-east', 'afghanistan', 'ural')
        'north-africa' = @('brazil', 'western-europe', 'southern-europe', 'egypt', 'east-africa', 'central-africa')
        'egypt' = @('north-africa', 'southern-europe', 'middle-east', 'east-africa')
        'east-africa' = @('egypt', 'north-africa', 'central-africa', 'south-africa', 'madagascar', 'middle-east')
        'central-africa' = @('north-africa', 'east-africa', 'south-africa')
        'south-africa' = @('central-africa', 'east-africa', 'madagascar')
        'madagascar' = @('south-africa', 'east-africa')
        'ural' = @('ukraine', 'siberia', 'china', 'afghanistan')
        'siberia' = @('ural', 'yakutsk', 'irkutsk', 'mongolia', 'china', 'afghanistan')
        'yakutsk' = @('siberia', 'irkutsk', 'kamchatka')
        'kamchatka' = @('yakutsk', 'irkutsk', 'mongolia', 'japan', 'alaska')
        'irkutsk' = @('siberia', 'yakutsk', 'kamchatka', 'mongolia')
        'mongolia' = @('siberia', 'irkutsk', 'kamchatka', 'japan', 'china')
        'japan' = @('kamchatka', 'mongolia')
        'afghanistan' = @('ukraine', 'ural', 'siberia', 'china', 'india', 'middle-east')
        'china' = @('ural', 'siberia', 'mongolia', 'afghanistan', 'india', 'siam')
        'middle-east' = @('ukraine', 'southern-europe', 'egypt', 'east-africa', 'afghanistan', 'india')
        'india' = @('afghanistan', 'china', 'middle-east', 'siam')
        'siam' = @('india', 'china', 'indonesia')
        'indonesia' = @('siam', 'new-guinea', 'western-australia', 'eastern-australia')
        'new-guinea' = @('indonesia', 'western-australia', 'eastern-australia')
        'western-australia' = @('indonesia', 'new-guinea', 'eastern-australia')
        'eastern-australia' = @('indonesia', 'new-guinea', 'western-australia')
    }
    $continents = @{
        'north-america' = 5; 'south-america' = 2; 'europe' = 5
        'africa' = 3; 'asia' = 7; 'oceania' = 2
    }
    $script:RiskCache = @{
        territories = $territories
        adjacency   = $adjacency
        continents  = $continents
    }
    return $script:RiskCache
}

function Get-RiskStartArmies {
    param([int]$Players)
    switch ($Players) {
        2 { return 30 }
        3 { return 35 }
        4 { return 30 }
        5 { return 25 }
        default { return 20 }
    }
}

function Copy-RiskState {
    # Copies the parts that never change for a move and takes overrides for the
    # rest, so adding a field to the state means adding one line here rather than
    # another positional argument at nine call sites.
    param($State, $Terr, $Reserves, [string]$Phase, [int]$Round, [bool]$Fortified, [hashtable]$Set = @{})

    # Cards come through the same normaliser as a move does, so a table saved
    # before cards existed is given a deck the first time it is touched rather
    # than losing the field.
    $cs = Get-RiskCardState -State $State
    $deck = $cs.deck
    $discards = $cs.discards
    $hands = $cs.hands
    $trades = $cs.trades
    $captured = $cs.captured
    $pending = $null
    try { if ($State.pendingAdvance) { $pending = $State.pendingAdvance } } catch { }

    if ($Set.ContainsKey('deck')) { $deck = @($Set.deck); $discards = @($Set.discards); $hands = @($Set.hands) }
    if ($Set.ContainsKey('trades')) { $trades = [int]$Set.trades }
    if ($Set.ContainsKey('captured')) { $captured = [bool]$Set.captured }
    if ($Set.ContainsKey('pendingAdvance')) { $pending = $Set.pendingAdvance }

    return [pscustomobject]@{
        territories = $Terr
        order       = $State.order
        reserves    = @($Reserves | ForEach-Object { [int]$_ })
        seats       = [int]$State.seats
        phase       = $Phase
        round       = $Round
        fortified   = [bool]$Fortified
        maxRounds   = [int]$State.maxRounds
        # Set the moment an attack empties a territory: the attacker must say how
        # many armies march in before anything else can happen. Null otherwise.
        pendingAdvance = $pending
        # Risk cards: two wilds among the 44, one per territory, drawn at the end
        # of a turn in which you took ground and traded in for armies.
        deck        = $deck
        discards    = $discards
        hands       = $hands
        trades      = $trades
        captured    = $captured
    }
}

function Get-RiskCards {
    # A fresh 44-card deck: one card per territory plus two wilds. Shuffled so a
    # deal cannot be predicted from the territory order.
    $map = Get-RiskMap
    $deck = @($map.territories.Keys | ForEach-Object { [string]$_ })
    $deck += 'wild'
    $deck += 'wild'
    return @($deck | Sort-Object { Get-Random })
}

function Get-RiskCardType {
    # Infantry, cavalry or artillery, as the printed deck's three symbols. The
    # assignment is deterministic (territory index in a sorted list, modulo 3)
    # so the same territory is always the same symbol on every install.
    param([string]$Card)

    if ($Card -eq 'wild') { return 'wild' }
    $map = Get-RiskMap
    $names = @($map.territories.Keys | Sort-Object)
    $i = [array]::IndexOf($names, $Card)
    if ($i -lt 0) { return 'infantry' }
    return @('infantry', 'cavalry', 'artillery')[$i % 3]
}

function Test-RiskCardSet {
    # Three cards form a set when they are all one symbol, one of each, or any
    # pair plus a wild - which is every combination a wild can complete.
    param([string[]]$Cards)

    if (@($Cards).Count -ne 3) { return $false }
    $types = @()
    $wilds = 0
    foreach ($c in $Cards) {
        $t = Get-RiskCardType $c
        if ($t -eq 'wild') { $wilds++ } else { $types += $t }
    }
    if ($wilds -ge 2) { return $true }
    if ($wilds -eq 1) { return $true }
    $uniq = @($types | Sort-Object -Unique)
    if ($uniq.Count -eq 1) { return $true }
    if ($uniq.Count -eq 3) { return $true }
    return $false
}

function Get-RiskTradeValue {
    # 4, 6, 8, 10, 12, 15, then five more each time - the printed table.
    param([int]$Trades)

    $table = @(4, 6, 8, 10, 12, 15)
    if ($Trades -lt $table.Count) { return [int]$table[$Trades] }
    return [int](15 + (5 * ($Trades - ($table.Count - 1))))
}

function Get-RiskReserves {
    # Troops for a turn: a third of the territories (floor of three), plus every
    # continent owned outright.
    param($Terr, [int]$Seat)

    $map = Get-RiskMap
    $count = 0
    $byContinent = @{}
    foreach ($name in $map.territories.Keys) {
        $t = $Terr[$name]
        if ($t -and [int]$t.owner -eq $Seat) {
            $count++
            $c = [string]$map.territories[$name]
            if (-not $byContinent.ContainsKey($c)) { $byContinent[$c] = 0 }
            $byContinent[$c] = [int]$byContinent[$c] + 1
        }
    }
    $r = [math]::Max(3, [math]::Floor($count / 3))
    foreach ($c in $map.continents.Keys) {
        $total = @($map.territories.Keys | Where-Object { $map.territories[$_] -eq $c }).Count
        if ([int]$byContinent[$c] -eq $total) { $r += [int]$map.continents[$c] }
    }
    return $r
}

function New-GameState {
    param($Seats)

    $map = Get-RiskMap
    $all = @($map.territories.Keys | Sort-Object)
    $shuffle = @($all | Sort-Object { Get-Random })

    $n = @($Seats).Count
    $total = Get-RiskStartArmies -Players $n

    $terr = @{}
    foreach ($t in $all) { $terr[$t] = [pscustomobject]@{ owner = -1; armies = 0 } }
    for ($i = 0; $i -lt $shuffle.Count; $i++) {
        $terr[$shuffle[$i]].owner = $i % $n
        $terr[$shuffle[$i]].armies = 1
    }
    # The rest of the starting complement spreads round-robin: the placement
    # phase is the boring half-hour of real Risk, and this is not a board game
    # evening, it is a referee.
    $left = $total * $n - $shuffle.Count
    $i = 0
    while ($left -gt 0) {
        $t = $shuffle[$i % $shuffle.Count]
        $terr[$t].armies += 1
        $left--
        $i++
    }

    $reserves = @()
    $hands = @()
    for ($s = 0; $s -lt $n; $s++) { $reserves += 0; $hands += ,(@()) }

    $state = [pscustomobject]@{
        territories = $terr
        order       = $all
        reserves    = $reserves
        seats       = $n
        phase       = 'deploy'
        round       = 1
        fortified   = $false
        maxRounds   = 150
        pendingAdvance = $null
        deck        = (Get-RiskCards)
        discards    = @()
        hands       = $hands
        trades      = 0
        captured    = $false
    }
    # Seat 0 opens the game with its deploy phase already computed.
    $state.reserves[0] = Get-RiskReserves -Terr $terr -Seat 0
    return $state
}

function Start-Turn {
    # The host calls this when the turn passes to a seat: fresh phase, fresh
    # reserves. A full lap of the table is one round.
    param($State, [int]$Seat)

    $terr = @{}
    foreach ($name in $State.order) {
        $t = $State.territories.$name
        $terr[$name] = [pscustomobject]@{ owner = [int]$t.owner; armies = [int]$t.armies }
    }
    $reserves = @($State.reserves | ForEach-Object { [int]$_ })
    $reserves[$Seat] = Get-RiskReserves -Terr $terr -Seat $Seat

    $round = [int]$State.round
    if ($Seat -eq 0) { $round++ }

    # One read of the card state: calling the helper per field would deal a
    # different deck each time for a table that predates cards.
    $cs = Get-RiskCardState -State $State

    return [pscustomobject]@{
        territories = $terr
        order       = $State.order
        reserves    = $reserves
        seats       = [int]$State.seats
        phase       = 'deploy'
        round       = $round
        fortified   = $false
        maxRounds   = [int]$State.maxRounds
        pendingAdvance = $null
        deck        = $cs.deck
        discards    = $cs.discards
        hands       = $cs.hands
        trades      = $cs.trades
        # "Did you take ground this turn?" resets with the turn; the card is
        # drawn at the end of it.
        captured    = $false
    }
}

function Get-LegalMoves {
    param($State, [int]$Seat)

    $out = @()
    $map = Get-RiskMap
    $mine = @()
    foreach ($name in $map.territories.Keys) {
        $t = $State.territories.$name
        if ($t -and [int]$t.owner -eq $Seat) { $mine += $name }
    }
    if (-not $mine.Count) { return @() }

    $pending = $null
    try { if ($State.pendingAdvance) { $pending = $State.pendingAdvance } } catch { }
    if ($pending) {
        # Nothing else is legal until the captured territory has a garrison.
        $out = @()
        for ($n = 1; $n -le [int]$pending.max; $n++) {
            $out += [pscustomobject]@{ id = ('advance ' + $n); label = ('move ' + $n + ' into ' + [string]$pending.to) }
        }
        return @($out)
    }

    $phase = [string]$State.phase
    if ($phase -eq 'deploy') {
        # A trade first: its armies join the same reserve pool, and a bot that
        # never trades is playing a weaker game than the one on the box.
        $hand = @((Get-RiskCardState -State $State).hands[$Seat])
        if ($hand.Count -ge 3) {
            $value = Get-RiskTradeValue -Trades ([int]$State.trades)
            $seen = 0
            for ($a = 0; $a -lt $hand.Count - 2 -and $seen -lt 6; $a++) {
                for ($b = $a + 1; $b -lt $hand.Count - 1 -and $seen -lt 6; $b++) {
                    for ($c = $b + 1; $c -lt $hand.Count -and $seen -lt 6; $c++) {
                        if (Test-RiskCardSet @([string]$hand[$a], [string]$hand[$b], [string]$hand[$c])) {
                            $out += [pscustomobject]@{
                                id = ('trade ' + ($a + 1) + ' ' + ($b + 1) + ' ' + ($c + 1))
                                label = ('trade cards ' + ($a + 1) + '/' + ($b + 1) + '/' + ($c + 1) + ' for ' + $value + ' armies')
                            }
                            $seen++
                        }
                    }
                }
            }
        }
        foreach ($t in ($mine | Sort-Object)) {
            $out += [pscustomobject]@{ id = ('deploy ' + $t + ' all'); label = ('deploy all reserves into ' + $t) }
        }
        return @($out)
    }
    if ($phase -eq 'attack') {
        foreach ($f in ($mine | Sort-Object)) {
            $fa = [int]$State.territories.$f.armies
            if ($fa -lt 2) { continue }
            foreach ($to in $map.adjacency[$f]) {
                if ([int]$State.territories.$to.owner -ne $Seat) {
                    $out += [pscustomobject]@{ id = ('attack ' + $f + ' ' + $to + ' ' + [math]::Min(3, $fa - 1)); label = ('attack ' + $to + ' from ' + $f) }
                }
            }
        }
        if ($out.Count -gt 60) { $out = @($out | Select-Object -First 60) }
        $out += [pscustomobject]@{ id = 'end'; label = 'stop attacking (go to fortify)' }
        return @($out)
    }
    # fortify
    foreach ($f in ($mine | Sort-Object)) {
        $fa = [int]$State.territories.$f.armies
        if ($fa -lt 2) { continue }
        foreach ($to in $map.adjacency[$f]) {
            if ([int]$State.territories.$to.owner -eq $Seat) {
                $out += [pscustomobject]@{ id = ('fortify ' + $f + ' ' + $to + ' ' + ($fa - 1)); label = ('move ' + ($fa - 1) + ' from ' + $f + ' to ' + $to) }
            }
        }
    }
    if ($out.Count -gt 40) { $out = @($out | Select-Object -First 40) }
    $out += [pscustomobject]@{ id = 'end'; label = 'end the turn' }
    return @($out)
}

function Add-RiskEndOfTurnCard {
    # One card at the end of a turn in which you took ground, as the printed
    # rules say. An empty deck is reshuffled from the discards rather than
    # running the table out of cards.
    param([int]$Seat, $Deck, $Discards, $Hands, [bool]$Captured)

    $deck2 = @($Deck | ForEach-Object { [string]$_ })
    $disc2 = @($Discards | ForEach-Object { [string]$_ })
    $hands2 = @($Hands | ForEach-Object { , @($_ | ForEach-Object { [string]$_ }) })
    if (-not $Captured) { return @{ deck = $deck2; discards = $disc2; hands = $hands2; drawn = '' } }
    if ($deck2.Count -eq 0 -and $disc2.Count -gt 0) {
        $deck2 = @($disc2 | Sort-Object { Get-Random })
        $disc2 = @()
    }
    if ($deck2.Count -eq 0) { return @{ deck = $deck2; discards = $disc2; hands = $hands2; drawn = '' } }
    $card = [string]$deck2[0]
    $deck2 = @($deck2 | Select-Object -Skip 1)
    $hands2[$Seat] = @($hands2[$Seat] + $card)
    return @{ deck = $deck2; discards = $disc2; hands = $hands2; drawn = $card }
}

function Get-RiskCardState {
    # Cards for any state, including one saved before cards existed: a mid-game
    # table gets a fresh deck rather than a crash on a missing field.
    param($State)

    $n = [int]$State.seats
    $deck = @()
    $discards = @()
    $trades = 0
    $captured = $false
    try { if ($null -ne $State.deck) { $deck = @($State.deck | ForEach-Object { [string]$_ }) } } catch { }
    try { if ($null -ne $State.discards) { $discards = @($State.discards | ForEach-Object { [string]$_ }) } } catch { }
    try { if ($null -ne $State.trades) { $trades = [int]$State.trades } } catch { }
    try { if ($null -ne $State.captured) { $captured = [bool]$State.captured } } catch { }

    $raw = @()
    try { if ($null -ne $State.hands) { $raw = @($State.hands) } } catch { }
    $hands = @()
    $held = 0
    for ($s = 0; $s -lt $n; $s++) {
        $h = @()
        if ($s -lt $raw.Count) { $h = @($raw[$s] | ForEach-Object { [string]$_ }) }
        $held += $h.Count
        $hands += , $h
    }
    if ($deck.Count -eq 0 -and $discards.Count -eq 0 -and $held -eq 0) {
        $deck = Get-RiskCards
    }
    return @{ deck = $deck; discards = $discards; hands = $hands; trades = $trades; captured = $captured }
}

function Apply-Move {
    param($State, [int]$Seat, [string]$Move)

    $map = Get-RiskMap
    $raw = ([string]$Move).Trim().ToLowerInvariant() -replace '\s+', ' '
    $parts = $raw.Split(' ')
    $verb = $parts[0]

    # Work on a copy: the caller's state (and the move log) may still want to
    # read the world as it was.
    $terr = @{}
    foreach ($name in $map.territories.Keys) {
        $t = $State.territories.$name
        $terr[$name] = [pscustomobject]@{ owner = [int]$t.owner; armies = [int]$t.armies }
    }
    $reserves = @($State.reserves | ForEach-Object { [int]$_ })
    $phase = [string]$State.phase
    # Cards: normalised (and dealt if this game predates them) before any move
    # touches them, so a refused move cannot half-apply a hand.
    $cs = Get-RiskCardState -State $State
    $deck = $cs.deck; $discards = $cs.discards; $hands = $cs.hands
    $trades = $cs.trades; $captured = $cs.captured

    # A captured territory with no garrison blocks everything until answered:
    # that is the "how many march in?" question, and it is part of the attack.
    $pending = $null
    try { if ($State.pendingAdvance) { $pending = $State.pendingAdvance } } catch { }
    if ($pending -and $verb -ne 'advance') {
        throw ('move armies into ' + [string]$pending.to + ' first (advance <n>, up to ' + [int]$pending.max + ')')
    }
    if ($verb -eq 'advance') {
        if (-not $pending) { throw 'nothing to advance into' }
        if ($parts.Count -lt 2) { throw 'advance wants: advance <n>' }
        $n = [int]$parts[1]
        $from = [string]$pending.from
        $to = [string]$pending.to
        $max = [int]$pending.max
        if ($n -lt 1) { throw 'move at least 1 army in' }
        if ($n -gt $max) { throw ('you can move at most ' + $max + ' into ' + $to) }
        $terr[$to].owner = $Seat
        $terr[$to].armies = $n
        $terr[$from].armies -= $n
        $s = Copy-RiskState $State $terr $reserves 'attack' ([int]$State.round) ([bool]$State.fortified) @{ pendingAdvance = $null }
        return @{ state = $s; note = ('moved ' + $n + ' into ' + $to + ' from ' + $from); turnDone = $false }
    }

    if ($verb -eq 'trade') {
        # Trading is the start-of-turn decision: the armies land in the same
        # reserve pool as the territory count, so it belongs in the deploy phase.
        if ($phase -ne 'deploy') { throw ('trade cards before you deploy (you are in ' + $phase + ')') }
        if ($parts.Count -lt 4) { throw 'trade wants: trade <i> <j> <k> (positions in your hand)' }
        $hand = @($hands[$Seat])
        $idx = @()
        foreach ($p in $parts[1..3]) {
            $i = 0
            if (-not [int]::TryParse($p, [ref]$i)) { throw ('positions are 1,2,3..., not "' + $p + '"') }
            if ($i -lt 1 -or $i -gt $hand.Count) { throw ('there is no card ' + $i + ' in your hand') }
            $idx += ($i - 1)
        }
        if (@($idx | Sort-Object -Unique).Count -ne 3) { throw 'three different cards, please' }
        $cards = @($idx | ForEach-Object { [string]$hand[$_] })
        if (-not (Test-RiskCardSet $cards)) { throw 'those three are not a set (all one symbol, one of each, or two plus a wild)' }

        $value = Get-RiskTradeValue -Trades $trades
        $keep = @()
        for ($i = 0; $i -lt $hand.Count; $i++) { if ($idx -notcontains $i) { $keep += [string]$hand[$i] } }
        # The printed rule: two extra armies on a traded territory you still hold.
        $bonus = @()
        foreach ($c in $cards) {
            if ($c -eq 'wild') { continue }
            if ($terr.ContainsKey($c) -and [int]$terr[$c].owner -eq $Seat) { $bonus += $c; $terr[$c].armies += 2 }
        }
        $hands[$Seat] = $keep
        $discards = @($discards + $cards)
        $reserves[$Seat] += $value
        $trades++
        $note = ('traded a set for ' + $value + ' armies' + $(if ($bonus.Count) { ' (+2 on ' + ($bonus -join ', ') + ')' } else { '' }))
        $s = Copy-RiskState $State $terr $reserves 'deploy' ([int]$State.round) ([bool]$State.fortified) @{ deck = $deck; discards = $discards; hands = $hands; trades = $trades; captured = $captured }
        return @{ state = $s; note = $note; turnDone = $false }
    }

    if ($verb -eq 'end') {
        if ($phase -eq 'deploy' -and $reserves[$Seat] -gt 0) {
            throw ('you still have ' + $reserves[$Seat] + ' to deploy - deploy them first')
        }
        if ($phase -eq 'attack') {
            $s = Copy-RiskState $State $terr $reserves 'fortify' ([int]$State.round) ([bool]$State.fortified)
            return @{ state = $s; note = 'attacks over'; turnDone = $false }
        }
        $d = Add-RiskEndOfTurnCard -Seat $Seat -Deck $deck -Discards $discards -Hands $hands -Captured $captured
        $note = 'turn ended' + $(if ($d.drawn) { '; drew ' + $d.drawn } else { '' })
        $s = Copy-RiskState $State $terr $reserves 'fortify' ([int]$State.round) $true @{ deck = $d.deck; discards = $d.discards; hands = $d.hands; captured = $false }
        return @{ state = $s; note = $note; turnDone = $true }
    }

    if ($verb -eq 'deploy') {
        if ($phase -ne 'deploy') { throw ('deploying happens at the start of your turn (you are in ' + $phase + ')') }
        if ($parts.Count -lt 3) { throw 'deploy wants: deploy <territory> <n|all>' }
        $t = $parts[1]
        if (-not $terr.ContainsKey($t)) { throw ('no territory called "' + $t + '"') }
        if ([int]$terr[$t].owner -ne $Seat) { throw ($t + ' is not yours') }
        $n = 0
        if ($parts[2] -eq 'all') { $n = $reserves[$Seat] } else { $n = [int]$parts[2] }
        if ($n -lt 1) { throw 'deploy at least 1' }
        if ($n -gt $reserves[$Seat]) { throw ('you only have ' + $reserves[$Seat] + ' to deploy') }
        $terr[$t].armies += $n
        $reserves[$Seat] -= $n
        $note = ('deployed ' + $n + ' into ' + $t)
        if ($reserves[$Seat] -eq 0) {
            $s = Copy-RiskState $State $terr $reserves 'attack' ([int]$State.round) ([bool]$State.fortified)
            return @{ state = $s; note = $note; turnDone = $false }
        }
        $s = Copy-RiskState $State $terr $reserves 'deploy' ([int]$State.round) ([bool]$State.fortified)
        return @{ state = $s; note = $note; turnDone = $false }
    }

    if ($verb -eq 'attack') {
        if ($phase -ne 'attack') { throw ('attacking happens in the attack phase (you are in ' + $phase + ')') }
        if ($parts.Count -lt 4) { throw 'attack wants: attack <from> <to> <n>' }
        $from = $parts[1]; $to = $parts[2]; $n = [int]$parts[3]
        if (-not $terr.ContainsKey($from)) { throw ('no territory called "' + $from + '"') }
        if (-not $terr.ContainsKey($to)) { throw ('no territory called "' + $to + '"') }
        if ([int]$terr[$from].owner -ne $Seat) { throw ($from + ' is not yours') }
        if ([int]$terr[$to].owner -eq $Seat) { throw ($to + ' is already yours') }
        if ($map.adjacency[$from] -notcontains $to) { throw ($to + ' does not border ' + $from) }
        $fa = [int]$terr[$from].armies
        if ($fa -lt 2) { throw ($from + ' needs at least 2 armies to attack') }
        if ($n -lt 1) { throw 'attack with at least 1 army' }
        if ($n -gt $fa - 1) { throw ('you can only commit ' + ($fa - 1) + ' from ' + $from + ' (one must stay)') }

        # One round of dice: attacker up to 3, defender up to 2, highest wins.
        $atk = @(); $def = @()
        for ($i = 0; $i -lt [math]::Min(3, $n); $i++) { $atk += (Get-Random -Minimum 1 -Maximum 7) }
        for ($i = 0; $i -lt [math]::Min(2, [int]$terr[$to].armies); $i++) { $def += (Get-Random -Minimum 1 -Maximum 7) }
        $atk = @($atk | Sort-Object -Descending)
        $def = @($def | Sort-Object -Descending)
        $aLoss = 0; $dLoss = 0
        for ($i = 0; $i -lt [math]::Min($atk.Count, $def.Count); $i++) {
            if ($atk[$i] -gt $def[$i]) { $dLoss++ } else { $aLoss++ }
        }
        $terr[$from].armies -= $aLoss
        $terr[$to].armies -= $dLoss
        $note = ('attacked ' + $to + ' from ' + $from + ' with ' + $n + ': attacker -' + $aLoss + ', defender -' + $dLoss)

        if ([int]$terr[$to].armies -le 0) {
            # The territory is empty and now yours, but it has no garrison yet:
            # the attacker says how many march in, so the game pauses here.
            $terr[$to].owner = $Seat
            $terr[$to].armies = 0
            $maxIn = [int]$terr[$from].armies - 1
            if ($maxIn -lt 1) { $maxIn = 1 }
            $pending = [pscustomobject]@{ from = $from; to = $to; max = $maxIn }
            $note += ' - CAPTURED, awaiting the advance'
            $s = Copy-RiskState $State $terr $reserves 'attack' ([int]$State.round) ([bool]$State.fortified) @{ pendingAdvance = $pending; captured = $true }
            return @{ state = $s; note = $note; turnDone = $false }
        }
        $s = Copy-RiskState $State $terr $reserves 'attack' ([int]$State.round) ([bool]$State.fortified)
        return @{ state = $s; note = $note; turnDone = $false }
    }

    if ($verb -eq 'fortify') {
        if ($phase -ne 'fortify') { throw ('fortifying happens at the end of your turn (you are in ' + $phase + ')') }
        if ($parts.Count -lt 4) { throw 'fortify wants: fortify <from> <to> <n>' }
        $from = $parts[1]; $to = $parts[2]; $n = [int]$parts[3]
        if (-not $terr.ContainsKey($from) -or -not $terr.ContainsKey($to)) { throw 'unknown territory' }
        if ([int]$terr[$from].owner -ne $Seat -or [int]$terr[$to].owner -ne $Seat) { throw 'both territories must be yours' }
        if ($map.adjacency[$from] -notcontains $to) { throw ($to + ' does not border ' + $from) }
        $fa = [int]$terr[$from].armies
        if ($n -lt 1) { throw 'move at least 1' }
        if ($n -gt $fa - 1) { throw ('one army must stay in ' + $from) }
        $terr[$from].armies -= $n
        $terr[$to].armies += $n
        $d = Add-RiskEndOfTurnCard -Seat $Seat -Deck $deck -Discards $discards -Hands $hands -Captured $captured
        $note = 'fortified ' + $to + ' with ' + $n + ' from ' + $from + $(if ($d.drawn) { '; drew ' + $d.drawn } else { '' })
        $s = Copy-RiskState $State $terr $reserves 'fortify' ([int]$State.round) $true @{ deck = $d.deck; discards = $d.discards; hands = $d.hands; captured = $false }
        return @{ state = $s; note = $note; turnDone = $true }
    }

    throw ('a move is deploy/attack/fortify/trade/end, not "' + $Move + '"')
}

function Get-SeatView {
    param($State, [int]$Seat)

    $map = Get-RiskMap
    $lines = @()
    $res = [int]$State.reserves[$Seat]
    $lines += ('phase: ' + [string]$State.phase + ' | round ' + [int]$State.round + ' of ' + [int]$State.maxRounds +
        ' | your reserves: ' + $res)

    if ($State.phase -eq 'deploy' -and $res -gt 0) {
        $lines += ('DEPLOY: place all ' + $res + ' armies. A move looks like: deploy <territory> all (or a number)')
    }

    # Cards: a bot needs to know it is holding a set, or it will never trade.
    $cs = Get-RiskCardState -State $State
    $hand = @($cs.hands[$Seat])
    if ($hand.Count) {
        $named = @($hand | ForEach-Object { $_ + '(' + (Get-RiskCardType $_) + ')' })
        $lines += ('your cards (' + $hand.Count + '): ' + ($named -join ', ') + ' | deck: ' + @($cs.deck).Count +
            ' | next trade is worth ' + (Get-RiskTradeValue -Trades $cs.trades) + ' armies')
    } else {
        $lines += ('your cards: none | deck: ' + @($cs.deck).Count + ' | next trade is worth ' +
            (Get-RiskTradeValue -Trades $cs.trades) + ' armies')
    }

    $mine = @()
    foreach ($name in $map.territories.Keys) {
        $t = $State.territories.$name
        if ([int]$t.owner -eq $Seat) { $mine += $name }
    }
    $lines += ('your territories: ' + $mine.Count + ' of ' + $map.territories.Keys.Count)

    $byCont = @{}
    foreach ($name in $mine) {
        $c = [string]$map.territories[$name]
        if (-not $byCont.ContainsKey($c)) { $byCont[$c] = @() }
        $byCont[$c] += $name
    }
    foreach ($c in ($byCont.Keys | Sort-Object)) {
        $lines += ($c + ':')
        foreach ($name in ($byCont[$c] | Sort-Object)) {
            $threat = ''
            foreach ($a in $map.adjacency[$name]) {
                $t = $State.territories.$a
                if ([int]$t.owner -ne $Seat) { $threat += (' ' + $a + '(' + [int]$t.armies + ')') }
            }
            $lines += ('  ' + $name + ' ' + [int]$State.territories.$name.armies + $(if ($threat) { ' | enemy:' + $threat }))
        }
    }

    $others = @()
    foreach ($name in $map.territories.Keys) {
        $t = $State.territories.$name
        if ([int]$t.owner -ne $Seat) { $others += ($name + ':' + [int]$t.armies + '(s' + ([int]$t.owner + 1) + ')') }
    }
    $lines += ('opponents: ' + ($others -join ', '))
    return ($lines -join "`n")
}

function Get-GuestState {
    # A guest sees their own cards and the public table; other hands and the deck
    # order stay on the host.
    param($State, [int]$Seat)

    $s = $State | ConvertTo-Json -Depth 14 | ConvertFrom-Json
    if ($s.hands) {
        $hands = @($s.hands)
        for ($i = 0; $i -lt $hands.Count; $i++) { if ($i -ne $Seat) { $hands[$i] = @() } }
        $s.hands = [object[]]$hands
    }
    $s.deck = @()
    return $s
}

function Get-Winner {
    param($State)

    $map = Get-RiskMap
    $owners = @{}
    foreach ($name in $map.territories.Keys) {
        $o = [int]$State.territories.$name.owner
        if ($o -ge 0) { $owners[$o] = $true }
    }
    $keys = @($owners.Keys)
    if ($keys.Count -eq 1) { return [pscustomobject]@{ result = 'win'; seat = $keys[0] } }
    if ([int]$State.round -gt [int]$State.maxRounds) { return [pscustomobject]@{ result = 'draw' } }
    return $null
}

function Get-Metrics {
    # The chart panel's data, one row per seat: how much of the world each side
    # holds and how many armies it has. The host calls this after every move and
    # stores the answer beside the move, so history does not have to be replayed.
    param($State)

    $map = Get-RiskMap
    $terrs = @{}
    $arms = @{}
    foreach ($name in $map.territories.Keys) {
        $t = $State.territories.$name
        if (-not $t) { continue }
        $o = [int]$t.owner
        if ($o -lt 0) { continue }
        if (-not $terrs.ContainsKey($o)) { $terrs[$o] = 0; $arms[$o] = 0 }
        $terrs[$o] = [int]$terrs[$o] + 1
        $arms[$o] = [int]$arms[$o] + [int]$t.armies
    }
    $out = @()
    foreach ($k in @($terrs.Keys | Sort-Object)) {
        $out += [pscustomobject]@{ seat = [int]$k; territories = [int]$terrs[$k]; armies = [int]$arms[$k] }
    }
    return @($out)
}

Export-ModuleMember -Function @(
    'New-GameState', 'Start-Turn', 'Get-LegalMoves', 'Apply-Move', 'Get-SeatView', 'Get-GuestState', 'Get-Winner', 'Get-Metrics'
)
