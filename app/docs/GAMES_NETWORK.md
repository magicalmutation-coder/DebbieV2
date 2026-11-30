# Games on a network: lobby, discovery and invitations

A design note, written after the operator sketched it: *"a social chat for the
games... invite people by network, email or WhatsApp... use bonjour to shout out
to the network that it is hosting a new game waiting for players... one lobby for
WhatsApp, email and network."*

That is the right shape. This is what it means in this codebase, what already
exists, and the order to build it in.

## The idea in one sentence

**One lobby, three ways to fill a seat.** A table is opened in the Game House;
the lobby lists tables from your own machine *and* from other machines on the
network; a seat can be filled by a link you copy, an email, a WhatsApp message or
a join request - and every one of those ends in the same thing, an invite key the
seat accepts.

## What already exists (and is not thrown away)

| piece | where | what it gives us |
|---|---|---|
| the table, seats, turn order, move log | `modules\games` | the thing being joined |
| **invite key per human seat** | `games.psm1`, `GET .../links` | the proof of identity, no account |
| invite link `?table=N&key=...` | `games.html` | the thing an invitation carries |
| shared-token / LAN bind / TLS | `core`, `-BindAddress` | another machine can already reach a table |
| email | `modules\graph` (`mail_send`) | an invitation by email |
| WhatsApp | `modules\whatsapp` (bridge, chats, send) | an invitation by message, and a group per table |
| contacts + (planned) `game` tag | `modules\contacts` | who is allowed to be invited |
| table talk | `games.psm1` tick (`team_say`) | bots already speak at the table |

The new pieces are small: **a chat attached to a table**, **a way to say "this
table is open" to the network**, and **a join request**.

## 1. Social chat, per table

Not the team feed (that is the crew talking to you). A table chat is about the
game and belongs to it, so it survives the table and is visible to everyone seated.

- Storage: `game_chat` in `jobs\games.db` - `game_id, seat, name, text, at, source`.
  `source` is `page`, `whatsapp` or `agent`, so a WhatsApp line and a page line
  read the same in the log.
- The page gets a **Chat** fold under the board, next to Charts and the move log.
  It refreshes on the same 15 s poll.
- Bots already produce table talk on a capture or a game end (`team_say`); the
  tick's line is written to the table chat as well as the team feed, so the
  banter finally has a home.
- When a table is linked to a WhatsApp group, the chat is **mirrored**: page lines
  go out as messages, group lines come in tagged with the sender's contact.
  This is the "social chat for the games" the operator asked for, without a
  second chat app.

## 2. Open tables and discovery

A table is either **invite-only** (today: keys handed out by hand) or **open**
(anyone who can reach the machine may ask for a seat). Opening a table publishes
**no keys** - just the fact that a seat exists.

The advert, which is the whole protocol:

```json
{ "app": "poweragent", "v": 1, "host": "desk", "url": "http://192.168.122.132:7795",
  "table": 4, "pack": "risk", "title": "Friday night Risk", "seats": 3, "free": 1,
  "policy": "request" }
```

- **Local** tables are listed from `jobs\games.db` (already done).
- **Remote** tables come from two sources:
  - **A UDP multicast beacon** (239.x:port, every 10 s, TTL 1) on the LAN. No
    dependency, works on a fresh Windows install, and it is us - no Bonjour
    responder to install. A beacon is a hint, not a protocol: if it is missed,
    the table is still joinable by link.
  - **mDNS/Bonjour** as an optional extra so *other* software can see it
    (`_poweragent._tcp`). Windows has no responder by default, so this cannot be
    the only mechanism; it is a nicety for people using tools that speak it.
- The lobby grows a **"on the network"** section: host, table, pack, seats free,
  and a **Request seat** button.
- Multicast does not cross a router or Tailscale. Over Tailscale you paste the
  link, which already works; that is a limitation of discovery, not of play.

## 3. Filling a seat: one join, four doors

All four end in the same place - the host mints a seat key and the guest holds it.

1. **Copy link** (exists). Host presses *invite links*, sends it however they like.
2. **Email** (small): the same link in a message through `mail_send`, addressed to
   a contact tagged `game`. The subject says the pack and the time; the body says
   "open the link, you are seat 2".
3. **WhatsApp** (small): a message with the link, or - better - a **group per
   table**: then the invitation, the turn notices and the chat are all one thread.
4. **Join request** (the new bit): a guest who sees an open table presses *Request
   seat*; the host sees "Bob (192.168.122.158) asks for a seat at Friday night
   Risk" as a UI notice with **Accept** / **Decline**. Accept mints the key and
   sends it back on the same channel the request arrived from.

Why a request and not an open door: a table is a shared thing, and the host should
know who is at it. It also keeps the rule that a seat is proved by a key, so a
guest who was never accepted cannot move anything.

## 4. Rules that keep it safe

- **Never broadcast a key.** Adverts carry table id and policy only.
- **A request is not a seat.** Nothing is playable until the host accepts and the
  key is issued.
- **Accepting is a human decision.** The agent may prepare the invitation
  (`game_invite` tool), but sending an email, posting in a group or accepting a
  stranger is an approval, the same as any other send.
- **The group is opt-in per table** and WhatsApp never auto-sends to groups; a
  table that is linked says so in its header.
- **Rate-limit requests** (one per guest per table per minute) so a beacon cannot
  be turned into a nuisance.

## 5. Build order

1. **Table chat** (page + storage + tick writes banter there). No networking; it
   makes the tables feel social immediately and every later channel reuses it.
2. **Invite by email and WhatsApp** from the invite-links panel (both modules
   already have the send path, so this is UI plus one tool call each).
3. **Open tables + beacon + join requests** - the lobby "on the network" section.
4. **Group linking**: a table chooses a WhatsApp group; chat and notices mirror.
5. **mDNS record** if and when someone wants another program to discover us.

Steps 1 and 2 need no new protocol and no new permissions; step 3 is the only
part that touches the network in a new way, and it degrades to "paste the link"
when multicast is blocked.

## 6. What we are deliberately not doing

- **No accounts** (settled): a seat is a contact plus a key.
- **No central server**: every instance hosts its own tables; the network is for
  discovery and chat, not for authority.
- **No automatic join on a beacon**: discovery is an invitation to ask, never a
  seat.
- **No chat in the team feed**: a table's chat belongs to the table, so it dies
  with the table and does not clutter the crew room.
