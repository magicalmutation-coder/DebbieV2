# Chess

The whole game: both sides start in the standard position, and the pack is the
referee, so only legal moves are ever offered.

**2 seats.**

## Your turn

One move. Every legal move for your side is generated with check, pins, castling
and en passant taken into account, so the list you see is complete and nothing
outside it will be accepted.

## The moves you will see

| Move | What it does |
|---|---|
| `e2e4` | move the piece on e2 to e4 |
| `g1f3` | knight from g1 to f3 |
| `e1g1` | castle kingside (the king's two-square move) |
| `e1c1` | castle queenside |
| `e7e8q` | a pawn promoting - the `q` is accepted, the queen is what you get |

Squares are given as **from** then **to**, in algebraic squares with no dash.
Captures, checks and en passant look the same as the piece simply moving.

## Special rules, as implemented

- **Castling** both sides, with the usual conditions: king and rook unmoved, the
  squares between empty, and the king not in, through, or into check.
- **En passant** is available on the move right after a pawn's two-square advance.
- **Promotion is always to a queen.** There is no under-promotion in this version.
- **Check** must be answered - an illegal escape is simply not in the list.

## Winning

**Checkmate**, or a **stalemate** / **fifty moves without a capture or pawn move**
which is a draw. Threefold repetition is not implemented.

## The board

Click a piece to see its legal targets light up, then click a target to move. The
text list under the board is the same set of moves if you would rather read them.
