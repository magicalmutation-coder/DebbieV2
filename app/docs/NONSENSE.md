# Absolute Nonsense - the pack

The comedy card RPG from the attached design, as a Game House pack
(`modules\nonsense`). Two to six seats, two actions a turn, absurd cards, a boss,
personal quests, duels, Fame and Gold.

The pack owns the **deterministic** rules. The comedy is layered on top:

- every card carries a **line** ("The narrator would like it noted that this was
  avoidable.") which is written into the move log and the table chat;
- the **bot seats** are LLM runs, so the table talk is theirs;
- a live model narrating every move (the GDD's sarcastic host) is the next host
  feature, not something the referee can do - the pack never calls a model.

## The rules as built

| | |
|---|---|
| Seats | 2-6, no teams |
| Start | 5 Gold, 10 HP, 0 Fame, a hand of 5, a personal quest, one boss |
| Turn | **upkeep** (+1 Gold, +1 per companion, Power resets), **draw** 2, **two actions** |
| Actions | play a card, or attack the boss, or end the turn |
| Win | 25 Fame, or the most Fame when the last of the five bosses falls |
| A card | one action. Rival-targeted cards name a seat in the move id |

**The five types** are the attached library's, with the effects it implies:

- **Mischief** - steal Gold, curse a rival (no upkeep Gold next turn), swap hands,
  a little damage, a little Fame.
- **Items** - Power this turn, Gold, healing, draw, or a permanent **companion**
  (+1 Gold every upkeep).
- **Monsters** - damage a rival, Power, or damage the **boss**.
- **Events** - every seat gains Gold or draws, a random rival loses Gold, healing.
- **Chaos** - a **duel** (Power + d6 each; the loser drops 2 Gold, the winner takes
  1 Fame), a hand swap, a random tax.

**The boss** has HP `base + 2 per seat`, and at the top of every round it leans on
whoever has the most Fame for 2 damage. When it dies, the killer takes 3 Fame and
everyone who damaged it takes 1, and the next boss arrives. There are five, from
the GDD: Karen the Eternal, the Tax Dragon, the Unionised Cheese Wheel, the Ancient
Goose King, and Derek, Destroyer of Tuesdays.

**Quests** are personal and re-drawn: play 3 Mischief, play 3 Items, play 2 Monsters,
win a duel, hold 12 Gold at the end of a turn, or deal 5 damage to a boss. Finishing
one at the end of your turn pays 2 Fame.

**HP** cannot eliminate a seat: at 0 you are knocked back to 1 HP and 3 Gold lighter,
which keeps a comedy table from losing a player in the first ten minutes.

**Relics.** The seat that lands the killing blow on a boss takes a **relic**, worth
+1 Gold every upkeep for the rest of the game. Three relics is a real economy; it is
also why the table starts ganging up on whoever has the most bosses.

## The AI host

The host is live, and it is a **setting**, not hidden state:

| Setting | Default | What it does |
|---|---|---|
| `games.narrator` | on | After each move, one sarcastic line is written to the table chat |
| `games.narratorModel` | blank | The model; blank uses **Conversation and replies** (`model.chat`) |
| `games.narratorTone` | dry British | dry British, evil overlord, sports commentator, dungeon master, goblin accountant |

The line is written by the **host's browser**, after the move has been accepted by
the referee. Nothing in the game waits for it: an offline model, a rate limit or a
slow answer costs the commentary, never the move. It only runs while the host's
dashboard is open, so a guest on an invite link cannot cause model calls. The prompt
carries the table title, the last few moves and the chosen tone, which is enough for
the host to call back to earlier nonsense ("another mandatory karaoke event").

## The cards are data

`modules\nonsense\cards.json` holds 60 cards:

```json
{ "id": "MIS01", "name": "Petty Vandalism", "type": "Mischief",
  "effect": { "kind": "steal", "n": 1 },
  "text": "Take 1 Gold from a rival.",
  "line": "The narrator would like it noted that this was avoidable." }
```

The pack interprets `effect.kind` and `effect.n`:

| kind | effect | target |
|---|---|---|
| `gold`, `power`, `fame`, `draw`, `heal`, `boss` | self / boss, by `n` | no |
| `steal`, `damage`, `duel`, `swap`, `curse` | on a rival | **yes** |
| `allgold`, `alldraw` | every seat | no |
| `randomgold` | a random rival | no |
| `companion` | +`n` Gold per upkeep, permanent | no |

`tools\build-nonsense-cards.py` writes the file from the name and effect tables;
adding a card is adding a line there (or editing the JSON by hand) - no change to
the pack. `tools\test-nonsense.ps1` covers the upkeep, a targeted card, a steal that
cannot overdraw an empty purse, a duel giving exactly one Fame, a boss being
replaced, a quest paying, the fame win, and the board.

## The board

`Get-Board` returns three card panels - the boss, the table, and your hand - so the
page needs no branch: the generic card renderer draws them. A targeted card is one
cell per rival (`Petty Vandalism > 2`), so it is still one click. Each type has a
glyph (goose, hat, dragon, trumpet, die) drawn by the page.

**Card art.** The five SVG scenes in `assets\nonsense\` — the crowned goose, the top
hat, the dragon, the trumpet and the dice — **are the card art**, chosen rather than
placeholder. They are flat, bold-outlined and legible at card size, and each type has
its own. Copilot's image endpoint accepts a request and returns an empty message on
this account (checked through the MCP tool and by calling `/v1/chat/completions`
directly), so generated art is an option, not a gap. If one is ever wanted, replace a
path in `Get-TypeArt` and drop the image in the same folder; one per type is enough.

## House memory

The GDD's "welcome back, you were defeated by geese three matches in a row" is real:
when a table ends, the host records each seat's **finished / wins / losing streak /
last table** in `game_players` (`jobs\games.db`), and every table returns that record
as `history`. With `games.narratorMemory` on (the default), the AI host is given the
moving seat's record and can call back to it. It is per **seat name**, not per contact:
two people called "Owner" share a record, and a record follows a name across every
table on this machine. Nothing leaves the machine.

## What this version does not do

- **Identity for the record.** A seat is a name and an optional phone; the memory is
  keyed by the name. Joining it to a contact (the phone already on a seat) is the next
  step, and needs a decision about what a person is when they change their display
  name.
- **Player chat to the host costing 1 Gold.** The table chat exists; charging for a
  question and having the host answer it is the same narration mechanism with a price.
- **Generated card art.** The Copilot image bridge accepted text but returned no
  image when this was built; the five SVG scenes are the chosen art (`Get-TypeArt`).
- **Per-seat secrecy.** Hands are in the state and the page receives it, so the board
  drawing only your hand is courtesy, not a guarantee. `Get-SeatState` is the fix; the
  guest state is already redacted by `Get-GuestState`.
