# Risk

The classic map: 42 territories, six continents, three phases a turn. Take every
territory to win, or hold the most when the table runs out of rounds.

**2-6 seats.** Everything on the board is public.

## The table

Every territory is dealt out and garrisoned before the first turn. Starting armies
depend on the number of seats (30 each at two seats, fewer as the table grows).

Continents pay a **reinforcement bonus** when one seat holds every territory in
them - the bonus is the number shown on the map beside the continent name.

## Your turn: three phases

1. **Deploy** - place all of your reserves, one territory at a time.
2. **Attack** - as many rounds of dice as you like, against any adjacent enemy.
3. **Fortify** - one move of armies from one of your territories to an adjacent one
   of yours. It ends your turn.

You cannot skip from deploy straight to fortify while reserves remain, and you
cannot fortify before attacking if you still want to attack.

## Reserves

`territories / 3` rounded down, with a minimum of **3**, plus every continent bonus
you hold outright. Deploying is how a continent gets defended.

## The moves you will see

| Move | What it does |
|---|---|
| `deploy alaska 3` | put 3 reserves in Alaska |
| `deploy alaska all` | put every reserve there |
| `attack alaska northwest-territory 3` | attack from Alaska with 3 armies |
| `advance 2` | move 2 armies into the territory you just took |
| `fortify alaska alberta 4` | move 4 armies, ending your turn |
| `trade 1 2 3` | trade cards 1, 2 and 3 from your hand |
| `end` | finish the current phase |

Territory names are the ids on the board: `alaska`, `northwest-territory`,
`eastern-australia`. When an attack empties a territory, nothing else is legal until
you say how many armies march in (`advance <n>`).

## Battle

Up to **three attacker dice** against up to **two defender dice**, highest against
highest. **Ties go to the defender.** Each lost comparison costs one army, and a
territory that reaches zero armies is taken by the attacker.

## Cards

You draw a card at the end of a turn **in which you took at least one territory**.
Trading a set - three of one symbol, one of each, or two plus a wild - gives reserves
on the printed table: **4, 6, 8, 10, 12, 15, then +5 each time**.

## Winning

**Own every territory on the board.** If the round limit (150) is reached first, the
table is a draw - the seat with the most territory does not automatically win, which
is deliberate: a stalemate is a stalemate.

## The board

Click a territory to see what can be done with it, then click a target. The move list
under the board is the same set, for reading or for an agent seat.
