# modules\nonsense\nonsense.psm1
#
# Absolute Nonsense - the comedy card RPG from the attached design: an AI-hosted,
# multiplayer card game where the narrator is sarcastic, the cards are absurd and
# the table remembers. The pack owns the deterministic rules; the comedy comes from
# the notes (one line per card), the table chat, and the LLM seats talking to it.
#
#   New-GameState -Seats            deal hands, draw a quest each, wake the first boss
#   Start-Turn -State -Seat         upkeep (gold, companions), draw 2, two actions
#   Get-LegalMoves -State -Seat     play a card (targeted cards name a rival), attack the boss, end
#   Apply-Move -State -Seat -Move   resolve an effect, check the quest and the win
#   Get-SeatView -State -Seat       your sheet, the boss, the rivals, your hand
#   Get-Board -State -Seat          cards: the boss, the table, your hand
#   Get-Winner -State               the first seat to the fame target, or the last boss
#   Get-Metrics -State              fame, gold, HP, quests - the charts
#
# The card library is data (cards.json, built by tools\build-nonsense-cards.py): each
# card names an effect kind and a number, and this file interprets it. Adding a card
# is editing JSON, not code. The five types are the attached library's (Mischief,
# Items, Monsters, Events, Chaos) and the monsters are the GDD's bosses.
#
# Deliberate v1 limits, stated in the description: hands are in the table state (the
# board only draws your own), there is one boss at a time, and the narrator's lines
# are the cards' own - a live model narrating every move is the next host feature.

$script:NCards = @()
try {
    $file = Join-Path $PSScriptRoot 'cards.json'
    if (Test-Path -LiteralPath $file) {
        $doc = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
        $script:NCards = @($doc.cards)
    }
} catch { }
if (-not $script:NCards.Count) {
    # A pack that cannot find its data still has to be playable: a tiny deck.
    $script:NCards = @(
        [pscustomobject]@{ id = 'MIS01'; name = 'Petty Vandalism'; type = 'Mischief'; effect = [pscustomobject]@{ kind = 'steal'; n = 2 }; text = 'Take 2 Gold from a rival.'; line = 'The narrator has seen worse. Not much worse.' }
        [pscustomobject]@{ id = 'ITE01'; name = 'The Good Chair'; type = 'Items'; effect = [pscustomobject]@{ kind = 'power'; n = 2 }; text = 'Gain 2 Power this turn.'; line = 'It is a very good chair.' }
        [pscustomobject]@{ id = 'MON01'; name = 'Angry Goose'; type = 'Monsters'; effect = [pscustomobject]@{ kind = 'damage'; n = 2 }; text = 'Deal 2 damage to a rival.'; line = 'The goose has opinions.' }
        [pscustomobject]@{ id = 'EVE01'; name = 'Free Bread'; type = 'Events'; effect = [pscustomobject]@{ kind = 'allgold'; n = 1 }; text = 'Every seat gains 1 Gold.'; line = 'Bread is bread.' }
        [pscustomobject]@{ id = 'CHA01'; name = 'Duel!'; type = 'Chaos'; effect = [pscustomobject]@{ kind = 'duel' }; text = 'Duel a rival.'; line = 'Honour demands it. Sense does not.' }
    )
}

$script:NBosses = @(
    @{ name = 'Karen the Eternal'; hp = 12 }
    @{ name = 'The Tax Dragon'; hp = 14 }
    @{ name = 'The Unionised Cheese Wheel'; hp = 16 }
    @{ name = 'The Ancient Goose King'; hp = 18 }
    @{ name = 'Derek, Destroyer of Tuesdays'; hp = 20 }
)

$script:NQuests = @(
    @{ kind = 'mischief'; need = 3; text = 'Play 3 Mischief cards.' }
    @{ kind = 'items'; need = 3; text = 'Play 3 Items.' }
    @{ kind = 'monsters'; need = 2; text = 'Play 2 Monsters.' }
    @{ kind = 'duel'; need = 1; text = 'Win a duel.' }
    @{ kind = 'gold'; need = 12; text = 'Hold 12 Gold at the end of your turn.' }
    @{ kind = 'boss'; need = 5; text = 'Deal 5 damage to a boss.' }
)

function New-GameState {
    param($Seats)

    $n = @($Seats).Count
    if ($n -lt 2 -or $n -gt 6) { throw 'Absolute Nonsense seats two to six players' }

    $deck = @($script:NCards | ForEach-Object { [string]$_.id })
    for ($i = $deck.Count - 1; $i -gt 0; $i--) {
        $j = Get-Random -Minimum 0 -Maximum ($i + 1)
        $t = $deck[$i]; $deck[$i] = $deck[$j]; $deck[$j] = $t
    }

    $quests = @($script:NQuests | Get-Random -Count $n)
    $seats = @()
    for ($i = 0; $i -lt $n; $i++) {
        $hand = @()
        for ($c = 0; $c -lt 5 -and $deck.Count -gt 0; $c++) { $hand += [string]$deck[0]; $deck = @($deck | Select-Object -Skip 1) }
        $q = $quests[$i % $quests.Count]
        $seats += [pscustomobject]@{
            i = $i; gold = 5; fame = 0; hp = 10; maxhp = 10; power = 0; relics = 0
            hand = [object[]]$hand; companion = 0; curse = $false
            quest = [pscustomobject]@{ kind = [string]$q.kind; need = [int]$q.need; have = 0; text = [string]$q.text }
            questsDone = 0
        }
    }

    $boss = $script:NBosses[0]
    $state = [pscustomobject]@{
        players = $n; seats = [object[]]$seats
        deck = [object[]]$deck; discard = @()
        boss = [pscustomobject]@{ name = [string]$boss.name; hp = ([int]$boss.hp + 2 * $n); max = ([int]$boss.hp + 2 * $n); chips = @() }
        bossIndex = 0; bossesDefeated = 0
        round = 0; actions = 0; fameTarget = 25
        winner = -1; last = $null; log = @()
    }
    # The host opens the table on seat 0 and only calls Start-Turn when the turn
    # passes, so seat 0's first upkeep has to happen here or the table would open with
    # no cards and no actions.
    return (Start-Turn -State $state -Seat 0)
}

function Get-Card {
    param([string]$Id)
    $c = @($script:NCards | Where-Object { $_.id -eq $Id })[0]
    if ($c) { return $c }
    return $null
}

function Copy-NSeat {
    param($S)
    $q = [pscustomobject]@{ kind = [string]$S.quest.kind; need = [int]$S.quest.need; have = [int]$S.quest.have; text = [string]$S.quest.text }
    return [pscustomobject]@{
        i = [int]$S.i; gold = [int]$S.gold; fame = [int]$S.fame; hp = [int]$S.hp; maxhp = [int]$S.maxhp; power = [int]$S.power; relics = [int]$S.relics
        hand = [object[]]@(@($S.hand) | ForEach-Object { [string]$_ })
        companion = [int]$S.companion; curse = [bool]$S.curse; quest = $q; questsDone = [int]$S.questsDone
    }
}

function Copy-NState {
    param($S)
    $seats = @()
    foreach ($x in @($S.seats)) { $seats += (Copy-NSeat $x) }
    $chips = @()
    foreach ($c in @($S.boss.chips)) { if ($c) { $chips += [pscustomobject]@{ seat = [int]$c.seat; n = [int]$c.n } } }
    return [pscustomobject]@{
        players = [int]$S.players; seats = [object[]]$seats
        deck = [object[]]@(@($S.deck) | ForEach-Object { [string]$_ })
        discard = [object[]]@(@($S.discard) | ForEach-Object { [string]$_ })
        boss = [pscustomobject]@{ name = [string]$S.boss.name; hp = [int]$S.boss.hp; max = [int]$S.boss.max; chips = [object[]]$chips }
        bossIndex = [int]$S.bossIndex; bossesDefeated = [int]$S.bossesDefeated
        round = [int]$S.round; actions = [int]$S.actions; fameTarget = [int]$S.fameTarget
        winner = [int]$S.winner; last = $S.last; log = [object[]]@($S.log)
    }
}

function Get-SeatAt {
    param($State, [int]$Index)
    $list = @($State.seats)
    return $list[$Index]
}

function Set-SeatAt {
    param($State, [int]$Index, $SeatObj)
    $out = @()
    foreach ($x in @($State.seats)) { if ([int]$x.i -eq $Index) { $out += $SeatObj } else { $out += $x } }
    return [object[]]$out
}

function Draw-NCards {
    # Draw n into a hand, reshuffling the discard when the deck runs out.
    param($State, $Hand, [int]$N)

    $deck = @(@($State.deck) | ForEach-Object { [string]$_ })
    $discard = @(@($State.discard) | ForEach-Object { [string]$_ })
    $hand = @(@($Hand) | ForEach-Object { [string]$_ })
    for ($i = 0; $i -lt $N; $i++) {
        if (-not $deck.Count) {
            if (-not $discard.Count) { break }
            $deck = @($discard | Get-Random -Count $discard.Count)
            $discard = @()
        }
        $hand += [string]$deck[0]
        $deck = @($deck | Select-Object -Skip 1)
    }
    return @{ hand = [object[]]$hand; deck = [object[]]$deck; discard = [object[]]$discard }
}

function Add-NLog {
    param($State, [string]$Line)
    $log = @(@($State.log) | ForEach-Object { [string]$_ })
    $log += $Line
    if ($log.Count -gt 40) { $log = @($log | Select-Object -Last 40) }
    return [object[]]$log
}

function Get-TypeIcon {
    # No image is shipped with the pack (the Copilot image bridge was unavailable when
    # this was built), so each type has a glyph. Dropping art in later is a page change,
    # not a rules change.
    param([string]$Type)
    switch ($Type) {
        'Mischief' { return [char]::ConvertFromUtf32(0x1FABF) }
        'Items' { return [char]::ConvertFromUtf32(0x1F3A9) }
        'Monsters' { return [char]::ConvertFromUtf32(0x1F409) }
        'Events' { return [char]::ConvertFromUtf32(0x1F3BA) }
        'Chaos' { return [char]::ConvertFromUtf32(0x1F3B2) }
    }
    return ''
}

function Get-TypeArt {
    # The placeholder card art. Copilot's image endpoint accepts the request and
    # returns no image on this account (checked directly and through the MCP tool),
    # so each type has a hand-drawn SVG scene in assets\nonsense. Replacing one with a
    # generated PNG is changing the path, nothing else.
    param([string]$Type)
    switch ($Type) {
        'Mischief' { return '/assets/nonsense/mischief.svg' }
        'Items' { return '/assets/nonsense/items.svg' }
        'Monsters' { return '/assets/nonsense/monsters.svg' }
        'Events' { return '/assets/nonsense/events.svg' }
        'Chaos' { return '/assets/nonsense/chaos.svg' }
    }
    return ''
}

function Get-ShortCode {
    param($Effect)
    $n = 0
    try { $n = [int]$Effect.n } catch { }
    switch ([string]$Effect.kind) {
        'gold' { return ('G' + $n) }
        'steal' { return ('S' + $n) }
        'damage' { return ('D' + $n) }
        'power' { return ('P' + $n) }
        'fame' { return ('F' + $n) }
        'draw' { return ('C' + $n) }
        'heal' { return ('H' + $n) }
        'allgold' { return ('G' + $n + '*') }
        'alldraw' { return ('C' + $n + '*') }
        'randomgold' { return ('?G' + $n) }
        'duel' { return 'VS' }
        'swap' { return 'SWAP' }
        'curse' { return 'CURSE' }
        'companion' { return 'PET' }
        'boss' { return ('B' + $n) }
    }
    return '?'
}

function Get-NeedTarget {
    param([string]$Kind)
    return ($Kind -in @('steal', 'damage', 'duel', 'swap', 'curse'))
}

function Start-Turn {
    param($State, [int]$Seat)

    $s = Copy-NState $State
    $seatObj = Copy-NSeat (Get-SeatAt $s $Seat)

    if ($Seat -eq 0) {
        $s.round = [int]$s.round + 1
        # The boss leans on whoever is winning, at the top of the round.
        $leader = 0
        $best = -1
        for ($i = 0; $i -lt [int]$s.players; $i++) {
            $f = [int](Get-SeatAt $s $i).fame
            if ($f -gt $best) { $best = $f; $leader = $i }
        }
        if ($best -gt 0) {
            $victim = Copy-NSeat (Get-SeatAt $s $leader)
            $victim.hp = [int]$victim.hp - 2
            if ([int]$victim.hp -le 0) { $victim.hp = 1; $victim.gold = [math]::Max(0, [int]$victim.gold - 3) }
            $s.seats = Set-SeatAt $s $leader $victim
            $s.log = Add-NLog $s ($s.boss.name + ' leans on ' + ('seat ' + ($leader + 1)) + ' for 2 damage.')
        }
    }

    # Upkeep: curse first, then income (one Gold plus one per companion).
    if ([bool]$seatObj.curse) {
        $seatObj.curse = $false
        $s.log = Add-NLog $s ('seat ' + ($Seat + 1) + ' is cursed: no upkeep Gold.')
    } else {
        $seatObj.gold = [int]$seatObj.gold + 1 + [int]$seatObj.companion + [int]$seatObj.relics
    }
    $seatObj.power = 0
    $d = Draw-NCards -State $s -Hand $seatObj.hand -N 2
    $seatObj.hand = [object[]]$d.hand
    $s.deck = [object[]]$d.deck
    $s.discard = [object[]]$d.discard
    $s.actions = 2
    $s.seats = Set-SeatAt $s $Seat $seatObj
    return $s
}

function Get-LegalMoves {
    param($State, [int]$Seat)

    $out = @()
    $seatObj = Get-SeatAt $State $Seat
    if ([int]$State.actions -le 0) {
        return @([pscustomobject]@{ id = 'end'; label = 'end the turn' })
    }

    foreach ($id in @($seatObj.hand)) {
        $card = Get-Card ([string]$id)
        if (-not $card) { continue }
        if (Get-NeedTarget ([string]$card.effect.kind)) {
            for ($i = 0; $i -lt [int]$State.players; $i++) {
                if ($i -eq $Seat) { continue }
                $name = 'seat ' + ($i + 1)
                $out += [pscustomobject]@{ id = ('play ' + $card.id + ' ' + $i); label = ([string]$card.name + ' on ' + $name) }
            }
        } else {
            $out += [pscustomobject]@{ id = ('play ' + $card.id); label = [string]$card.name }
        }
    }
    $out += [pscustomobject]@{ id = 'attack boss'; label = ('attack ' + [string]$State.boss.name + ' for Power + d6') }
    $out += [pscustomobject]@{ id = 'end'; label = 'end the turn' }
    return @($out)
}

function Resolve-NCard {
    # Everything a card does, in one place. Returns the state; the caller owns the
    # log line, the action count and the quest check.
    param($State, [int]$Seat, $Card, [int]$Target)

    $s = Copy-NState $State
    $seatObj = Copy-NSeat (Get-SeatAt $s $Seat)
    $eff = $Card.effect
    $kind = [string]$eff.kind
    $n = 0
    try { $n = [int]$eff.n } catch { }
    $targetObj = $null
    if ($Target -ge 0 -and $Target -lt [int]$s.players -and $Target -ne $Seat) { $targetObj = Copy-NSeat (Get-SeatAt $s $Target) }

    switch ($kind) {
        'gold' { $seatObj.gold = [int]$seatObj.gold + $n }
        'steal' {
            $take = [math]::Min($n, [int]$targetObj.gold)
            $targetObj.gold = [int]$targetObj.gold - $take
            $seatObj.gold = [int]$seatObj.gold + $take
        }
        'damage' {
            $targetObj.hp = [int]$targetObj.hp - $n
            if ([int]$targetObj.hp -le 0) {
                $targetObj.hp = 1
                $targetObj.gold = [math]::Max(0, [int]$targetObj.gold - 3)
                $s.log = Add-NLog $s ('seat ' + ($Target + 1) + ' is knocked out: back to 1 HP and 3 Gold lighter.')
            }
        }
        'power' { $seatObj.power = [int]$seatObj.power + $n }
        'fame' { $seatObj.fame = [int]$seatObj.fame + $n }
        'draw' {
            $d = Draw-NCards -State $s -Hand $seatObj.hand -N $n
            $seatObj.hand = [object[]]$d.hand
            $s.deck = [object[]]$d.deck
            $s.discard = [object[]]$d.discard
        }
        'heal' { $seatObj.hp = [math]::Min([int]$seatObj.maxhp, [int]$seatObj.hp + $n) }
        'allgold' {
            for ($i = 0; $i -lt [int]$s.players; $i++) {
                if ($i -eq $Seat) { continue }
                $x = Copy-NSeat (Get-SeatAt $s $i); $x.gold = [int]$x.gold + $n
                $s.seats = Set-SeatAt $s $i $x
            }
            $seatObj.gold = [int]$seatObj.gold + $n
        }
        'alldraw' {
            for ($i = 0; $i -lt [int]$s.players; $i++) {
                if ($i -eq $Seat) { continue }
                $x = Copy-NSeat (Get-SeatAt $s $i)
                $d = Draw-NCards -State $s -Hand $x.hand -N $n
                $x.hand = [object[]]$d.hand; $s.deck = [object[]]$d.deck; $s.discard = [object[]]$d.discard
                $s.seats = Set-SeatAt $s $i $x
            }
            $d = Draw-NCards -State $s -Hand $seatObj.hand -N $n
            $seatObj.hand = [object[]]$d.hand; $s.deck = [object[]]$d.deck; $s.discard = [object[]]$d.discard
        }
        'randomgold' {
            $others = @(0..([int]$s.players - 1) | Where-Object { $_ -ne $Seat })
            $pick = $others[(Get-Random -Maximum $others.Count)]
            $x = Copy-NSeat (Get-SeatAt $s $pick)
            $x.gold = [math]::Max(0, [int]$x.gold - $n)
            $s.seats = Set-SeatAt $s $pick $x
            $s.log = Add-NLog $s ([string]$Card.name + ' picks on seat ' + ($pick + 1) + '.')
        }
        'duel' {
            $a = $seatObj.power + (Get-Random -Minimum 1 -Maximum 7)
            $b = $targetObj.power + (Get-Random -Minimum 1 -Maximum 7)
            if ($a -ge $b) {
                $targetObj.gold = [math]::Max(0, [int]$targetObj.gold - 2)
                $seatObj.fame = [int]$seatObj.fame + 1
                $s.log = Add-NLog $s ('duel: seat ' + ($Seat + 1) + ' beats seat ' + ($Target + 1) + ' ' + $a + '-' + $b + '.')
                $seatObj.quest = Update-NQuest -Quest $seatObj.quest -Kind 'duel' -N 1
            } else {
                $seatObj.gold = [math]::Max(0, [int]$seatObj.gold - 2)
                $targetObj.fame = [int]$targetObj.fame + 1
                $s.log = Add-NLog $s ('duel: seat ' + ($Target + 1) + ' beats seat ' + ($Seat + 1) + ' ' + $b + '-' + $a + '.')
            }
        }
        'swap' {
            $mine = @($seatObj.hand); $theirs = @($targetObj.hand)
            $seatObj.hand = [object[]]$theirs; $targetObj.hand = [object[]]$mine
        }
        'curse' { $targetObj.curse = $true }
        'companion' { $seatObj.companion = [int]$seatObj.companion + $n }
        'boss' {
            $s.boss.hp = [int]$s.boss.hp - $n
            $seatObj.quest = Update-NQuest -Quest $seatObj.quest -Kind 'boss' -N $n
            $s = Add-NBossChip -State $s -Seat $Seat -N $n
        }
    }

    $s.seats = Set-SeatAt $s $Seat $seatObj
    if ($targetObj) { $s.seats = Set-SeatAt $s $Target $targetObj }
    return $s
}

function Add-NBossChip {
    param($State, [int]$Seat, [int]$N)
    $chips = @()
    $found = $false
    foreach ($c in @($State.boss.chips)) {
        if ($c -and [int]$c.seat -eq $Seat) { $chips += [pscustomobject]@{ seat = $Seat; n = [int]$c.n + $N }; $found = $true }
        elseif ($c) { $chips += $c }
    }
    if (-not $found) { $chips += [pscustomobject]@{ seat = $Seat; n = $N } }
    $State.boss.chips = [object[]]$chips
    return $State
}

function Update-NQuest {
    # Quest progress: a fact about a play, a duel or a hit. Returns a new quest object.
    param($Quest, [string]$Kind, [int]$N)

    if (-not $Quest) { return $Quest }
    if ([string]$Quest.kind -ne $Kind) { return $Quest }
    return [pscustomobject]@{ kind = $Quest.kind; need = $Quest.need; have = [int]$Quest.have + $N; text = $Quest.text }
}

function Test-NQuestDone {
    param($SeatObj)
    $q = $SeatObj.quest
    if (-not $q) { return $false }
    if ([string]$q.kind -eq 'gold') { return ([int]$SeatObj.gold -ge [int]$q.need) }
    return ([int]$q.have -ge [int]$q.need)
}

function New-NQuest {
    $q = @($script:NQuests | Get-Random -Count 1)[0]
    return [pscustomobject]@{ kind = [string]$q.kind; need = [int]$q.need; have = 0; text = [string]$q.text }
}

function Apply-Move {
    param($State, [int]$Seat, [string]$Move)

    $raw = ([string]$Move).Trim().ToLowerInvariant() -replace '\s+', ' '
    $s = Copy-NState $State
    $seatObj = Copy-NSeat (Get-SeatAt $s $Seat)

    if ($raw -eq 'end') {
        if (Test-NQuestDone $seatObj) {
            $seatObj.fame = [int]$seatObj.fame + 2
            $seatObj.questsDone = [int]$seatObj.questsDone + 1
            $s.log = Add-NLog $s ('seat ' + ($Seat + 1) + ' completes a quest: +2 Fame.')
            $seatObj.quest = New-NQuest
        }
        $s.seats = Set-SeatAt $s $Seat $seatObj
        $s = Test-NWinner $s $Seat
        $s.last = [pscustomobject]@{ seat = $Seat; move = 'end'; note = 'turn ends' }
        return @{ state = $s; note = 'turn ends'; turnDone = $true }
    }

    if ([int]$s.actions -le 0) { throw 'no actions left - end the turn' }

    if ($raw -eq 'attack boss') {
        $dmg = [int]$seatObj.power + (Get-Random -Minimum 1 -Maximum 7)
        $s.boss.hp = [int]$s.boss.hp - $dmg
        $s = Add-NBossChip -State $s -Seat $Seat -N $dmg
        $seatObj.quest = Update-NQuest -Quest $seatObj.quest -Kind 'boss' -N $dmg
        $s.actions = [int]$s.actions - 1
        $s.seats = Set-SeatAt $s $Seat $seatObj
        $note = ('Power ' + [int]$seatObj.power + ' + d6 = ' + $dmg + ' damage to ' + [string]$s.boss.name + ' (' + [math]::Max(0, [int]$s.boss.hp) + ' left)')
        $s = Test-NBossDefeated $s $Seat
        $s.last = [pscustomobject]@{ seat = $Seat; move = 'attack boss'; note = $note }
        return @{ state = (Test-NWinner $s $Seat); note = $note; turnDone = $false }
    }

    $m = [regex]::Match($raw, '^play ([a-z]{3}[0-9]{2})( [0-9]+)?$')
    if (-not $m.Success) { throw ('a move is: play <card> [seat], attack boss, or end, not "' + $Move + '"') }
    $id = [string]$m.Groups[1].Value.ToUpperInvariant()
    $card = Get-Card $id
    if (-not $card) { throw ('there is no card called ' + $id) }
    $handList = @($seatObj.hand)
    $at = -1
    for ($i = 0; $i -lt $handList.Count; $i++) { if ([string]$handList[$i] -eq $id) { $at = $i; break } }
    if ($at -lt 0) { throw ('you do not hold ' + [string]$card.name) }

    $target = -1
    if ($m.Groups[2].Success) { [void][int]::TryParse($m.Groups[2].Value.Trim(), [ref]$target) }
    if ((Get-NeedTarget ([string]$card.effect.kind)) -and ($target -lt 0 -or $target -eq $Seat -or $target -ge [int]$s.players)) {
        throw ([string]$card.name + ' needs another seat as its target')
    }
    if (-not (Get-NeedTarget ([string]$card.effect.kind)) -and $target -ge 0) { throw ([string]$card.name + ' does not take a target') }

    $hand = @()
    for ($i = 0; $i -lt $handList.Count; $i++) { if ($i -ne $at) { $hand += [string]$handList[$i] } }
    $seatObj.hand = [object[]]$hand
    $s.seats = Set-SeatAt $s $Seat $seatObj
    $s.discard = [object[]](@($s.discard) + $id)
    $s.actions = [int]$s.actions - 1
    $s = Resolve-NCard -State $s -Seat $Seat -Card $card -Target $target
    $seatObj = Copy-NSeat (Get-SeatAt $s $Seat)

    # Quest work that is a fact about this play.
    $typeKey = switch ([string]$card.type) { 'Mischief' { 'mischief' } 'Items' { 'items' } 'Monsters' { 'monsters' } default { '' } }
    if ($typeKey) { $seatObj.quest = Update-NQuest -Quest $seatObj.quest -Kind $typeKey -N 1 }
    $s.seats = Set-SeatAt $s $Seat $seatObj

    $where = $(if ($target -ge 0) { ' on seat ' + ($target + 1) } else { '' })
    $note = ([string]$card.name + ' (' + [string]$card.type + ')' + $where + ': ' + [string]$card.text)
    $s.log = Add-NLog $s ('seat ' + ($Seat + 1) + ' plays ' + $note)
    if ($card.line) { $s.log = Add-NLog $s ([string]$card.line) }
    $s = Test-NBossDefeated $s $Seat
    $s.last = [pscustomobject]@{ seat = $Seat; move = ('play ' + $id); note = $note; line = [string]$card.line }
    return @{ state = (Test-NWinner $s $Seat); note = $note; turnDone = $false }
}

function Test-NBossDefeated {
    param($State, [int]$Seat)
    $s = $State
    if ([int]$s.boss.hp -gt 0) { return $s }

    $s.bossesDefeated = [int]$s.bossesDefeated + 1
    $s.log = Add-NLog $s ([string]$s.boss.name + ' is defeated!')
    foreach ($c in @($s.boss.chips)) {
        if (-not $c) { continue }
        $x = Copy-NSeat (Get-SeatAt $s ([int]$c.seat))
        $x.fame = [int]$x.fame + $(if ([int]$c.seat -eq $Seat) { 3 } else { 1 })
        if ([int]$c.seat -eq $Seat) { $x.relics = [int]$x.relics + 1 }
        $s.seats = Set-SeatAt $s ([int]$c.seat) $x
    }
    $s.log = Add-NLog $s ('the killer takes a relic; it pays 1 extra Gold every upkeep.')
    $next = [int]$s.bossIndex + 1
    if ($next -lt $script:NBosses.Count) {
        $b = $script:NBosses[$next]
        $s.bossIndex = $next
        $s.boss = [pscustomobject]@{ name = [string]$b.name; hp = ([int]$b.hp + 2 * [int]$s.players); max = ([int]$b.hp + 2 * [int]$s.players); chips = @() }
        $s.log = Add-NLog $s ('A new boss arrives: ' + [string]$b.name + '.')
    } else {
        # No boss left: the campaign is over, and the most famous seat takes it.
        $best = 0; $bestFame = -1
        for ($i = 0; $i -lt [int]$s.players; $i++) {
            $f = [int](Get-SeatAt $s $i).fame
            if ($f -gt $bestFame) { $bestFame = $f; $best = $i }
        }
        $s.winner = $best
        $s.log = Add-NLog $s ('Every boss is down. Seat ' + ($best + 1) + ' has the most Fame and wins the campaign.')
    }
    return $s
}

function Test-NWinner {
    param($State, [int]$Seat)
    $s = $State
    if ([int]$s.winner -ge 0) { return $s }
    if ([int](Get-SeatAt $s $Seat).fame -ge [int]$s.fameTarget) { $s.winner = $Seat }
    return $s
}

function Get-SeatView {
    param($State, [int]$Seat)

    $seatObj = Get-SeatAt $State $Seat
    $lines = @()
    $lines += ('seat ' + ($Seat + 1) + ' - gold ' + [int]$seatObj.gold + ', fame ' + [int]$seatObj.fame + '/' + [int]$State.fameTarget +
        ', HP ' + [int]$seatObj.hp + '/' + [int]$seatObj.maxhp + ', Power this turn ' + [int]$seatObj.power +
        ', companions ' + [int]$seatObj.companion + ', relics ' + [int]$seatObj.relics + ', actions left ' + [int]$State.actions)
    $lines += ('quest (' + [int]$seatObj.questsDone + ' done): ' + [string]$seatObj.quest.text +
        ' [' + [int]$seatObj.quest.have + '/' + [int]$seatObj.quest.need + ']')
    $lines += ('boss: ' + [string]$State.boss.name + ' ' + [math]::Max(0, [int]$State.boss.hp) + '/' + [int]$State.boss.max + ' HP')
    $rivals = @()
    for ($i = 0; $i -lt [int]$State.players; $i++) {
        if ($i -eq $Seat) { continue }
        $x = Get-SeatAt $State $i
        $rivals += ('seat ' + ($i + 1) + ': ' + [int]$x.gold + ' gold, ' + [int]$x.fame + ' fame, ' + [int]$x.hp + ' HP')
    }
    $lines += ('rivals: ' + ($rivals -join '; '))
    $lines += 'your hand:'
    foreach ($id in @($seatObj.hand)) {
        $c = Get-Card ([string]$id)
        if ($c) {
            $t = ''
            if (Get-NeedTarget ([string]$c.effect.kind)) { $t = ' (choose a rival)' }
            $lines += ('  ' + [string]$c.id + ' ' + [string]$c.name + ' [' + [string]$c.type + '] ' + [string]$c.text + $t)
        }
    }
    if ([string]$State.last.note) { $lines += ('last: ' + [string]$State.last.note) }
    return ($lines -join "`n")
}

function Get-Board {
    param($State, [int]$Seat)

    $seatObj = Get-SeatAt $State $Seat
    $cards = @()
    foreach ($id in @($seatObj.hand)) {
        $c = Get-Card ([string]$id)
        if (-not $c) { continue }
        $code = Get-ShortCode $c.effect
        if (Get-NeedTarget ([string]$c.effect.kind)) {
            # One cell per possible victim, so a targeted card is still one click.
            for ($i = 0; $i -lt [int]$State.players; $i++) {
                if ($i -eq $Seat) { continue }
                $cards += [pscustomobject]@{
                    top = ([string]$c.name + ' > ' + ($i + 1)); text = $code; cls = ('c-' + ([string]$c.type).ToLowerInvariant()); img = (Get-TypeArt ([string]$c.type))
                    move = ('play ' + $c.id + ' ' + $i); title = ([string]$c.name + ': ' + [string]$c.text)
                }
            }
        } else {
            $cards += [pscustomobject]@{
                top = [string]$c.name; text = $code; cls = ('c-' + ([string]$c.type).ToLowerInvariant()); img = (Get-TypeArt ([string]$c.type))
                move = ('play ' + $c.id); title = ([string]$c.name + ': ' + [string]$c.text)
            }
        }
    }
    if ([int]$State.actions -gt 0) {
        $cards += [pscustomobject]@{ top = 'BOSS'; text = ('attack ' + [string]$State.boss.name); cls = 'c-monsters'; move = 'attack boss'; title = 'Power + d6 damage to the boss' }
    }
    $cards += [pscustomobject]@{ top = 'END'; text = 'end turn'; cls = 'c-wild'; move = 'end'; title = 'end the turn' }

    $table = @()
    for ($i = 0; $i -lt [int]$State.players; $i++) {
        $x = Get-SeatAt $State $i
        $table += [pscustomobject]@{
            top = ('S' + ($i + 1)); text = ([string][int]$x.fame + ' fame, ' + [int]$x.gold + 'g, ' + [int]$x.hp + 'hp')
            cls = $(if ($i -eq $Seat) { 'c-items' } elseif ([int]$x.fame -ge 15) { 'c-monsters' } else { 'c-mischief' })
            move = ''; title = ('seat ' + ($i + 1) + ': ' + [int]$x.gold + ' gold, ' + [int]$x.fame + ' fame, ' + [int]$x.hp + ' HP')
        }
    }

    return @(
        @{ kind = 'cards'; title = ([string]$State.boss.name + ' - ' + [math]::Max(0, [int]$State.boss.hp) + '/' + [int]$State.boss.max + ' HP'); cols = 1; rows = 1; cells = @([pscustomobject]@{ top = ([string][int]$State.boss.hp); text = 'HP'; cls = 'c-monsters'; move = ''; img = '/assets/nonsense/monsters.svg'; title = [string]$State.boss.name }) }
        @{ kind = 'cards'; title = 'the table'; cols = 1; rows = 1; cells = @($table) }
        @{ kind = 'cards'; title = ('your hand - ' + [int]$State.actions + ' action(s) left'); cols = 1; rows = 1; cells = @($cards) }
    )
}

function Get-GuestState {
    # What a guest's browser may see: their own hand, quest, objective and relics,
    # and the public table. The deck order and other hands stay on the host.
    param($State, [int]$Seat)

    $s = $State | ConvertTo-Json -Depth 14 | ConvertFrom-Json
    foreach ($x in @($s.seats)) {
        if ([int]$x.i -eq $Seat) { continue }
        $x.hand = @()
        $x.quest = $null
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
        $x = Get-SeatAt $State $i
        $out += [pscustomobject]@{ seat = $i; fame = [int]$x.fame; gold = [int]$x.gold; hp = [int]$x.hp; quests = [int]$x.questsDone; relics = [int]$x.relics }
    }
    return @($out)
}

Export-ModuleMember -Function @(
    'New-GameState', 'Start-Turn', 'Get-LegalMoves', 'Apply-Move', 'Get-SeatView', 'Get-Board', 'Get-GuestState', 'Get-Winner', 'Get-Metrics'
)
