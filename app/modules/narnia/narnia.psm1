# modules\narnia\narnia.psm1
#
# Campaign of Narnia - a grand-strategy pack for the Game House: 35 territories
# across six continents, capitals, strongholds, six factions, heroes, and the
# artefact, event, quest and objective decks.
#
#   New-GameState -Seats            deal the map, assign factions, ask for capitals
#   Start-Turn -State -Seat         round start, event, reinforcements, respawn roll
#   Get-LegalMoves -State -Seat     place / attack / advance / move / play / end
#   Apply-Move -State -Seat -Move   validate, resolve, return the new state
#   Get-SeatView -State -Seat       everything that seat may know
#   Get-Board -State -Seat          the map (nodes and edges) for the page
#   Get-Winner -State               domination, 30 VP, or 3 objectives / 40 VP
#   Get-Metrics -State              territories, armies, VP, quests per seat
#
# Deliberate v1 limits, written down rather than pretended away:
#   * alliances, trading, mercenaries and legendary heroes are not implemented;
#   * an attack always uses every army but one, and one move phase action is
#     allowed per turn (artefacts/events can grant more);
#   * the state carries every hand, so a reader of the raw JSON can see them - the
#     map only draws what the reader's seat knows, but that is courtesy, not secrecy.
#
# Setup: territories are dealt round-robin, three armies each, then each seat picks
# one of its own territories as its capital (a capital adds 3 reinforcement, +2 to
# its defence dice, and costs 5 VP if it falls). Factions are assigned in seat order.

$script:NCont = [ordered]@{
    NARNIA         = @{ bonus = 5; lands = @('CAIR_PARAVEL', 'LANTERN_WASTE', 'BEAVERSDAM', 'THE_GREAT_WOODS', 'DANCING_LAWN', 'STONE_TABLE', 'BERUNA') }
    ARCHENLAND     = @{ bonus = 3; lands = @('ANVARD', 'RIVER_FORD', 'SOUTHERN_PLAINS', 'EASTERN_MARCHES') }
    CALORMEN       = @{ bonus = 7; lands = @('TASHBAAN', 'DESERT_ROAD', 'AZIM_BALDA', 'ETTINS_MARKET', 'SOUTHERN_COAST', 'GREAT_OASIS', 'FIRE_HILLS', 'SLAVE_TERRITORIES') }
    NORTHERN_WILDS = @{ bonus = 4; lands = @('GIANT_COUNTRY', 'FROZEN_MOUNTAINS', 'ICE_RIVER', 'WOLF_WOODS', 'NORTHERN_PASS') }
    EASTERN_SEAS   = @{ bonus = 4; lands = @('LONE_ISLANDS', 'DRAGON_ISLE', 'SEVEN_ISLES', 'SEA_KINGS_REEF', 'EASTERN_PORT') }
    WESTERN_OCEAN  = @{ bonus = 2; lands = @('WESTERN_ISLES', 'MOON_ROCK', 'MERMAID_SHOALS') }
}

$script:NAll = @('CAIR_PARAVEL', 'LANTERN_WASTE', 'BEAVERSDAM', 'THE_GREAT_WOODS', 'DANCING_LAWN', 'STONE_TABLE', 'BERUNA',
    'ANVARD', 'RIVER_FORD', 'SOUTHERN_PLAINS', 'EASTERN_MARCHES',
    'TASHBAAN', 'DESERT_ROAD', 'AZIM_BALDA', 'ETTINS_MARKET', 'SOUTHERN_COAST', 'GREAT_OASIS', 'FIRE_HILLS', 'SLAVE_TERRITORIES',
    'GIANT_COUNTRY', 'FROZEN_MOUNTAINS', 'ICE_RIVER', 'WOLF_WOODS', 'NORTHERN_PASS',
    'LONE_ISLANDS', 'DRAGON_ISLE', 'SEVEN_ISLES', 'SEA_KINGS_REEF', 'EASTERN_PORT',
    'WESTERN_ISLES', 'MOON_ROCK', 'MERMAID_SHOALS', 'BERUNA_CROSSING', 'WHITE_WITCH_CASTLE', 'ASLAN_TABLE')

$script:NAdj = @{
    GIANT_COUNTRY      = @('FROZEN_MOUNTAINS')
    FROZEN_MOUNTAINS   = @('GIANT_COUNTRY', 'ICE_RIVER', 'WOLF_WOODS')
    ICE_RIVER          = @('FROZEN_MOUNTAINS', 'NORTHERN_PASS')
    WOLF_WOODS         = @('FROZEN_MOUNTAINS', 'NORTHERN_PASS', 'THE_GREAT_WOODS')
    NORTHERN_PASS      = @('ICE_RIVER', 'WOLF_WOODS')
    THE_GREAT_WOODS    = @('WOLF_WOODS', 'LANTERN_WASTE')
    LANTERN_WASTE      = @('THE_GREAT_WOODS', 'STONE_TABLE', 'BEAVERSDAM')
    STONE_TABLE        = @('LANTERN_WASTE', 'DANCING_LAWN', 'BERUNA')
    BERUNA             = @('STONE_TABLE', 'CAIR_PARAVEL')
    CAIR_PARAVEL       = @('BERUNA', 'RIVER_FORD')
    BEAVERSDAM         = @('LANTERN_WASTE', 'ANVARD')
    ANVARD             = @('BEAVERSDAM', 'RIVER_FORD', 'SOUTHERN_PLAINS')
    RIVER_FORD         = @('ANVARD', 'EASTERN_MARCHES', 'CAIR_PARAVEL')
    SOUTHERN_PLAINS    = @('ANVARD', 'DESERT_ROAD')
    EASTERN_MARCHES    = @('RIVER_FORD', 'TASHBAAN')
    DESERT_ROAD        = @('SOUTHERN_PLAINS', 'GREAT_OASIS', 'AZIM_BALDA', 'TASHBAAN')
    TASHBAAN           = @('DESERT_ROAD', 'AZIM_BALDA', 'SOUTHERN_COAST', 'EASTERN_MARCHES')
    AZIM_BALDA         = @('DESERT_ROAD', 'TASHBAAN', 'ETTINS_MARKET')
    ETTINS_MARKET      = @('AZIM_BALDA', 'SLAVE_TERRITORIES')
    GREAT_OASIS        = @('DESERT_ROAD', 'FIRE_HILLS')
    FIRE_HILLS         = @('GREAT_OASIS', 'SLAVE_TERRITORIES')
    SLAVE_TERRITORIES  = @('FIRE_HILLS', 'ETTINS_MARKET', 'LONE_ISLANDS')
    LONE_ISLANDS       = @('SLAVE_TERRITORIES', 'DRAGON_ISLE', 'SEVEN_ISLES')
    DRAGON_ISLE        = @('LONE_ISLANDS', 'SEA_KINGS_REEF')
    SEVEN_ISLES        = @('LONE_ISLANDS', 'EASTERN_PORT')
    SEA_KINGS_REEF     = @('DRAGON_ISLE', 'EASTERN_PORT')
    EASTERN_PORT       = @('SEA_KINGS_REEF', 'SEVEN_ISLES')
    WESTERN_ISLES      = @('MOON_ROCK')
    MOON_ROCK          = @('WESTERN_ISLES', 'MERMAID_SHOALS')
    MERMAID_SHOALS     = @('MOON_ROCK')
    # Three set-piece names from an older draft, kept so such a save still loads.
    # They are not played and are not owned at the start.
    BERUNA_CROSSING    = @('BERUNA')
    WHITE_WITCH_CASTLE = @('GIANT_COUNTRY')
    ASLAN_TABLE        = @('STONE_TABLE')
}

# The spec lists 35 territories but its six continent lists add up to 32; the 32
# are what is played. THE_GREAT_WOODS is the spec's GREAT_WOODS.
$script:NPlay = @('CAIR_PARAVEL', 'LANTERN_WASTE', 'BEAVERSDAM', 'THE_GREAT_WOODS', 'DANCING_LAWN', 'STONE_TABLE', 'BERUNA',
    'ANVARD', 'RIVER_FORD', 'SOUTHERN_PLAINS', 'EASTERN_MARCHES',
    'TASHBAAN', 'DESERT_ROAD', 'AZIM_BALDA', 'ETTINS_MARKET', 'SOUTHERN_COAST', 'GREAT_OASIS', 'FIRE_HILLS', 'SLAVE_TERRITORIES',
    'GIANT_COUNTRY', 'FROZEN_MOUNTAINS', 'ICE_RIVER', 'WOLF_WOODS', 'NORTHERN_PASS',
    'LONE_ISLANDS', 'DRAGON_ISLE', 'SEVEN_ISLES', 'SEA_KINGS_REEF', 'EASTERN_PORT',
    'WESTERN_ISLES', 'MOON_ROCK', 'MERMAID_SHOALS')

$script:NStrong = @('CAIR_PARAVEL', 'ANVARD', 'TASHBAAN', 'GIANT_COUNTRY', 'LONE_ISLANDS', 'WESTERN_ISLES')
$script:NCoastal = @('CAIR_PARAVEL', 'SOUTHERN_COAST', 'SLAVE_TERRITORIES', 'LONE_ISLANDS', 'DRAGON_ISLE', 'SEVEN_ISLES',
    'SEA_KINGS_REEF', 'EASTERN_PORT', 'WESTERN_ISLES', 'MOON_ROCK', 'MERMAID_SHOALS')
$script:NIslands = @('LONE_ISLANDS', 'DRAGON_ISLE', 'SEVEN_ISLES', 'SEA_KINGS_REEF', 'EASTERN_PORT', 'WESTERN_ISLES', 'MOON_ROCK', 'MERMAID_SHOALS')
$script:NContinentsOf = @{}
foreach ($c in $script:NCont.Keys) { foreach ($t in $script:NCont[$c].lands) { $script:NContinentsOf[$t] = $c } }

$script:NFactions = @(
    @{ id = 'NARNIA'; label = 'Narnian Kingdom'; rule = '+1 reinforcement every turn.' }
    @{ id = 'CALORMEN'; label = 'Calormene Empire'; rule = '+1 army in a territory the moment it is conquered.' }
    @{ id = 'WHITE_WITCH'; label = 'White Witch Alliance'; rule = 'Freeze one territory for two rounds, once per game.' }
    @{ id = 'SEA_KINGS'; label = 'Sea Kings'; rule = 'One naval move between coastal territories each turn.' }
    @{ id = 'GIANT_CLANS'; label = 'Giant Clans'; rule = 'Win tied comparisons when attacking as well as defending.' }
    @{ id = 'ASLAN'; label = "Aslan's Host"; rule = 'Summon 10 armies into one territory, once per game.' }
)

$script:NArtefacts = @(
    @{ id = 'ASLANS_BANNER'; label = "Aslan's Banner"; text = 'Re-roll all attack dice once (next battle).' }
    @{ id = 'DEEP_MAGIC'; label = 'Deep Magic'; text = 'Cancel one attacker loss (next battle).' }
    @{ id = 'DWARF_FORGE'; label = 'Dwarf Forge'; text = '+3 armies now.' }
    @{ id = 'EAGLE_FLIGHT'; label = 'Eagle Flight'; text = 'One extra move this turn.' }
    @{ id = 'WINTERS_CURSE'; label = "Winter's Curse"; text = 'Target seat gets half reinforcements next turn.' }
    @{ id = 'HEALING_CORDIAL'; label = 'Healing Cordial'; text = 'Restore your hero to full health.' }
    @{ id = 'LAMP_OF_TRUTH'; label = 'Lamp of Truth'; text = 'See every seat objective for the rest of the game.' }
    @{ id = 'HORN_OF_NARNIA'; label = 'Horn of Narnia'; text = '+5 armies into a territory you own.' }
    @{ id = 'DRAGON_SCALE_ARMOUR'; label = 'Dragon Scale Armour'; text = 'Your hero gains +1 maximum health permanently.' }
    @{ id = 'STAR_STONE'; label = 'Star Stone'; text = 'Draw two extra artefacts.' }
)

$script:NEvents = @(
    @{ id = 'LONG_WINTER'; label = 'Long Winter'; text = 'Every seat loses 2 reinforcements next turn.' }
    @{ id = 'GREAT_FEAST'; label = 'Great Feast'; text = 'Every seat gains 2 armies in its capital.' }
    @{ id = 'EAGLE_RESCUE'; label = 'Eagle Rescue'; text = 'The drawer gains one extra move this turn.' }
    @{ id = 'EARTHQUAKE'; label = 'Earthquake'; text = 'Choose a territory: it loses 3 armies.' }
    @{ id = 'REBELLION'; label = 'Rebellion'; text = 'Choose an enemy territory: it loses 2 armies.' }
    @{ id = 'ROYAL_MUSTER'; label = 'Royal Muster'; text = 'The drawer gains 5 armies in its capital.' }
    @{ id = 'FAMINE'; label = 'Famine'; text = 'The largest empire gets half reinforcements next turn.' }
    @{ id = 'GOLD_RUSH'; label = 'Gold Rush'; text = 'The drawer gains 3 victory points.' }
    @{ id = 'MYSTIC_PORTAL'; label = 'Mystic Portal'; text = 'The drawer may attack any territory once, ignoring adjacency.' }
    @{ id = 'DIVINE_INTERVENTION'; label = 'Divine Intervention'; text = 'The drawer ignores all losses in its next battle.' }
)

$script:NQuests = @(
    @{ id = 'CONQUEROR'; label = 'Conqueror'; text = 'Capture 3 territories in one turn.'; reward = 'armies 5' }
    @{ id = 'MONSTER_HUNTER'; label = 'Monster Hunter'; text = 'Destroy 8 enemy armies.'; reward = 'artefact 1' }
    @{ id = 'GUARDIAN'; label = 'Guardian'; text = 'Hold the same stronghold for 3 turns.'; reward = 'vp 3' }
    @{ id = 'WANDERER'; label = 'Wanderer'; text = 'Move your hero through 5 territories.'; reward = 'hero 1' }
    @{ id = 'LIBERATOR'; label = 'Liberator'; text = 'Capture a territory on every continent.'; reward = 'artefact 2' }
    @{ id = 'KINGMAKER'; label = 'Kingmaker'; text = 'Capture an enemy capital.'; reward = 'vp 5' }
    @{ id = 'DRAGON_SLAYER'; label = 'Dragon Slayer'; text = 'Win 5 battles.'; reward = 'armies 5' }
    @{ id = 'MASTER_OF_SEAS'; label = 'Master of the Seas'; text = 'Control all the islands.'; reward = 'vp 2' }
)

$script:NObjectives = @(
    @{ id = 'KING_OF_NARNIA'; label = 'King of Narnia'; text = 'Control all of Narnia.' }
    @{ id = 'MASTER_OF_CALORMEN'; label = 'Master of Calormen'; text = 'Control all of Calormen.' }
    @{ id = 'HIGH_KING'; label = 'High King'; text = 'Control 20 territories.' }
    @{ id = 'WARDEN_OF_THE_NORTH'; label = 'Warden of the North'; text = 'Control the Northern Wilds.' }
    @{ id = 'SEA_LORD'; label = 'Sea Lord'; text = 'Control the Eastern Seas.' }
    @{ id = 'EMPIRE_BUILDER'; label = 'Empire Builder'; text = 'Control three entire continents.' }
    @{ id = 'DESTROYER'; label = 'Destroyer'; text = 'Eliminate a seat.' }
    @{ id = 'LEGENDARY_RULER'; label = 'Legendary Ruler'; text = 'Control 25 territories.' }
)

$script:NXY = @{
    GIANT_COUNTRY = @(430, 60); FROZEN_MOUNTAINS = @(480, 115); ICE_RIVER = @(540, 95)
    WOLF_WOODS = @(565, 165); NORTHERN_PASS = @(545, 215)
    THE_GREAT_WOODS = @(360, 185); LANTERN_WASTE = @(420, 225); BEAVERSDAM = @(350, 275)
    STONE_TABLE = @(420, 300); DANCING_LAWN = @(470, 285); BERUNA = @(480, 245)
    CAIR_PARAVEL = @(535, 285); ANVARD = @(405, 345); RIVER_FORD = @(455, 355)
    SOUTHERN_PLAINS = @(390, 405); EASTERN_MARCHES = @(515, 390)
    TASHBAAN = @(470, 455); DESERT_ROAD = @(415, 480); AZIM_BALDA = @(355, 505)
    ETTINS_MARKET = @(320, 550); SOUTHERN_COAST = @(475, 510); GREAT_OASIS = @(390, 530)
    FIRE_HILLS = @(345, 575); SLAVE_TERRITORIES = @(285, 520)
    LONE_ISLANDS = @(615, 415); DRAGON_ISLE = @(680, 455); SEVEN_ISLES = @(700, 390)
    SEA_KINGS_REEF = @(745, 435); EASTERN_PORT = @(770, 375)
    WESTERN_ISLES = @(190, 330); MOON_ROCK = @(145, 385); MERMAID_SHOALS = @(105, 435)
}

function New-GameState {
    # Deal every playable territory round-robin, three armies each, then ask the
    # seats for capitals. A two-seat game is 16/16 with the odd three left neutral.
    param($Seats)
    $n = @($Seats).Count
    if ($n -lt 2 -or $n -gt 6) { throw 'the Campaign of Narnia seats two to six players' }
    $terrs = @()
    foreach ($id in $script:NPlay) {
        $terrs += [pscustomobject]@{
            id = $id; owner = -1; armies = 0; stronghold = ($script:NStrong -contains $id)
            capital = -1; frozenUntil = 0; walls = 0
        }
    }
    $deal = Get-Shuffle @($script:NPlay)
    for ($i = 0; $i -lt $deal.Count; $i++) { $t = Get-T $terrs $deal[$i]; $t.owner = ($i % $n); $t.armies = 3 }
    $seats = @()
    $questPool = Get-Shuffle (Get-Ids $script:NQuests)
    $objectivePool = Get-Shuffle (Get-Ids $script:NObjectives)
    $artPool = Get-Shuffle (Get-Ids $script:NArtefacts)
    for ($i = 0; $i -lt $n; $i++) {
        $f = $script:NFactions[$i % $script:NFactions.Count]
        # Every seat starts with one quest, one objective and one artefact, so the
        # decks matter from the first turn instead of waiting for a reward.
        $seats += [pscustomobject]@{
            i = $i; faction = [string]$f.id; factionLabel = [string]$f.label; capital = ''
            hero = [pscustomobject]@{ health = 3; max = 3; at = ''; dead = $false }
            artefacts = [object[]]@($artPool[0]); quest = [string]$questPool[0]; questProgress = [pscustomobject]@{}
            objective = [string]$objectivePool[0]; completedQuests = 0; completedObjectives = 0
            bonusVP = 0; penaltyVP = 0; halfNext = $false
            freezeUsed = $false; summonUsed = $false; revealObjectives = $false
            conquered = 0; destroyed = 0; battles = 0; capitalsTaken = 0
            liberated = @(); wanderPath = 0; strongholdTurns = 0
        }
        $questPool = @($questPool | Select-Object -Skip 1)
        $objectivePool = @($objectivePool | Select-Object -Skip 1)
        $artPool = @($artPool | Select-Object -Skip 1)
    }
    return [pscustomobject]@{
        phase = 'setup'; round = 0; reserves = 0; seatTurn = 0
        territories = [object[]]$terrs; seats = [object[]]$seats; players = $n
        artefacts = [object[]]$artPool; artDiscard = @()
        events = Get-Shuffle (Get-Ids $script:NEvents); eventDiscard = @()
        quests = [object[]]$questPool; objectives = [object[]]$objectivePool
        pendingAdvance = $null; pendingEvent = $null
        moved = $false; navalUsed = $false; heroMoved = $false; artefactUsed = $false; attacked = $false
        extraMoves = 0; flags = [pscustomobject]@{ reroll = $false; cancelLoss = $false; ignoreLosses = $false; portal = $false }
        last = $null; winner = -1; log = @()
    }
}

function Get-Ids {
    param($List)
    return @($List | ForEach-Object { [string]$_.id })
}

function Get-Shuffle {
    param($Items)
    $a = @($Items | ForEach-Object { [string]$_ })
    for ($i = $a.Count - 1; $i -gt 0; $i--) {
        $j = Get-Random -Minimum 0 -Maximum ($i + 1)
        $t = $a[$i]; $a[$i] = $a[$j]; $a[$j] = $t
    }
    return @($a)
}

function Get-T {
    # One territory, by id, from a territory list.
    param($List, [string]$Id)
    return @($List | Where-Object { [string]$_.id -eq $Id })[0]
}

function Set-T {
    # Replace one territory in a copied list. Territories are small objects, so a
    # copy per change is cheap and keeps the old state readable.
    param($List, $T)
    $out = @()
    foreach ($x in @($List)) {
        if ([string]$x.id -eq [string]$T.id) {
            $out += [pscustomobject]@{ id = $x.id; owner = [int]$T.owner; armies = [int]$T.armies; stronghold = [bool]$T.stronghold; capital = [int]$T.capital; frozenUntil = [int]$T.frozenUntil; walls = [int]$T.walls }
        } else {
            $out += $x
        }
    }
    return [object[]]$out
}

function Copy-NSeat {
    param($S)
    $hero = [pscustomobject]@{ health = [int]$S.hero.health; max = [int]$S.hero.max; at = [string]$S.hero.at; dead = [bool]$S.hero.dead }
    return [pscustomobject]@{
        i = [int]$S.i; faction = [string]$S.faction; factionLabel = [string]$S.factionLabel; capital = [string]$S.capital
        hero = $hero
        artefacts = [object[]]@(@($S.artefacts) | ForEach-Object { [string]$_ })
        quest = $S.quest; questProgress = $S.questProgress
        objective = [string]$S.objective; completedQuests = [int]$S.completedQuests; completedObjectives = [int]$S.completedObjectives
        bonusVP = [int]$S.bonusVP; penaltyVP = [int]$S.penaltyVP; halfNext = [bool]$S.halfNext
        freezeUsed = [bool]$S.freezeUsed; summonUsed = [bool]$S.summonUsed; revealObjectives = [bool]$S.revealObjectives
        conquered = [int]$S.conquered; destroyed = [int]$S.destroyed; battles = [int]$S.battles; capitalsTaken = [int]$S.capitalsTaken
        liberated = [object[]]@(@($S.liberated) | ForEach-Object { [string]$_ })
        wanderPath = [int]$S.wanderPath; strongholdTurns = [int]$S.strongholdTurns
    }
}

function Copy-NState {
    param($S)
    $seats = @()
    foreach ($x in @($S.seats)) { $seats += (Copy-NSeat $x) }
    $terrs = @()
    foreach ($t in @($S.territories)) {
        $terrs += [pscustomobject]@{ id = $t.id; owner = [int]$t.owner; armies = [int]$t.armies; stronghold = [bool]$t.stronghold; capital = [int]$t.capital; frozenUntil = [int]$t.frozenUntil; walls = [int]$t.walls }
    }
    $flags = [pscustomobject]@{ reroll = [bool]$S.flags.reroll; cancelLoss = [bool]$S.flags.cancelLoss; ignoreLosses = [bool]$S.flags.ignoreLosses; portal = [bool]$S.flags.portal }
    return [pscustomobject]@{
        phase = [string]$S.phase; round = [int]$S.round; reserves = [int]$S.reserves; seatTurn = [int]$S.seatTurn
        territories = [object[]]$terrs; seats = [object[]]$seats; players = [int]$S.players
        artefacts = [object[]]@(@($S.artefacts) | ForEach-Object { [string]$_ }); artDiscard = [object[]]@(@($S.artDiscard) | ForEach-Object { [string]$_ })
        events = [object[]]@(@($S.events) | ForEach-Object { [string]$_ }); eventDiscard = [object[]]@(@($S.eventDiscard) | ForEach-Object { [string]$_ })
        quests = [object[]]@(@($S.quests) | ForEach-Object { [string]$_ }); objectives = [object[]]@(@($S.objectives) | ForEach-Object { [string]$_ })
        pendingAdvance = $S.pendingAdvance; pendingEvent = $S.pendingEvent
        moved = [bool]$S.moved; navalUsed = [bool]$S.navalUsed; heroMoved = [bool]$S.heroMoved; artefactUsed = [bool]$S.artefactUsed; attacked = [bool]$S.attacked
        extraMoves = [int]$S.extraMoves; flags = $flags
        last = $S.last; winner = [int]$S.winner; log = [object[]]@($S.log)
    }
}

function Get-NOwn {
    # Territories a seat owns, and how many.
    param($State, [int]$Seat)
    return @(@($State.territories) | Where-Object { [int]$_.owner -eq $Seat })
}

function Get-NContBonus {
    # A continent bonus is paid only when every one of its lands is owned by one seat.
    param($State, [int]$Seat)
    $bonus = 0
    $owned = @{}
    foreach ($t in @($State.territories)) { if ([int]$t.owner -eq $Seat) { $owned[[string]$t.id] = $true } }
    foreach ($c in $script:NCont.Keys) {
        $all = $true
        foreach ($land in $script:NCont[$c].lands) { if (-not $owned.ContainsKey($land)) { $all = $false; break } }
        if ($all) { $bonus += [int]$script:NCont[$c].bonus }
    }
    return $bonus
}

function Get-NVP {
    # The scoreboard, recomputed from the board every time it is asked for.
    param($State, [int]$Seat)
    $own = @(Get-NOwn -State $State -Seat $Seat)
    $vp = [math]::Floor($own.Count / 3)
    foreach ($t in $own) {
        if ([bool]$t.stronghold) { $vp += 2 }
        if ([int]$t.capital -eq $Seat) { $vp += 3 }
    }
    $s = ($State.seats)[$Seat]
    $vp += 2 * [int]$s.completedQuests
    $vp += 5 * [int]$s.completedObjectives
    $vp += [int]$s.bonusVP - [int]$s.penaltyVP
    if ($vp -lt 0) { $vp = 0 }
    return [int]$vp
}

function Get-NReinforcements {
    param($State, [int]$Seat)
    $s = ($State.seats)[$Seat]
    $own = @(Get-NOwn -State $State -Seat $Seat)
    $n = [math]::Max(3, [math]::Floor($own.Count / 3))
    $n += (Get-NContBonus -State $State -Seat $Seat)
    if ([string]$s.capital) {
        $cap = Get-T $State.territories $s.capital
        if ($cap -and [int]$cap.owner -eq $Seat) { $n += 3 }
    }
    foreach ($t in $own) { if ([bool]$t.stronghold) { $n += 1 } }
    if ([string]$s.faction -eq 'NARNIA') { $n += 1 }
    if ([bool]$s.halfNext) { $n = [math]::Floor($n / 2) }
    return [int]$n
}

function Get-NNeighbours {
    param([string]$Id)
    $out = @()
    if ($script:NAdj.ContainsKey($Id)) { $out = @($script:NAdj[$Id]) }
    return @($out | Where-Object { $script:NPlay -contains $_ })
}

function Get-NCoast {
    param([string]$Id)
    return ($script:NCoastal -contains $Id)
}

function Get-NContinents {
    param($State, [int]$Seat)
    $owned = @{}
    foreach ($t in @(Get-NOwn -State $State -Seat $Seat)) { $owned[[string]$t.id] = $true }
    $out = @()
    foreach ($c in $script:NCont.Keys) {
        $all = $true
        foreach ($land in $script:NCont[$c].lands) { if (-not $owned.ContainsKey($land)) { $all = $false; break } }
        if ($all) { $out += $c }
    }
    return @($out)
}

function Get-NQuestProgress {
    # Progress that is a fact on the board is recomputed; progress that is an event
    # ("capture 3 in one turn") is a counter kept on the seat.
    param($State, [int]$Seat)
    $s = ($State.seats)[$Seat]
    $own = @(Get-NOwn -State $State -Seat $Seat)
    $p = [ordered]@{}
    switch ([string]$s.quest) {
        'CONQUEROR' { $p['captures'] = [int]$s.conquered }
        'MONSTER_HUNTER' { $p['destroyed'] = [int]$s.destroyed }
        'GUARDIAN' {
            $best = 0
            foreach ($t in $own) { if ([bool]$t.stronghold) { $best = [math]::Max($best, [int]$s.strongholdTurns) } }
            $p['turns'] = $best
        }
        'WANDERER' { $p['path'] = [int]$s.wanderPath }
        'LIBERATOR' { $p['continents'] = @((Get-NContinentsTaken -State $State -Seat $Seat)).Count }
        'KINGMAKER' { $p['capitals'] = [int]$s.capitalsTaken }
        'DRAGON_SLAYER' { $p['battles'] = [int]$s.battles }
        'MASTER_OF_SEAS' {
            $held = 0
            foreach ($id in $script:NIslands) { $t = Get-T $State.territories $id; if ($t -and [int]$t.owner -eq $Seat) { $held++ } }
            $p['islands'] = $held
        }
    }
    return [pscustomobject]$p
}

function Get-NContinentsTaken {
    # Continents on which this seat has captured at least one territory this game.
    param($State, [int]$Seat)
    $s = ($State.seats)[$Seat]
    return @($s.liberated)
}

function Test-NQuestDone {
    param($State, [int]$Seat)
    $s = ($State.seats)[$Seat]
    $p = Get-NQuestProgress -State $State -Seat $Seat
    switch ([string]$s.quest) {
        'CONQUEROR' { return ([int]$p.captures -ge 3) }
        'MONSTER_HUNTER' { return ([int]$p.destroyed -ge 8) }
        'GUARDIAN' { return ([int]$p.turns -ge 3) }
        'WANDERER' { return ([int]$p.path -ge 5) }
        'LIBERATOR' { return (@($p.continents).Count -ge 6) }
        'KINGMAKER' { return ([int]$p.capitals -ge 1) }
        'DRAGON_SLAYER' { return ([int]$p.battles -ge 5) }
        'MASTER_OF_SEAS' { return ([int]$p.islands -ge $script:NIslands.Count) }
    }
    return $false
}

function Test-NObjectiveDone {
    param($State, [int]$Seat)
    $s = ($State.seats)[$Seat]
    $own = @(Get-NOwn -State $State -Seat $Seat)
    switch ([string]$s.objective) {
        'KING_OF_NARNIA' { return (@(Get-NContinents -State $State -Seat $Seat) -contains 'NARNIA') }
        'MASTER_OF_CALORMEN' { return (@(Get-NContinents -State $State -Seat $Seat) -contains 'CALORMEN') }
        'HIGH_KING' { return ($own.Count -ge 20) }
        'WARDEN_OF_THE_NORTH' { return (@(Get-NContinents -State $State -Seat $Seat) -contains 'NORTHERN_WILDS') }
        'SEA_LORD' { return (@(Get-NContinents -State $State -Seat $Seat) -contains 'EASTERN_SEAS') }
        'EMPIRE_BUILDER' { return (@(Get-NContinents -State $State -Seat $Seat).Count -ge 3) }
        'DESTROYER' {
            for ($i = 0; $i -lt [int]$State.players; $i++) { if ($i -ne $Seat -and @(Get-NOwn -State $State -Seat $i).Count -eq 0) { return $true } }
            return $false
        }
        'LEGENDARY_RULER' { return ($own.Count -ge 25) }
    }
    return $false
}

function Draw-NCard {
    # Draw from a deck, reshuffling its discard when it runs out.
    param($State, [string]$Deck, [string]$Discard)
    $cards = @(@($State.$Deck) | ForEach-Object { [string]$_ })
    $disc = @(@($State.$Discard) | ForEach-Object { [string]$_ })
    if (-not $cards.Count) {
        if (-not $disc.Count) { return @{ card = ''; deck = @(); discard = @() } }
        $cards = Get-Shuffle $disc
        $disc = @()
    }
    $card = [string]$cards[0]
    $cards = @($cards | Select-Object -Skip 1)
    return @{ card = $card; deck = [object[]]$cards; discard = [object[]]$disc }
}

function Set-NLog {
    param($State, [string]$Line)
    $log = @(@($State.log) | ForEach-Object { [string]$_ })
    $log += $Line
    if ($log.Count -gt 60) { $log = @($log | Select-Object -Last 60) }
    return [object[]]$log
}

function Start-Turn {
    param($State, [int]$Seat)

    $s = Copy-NState $State
    $s.seatTurn = $Seat
    $s.pendingAdvance = $null

    if ([string]$s.phase -eq 'setup') {
        # Still asking for capitals; no reinforcements yet.
        return $s
    }

    if ($Seat -eq 0) {
        $s.round = [int]$s.round + 1
        # One event per round, drawn by the seat that opens it.
        $d = Draw-NCard -State $s -Deck 'events' -Discard 'eventDiscard'
        $s.events = [object[]]$d.deck
        $s.eventDiscard = [object[]]$d.discard
        if ($d.card) {
            $s.eventDiscard = [object[]](@($s.eventDiscard) + [string]$d.card)
            $s.log = Set-NLog $s ('round ' + $s.round + ': ' + (Get-EventText $d.card))
            $s = Apply-NEvent -State $s -Id ([string]$d.card) -Seat $Seat
        }
    }

    $s.moved = $false; $s.navalUsed = $false; $s.heroMoved = $false; $s.artefactUsed = $false; $s.attacked = $false
    $s.extraMoves = 0
    $s.flags = [pscustomobject]@{ reroll = $false; cancelLoss = $false; ignoreLosses = $false; portal = $false }

    $seatObj = Copy-NSeat ($s.seats)[$Seat]
    # Guardian progress: a full turn holding at least one stronghold.
    $held = @(@(Get-NOwn -State $s -Seat $Seat) | Where-Object { [bool]$_.stronghold })
    if ($held.Count) { $seatObj.strongholdTurns = [int]$seatObj.strongholdTurns + 1 } else { $seatObj.strongholdTurns = 0 }
    # A slain hero rolls to return during its own reinforcement phase.
    if ([bool]$seatObj.hero.dead) {
        if ((Get-Random -Minimum 1 -Maximum 7) -eq 6) {
            $seatObj.hero.dead = $false; $seatObj.hero.health = [int]$seatObj.hero.max; $seatObj.hero.at = [string]$seatObj.capital
            $s.log = Set-NLog $s ($seatObj.factionLabel + ': the hero returns to ' + $seatObj.capital)
        }
    }
    if (-not $seatObj.capital) {
        # No capital yet (lost or never chosen) - the seat starts in its largest force.
        $own = @(Get-NOwn -State $s -Seat $Seat)
        if ($own.Count) {
            $best = $own[0]
            foreach ($t in $own) { if ([int]$t.armies -gt [int]$best.armies) { $best = $t } }
            $seatObj.capital = [string]$best.id
        }
    }
    $s.seats = @(@($s.seats) | ForEach-Object { if ([int]$_.i -eq $Seat) { $seatObj } else { $_ } })

    $s.reserves = Get-NReinforcements -State $s -Seat $Seat
    $seatObj.halfNext = $false
    # "Capture 3 territories in one turn" is the only quest that counts a single turn;
    # the rest (armies destroyed, battles won, capitals taken, the hero's path) are
    # cumulative for the life of the quest.
    $seatObj.conquered = 0
    $s.seats = @(@($s.seats) | ForEach-Object { if ([int]$_.i -eq $Seat) { $seatObj } else { $_ } })
    $s.phase = 'reinforce'
    return $s
}

function Apply-NEvent {
    param($State, [string]$Id, [int]$Seat)

    $s = Copy-NState $State
    switch ($Id) {
        'LONG_WINTER' {
            for ($i = 0; $i -lt [int]$s.players; $i++) {
                $x = Copy-NSeat ($s.seats)[$i]; $x.halfNext = $true
                $s.seats = @(@($s.seats) | ForEach-Object { if ([int]$_.i -eq $i) { $x } else { $_ } })
            }
        }
        'GREAT_FEAST' {
            for ($i = 0; $i -lt [int]$s.players; $i++) {
                $x = Copy-NSeat ($s.seats)[$i]
                if ($x.capital) {
                    $t = Get-T $s.territories $x.capital
                    if ($t -and [int]$t.owner -eq $i) { $t.armies = [int]$t.armies + 2; $s.territories = Set-T $s.territories $t }
                }
            }
        }
        'EAGLE_RESCUE' { $s.extraMoves = [int]$s.extraMoves + 1 }
        'EARTHQUAKE' { $s.pendingEvent = [pscustomobject]@{ id = $Id; seat = $Seat; text = 'Choose a territory: it loses 3 armies.' } }
        'REBELLION' { $s.pendingEvent = [pscustomobject]@{ id = $Id; seat = $Seat; text = 'Choose an enemy territory: it loses 2 armies.' } }
        'ROYAL_MUSTER' {
            $x = Copy-NSeat ($s.seats)[$Seat]
            if ($x.capital) { $t = Get-T $s.territories $x.capital; if ($t -and [int]$t.owner -eq $Seat) { $t.armies = [int]$t.armies + 5; $s.territories = Set-T $s.territories $t } }
        }
        'FAMINE' {
            $best = 0; $bestN = -1
            for ($i = 0; $i -lt [int]$s.players; $i++) { $c = @(Get-NOwn -State $s -Seat $i).Count; if ($c -gt $bestN) { $bestN = $c; $best = $i } }
            $x = Copy-NSeat ($s.seats)[$best]; $x.halfNext = $true
            $s.seats = @(@($s.seats) | ForEach-Object { if ([int]$_.i -eq $best) { $x } else { $_ } })
        }
        'GOLD_RUSH' {
            $x = Copy-NSeat ($s.seats)[$Seat]; $x.bonusVP = [int]$x.bonusVP + 3
            $s.seats = @(@($s.seats) | ForEach-Object { if ([int]$_.i -eq $Seat) { $x } else { $_ } })
        }
        'MYSTIC_PORTAL' { $s.flags.portal = $true }
        'DIVINE_INTERVENTION' { $s.flags.ignoreLosses = $true }
    }
    return $s
}

function Get-EventText {
    param([string]$Id)
    $e = @($script:NEvents | Where-Object { $_.id -eq $Id })[0]
    if ($e) { return ([string]$e.label + ' - ' + [string]$e.text) }
    return $Id
}

function Get-ArtefactLabel {
    param([string]$Id)
    $a = @($script:NArtefacts | Where-Object { $_.id -eq $Id })[0]
    if ($a) { return [string]$a.label }
    return $Id
}

function Get-LegalMoves {
    param($State, [int]$Seat)

    $out = @()
    $seatObj = ($State.seats)[$Seat]

    if ([string]$State.phase -eq 'setup') {
        if (-not [string]$seatObj.capital) {
            foreach ($t in @(Get-NOwn -State $State -Seat $Seat)) {
                $out += [pscustomobject]@{ id = ('capital ' + $t.id); label = ('make ' + $t.id + ' your capital') }
            }
        }
        return @($out)
    }

    if ($State.pendingEvent) {
        # A targeted event is a move the seat has to make, not a banner: offer the
        # territories it can land on.
        $own = @(Get-NOwn -State $State -Seat $Seat)
        foreach ($t in @($State.territories)) {
            if ([string]$State.pendingEvent.id -eq 'REBELLION' -and [int]$t.owner -eq $Seat) { continue }
            $out += [pscustomobject]@{ id = ('event ' + $t.id); label = ([string]$State.pendingEvent.text + ' -> ' + $t.id) }
        }
        return @($out)
    }
    if ($State.pendingAdvance) {
        return @([pscustomobject]@{ id = 'advance 1'; label = 'advance the armies into the captured territory' })
    }

    if (-not [string]$seatObj.capital) {
        foreach ($t in @(Get-NOwn -State $State -Seat $Seat)) {
            $out += [pscustomobject]@{ id = ('capital ' + $t.id); label = ('make ' + $t.id + ' your capital') }
        }
    }

    # Reinforce: place one or more, then the rest of the turn.
    if ([int]$State.reserves -gt 0) {
        foreach ($t in @(Get-NOwn -State $State -Seat $Seat)) {
            if ([int]$t.frozenUntil -gt [int]$State.round) { continue }
            $out += [pscustomobject]@{ id = ('place ' + $t.id + ' 1'); label = ('place 1 army in ' + $t.id) }
        }
    }

    # Artefacts and faction powers are used in the reinforce phase.
    if (-not [bool]$State.artefactUsed) {
        foreach ($a in @($seatObj.artefacts)) {
            switch ([string]$a) {
                'WINTERS_CURSE' { for ($i = 0; $i -lt [int]$State.players; $i++) { if ($i -ne $Seat) { $out += [pscustomobject]@{ id = ('play WINTERS_CURSE ' + $i); label = ('curse seat ' + ($i + 1)) } } } }
                'HORN_OF_NARNIA' { foreach ($t in @(Get-NOwn -State $State -Seat $Seat)) { $out += [pscustomobject]@{ id = ('play HORN_OF_NARNIA ' + $t.id); label = ('horn: 5 armies in ' + $t.id) } } }
                default { $out += [pscustomobject]@{ id = ('play ' + $a); label = ('play ' + (Get-ArtefactLabel $a)) } }
            }
        }
    }
    if ([string]$seatObj.faction -eq 'WHITE_WITCH' -and -not [bool]$seatObj.freezeUsed) {
        foreach ($t in @($State.territories | Where-Object { [int]$_.owner -ne $Seat })) {
            $out += [pscustomobject]@{ id = ('freeze ' + $t.id); label = ('freeze ' + $t.id + ' for two rounds') }
        }
    }
    if ([string]$seatObj.faction -eq 'ASLAN' -and -not [bool]$seatObj.summonUsed) {
        foreach ($t in @(Get-NOwn -State $State -Seat $Seat)) {
            $out += [pscustomobject]@{ id = ('summon ' + $t.id); label = ('summon 10 armies in ' + $t.id) }
        }
    }

    # Attacks, marches, sails and hero moves wait until every reinforcement has been
    # placed. That is a real rule, and it also keeps the map unambiguous: while armies
    # are waiting, clicking your own territory places one; after that, clicking it
    # picks the stack up and the neighbouring enemy territories light up.
    if ([int]$State.reserves -le 0) {
    # Attack: any adjacent enemy territory, from a territory with two or more armies.
    foreach ($from in @(Get-NOwn -State $State -Seat $Seat)) {
        if ([int]$from.armies -lt 2) { continue }
        if ([int]$from.frozenUntil -gt [int]$State.round) { continue }
        foreach ($toId in (Get-NNeighbours ([string]$from.id))) {
            $to = Get-T $State.territories $toId
            if (-not $to -or [int]$to.owner -eq $Seat) { continue }
            $out += [pscustomobject]@{ id = ('attack ' + $from.id + ' ' + $toId); label = ('attack ' + $toId + ' from ' + $from.id) }
        }
        if ([bool]$State.flags.portal) {
            foreach ($t in @($State.territories | Where-Object { [int]$_.owner -ne $Seat })) {
                $out += [pscustomobject]@{ id = ('attack ' + $from.id + ' ' + $t.id); label = ('portal attack ' + $t.id + ' from ' + $from.id) }
            }
        }
    }

    # One move per turn (plus anything an artefact or event granted).
    if (-not [bool]$State.moved -or [int]$State.extraMoves -gt 0) {
        foreach ($from in @(Get-NOwn -State $State -Seat $Seat)) {
            if ([int]$from.armies -lt 2) { continue }
            foreach ($toId in (Get-NNeighbours ([string]$from.id))) {
                $to = Get-T $State.territories $toId
                if ($to -and [int]$to.owner -eq $Seat) {
                    $out += [pscustomobject]@{ id = ('move ' + $from.id + ' ' + $toId); label = ('move armies ' + $from.id + ' to ' + $toId) }
                }
            }
        }
    }
    if ([string]$seatObj.faction -eq 'SEA_KINGS' -and -not [bool]$State.navalUsed) {
        foreach ($from in @(Get-NOwn -State $State -Seat $Seat)) {
            if (-not (Get-NCoast ([string]$from.id)) -or [int]$from.armies -lt 2) { continue }
            foreach ($to in @(Get-NOwn -State $State -Seat $Seat)) {
                if ($to.id -ne $from.id -and (Get-NCoast ([string]$to.id))) {
                    $out += [pscustomobject]@{ id = ('naval ' + $from.id + ' ' + $to.id); label = ('sail ' + $from.id + ' to ' + $to.id) }
                }
            }
        }
    }
    if (-not [bool]$State.heroMoved -and -not [bool]$seatObj.hero.dead -and [string]$seatObj.hero.at) {
        foreach ($toId in (Get-NNeighbours ([string]$seatObj.hero.at))) {
            $out += [pscustomobject]@{ id = ('hero ' + $seatObj.hero.at + ' ' + $toId); label = ('move the hero to ' + $toId) }
        }
    }
    }

    if ([int]$State.reserves -le 0) {
        $out += [pscustomobject]@{ id = 'end'; label = 'end the turn' }
    }
    return @($out)
}

function Apply-Move {
    param($State, [int]$Seat, [string]$Move)

    $raw = ([string]$Move).Trim().ToUpperInvariant() -replace '\s+', ' '
    $s = Copy-NState $State
    $seatObj = Copy-NSeat ($s.seats)[$Seat]
    $parts = $raw.Split(' ')
    $verb = $parts[0]

    if ([string]$s.phase -eq 'setup') {
        if ($verb -ne 'CAPITAL') { throw 'choose a capital first: capital <territory>' }
        $tid = $parts[1]
        $t = Get-T $s.territories $tid
        if (-not $t) { throw ('there is no territory called ' + $tid) }
        if ([int]$t.owner -ne $Seat) { throw ('you do not own ' + $tid) }
        $t.capital = $Seat
        $s.territories = Set-T $s.territories $t
        $seatObj.capital = $tid
        $seatObj.hero.at = $tid
        $s.seats = @(@($s.seats) | ForEach-Object { if ([int]$_.i -eq $Seat) { $seatObj } else { $_ } })
        $s.last = [pscustomobject]@{ seat = $Seat; move = ('capital ' + $tid); note = ($seatObj.factionLabel + ' raises its standard at ' + $tid) }
        # Last capital in: everyone is ready, the host starts the first round.
        $all = $true
        foreach ($x in @($s.seats)) { if (-not [string]$x.capital) { $all = $false } }
        if ($all) { $s.phase = 'reinforce' }
        return @{ state = $s; note = ('capital at ' + $tid); turnDone = $true }
    }

    if ($s.pendingEvent) {
        if ($verb -ne 'EVENT') { throw ('resolve the event first: ' + [string]$s.pendingEvent.text) }
        $tid = $parts[1]
        $t = Get-T $s.territories $tid
        if (-not $t) { throw ('there is no territory called ' + $tid) }
        $id = [string]$s.pendingEvent.id
        if ($id -eq 'EARTHQUAKE') {
            $t.armies = [math]::Max(0, [int]$t.armies - 3)
        } elseif ($id -eq 'REBELLION') {
            if ([int]$t.owner -eq $Seat) { throw 'rebellion must name a territory you do not own' }
            $t.armies = [math]::Max(0, [int]$t.armies - 2)
        }
        $s.territories = Set-T $s.territories $t
        $s.log = Set-NLog $s ('event ' + $id + ' strikes ' + $tid)
        $s.pendingEvent = $null
        $s.last = [pscustomobject]@{ seat = $Seat; move = ('event ' + $tid); note = $id }
        return @{ state = $s; note = ($id + ' strikes ' + $tid); turnDone = $false }
    }

    if ($s.pendingAdvance) {
        if ($verb -ne 'ADVANCE') { throw ('the captured territory is waiting: advance <number>, then carry on') }
        $n = 1
        if ($parts.Count -gt 1) { [void][int]::TryParse($parts[1], [ref]$n) }
        $from = Get-T $s.territories ([string]$s.pendingAdvance.from)
        $to = Get-T $s.territories ([string]$s.pendingAdvance.to)
        if (-not $from -or -not $to) { $s.pendingAdvance = $null; return @{ state = $s; note = 'nothing to advance into'; turnDone = $false } }
        $max = [math]::Max(0, [int]$from.armies - 1)
        if ($n -lt 1) { $n = 1 }
        if ($n -gt $max) { $n = $max }
        $from.armies = [int]$from.armies - $n
        # A stronghold costs the attacker two more armies before it falls.
        $extra = 0
        if ([bool]$to.stronghold -and [int]$s.pendingAdvance.walls -gt 0) {
            $extra = [math]::Min(2, [math]::Max(0, [int]$from.armies))
            $from.armies = [int]$from.armies - $extra
        }
        $to.armies = $n
        $to.owner = $Seat
        if ([string]$seatObj.faction -eq 'CALORMEN') { $to.armies = [int]$to.armies + 1 }
        $seatObj.conquered = [int]$seatObj.conquered + 1
        $cont = [string]$script:NContinentsOf[$to.id]
        if ($cont -and (@($seatObj.liberated) -notcontains $cont)) { $seatObj.liberated = [object[]](@($seatObj.liberated) + $cont) }

        # A captured capital is a catastrophe for its owner.
        $former = [int]$s.pendingAdvance.former
        if ($former -ge 0) {
            $fs = Copy-NSeat ($s.seats)[$former]
            if ([int]$to.capital -eq $former -or [string]$fs.capital -eq [string]$to.id) {
                $fs.capital = ''
                $fs.penaltyVP = [int]$fs.penaltyVP + 5
                $seatObj.capitalsTaken = [int]$seatObj.capitalsTaken + 1
                $s.log = Set-NLog $s ('the capital ' + $to.id + ' has fallen; seat ' + ($former + 1) + ' loses 5 VP')
                $s.seats = @(@($s.seats) | ForEach-Object { if ([int]$_.i -eq $former) { $fs } else { $_ } })
            }
        }
        $s.territories = Set-T (Set-T $s.territories $from) $to
        $s.seats = @(@($s.seats) | ForEach-Object { if ([int]$_.i -eq $Seat) { $seatObj } else { $_ } })
        $s.pendingAdvance = $null
        $s.last = [pscustomobject]@{ seat = $Seat; move = ('advance ' + $n); note = ('took ' + $to.id) }
        return @{ state = (Test-NTurnEnds $s $Seat); note = ('advanced ' + $n + ' into ' + $to.id + $(if ($extra) { ' (the walls cost ' + $extra + ' more)' } else { '' })); turnDone = $false }
    }

    if ($verb -eq 'EVENT') { throw 'there is no event waiting' }

    if ([int]$s.reserves -gt 0 -and $verb -in @('ATTACK', 'MOVE', 'NAVAL', 'HERO')) {
        throw ('place your reinforcements first: ' + [int]$s.reserves + ' left')
    }

    switch ($verb) {
        'CAPITAL' {
            if ([string]$seatObj.capital) { throw 'your capital is already set and cannot be moved' }
            $tid = $parts[1]
            $t = Get-T $s.territories $tid
            if (-not $t -or [int]$t.owner -ne $Seat) { throw ('you do not own ' + $tid) }
            $t.capital = $Seat; $seatObj.capital = $tid; $seatObj.hero.at = $tid
            $s.territories = Set-T $s.territories $t
            $s.seats = @(@($s.seats) | ForEach-Object { if ([int]$_.i -eq $Seat) { $seatObj } else { $_ } })
            $s.last = [pscustomobject]@{ seat = $Seat; move = ('capital ' + $tid); note = 'capital moved' }
            return @{ state = $s; note = ('capital now at ' + $tid); turnDone = $false }
        }
        'PLACE' {
            if ([int]$s.reserves -le 0) { throw 'no reinforcements are left this turn' }
            $tid = $parts[1]
            $n = 1
            if ($parts.Count -gt 2) { [void][int]::TryParse($parts[2], [ref]$n) }
            $t = Get-T $s.territories $tid
            if (-not $t -or [int]$t.owner -ne $Seat) { throw ('you do not own ' + $tid) }
            if ([int]$t.frozenUntil -gt [int]$s.round) { throw ($tid + ' is frozen and cannot be reinforced') }
            if ($n -lt 1) { $n = 1 }
            if ($n -gt [int]$s.reserves) { throw ('only ' + [int]$s.reserves + ' reinforcements are left') }
            $t.armies = [int]$t.armies + $n
            $s.reserves = [int]$s.reserves - $n
            $s.territories = Set-T $s.territories $t
            $s.last = [pscustomobject]@{ seat = $Seat; move = ('place ' + $tid + ' ' + $n); note = ('+' + $n + ' at ' + $tid) }
            return @{ state = $s; note = ('placed ' + $n + ' armies in ' + $tid); turnDone = $false }
        }
        'PLAY' {
            if ([bool]$s.artefactUsed) { throw 'one artefact per turn' }
            $id = $parts[1]
            if (-not (@($seatObj.artefacts) -contains $id)) { throw ('you do not hold ' + $id) }
            $target = $(if ($parts.Count -gt 2) { $parts[2] } else { '' })
            $hand = @(@($seatObj.artefacts) | Where-Object { $_ -ne $id })
            $seatObj.artefacts = [object[]]$hand
            $s.artefactUsed = $true
            switch ($id) {
                'ASLANS_BANNER' { $s.flags.reroll = $true }
                'DEEP_MAGIC' { $s.flags.cancelLoss = $true }
                'DWARF_FORGE' { $t = Get-T $s.territories $seatObj.capital; if ($t) { $t.armies = [int]$t.armies + 3; $s.territories = Set-T $s.territories $t } }
                'EAGLE_FLIGHT' { $s.extraMoves = [int]$s.extraMoves + 1 }
                'WINTERS_CURSE' {
                    $i = 0
                    if (-not [int]::TryParse($target, [ref]$i) -or $i -lt 0 -or $i -ge [int]$s.players -or $i -eq $Seat) { throw 'winter''s curse needs another seat: play WINTERS_CURSE <seat>' }
                    $x = Copy-NSeat ($s.seats)[$i]; $x.halfNext = $true
                    $s.seats = @(@($s.seats) | ForEach-Object { if ([int]$_.i -eq $i) { $x } else { $_ } })
                }
                'HEALING_CORDIAL' { $seatObj.hero.health = [int]$seatObj.hero.max; $seatObj.hero.dead = $false }
                'LAMP_OF_TRUTH' { $seatObj.revealObjectives = $true }
                'HORN_OF_NARNIA' {
                    $t = Get-T $s.territories $target
                    if (-not $t -or [int]$t.owner -ne $Seat) { throw 'the horn needs one of your territories: play HORN_OF_NARNIA <territory>' }
                    $t.armies = [int]$t.armies + 5; $s.territories = Set-T $s.territories $t
                }
                'DRAGON_SCALE_ARMOUR' { $seatObj.hero.max = [int]$seatObj.hero.max + 1; $seatObj.hero.health = [int]$seatObj.hero.health + 1 }
                'STAR_STONE' {
                    for ($k = 0; $k -lt 2; $k++) {
                        $d = Draw-NCard -State $s -Deck 'artefacts' -Discard 'artDiscard'
                        $s.artefacts = [object[]]$d.deck; $s.artDiscard = [object[]]$d.discard
                        if ($d.card) { $seatObj.artefacts = [object[]](@($seatObj.artefacts) + [string]$d.card) }
                    }
                }
            }
            $s.seats = @(@($s.seats) | ForEach-Object { if ([int]$_.i -eq $Seat) { $seatObj } else { $_ } })
            $s.last = [pscustomobject]@{ seat = $Seat; move = ('play ' + $id); note = (Get-ArtefactLabel $id) }
            return @{ state = $s; note = ('played ' + (Get-ArtefactLabel $id)); turnDone = $false }
        }
        'FREEZE' {
            if ([string]$seatObj.faction -ne 'WHITE_WITCH') { throw 'only the White Witch can freeze a territory' }
            if ([bool]$seatObj.freezeUsed) { throw 'the freeze has already been used this game' }
            $t = Get-T $s.territories $parts[1]
            if (-not $t) { throw ('there is no territory called ' + $parts[1]) }
            if ([int]$t.owner -eq $Seat) { throw 'freeze an enemy territory, not your own' }
            $t.frozenUntil = [int]$s.round + 2
            $s.territories = Set-T $s.territories $t
            $seatObj.freezeUsed = $true
            $s.seats = @(@($s.seats) | ForEach-Object { if ([int]$_.i -eq $Seat) { $seatObj } else { $_ } })
            $s.last = [pscustomobject]@{ seat = $Seat; move = ('freeze ' + $t.id); note = 'frozen for two rounds' }
            return @{ state = $s; note = ($t.id + ' is frozen until round ' + ($s.round + 2)); turnDone = $false }
        }
        'SUMMON' {
            if ([string]$seatObj.faction -ne 'ASLAN') { throw "only Aslan's Host can summon" }
            if ([bool]$seatObj.summonUsed) { throw 'the summon has already been used this game' }
            $t = Get-T $s.territories $parts[1]
            if (-not $t -or [int]$t.owner -ne $Seat) { throw 'summon into one of your territories' }
            $t.armies = [int]$t.armies + 10
            $s.territories = Set-T $s.territories $t
            $seatObj.summonUsed = $true
            $s.seats = @(@($s.seats) | ForEach-Object { if ([int]$_.i -eq $Seat) { $seatObj } else { $_ } })
            $s.last = [pscustomobject]@{ seat = $Seat; move = ('summon ' + $t.id); note = '+10 armies' }
            return @{ state = $s; note = ('10 armies answer the horn at ' + $t.id); turnDone = $false }
        }
        'ATTACK' {
            $from = Get-T $s.territories $parts[1]
            $to = Get-T $s.territories $parts[2]
            if (-not $from -or -not $to) { throw 'an attack is: attack <from> <to>' }
            if ([int]$from.owner -ne $Seat) { throw ('you do not own ' + $from.id) }
            if ([int]$to.owner -eq $Seat) { throw ('you already own ' + $to.id) }
            if ([int]$from.armies -lt 2) { throw ('leave one army behind: ' + $from.id + ' has ' + $from.armies) }
            if ([int]$from.frozenUntil -gt [int]$s.round) { throw ($from.id + ' is frozen and cannot attack') }
            $adj = (Get-NNeighbours ([string]$from.id)) -contains [string]$to.id
            if (-not $adj -and -not [bool]$s.flags.portal) { throw ($to.id + ' is not next to ' + $from.id) }

            $s.phase = 'attack'
            $s.attacked = $true
            if ([bool]$s.flags.portal) { $s.flags.portal = $false }
            $res = Resolve-NBattle -State $s -Seat $Seat -From $from.id -To $to.id
            $s = $res.state
            $s.last = [pscustomobject]@{ seat = $Seat; move = ('attack ' + $from.id + ' ' + $to.id); note = [string]$res.note }
            $s = Test-NTurnEnds $s $Seat
            return @{ state = $s; note = [string]$res.note; turnDone = $false }
        }
        'ADVANCE' { throw 'there is no capture waiting' }
        'MOVE' {
            if ([bool]$s.moved -and [int]$s.extraMoves -le 0) { throw 'one move per turn - end the turn instead' }
            $from = Get-T $s.territories $parts[1]
            $to = Get-T $s.territories $parts[2]
            if (-not $from -or -not $to) { throw 'a move is: move <from> <to>' }
            if ([int]$from.owner -ne $Seat -or [int]$to.owner -ne $Seat) { throw 'both territories must be yours' }
            if ((Get-NNeighbours ([string]$from.id)) -notcontains [string]$to.id) { throw ($to.id + ' is not next to ' + $from.id) }
            if ([int]$from.armies -lt 2) { throw ('leave one army behind: ' + $from.id + ' has ' + $from.armies) }
            $n = [int]$from.armies - 1
            $from.armies = [int]$from.armies - $n
            $to.armies = [int]$to.armies + $n
            $s.territories = Set-T (Set-T $s.territories $from) $to
            if ([int]$s.extraMoves -gt 0) { $s.extraMoves = [int]$s.extraMoves - 1 } else { $s.moved = $true }
            $s.phase = 'move'
            $s.last = [pscustomobject]@{ seat = $Seat; move = ('move ' + $from.id + ' ' + $to.id); note = ('moved ' + $n) }
            return @{ state = $s; note = ('moved ' + $n + ' armies to ' + $to.id); turnDone = $false }
        }
        'NAVAL' {
            if ([string]$seatObj.faction -ne 'SEA_KINGS') { throw 'only the Sea Kings sail between coastal territories' }
            if ([bool]$s.navalUsed) { throw 'one naval move per turn' }
            $from = Get-T $s.territories $parts[1]
            $to = Get-T $s.territories $parts[2]
            if (-not $from -or -not $to) { throw 'a naval move is: naval <from> <to>' }
            if ([int]$from.owner -ne $Seat -or [int]$to.owner -ne $Seat) { throw 'both ports must be yours' }
            if (-not (Get-NCoast ([string]$from.id)) -or -not (Get-NCoast ([string]$to.id))) { throw 'both territories must be coastal' }
            if ([int]$from.armies -lt 2) { throw ('leave one army behind: ' + $from.id + ' has ' + $from.armies) }
            $n = [int]$from.armies - 1
            $from.armies = [int]$from.armies - $n
            $to.armies = [int]$to.armies + $n
            $s.territories = Set-T (Set-T $s.territories $from) $to
            $s.navalUsed = $true
            $s.phase = 'move'
            $s.last = [pscustomobject]@{ seat = $Seat; move = ('naval ' + $from.id + ' ' + $to.id); note = ('sailed ' + $n) }
            return @{ state = $s; note = ('the fleet carries ' + $n + ' armies to ' + $to.id); turnDone = $false }
        }
        'HERO' {
            if ([bool]$s.heroMoved) { throw 'the hero has already moved this turn' }
            if ([bool]$seatObj.hero.dead) { throw 'your hero is slain' }
            $from = [string]$parts[1]
            $to = [string]$parts[2]
            if ([string]$seatObj.hero.at -ne $from) { throw ('your hero is at ' + $seatObj.hero.at + ', not ' + $from) }
            if (-not ((Get-NNeighbours $from) -contains $to)) { throw ($to + ' is not next to ' + $from) }
            $seatObj.hero.at = $to
            $seatObj.wanderPath = [int]$seatObj.wanderPath + 1
            $s.heroMoved = $true
            $s.seats = @(@($s.seats) | ForEach-Object { if ([int]$_.i -eq $Seat) { $seatObj } else { $_ } })
            $s.last = [pscustomobject]@{ seat = $Seat; move = ('hero ' + $to); note = 'the hero rides' }
            return @{ state = $s; note = ('the hero moves to ' + $to); turnDone = $false }
        }
        'END' {
            if ([int]$s.reserves -gt 0) { throw ('place your reinforcements first: ' + $s.reserves + ' left') }
            $s = Test-NTurnEnds $s $Seat
            $s.last = [pscustomobject]@{ seat = $Seat; move = 'end'; note = 'turn ends' }
            return @{ state = $s; note = 'turn ends'; turnDone = $true }
        }
        default { throw ('a move is place / attack / advance / move / play / freeze / summon / hero / end, not "' + $Move + '"') }
    }
}

function Resolve-NBattle {
    # One battle: attacker dice by armies (plus a hero), defender dice by armies
    # (plus a hero, plus 2 on each die in a capital). Ties go to the defender unless
    # the attacker is a Giant Clan.
    param($State, [int]$Seat, [string]$FromId, [string]$ToId)

    $s = Copy-NState $State
    $from = Get-T $s.territories $FromId
    $to = Get-T $s.territories $ToId
    $seatObj = Copy-NSeat ($s.seats)[$Seat]
    $defSeat = Copy-NSeat ($s.seats)[[int]$to.owner]

    $aDice = [math]::Min(3, [int]$from.armies - 1)
    if (-not [bool]$seatObj.hero.dead -and [string]$seatObj.hero.at -eq $From) { $aDice += 1 }
    $dDice = [math]::Min(2, [int]$to.armies)
    if (-not [bool]$defSeat.hero.dead -and [string]$defSeat.hero.at -eq $To) { $dDice += 1 }
    if ($aDice -lt 1) { $aDice = 1 }
    if ($dDice -lt 1) { $dDice = 1 }

    $cap = ([int]$to.capital -eq [int]$to.owner)
    $rollA = @()
    for ($i = 0; $i -lt $aDice; $i++) { $rollA += (Get-Random -Minimum 1 -Maximum 7) }
    $rollD = @()
    for ($i = 0; $i -lt $dDice; $i++) {
        $d = Get-Random -Minimum 1 -Maximum 7
        if ($cap) { $d = [math]::Min(6, $d + 2) }
        $rollD += $d
    }
    if ([bool]$s.flags.reroll) {
        $second = @()
        for ($i = 0; $i -lt $aDice; $i++) { $second += (Get-Random -Minimum 1 -Maximum 7) }
        if ((($second | Measure-Object -Sum).Sum) -gt (($rollA | Measure-Object -Sum).Sum)) { $rollA = $second }
        $s.flags.reroll = $false
    }
    $rollA = @($rollA | Sort-Object -Descending)
    $rollD = @($rollD | Sort-Object -Descending)

    $aLoss = 0; $dLoss = 0
    $pairs = [math]::Min($rollA.Count, $rollD.Count)
    $giant = ([string]$seatObj.faction -eq 'GIANT_CLANS')
    for ($i = 0; $i -lt $pairs; $i++) {
        $a = [int]$rollA[$i]; $d = [int]$rollD[$i]
        $attackerWins = ($a -gt $d) -or ($giant -and $a -eq $d)
        if ($attackerWins) { $dLoss++ } else { $aLoss++ }
    }
    if ([bool]$s.flags.ignoreLosses) { $aLoss = 0; $s.flags.ignoreLosses = $false }
    if ([bool]$s.flags.cancelLoss -and $aLoss -gt 0) { $aLoss--; $s.flags.cancelLoss = $false }
    if ($aLoss -gt [int]$from.armies - 1) { $aLoss = [math]::Max(0, [int]$from.armies - 1) }
    if ($dLoss -gt [int]$to.armies) { $dLoss = [int]$to.armies }

    $from.armies = [int]$from.armies - $aLoss
    $to.armies = [int]$to.armies - $dLoss
    $seatObj.destroyed = [int]$seatObj.destroyed + $dLoss
    if ($aLoss + $dLoss -gt 0) { $seatObj.battles = [int]$seatObj.battles + 1 }

    $note = ('dice ' + (($rollA | ForEach-Object { [string]$_ }) -join '') + ' vs ' + (($rollD | ForEach-Object { [string]$_ }) -join '') +
        ': attacker loses ' + $aLoss + ', defender loses ' + $dLoss)

    if ([int]$to.armies -le 0) {
        # The defender's hero is wounded when the army it stands with is wiped out.
        if (-not [bool]$defSeat.hero.dead -and [string]$defSeat.hero.at -eq $To) {
            $defSeat.hero.health = [int]$defSeat.hero.health - 1
            if ([int]$defSeat.hero.health -le 0) { $defSeat.hero.dead = $true; $defSeat.hero.health = 0; $defSeat.hero.at = '' }
        }
        $s.pendingAdvance = [pscustomobject]@{ from = $FromId; to = $ToId; former = [int]$to.owner; walls = $(if ([bool]$to.stronghold) { 1 } else { 0 }) }
        $note += ' - the territory is open; advance'
    }

    $s.territories = Set-T (Set-T $s.territories $from) $to
    $s.seats = @(@($s.seats) | ForEach-Object {
            if ([int]$_.i -eq $Seat) { $seatObj }
            elseif ([int]$_.i -eq [int]$to.owner) { $defSeat }
            else { $_ }
        })
    return @{ state = $s; note = $note }
}

function Test-NTurnEnds {
    # Called after a capture, a battle and an end: a completed quest or objective
    # pays out at once, and a seat that owns everything (or has the VP) has won.
    param($State, [int]$Seat)

    $s = Copy-NState $State
    $seatObj = Copy-NSeat ($s.seats)[$Seat]

    if ($seatObj.quest -and (Test-NQuestDone -State $s -Seat $Seat)) {
        $q = @($script:NQuests | Where-Object { $_.id -eq $seatObj.quest })[0]
        $seatObj.completedQuests = [int]$seatObj.completedQuests + 1
        $s.log = Set-NLog $s ($seatObj.factionLabel + ' completes the quest ' + [string]$q.label)
        $reward = [string]$q.reward
        $rp = $reward.Split(' ')
        switch ($rp[0]) {
            'armies' { $t = Get-T $s.territories $seatObj.capital; if ($t) { $t.armies = [int]$t.armies + [int]$rp[1]; $s.territories = Set-T $s.territories $t } }
            'artefact' {
                for ($k = 0; $k -lt [int]$rp[1]; $k++) {
                    $d = Draw-NCard -State $s -Deck 'artefacts' -Discard 'artDiscard'
                    $s.artefacts = [object[]]$d.deck; $s.artDiscard = [object[]]$d.discard
                    if ($d.card) { $seatObj.artefacts = [object[]](@($seatObj.artefacts) + [string]$d.card) }
                }
            }
            'vp' { $seatObj.bonusVP = [int]$seatObj.bonusVP + [int]$rp[1] }
            'hero' { $seatObj.hero.max = [int]$seatObj.hero.max + 1; $seatObj.hero.health = [int]$seatObj.hero.health + 1 }
        }
        # The next quest is drawn at once, so there is always something to chase.
        if (@($s.quests).Count) { $seatObj.quest = [string]@($s.quests)[0]; $s.quests = [object[]]@(@($s.quests) | Select-Object -Skip 1) }
        else { $seatObj.quest = '' }
        $seatObj.conquered = 0; $seatObj.destroyed = 0; $seatObj.battles = 0; $seatObj.capitalsTaken = 0; $seatObj.wanderPath = 0
    }

    if ($seatObj.objective -and (Test-NObjectiveDone -State $s -Seat $Seat)) {
        $o = @($script:NObjectives | Where-Object { $_.id -eq $seatObj.objective })[0]
        $seatObj.completedObjectives = [int]$seatObj.completedObjectives + 1
        $seatObj.bonusVP = [int]$seatObj.bonusVP + 5
        $s.log = Set-NLog $s ($seatObj.factionLabel + ' completes the objective ' + [string]$o.label)
        if (@($s.objectives).Count) { $seatObj.objective = [string]@($s.objectives)[0]; $s.objectives = [object[]]@(@($s.objectives) | Select-Object -Skip 1) }
        else { $seatObj.objective = '' }
    }

    $s.seats = @(@($s.seats) | ForEach-Object { if ([int]$_.i -eq $Seat) { $seatObj } else { $_ } })

    # Victory: world domination, 30 VP, or 3 objectives / 40 VP.
    $own = @(Get-NOwn -State $s -Seat $Seat)
    if ($own.Count -eq $script:NPlay.Count) { $s.winner = $Seat }
    $vp = Get-NVP -State $s -Seat $Seat
    if ($vp -ge 30) { $s.winner = $Seat }
    if (([int]$seatObj.completedObjectives -ge 3) -or ($vp -ge 40)) { $s.winner = $Seat }
    if ($s.winner -lt 0) {
        $alive = @()
        for ($i = 0; $i -lt [int]$s.players; $i++) { if (@(Get-NOwn -State $s -Seat $i).Count -gt 0) { $alive += $i } }
        if ($alive.Count -eq 1) { $s.winner = [int]$alive[0] }
    }
    return $s
}

function Get-SeatView {
    param($State, [int]$Seat)

    $seatObj = ($State.seats)[$Seat]
    $own = @(Get-NOwn -State $State -Seat $Seat)
    $lines = @()
    $lines += ('seat ' + ($Seat + 1) + ' - ' + $seatObj.factionLabel + ': ' + (Get-FactionRule $seatObj.faction))
    $lines += ('round ' + [int]$State.round + ', phase ' + [string]$State.phase + ', reinforcements left ' + [int]$State.reserves)
    $lines += ('your capital: ' + $(if ($seatObj.capital) { $seatObj.capital } else { 'none' }) +
        '   hero: ' + $(if ([bool]$seatObj.hero.dead) { 'slain' } else { ([string]$seatObj.hero.at + ' health ' + [int]$seatObj.hero.health + '/' + [int]$seatObj.hero.max) }))
    $lines += ('territories ' + $own.Count + ', armies ' + (($own | Measure-Object -Property armies -Sum).Sum) + ', VP ' + (Get-NVP -State $State -Seat $Seat) +
        ', continent bonus +' + (Get-NContBonus -State $State -Seat $Seat))
    $lines += ('strongholds held: ' + ((@($own | Where-Object { $_.stronghold }) | ForEach-Object { [string]$_.id }) -join ', '))
    $qlabel = ''
    $q = @($script:NQuests | Where-Object { $_.id -eq $seatObj.quest })[0]
    if ($q) { $qlabel = [string]$q.label + ' - ' + [string]$q.text }
    $lines += ('your quest: ' + $qlabel)
    $o = @($script:NObjectives | Where-Object { $_.id -eq $seatObj.objective })[0]
    $lines += ('your objective: ' + $(if ($o) { [string]$o.label + ' - ' + [string]$o.text } else { 'none' }))
    $lines += ('artefacts: ' + $(if (@($seatObj.artefacts).Count) { (@($seatObj.artefacts) | ForEach-Object { Get-ArtefactLabel $_ }) -join ', ' } else { 'none' }))
    if ($State.pendingEvent) { $lines += ('WAITING: ' + [string]$State.pendingEvent.text + ' (event <territory>)') }
    if ($State.pendingAdvance) { $lines += ('WAITING: advance <n> into ' + [string]$State.pendingAdvance.to) }
    if ([bool]$seatObj.revealObjectives) {
        $lines += 'objectives (Lamp of Truth):'
        foreach ($x in @($State.seats)) { $lines += ('  seat ' + ([int]$x.i + 1) + ': ' + [string]$x.objective) }
    }
    $lines += 'your territories (armies):'
    foreach ($t in $own) { $lines += ('  ' + $t.id + ' ' + [int]$t.armies + $(if ([bool]$t.stronghold) { ' [stronghold]' } else { '' }) + $(if ([int]$t.capital -eq $Seat) { ' [capital]' } else { '' }) + $(if ([int]$t.frozenUntil -gt [int]$State.round) { ' [frozen]' } else { '' })) }
    return ($lines -join "`n")
}

function Get-FactionRule {
    param([string]$Id)
    $f = @($script:NFactions | Where-Object { $_.id -eq $Id })[0]
    if ($f) { return [string]$f.rule }
    return ''
}

function Get-Board {
    param($State, [int]$Seat)

    $seatObj = ($State.seats)[$Seat]
    $legal = @(Get-LegalMoves -State $State -Seat $Seat)
    $nodes = @()
    foreach ($id in $script:NPlay) {
        $t = Get-T $State.territories $id
        if (-not $t) { continue }
        $xy = $script:NXY[$id]
        $x = $xy[0]; $y = $xy[1]
        $cls = $(if ([int]$t.owner -eq $Seat) { 'own' } elseif ([int]$t.owner -eq -1) { 'neutral' } else { 'enemy' })
        if ([bool]$t.stronghold) { $cls += ' strong' }
        if ([int]$t.frozenUntil -gt [int]$State.round) { $cls += ' frozen' }
        $move = ''
        $label = [string]$id
        # A one-click action the map can express: choosing a capital, or dropping one
        # army in while reinforcements wait.
        if ([string]$State.phase -eq 'setup' -and -not [string]$seatObj.capital -and [int]$t.owner -eq $Seat) { $move = ('capital ' + $id) }
        elseif ([int]$State.reserves -gt 0 -and [int]$t.owner -eq $Seat -and [int]$t.frozenUntil -le [int]$State.round) { $move = ('place ' + $id + ' 1') }
        $nodes += [pscustomobject]@{
            id = $id; label = $label; x = [int]$x; y = [int]$y; text = [string][int]$t.armies
            cls = $cls; square = $id; move = $move
            owner = [int]$t.owner; capital = [int]$t.capital; stronghold = [bool]$t.stronghold
            hero = $(if ([string]$seatObj.hero.at -eq $id -and -not [bool]$seatObj.hero.dead) { $Seat } else { -1 })
        }
    }
    $edges = @()
    $seen = @{}
    foreach ($a in $script:NPlay) {
        foreach ($b in (Get-NNeighbours $a)) {
            $key = (@($a, $b) | Sort-Object) -join '|'
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            $edges += [pscustomobject]@{ a = $a; b = $b }
        }
    }
    return , @(
        @{ kind = 'map'; title = ('Campaign of Narnia - round ' + [int]$State.round + ', ' + [string]$State.phase + ', ' + [int]$State.reserves + ' reinforcements'); width = 820; height = 620; nodes = @($nodes); edges = @($edges) }
    )
}

function Get-GuestState {
    # A guest sees their own quest, objective, artefacts and hero, plus the public
    # board. Other seats' secrets and the four draw piles stay on the host.
    param($State, [int]$Seat)

    $s = $State | ConvertTo-Json -Depth 14 | ConvertFrom-Json
    foreach ($x in @($s.seats)) {
        if ([int]$x.i -eq $Seat) { continue }
        $x.quest = $null
        $x.objective = ''
        $x.artefacts = @()
    }
    $s.quests = @()
    $s.objectives = @()
    $s.events = @()
    $s.artefacts = @()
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
        $own = @(Get-NOwn -State $State -Seat $i)
        $out += [pscustomobject]@{
            seat = $i; territories = $own.Count; armies = [int](($own | Measure-Object -Property armies -Sum).Sum)
            vp = (Get-NVP -State $State -Seat $i); quests = [int](($State.seats)[$i]).completedQuests
            objectives = [int](($State.seats)[$i]).completedObjectives
        }
    }
    return @($out)
}

Export-ModuleMember -Function @(
    'New-GameState', 'Start-Turn', 'Get-LegalMoves', 'Apply-Move', 'Get-SeatView', 'Get-Board', 'Get-GuestState', 'Get-Winner', 'Get-Metrics'
)
