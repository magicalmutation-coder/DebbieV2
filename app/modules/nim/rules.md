# Nim

The oldest game in the house: three piles of stones, take some, and whoever takes
the last one wins.

**2-4 seats.** No hidden information - everyone sees every pile.

## The table

Three piles hold **3, 4 and 5** stones to start.

## Your turn

Take **1 to 3 stones from one pile**. That is the whole turn - one take, then the
next seat moves.

## The moves you will see

| Move | What it does |
|---|---|
| `take 1 2` | take 2 stones from pile 1 |
| `take 2 1` | take 1 stone from pile 2 |
| `take 3 3` | take 3 stones from pile 3 |

The first number is the pile (1-3), the second is how many stones (1-3). You
cannot take more stones than the pile holds.

## Winning

**The seat that takes the last stone wins.** A pile emptied by your take may leave
stones elsewhere; the game only ends when all three piles are empty.

## Playing it well

This is a solved game with a known first-player win at these sizes, so it is the
house's teaching table: it is small enough to reason about completely, which makes
it a good place to notice that the table only ever offers you legal moves.
