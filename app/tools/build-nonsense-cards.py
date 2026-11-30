#!/usr/bin/env python3
# tools/build-nonsense-cards.py
#
# Writes modules/nonsense/cards.json - the card library for Absolute Nonsense.
#
# The attached library is 200 cards that are five types crossed with one effect
# template ("gain N gold, or make a rival lose N gold; a tie gives N fame"). That is
# a seed, not a game, so this generator keeps the five types and their flavour and
# gives each type the effects that make it worth playing. Every card is data: the
# pack evaluates the effect object, so adding a card is adding a line here (or
# editing the JSON by hand) - no code change.
#
# Run: python tools/build-nonsense-cards.py

import json
import os

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, 'modules', 'nonsense', 'cards.json')

NAMES = {
    'Mischief': [
        'Petty Vandalism', 'Borrowed Goat', 'Suspicious Invoice', 'Strategic Sneeze',
        'The Wrong Twin', 'Loud Silence', 'Aggressive Politeness', 'A Small Fire',
        'The Last Biscuit', 'Unpaid Intern', 'Confiscated Sock', 'Mild Treason',
    ],
    'Items': [
        'Cursed Ladle', 'Suspicious Sausage', 'The Good Chair', 'Emergency Boot',
        'Gravy Boat', 'Folding Goat', 'A Large Rock', 'The Spare Key',
        'Questionable Map', 'Lucky Pebble', 'Rusty Crown', 'Umbrella of Regret',
    ],
    'Monsters': [
        'Angry Goose', 'Tax Dragon', 'Unionised Cheese Wheel', 'Ancient Goose King',
        'Karen the Eternal', 'Derek, Destroyer of Tuesdays', 'The Unlicensed Wizard',
        'A Very Tall Sheep', 'Office Gremlin', 'Sentient Fog', 'The Second Goose',
        'Landlord of the Deep',
    ],
    'Events': [
        'Mandatory Karaoke', 'The Moon Is Late', 'Everyone Gets a Hat',
        'National Nap Day', 'The Rents Due', 'Sudden Pigeons', 'A Door Appears',
        'The Sun Flickers', 'Free Bread', 'Rude Weather', 'The Floor Is Lava',
        'Formal Apology',
    ],
    'Chaos': [
        'Duel!', 'Everybody Swap', 'Roll for Nonsense', 'The Hat Chooses',
        'Accidental Coup', 'Two Gooses Enter', 'The Goblins Unionise',
        'Reverse Tuesday', 'Pocket Dimension', 'A Wild Audit', 'The Dice Revolt',
        'Someone Yells Taxes',
    ],
}

# What each type does. Values cycle 1..3 so the deck has weak and strong cards.
#   gold / steal / damage / power / fame / draw / heal: a number
#   duel / swap / curse: a rival must be chosen
#   boss: damage the boss
#   allgold / alldraw: every seat
EFFECTS = {
    'Mischief': [
        {'kind': 'steal', 'n': 1}, {'kind': 'steal', 'n': 2}, {'kind': 'gold', 'n': 2},
        {'kind': 'curse'}, {'kind': 'swap'}, {'kind': 'steal', 'n': 3},
        {'kind': 'gold', 'n': 3}, {'kind': 'damage', 'n': 1}, {'kind': 'steal', 'n': 2},
        {'kind': 'fame', 'n': 1}, {'kind': 'gold', 'n': 1}, {'kind': 'curse'},
    ],
    'Items': [
        {'kind': 'power', 'n': 2}, {'kind': 'gold', 'n': 2}, {'kind': 'heal', 'n': 2},
        {'kind': 'draw', 'n': 1}, {'kind': 'power', 'n': 3}, {'kind': 'companion', 'n': 1},
        {'kind': 'gold', 'n': 1}, {'kind': 'heal', 'n': 1}, {'kind': 'power', 'n': 1},
        {'kind': 'draw', 'n': 2}, {'kind': 'companion', 'n': 1}, {'kind': 'power', 'n': 2},
    ],
    'Monsters': [
        {'kind': 'damage', 'n': 1}, {'kind': 'boss', 'n': 2}, {'kind': 'damage', 'n': 2},
        {'kind': 'boss', 'n': 3}, {'kind': 'power', 'n': 2}, {'kind': 'damage', 'n': 3},
        {'kind': 'boss', 'n': 1}, {'kind': 'damage', 'n': 2}, {'kind': 'boss', 'n': 2},
        {'kind': 'damage', 'n': 1}, {'kind': 'power', 'n': 1}, {'kind': 'boss', 'n': 3},
    ],
    'Events': [
        {'kind': 'allgold', 'n': 1}, {'kind': 'draw', 'n': 2}, {'kind': 'allgold', 'n': 2},
        {'kind': 'randomgold', 'n': 3}, {'kind': 'heal', 'n': 2}, {'kind': 'alldraw', 'n': 1},
        {'kind': 'gold', 'n': 2}, {'kind': 'randomgold', 'n': 2}, {'kind': 'fame', 'n': 1},
        {'kind': 'allgold', 'n': 1}, {'kind': 'heal', 'n': 1}, {'kind': 'draw', 'n': 1},
    ],
    'Chaos': [
        {'kind': 'duel'}, {'kind': 'swap'}, {'kind': 'duel'}, {'kind': 'randomgold', 'n': 2},
        {'kind': 'duel'}, {'kind': 'swap'}, {'kind': 'duel'}, {'kind': 'randomgold', 'n': 3},
        {'kind': 'duel'}, {'kind': 'draw', 'n': 2}, {'kind': 'duel'}, {'kind': 'swap'},
    ],
}

TEXT = {
    'gold': 'Gain {n} Gold.',
    'steal': 'Take {n} Gold from a rival.',
    'damage': 'Deal {n} damage to a rival.',
    'power': 'Gain {n} Power this turn.',
    'fame': 'Gain {n} Fame.',
    'draw': 'Draw {n} card(s).',
    'heal': 'Heal {n} HP.',
    'allgold': 'Every seat gains {n} Gold.',
    'alldraw': 'Every seat draws {n} card(s).',
    'randomgold': 'A random rival loses {n} Gold.',
    'duel': 'Challenge a rival to a duel: Power + d6 each, the loser drops 2 Gold and the winner takes 1 Fame.',
    'swap': 'Swap hands with a rival.',
    'curse': 'Curse a rival: they gain no upkeep Gold next turn.',
    'companion': 'Gain a companion: +{n} Gold every upkeep.',
    'boss': 'Deal {n} damage to the boss.',
}

LINES = [
    'The narrator would like it noted that this was avoidable.',
    'Somewhere, a goose approves.',
    'The rules were consulted. The rules have left the building.',
    'This is legally distinct from competence.',
    'A decision was made. History will judge it.',
    'The table has collectively lowered its standards.',
    'Nobody involved will be telling this story accurately.',
    'This is what happens when you let the dice speak.',
    'The narrator has written this down for the recap.',
    'It is not the worst thing that has happened tonight.',
]


def main():
    cards = []
    n = 1
    for kind, names in NAMES.items():
        effects = EFFECTS[kind]
        for i, name in enumerate(names):
            eff = effects[i % len(effects)]
            desc = TEXT[eff['kind']].format(n=eff.get('n', 0))
            cards.append({
                'id': f'{kind[:3].upper()}{i + 1:02d}',
                'name': name,
                'type': kind,
                'effect': eff,
                'text': desc,
                'line': LINES[(n - 1) % len(LINES)],
            })
            n += 1
    doc = {
        'version': 1,
        'title': 'Absolute Nonsense',
        'note': 'Effects are data; the pack evaluates kind + n. Rival-targeted kinds: steal, damage, duel, swap, curse.',
        'cards': cards,
    }
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with open(OUT, 'w', encoding='utf-8') as f:
        json.dump(doc, f, indent=2, ensure_ascii=False)
        f.write('\n')
    print(f'wrote {OUT} ({len(cards)} cards)')


if __name__ == '__main__':
    main()
