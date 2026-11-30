# Yahtzee

Five dice, three rolls, thirteen boxes. Fill every box; the highest total wins.

**1-4 seats.** All dice and all scoresheets are visible, so there is nothing to hide.

## The table

Everyone starts with an empty scoresheet. Dice are rolled for real by the pack -
nobody types a number, and no seat can claim a roll it did not get.

## Your turn

- **Roll** the unkept dice, up to **three rolls** in the turn.
- Between rolls, **keep** the dice you want to hold (or release them again).
- Then **score** the hand in **one unused box**. Scoring ends your turn.

You may score after any roll, including the first.

## The moves you will see

| Move | What it does |
|---|---|
| `roll` | roll every die not being kept |
| `keep 1 3 5` | keep the dice in positions 1, 3 and 5 |
| `unkeep all` | release everything and keep nothing |
| `score threes` | score the hand in the threes box |
| `score fullhouse` | score it in full house |

Positions are **1-5**, left to right, in the order the dice are shown.

## The boxes

| Box | Scores |
|---|---|
| `ones` ... `sixes` | the total of that number only |
| `3kind` | total of all five dice, if three or more match, else 0 |
| `4kind` | total of all five dice, if four or more match, else 0 |
| `fullhouse` | 25 for three of one number and two of another |
| `small` | 30 for four in a row (1-2-3-4, 2-3-4-5 or 3-4-5-6) |
| `large` | 40 for five in a row |
| `yahtzee` | 50 for five of a kind |
| `chance` | the total of all five dice |

**Upper bonus:** the six number boxes add to `upper`; reaching **63** adds **35**.
The sheet and the live total show `upper x/63` so you can see the bonus coming.

A box can only be used once, and a hand that does not qualify scores **0** in the box
you choose - that is the decision the game is made of.

## Winning

**Highest total when every box on every sheet is used.** A tie is a draw.
