# modules\uno\uno.psm1
#
# Uno for two to six seats. One card play per turn, or a draw; wilds choose a
# colour; reverse, skip, +2 and +4 change who moves next, which the host honours
# through the pack's `nextSeat` (see Submit-GamesMove in modules\games).
#
#   New-GameState -Seats            shuffle, deal seven each, flip the first card
#   Get-LegalMoves -State -Seat     playable cards (one move id per wild colour), or draw
#   Apply-Move -State -Seat -Move   play / draw / pass, with every rule re-checked
#   Get-SeatView -State -Seat       your hand, the top card, the colour, everyone's count
#   Get-Board -State -Seat          your hand as clickable cards
#   Get-Winner -State               first empty hand wins
#   Get-Metrics -State              cards left per seat, for the chart
#
# Hidden information: the state carries every hand, because a referee has to know
# them, and the page receives the state - so a guest who reads the JSON can see the
# other hands. The board is drawn per seat, but that is a courtesy, not a guarantee.
# Two house rules are deliberate: a drawn card may be played immediately, and a
# wild +4 may be played at any time (the official "only with no matching colour"
# rule is not enforced).

$script:UnoColours = @('red', 'yellow', 'green', 'blue')

function New-UnoDeck {
    $deck = @()
    foreach ($c in $script:UnoColours) {
        $deck += ($c + ':0')
        foreach ($v in 1..9) { $deck += ($c + ':' + $v); $deck += ($c + ':' + $v) }
        foreach ($v in @('skip', 'reverse', 'draw2')) { $deck += ($c + ':' + $v); $deck += ($c + ':' + $v) }
    }
    foreach ($i in 1..4) { $deck += 'wild'; $deck += 'wild4' }
    return @($deck)
}

function Get-UnoShuffled {
    param($Cards)
    $a = @($Cards | ForEach-Object { [string]$_ })
    for ($i = $a.Count - 1; $i -gt 0; $i--) {
        $j = Get-Random -Minimum 0 -Maximum ($i + 1)
        $t = $a[$i]; $a[$i] = $a[$j]; $a[$j] = $t
    }
    return @($a)
}

function Get-UnoColour {
    param([string]$Card)
    $i = $Card.IndexOf(':')
    if ($i -lt 0) { return '' }
    return $Card.Substring(0, $i)
}

function Get-UnoValue {
    param([string]$Card)
    $i = $Card.IndexOf(':')
    if ($i -lt 0) { return $Card }
    return $Card.Substring($i + 1)
}

function Test-UnoPlayable {
    param([string]$Card, [string]$Top, [string]$Colour)
    if ($Card -in @('wild', 'wild4')) { return $true }
    if ((Get-UnoColour $Card) -eq $Colour) { return $true }
    return ((Get-UnoValue $Card) -eq (Get-UnoValue $Top))
}

function Get-UnoNextSeat {
    param([int]$Seat, [int]$Players, [int]$Dir, [int]$Steps = 1)
    return (((($Seat + ($Dir * $Steps)) % $Players) + $Players) % $Players)
}

function New-GameState {
    param($Seats)

    $n = @($Seats).Count
    if ($n -lt 2 -or $n -gt 6) { throw 'uno seats two to six players' }
    $deck = Get-UnoShuffled (New-UnoDeck)

    $hands = @()
    for ($i = 0; $i -lt $n; $i++) {
        $hand = @()
        for ($c = 0; $c -lt 7; $c++) { $hand += [string]$deck[0]; $deck = @($deck | Select-Object -Skip 1) }
        $hands += , @($hand)
    }

    # Flip until a coloured card is on top, so the first player always has a colour
    # to match. The wilds that were flipped go to the bottom of the deck.
    $top = ''
    $colour = ''
    while (@($deck).Count -gt 0) {
        $card = [string]$deck[0]
        $deck = @($deck | Select-Object -Skip 1)
        if ($card -in @('wild', 'wild4')) { $deck += $card; continue }
        $top = $card
        $colour = Get-UnoColour $card
        break
    }
    if (-not $top) { throw 'the deck had no coloured card to start with' }

    return [pscustomobject]@{
        players      = $n
        hands        = [object[]]$hands
        deck         = [object[]]@($deck)
        discard      = [object[]]@($top)
        colour       = $colour
        dir          = 1
        mustPlayDrawn = ''
        winner       = -1
        last         = $null
    }
}

function Get-UnoHand {
    param($State, [int]$Seat)
    # The leading comma matters: a one-card hand would otherwise come back as a bare
    # string, and "$hand[0]" would then be the first character of the card's name.
    return , @(@($State.hands)[$Seat] | ForEach-Object { [string]$_ })
}

function Get-UnoPlayIds {
    # One id per playable card, and for a wild one per colour, because the colour is
    # part of the move: "play wild4 blue".
    param([string]$Card, [string]$Top, [string]$Colour)
    $out = @()
    if (-not (Test-UnoPlayable -Card $Card -Top $Top -Colour $Colour)) { return @() }
    if ($Card -in @('wild', 'wild4')) {
        foreach ($c in $script:UnoColours) { $out += ('play ' + $Card + ' ' + $c) }
    } else {
        $out += ('play ' + $Card)
    }
    return @($out)
}

function Get-LegalMoves {
    param($State, [int]$Seat)

    $hand = Get-UnoHand -State $State -Seat $Seat
    $top = [string](@($State.discard)[-1])
    $colour = [string]$State.colour
    $out = @()

    if ([string]$State.mustPlayDrawn) {
        $card = [string]$State.mustPlayDrawn
        foreach ($id in (Get-UnoPlayIds -Card $card -Top $top -Colour $colour)) {
            $out += [pscustomobject]@{ id = $id; label = ($id + ' (the card you drew)') }
        }
        $out += [pscustomobject]@{ id = 'pass'; label = 'keep the card you drew and end your turn' }
        return @($out)
    }

    foreach ($card in $hand) {
        foreach ($id in (Get-UnoPlayIds -Card $card -Top $top -Colour $colour)) {
            $out += [pscustomobject]@{ id = $id; label = $id }
        }
    }
    $out += [pscustomobject]@{ id = 'draw'; label = 'draw a card' }
    return @($out)
}

function Draw-UnoOne {
    # Draw one card, reshuffling the discard pile (except its top card) when the deck
    # runs out. Returns the card and the two piles as they now stand.
    param($State)

    $deck = @(@($State.deck) | ForEach-Object { [string]$_ })
    $discard = @(@($State.discard) | ForEach-Object { [string]$_ })
    if (-not $deck.Count) {
        if ($discard.Count -le 1) { return $null }
        $top = $discard[-1]
        $rest = @($discard | Select-Object -SkipLast 1)
        $deck = Get-UnoShuffled $rest
        $discard = @($top)
    }
    $card = [string]$deck[0]
    $deck = @($deck | Select-Object -Skip 1)
    return [pscustomobject]@{ card = $card; deck = [object[]]$deck; discard = [object[]]$discard }
}

function Copy-Uno {
    param($State)
    $hands = @()
    foreach ($h in @($State.hands)) { $hands += , @(@($h) | ForEach-Object { [string]$_ }) }
    return [pscustomobject]@{
        players       = [int]$State.players
        hands         = [object[]]$hands
        deck          = [object[]]@(@($State.deck) | ForEach-Object { [string]$_ })
        discard       = [object[]]@(@($State.discard) | ForEach-Object { [string]$_ })
        colour        = [string]$State.colour
        dir           = [int]$State.dir
        mustPlayDrawn = [string]$State.mustPlayDrawn
        winner        = [int]$State.winner
        last          = $State.last
    }
}

function Set-UnoHand {
    # Replace one seat's hand and keep the rest as they are. A plain pipeline copy
    # unrolls nested arrays (each hand is an array), which silently turns the list of
    # hands into one flat list of cards - so this builds the array element by element.
    param($State, [int]$Seat, $Hand)
    $out = @()
    for ($i = 0; $i -lt [int]$State.players; $i++) {
        if ($i -eq $Seat) { $out += , @(@($Hand) | ForEach-Object { [string]$_ }) }
        else { $out += , (Get-UnoHand -State $State -Seat $i) }
    }
    return , @($out)
}

function Apply-Move {
    param($State, [int]$Seat, [string]$Move)

    $raw = ([string]$Move).Trim().ToLowerInvariant() -replace '\s+', ' '
    $n = [int]$State.players
    $dir = [int]$State.dir
    $hand = Get-UnoHand -State $State -Seat $Seat

    if ($raw -eq 'draw') {
        if ([string]$State.mustPlayDrawn) { throw 'you have already drawn - play the card or pass' }
        $d = Draw-UnoOne -State $State
        if (-not $d) { throw 'the deck is empty and the discard pile has nothing to shuffle - say pass instead' }
        $next = Copy-Uno $State
        $hand += [string]$d.card
        $next.hands = Set-UnoHand -State $next -Seat $Seat -Hand $hand
        $next.deck = [object[]]$d.deck
        $next.discard = [object[]]$d.discard
        $next.last = [pscustomobject]@{ seat = $Seat; move = ('drew ' + $d.card); drawn = [string]$d.card }

        $top = [string](@($next.discard)[-1])
        if (Test-UnoPlayable -Card ([string]$d.card) -Top $top -Colour ([string]$next.colour)) {
            $next.mustPlayDrawn = [string]$d.card
            return @{ state = $next; note = ('drew ' + $d.card + ' - it can be played'); turnDone = $false }
        }
        $next.mustPlayDrawn = ''
        $nextTurn = Get-UnoNextSeat -Seat $Seat -Players $n -Dir $dir
        return @{ state = $next; note = ('drew ' + $d.card + ' and could not play it'); turnDone = $true; nextSeat = $nextTurn }
    }

    if ($raw -eq 'pass') {
        if (-not [string]$State.mustPlayDrawn) { throw 'there is nothing to pass - play a card or draw' }
        $next = Copy-Uno $State
        $next.mustPlayDrawn = ''
        $next.last = [pscustomobject]@{ seat = $Seat; move = 'kept the drawn card'; drawn = '' }
        $nextTurn = Get-UnoNextSeat -Seat $Seat -Players $n -Dir $dir
        return @{ state = $next; note = 'kept the card and ended the turn'; turnDone = $true; nextSeat = $nextTurn }
    }

    $m = [regex]::Match($raw, '^play (wild4|wild|[a-z]+:[a-z0-9]+)( [a-z]+)?$')
    if (-not $m.Success) { throw ('a move is: play <card>, or play wild <colour>, or draw, not "' + $Move + '"') }
    $card = [string]$m.Groups[1].Value
    $pick = $m.Groups[2].Value.Trim()

    if ([string]$State.mustPlayDrawn) {
        if ($card -ne [string]$State.mustPlayDrawn) { throw ('you must play the card you drew (' + [string]$State.mustPlayDrawn + ') or pass') }
    }
    $at = -1
    for ($i = 0; $i -lt $hand.Count; $i++) { if ($hand[$i] -eq $card) { $at = $i; break } }
    if ($at -lt 0) { throw ('you do not hold ' + $card) }

    $top = [string](@($State.discard)[-1])
    if (-not (Test-UnoPlayable -Card $card -Top $top -Colour ([string]$State.colour))) {
        throw ($card + ' does not match the colour ' + [string]$State.colour + ' or the top card ' + $top)
    }
    if ($card -in @('wild', 'wild4')) {
        if ($pick -notin $script:UnoColours) { throw ('a wild needs a colour: play ' + $card + ' red (or yellow, green, blue)') }
    } elseif ($pick) {
        throw ($card + ' is not a wild, so it does not take a colour')
    }

    $next = Copy-Uno $State
    $remaining = @()
    for ($i = 0; $i -lt $hand.Count; $i++) { if ($i -ne $at) { $remaining += [string]$hand[$i] } }
    $next.hands = Set-UnoHand -State $next -Seat $Seat -Hand $remaining
    $next.discard = [object[]](@($next.discard) + $card)
    $next.mustPlayDrawn = ''

    $value = Get-UnoValue $card
    if ($card -in @('wild', 'wild4')) { $next.colour = $pick }
    elseif ((Get-UnoColour $card)) { $next.colour = Get-UnoColour $card }

    $note = ('played ' + $card + $(if ($pick) { ' and chose ' + $pick } else { '' }))

    # Every effect is expressed as "who moves next", so the host does not need to
    # know what a reverse is.
    $nextTurn = Get-UnoNextSeat -Seat $Seat -Players $n -Dir $dir
    if ($value -eq 'reverse') {
        if ($n -eq 2) {
            # With two players a reverse acts as a skip: play again.
            $next.dir = $dir
            $nextTurn = $Seat
            $note += ' - reversed, which with two players means you play again'
        } else {
            $next.dir = -$dir
            $nextTurn = Get-UnoNextSeat -Seat $Seat -Players $n -Dir $next.dir
            $note += ' - direction reversed'
        }
    } elseif ($value -eq 'skip') {
        $nextTurn = Get-UnoNextSeat -Seat $Seat -Players $n -Dir $dir -Steps 2
        $note += ' - the next seat is skipped'
    } elseif ($value -in @('draw2', 'wild4')) {
        $count = $(if ($value -eq 'draw2') { 2 } else { 4 })
        $victim = $nextTurn
        for ($i = 0; $i -lt $count; $i++) {
            $d = Draw-UnoOne -State $next
            if (-not $d) { break }
            $vh = Get-UnoHand -State $next -Seat $victim
            $vh += [string]$d.card
            $next.hands = Set-UnoHand -State $next -Seat $victim -Hand $vh
            $next.deck = [object[]]$d.deck
            $next.discard = [object[]]$d.discard
        }
        $nextTurn = Get-UnoNextSeat -Seat $Seat -Players $n -Dir $dir -Steps 2
        $note += (' - seat ' + ($victim + 1) + ' draws ' + $count + ' and loses the turn')
    }

    if (-not $remaining.Count) {
        $next.winner = $Seat
        $note += ' - that was the last card'
    }
    $next.last = [pscustomobject]@{ seat = $Seat; move = $note; drawn = '' }
    return @{ state = $next; note = $note; turnDone = $true; nextSeat = $nextTurn }
}

function Get-SeatView {
    param($State, [int]$Seat)

    $hand = Get-UnoHand -State $State -Seat $Seat
    $top = [string](@($State.discard)[-1])
    $lines = @()
    $lines += ('you are seat ' + ($Seat + 1) + ' of ' + [int]$State.players +
        ' - the host calls on you when it is your move')
    $lines += ('top card: ' + $top + '   colour in play: ' + [string]$State.colour +
        '   direction: ' + $(if ([int]$State.dir -eq 1) { 'clockwise' } else { 'anticlockwise' }))
    $lines += ('your hand (' + $hand.Count + '): ' + ($hand -join ', '))
    $others = @()
    for ($i = 0; $i -lt [int]$State.players; $i++) {
        if ($i -eq $Seat) { continue }
        $others += ('seat ' + ($i + 1) + ': ' + (Get-UnoHand -State $State -Seat $i).Count + ' cards')
    }
    $lines += ('everyone else: ' + ($others -join '; '))
    if ([string]$State.mustPlayDrawn) { $lines += ('you drew ' + [string]$State.mustPlayDrawn + ' - play it or pass') }
    return ($lines -join "`n")
}

function Get-Board {
    param($State, [int]$Seat)

    $hand = Get-UnoHand -State $State -Seat $Seat
    $top = [string](@($State.discard)[-1])
    $cells = @()
    foreach ($card in $hand) {
        $ids = @(Get-UnoPlayIds -Card $card -Top $top -Colour ([string]$State.colour))
        if ([string]$State.mustPlayDrawn -and $card -ne [string]$State.mustPlayDrawn) { $ids = @() }
        $colour = Get-UnoColour $card
        $value = Get-UnoValue $card
        $face = $(if ($value -eq 'skip') { 'SKIP' } elseif ($value -eq 'reverse') { 'REV' } elseif ($value -eq 'draw2') { '+2' } elseif ($value -eq 'wild4') { '+4' } elseif ($value -eq 'wild') { 'W' } else { $value })
        if ($ids.Count -gt 1) {
            # A wild needs a colour, so it is four clickable cards rather than one -
            # clicking the red one plays red, with no typing and no second question.
            foreach ($id in $ids) {
                $pickColour = $id.Split(' ')[-1]
                $cells += [pscustomobject]@{ top = $face; text = $pickColour; cls = ('c-' + $pickColour); move = $id; title = $id }
            }
            continue
        }
        $cells += [pscustomobject]@{
            top   = $face
            text  = $(if ($colour) { $colour } else { 'wild' })
            cls   = $(if ($colour) { 'c-' + $colour } else { 'c-wild' })
            move  = $(if ($ids.Count) { [string]$ids[0] } else { '' })
            title = $card
        }
    }
    if ([string]$State.mustPlayDrawn) {
        $cells += [pscustomobject]@{ top = 'PASS'; text = 'keep it'; cls = 'c-wild'; move = 'pass'; title = 'keep the card you drew and end your turn' }
    } else {
        $cells += [pscustomobject]@{ top = 'DRAW'; text = 'one card'; cls = 'c-wild'; move = 'draw'; title = 'draw a card' }
    }
    $topCell = [pscustomobject]@{
        top = $(if ((Get-UnoValue $top) -eq 'skip') { 'SKIP' } elseif ((Get-UnoValue $top) -eq 'reverse') { 'REV' } elseif ((Get-UnoValue $top) -eq 'draw2') { '+2' } elseif ((Get-UnoValue $top) -eq 'wild4') { '+4' } elseif ((Get-UnoValue $top) -eq 'wild') { 'W' } else { (Get-UnoValue $top) })
        text = $(if ((Get-UnoColour $top)) { (Get-UnoColour $top) } else { 'colour is ' + [string]$State.colour })
        cls = $(if ((Get-UnoColour $top)) { 'c-' + (Get-UnoColour $top) } else { 'c-wild' })
        move = ''
        title = $top
    }
    return @(
        @{ kind = 'cards'; title = 'on the table - colour ' + [string]$State.colour; cols = 1; rows = 1; cells = @($topCell) }
        @{ kind = 'cards'; title = 'your hand'; cols = 1; rows = 1; cells = @($cells) }
    )
}

function Get-GuestState {
    # Only your own hand; the other hands and the deck order stay on the host. The
    # board already draws your hand only, but this also hides it in the raw JSON.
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

    if ([int]$State.winner -ge 0) { return [pscustomobject]@{ result = 'win'; seat = [int]$State.winner } }
    return $null
}

function Get-Metrics {
    param($State)
    $out = @()
    for ($i = 0; $i -lt [int]$State.players; $i++) {
        $out += [pscustomobject]@{ seat = $i; cards = (Get-UnoHand -State $State -Seat $i).Count }
    }
    return @($out)
}

Export-ModuleMember -Function @(
    'New-GameState', 'Get-LegalMoves', 'Apply-Move', 'Get-SeatView', 'Get-Board', 'Get-GuestState', 'Get-Winner', 'Get-Metrics'
)
