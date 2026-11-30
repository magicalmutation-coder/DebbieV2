# Campaign of Narnia

Grand strategy on an invented map of Narnia: 32 territories, six continents, six
factions, heroes, artefacts and a war that keeps score in Victory Points.

**2-6 seats.** The board is public apart from each seat's objective and hand.

## The table

32 territories in six continents. Every territory is dealt round-robin and
garrisoned with **3 armies** before the first turn, then each seat picks one of its
own territories as its **capital**.

A capital is worth having and worth taking:

- **+3 reinforcement** every turn while you hold it,
- **+2 on every defence die** in the capital,
- and if it falls, the seat that lost it pays **5 VP**.

**Continents** pay a bonus only when one seat holds every land in them:

| Continent | Lands | Bonus |
|---|---:|---:|
| Narnia | 7 | 5 |
| Archenland | 4 | 3 |
| Calormen | 8 | 7 |
| Northern Wilds | 5 | 4 |
| Eastern Seas | 5 | 4 |
| Western Ocean | 3 | 2 |

**Strongholds** (Cair Paravel, Anvard, Tashbaan, Giant Country, Lone Islands,
Western Isles) are worth **2 VP** each.

## Your turn

1. **Round start** - an event may fire, you collect reinforcements, and a slain hero
   may return at your capital.
2. **Reinforce** - place reserves one at a time. Artefacts and faction powers are used
   here.
3. **Attack** - any number of battles against adjacent enemy territories.
4. **Move** - one move of your own armies to an adjacent territory of yours (some
   artefacts grant another).
5. **Hero** - your hero may move to an adjacent territory, once per turn.
6. **End**.

Reinforcements are `territories / 3` (minimum 3) plus continent bonuses plus 3 for
your capital, adjusted by curses and faction rules.

## The moves you will see

| Move | What it does |
|---|---|
| `capital CAIR_PARAVEL` | claim a capital (setup only) |
| `place ANVARD 1` | put one reserve army there |
| `attack ANVARD RIVER_FORD` | attack from one of yours into an enemy |
| `advance 3` | move 3 armies into the territory you just took |
| `move ANVARD RIVER_FORD` | move armies between two of yours (all but one go) |
| `hero ANVARD RIVER_FORD` | move your hero |
| `play HORN_OF_NARNIA ANVARD` | use an artefact (some need a target) |
| `freeze TASHBAAN` | White Witch: freeze an enemy territory for two rounds |
| `summon ANVARD` | Aslan's Host: 10 armies, once per game |
| `naval WESTERN_ISLES MOON_ROCK` | Sea Kings: sail between two of your ports |
| `event TASHBAAN` | resolve a targeted event on that territory |
| `end` | end the turn |

Territory names are the ids on the map, in capitals with underscores.

## Battle

Up to **3 attacker dice** (one more if your hero is there) against up to **2 defender
dice** (one more for their hero), highest against highest, and **ties go to the
defender** - unless the attacker is the **Giant Clans**. In a capital the defender
adds 2 to each die, to a maximum of 6.

When an attack empties a territory nothing else is legal until you say how many
armies march in.

## Factions

Assigned in seat order at the start; each is once-per-game or always-on:

| Faction | Power |
|---|---|
| Narnian Kingdom | +1 reinforcement every turn |
| Calormene Empire | +1 army in a territory the moment it is conquered |
| White Witch Alliance | freeze one territory for two rounds, once per game |
| Sea Kings | one naval move between your coastal territories each turn |
| Giant Clans | win tied comparisons when attacking as well as defending |
| Aslan's Host | summon 10 armies into one territory, once per game |

## Heroes, artefacts, quests and objectives

A **hero** adds a die where it stands and can be slain; a slain hero returns at your
capital on a round-start roll. **Artefacts** are one-shot effects (re-roll attack dice,
cancel a loss, +3 armies, an extra move, and so on). A **quest** is a small goal that
pays VP. An **objective** is a bigger one; three completed objectives wins outright.

## Victory Points

`territories / 3` rounded down, **+2** per stronghold, **+3** for your capital, **+2**
per completed quest, **+5** per completed objective, plus artefact and event bonuses,
minus curses.

## Winning

Any one of these:

- **world domination** - every territory on the map,
- **30 VP**,
- **three completed objectives** (or 40 VP),
- or being the last seat with any territory left.

## Known limits

Alliances, trading, mercenaries and legendary heroes are not implemented. An attack
always commits every army but one. The state carries every hand, so a reader of the
raw JSON can see them - the board only draws what your seat knows, and that is
courtesy rather than secrecy.
