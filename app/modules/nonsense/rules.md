# Absolute Nonsense

A comedy card RPG: two actions a turn, absurd cards, a boss that hates you, a
personal quest, and Fame. The referee is strict; the narrator is not.

**2-6 seats.** Each seat sees its own hand; the table sees gold, HP, Fame and relics.

## The table

Everyone starts with **5 Gold, 10 HP, 0 Fame**, a hand of **5** cards, a **personal
quest**, and one **boss** on the table.

## Your turn

1. **Upkeep** - +1 Gold, +1 more per companion, and your Power resets for the turn.
2. **Draw** 2 cards.
3. **Two actions.** An action is: play a card, attack the boss, or end the turn.

## The moves you will see

| Move | What it does |
|---|---|
| `play MON01` | play that card (when it needs no target) |
| `play MIS01 2` | play that card **on seat 3** (seat numbers are 0-based) |
| `attack boss` | hit the boss for Power + d6 |
| `end` | end the turn |

The card ids are on the cards themselves (the small code at the bottom). A rival-
targeted card offers one move per other seat, so there is never a follow-up question.

## The five card types

- **Mischief** - steal Gold, curse a rival (no upkeep Gold next turn), swap hands, a
  little damage, a little Fame.
- **Items** - Power this turn, Gold, healing, draw, or a permanent **companion**
  (+1 Gold every upkeep).
- **Monsters** - damage a rival, Power, or damage the **boss**.
- **Events** - every seat gains Gold or draws, a random rival loses Gold, healing.
- **Chaos** - a **duel**: Power + d6 each, the loser drops 2 Gold and the winner takes
  1 Fame. Also hand swaps and random taxes.

Every card carries a **line** the narrator would like noted. It goes into the log.

## The boss

HP is `base + 2 per seat`. At the top of every round it leans on whoever has the most
Fame for 2 damage. When it dies, the killer takes **3 Fame**, everyone who damaged it
takes 1, and the next of the five bosses arrives.

## Quests

Personal, and re-drawn when finished: play 3 Mischief, play 3 Items, play 2 Monsters,
win a duel, hold 12 Gold at the end of a turn, or deal 5 damage to a boss. Finishing
one at the end of your turn pays **2 Fame**.

## HP, relics and Fame

**HP cannot eliminate a seat.** At 0 you are knocked back to 1 HP and 3 Gold lighter,
so nobody is knocked out in the first ten minutes.

The seat that lands the killing blow on a boss takes a **relic**, worth +1 Gold every
upkeep for the rest of the game. Three relics is a real economy - and it is why the
table starts ganging up on whoever has the most bosses.

## Winning

**25 Fame**, or the most Fame when the last of the five bosses falls.
