# bridges/whatsapp/app.py
#
# WhatsApp bridge for poweragent, built on neonize (whatsmeow - the multi-device
# protocol itself, not a browser driving WhatsApp Web).
#
# Why this shape: WhatsApp Web automation has to scrape an obfuscated React page and
# break when they ship a new build. neonize speaks the same protocol the phone does,
# so "list chats", "read messages" and "send" are real calls rather than screenshots
# with clicks on them. It is also pure Python here: no Node, no Chromium.
#
# The first start prints a QR. The page shows it; scanning it links the phone. The
# session is then persisted in ./session, so later starts reconnect without a scan.
#
# Endpoints (loopback only, used by modules/whatsapp):
#   GET  /health          - is the process alive
#   GET  /status          - state, account, counts, last error
#   GET  /qr.png          - the current QR as a PNG (404 when there is none)
#   GET  /chats           - known conversations, newest first
#   GET  /messages?chat=  - messages for one conversation
#   POST /send            - {to, text}
#   POST /group/create    - {name, participants:[digits]} create + invite
#   GET  /groups          - joined groups
#   POST /markread        - {chat}
#   POST /logout          - unlink this device
#
# Run:
#   .venv\Scripts\python.exe app.py --port 8120

import argparse
import io
import json
import os
import queue
import re
import sqlite3
import sys
import threading
import time
from collections import deque

from fastapi import FastAPI, HTTPException, Query
from fastapi.responses import FileResponse, Response
from pydantic import BaseModel

try:
    import segno
    from neonize.client import NewClient
    from neonize.proto.waCompanionReg.WAWebProtobufsCompanionReg_pb2 import DeviceProps
    from neonize.utils import build_jid
    from neonize.events import (
        QREv, ConnectedEv, DisconnectedEv, LoggedOutEv, MessageEv, ReceiptEv,
        HistorySyncEv, PushNameEv, ContactSyncEv,
    )
except Exception as exc:  # pragma: no cover - reported to the page, not a crash
    print('whatsapp bridge: missing dependency: %s' % exc, file=sys.stderr)
    print('  install: .venv\\Scripts\\python.exe -m pip install neonize fastapi uvicorn segno',
          file=sys.stderr)
    raise SystemExit(2)

HERE = os.path.dirname(os.path.abspath(__file__))
SESSION_DIR = os.path.join(HERE, 'session')
os.makedirs(SESSION_DIR, exist_ok=True)

# chats, messages and the contact list live in jobs\whatsapp.db, not in memory.
# A linked device is given its archive once and WhatsApp keeps no server-side copy
# for it, so losing the in-memory copy on restart loses history that cannot simply be
# fetched again. Python's stdlib sqlite3 is the whole dependency, and the app's own
# SQLite module can read the same file for inspection.
DB_PATH = os.path.abspath(os.path.join(HERE, '..', '..', 'jobs', 'whatsapp.db'))

# Auto-send: a draft is sent by the bridge only for chats with the LLM tick AND
# the auto tick, after this cancel window, and no more than the cap per chat per
# hour. Every decision is in auto_log and in jobs\whatsapp-auto.log.
AUTO_GRACE_SECONDS = 60
AUTO_MAX_PER_HOUR = 3
AUTO_LOG_PATH = os.path.join(os.path.dirname(DB_PATH), 'whatsapp-auto.log')

# A chat can be marked "ack" instead of "conversation": the bridge sends one
# canned line and does not ask the LLM for anything. That is what makes a
# non-LLM chat (a delivery number, a stranger, a group you only monitor) safe to
# answer. The text is pushed from Settings; this is the fallback.
DEFAULT_ACK_TEXT = "Thanks, your message has been received. I'll get back to you as soon as I can."


def db():
    os.makedirs(os.path.dirname(DB_PATH), exist_ok=True)
    conn = sqlite3.connect(DB_PATH, timeout=10)
    conn.row_factory = sqlite3.Row
    conn.execute('PRAGMA journal_mode=WAL')
    conn.execute('PRAGMA busy_timeout=8000')
    return conn


def init_db():
    conn = db()
    try:
        conn.executescript("""
            CREATE TABLE IF NOT EXISTS chats (
                id TEXT PRIMARY KEY,
                name TEXT,
                last TEXT,
                ts REAL,
                unread INTEGER DEFAULT 0,
                llm INTEGER DEFAULT 0,
                reply TEXT DEFAULT 'off',
                auto INTEGER DEFAULT 0,
                ack INTEGER DEFAULT 0,
                voice INTEGER DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS messages (
                chat TEXT NOT NULL,
                mid TEXT,
                ts REAL NOT NULL,
                from_me INTEGER DEFAULT 0,
                sender TEXT,
                text TEXT,
                mention_me INTEGER DEFAULT 0,
                media TEXT,
                about TEXT
            );
            CREATE UNIQUE INDEX IF NOT EXISTS messages_unique
                ON messages (chat, ts, coalesce(mid, ''));
            CREATE INDEX IF NOT EXISTS messages_by_chat ON messages (chat, ts);
            CREATE TABLE IF NOT EXISTS contacts (
                jid TEXT PRIMARY KEY,
                name TEXT,
                push_name TEXT,
                phone TEXT
            );
            -- A reply the agent composed but nobody sent yet. Draft-first is the whole
            -- point: nothing reaches a person until an operator presses send.
            CREATE TABLE IF NOT EXISTS drafts (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                chat TEXT NOT NULL,
                reply_to TEXT,
                text TEXT NOT NULL,
                created REAL NOT NULL,
                model TEXT,
                status TEXT DEFAULT 'pending',
                auto INTEGER DEFAULT 0,
                send_after REAL DEFAULT 0,
                kind TEXT DEFAULT 'reply'
            );
            CREATE INDEX IF NOT EXISTS drafts_pending ON drafts (chat, status, reply_to);
            -- Every auto-send decision, whether it sent or was refused. The app's
            -- audit log covers tool calls; this covers the bridge acting alone.
            CREATE TABLE IF NOT EXISTS auto_log (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                ts REAL NOT NULL,
                chat TEXT,
                draft INTEGER,
                action TEXT,
                detail TEXT
            );
            -- Facts about this database itself. `account` is the phone that owns the
            -- archive: a re-pair with a different number must not inherit the
            -- previous account's conversations.
            CREATE TABLE IF NOT EXISTS meta (
                key TEXT PRIMARY KEY,
                value TEXT
            );
        """)
        # Migrate databases created before the flags existed. ALTER TABLE has no
        # IF NOT EXISTS, so ask the table what it already has.
        have = {r['name'] for r in conn.execute('PRAGMA table_info(chats)')}
        for name, decl in (('llm', 'INTEGER DEFAULT 0'), ('reply', "TEXT DEFAULT 'off'"),
                           ('auto', 'INTEGER DEFAULT 0'), ('ack', 'INTEGER DEFAULT 0'),
                           ('voice', 'INTEGER DEFAULT 0')):
            if name not in have:
                conn.execute('ALTER TABLE chats ADD COLUMN %s %s' % (name, decl))
        have = {r['name'] for r in conn.execute('PRAGMA table_info(drafts)')}
        for name, decl in (('auto', 'INTEGER DEFAULT 0'), ('send_after', 'REAL DEFAULT 0'),
                           ('kind', "TEXT DEFAULT 'reply'")):
            if name not in have:
                conn.execute('ALTER TABLE drafts ADD COLUMN %s %s' % (name, decl))
        have = {r['name'] for r in conn.execute('PRAGMA table_info(messages)')}
        if 'mention_me' not in have:
            conn.execute('ALTER TABLE messages ADD COLUMN mention_me INTEGER DEFAULT 0')
        # The bytes of a message we could not decode. A parser bug used to be
        # unrecoverable - the text was lost and only the phone could re-send it - so
        # keep the protobuf for exactly the rows that failed and re-read them later.
        if 'raw' not in have:
            conn.execute('ALTER TABLE messages ADD COLUMN raw BLOB')
        # Where the downloaded file for this message lives, relative to MEDIA_DIR.
        # Null means it carried no file, or the download failed and can be retried.
        if 'media' not in have:
            conn.execute('ALTER TABLE messages ADD COLUMN media TEXT')
        # A short description of the file ("a photo of a red bike on a fence"), made
        # once by the dashboard's vision model and kept, so the agent reads context
        # instead of a bare path and the same image is never analysed twice.
        if 'about' not in have:
            conn.execute('ALTER TABLE messages ADD COLUMN about TEXT')
        conn.commit()
    finally:
        conn.close()


def load_db():
    """Rehydrate the working set from disk so a restart does not look like an empty
    account. The last 200 messages per chat are enough for the page and the tools."""
    init_db()
    conn = db()
    try:
        for row in conn.execute('SELECT jid, name, push_name, phone FROM contacts'):
            CONTACTS[row['jid']] = {'jid': row['jid'], 'name': row['name'] or '',
                                    'pushName': row['push_name'] or '',
                                    'phone': row['phone'] or row['jid'].split('@')[0]}
            if row['name']:
                NAMES[row['jid']] = row['name']
        # LID -> number, so a privacy-id chat shows the person's name rather than a
        # fifteen-digit number no one recognises.
        try:
            LID_TO_PN.update(read_lid_map())
        except Exception:
            pass
        # Timestamps written before they were normalised: a 13-digit value sorts every
        # other conversation into the past and looks like "nothing is updating".
        try:
            conn.execute('UPDATE messages SET ts = ts / 1000 WHERE ts > 100000000000')
            conn.execute('UPDATE chats SET ts = ts / 1000 WHERE ts > 100000000000')
            conn.commit()
        except Exception:
            pass
        # One person should not appear twice because WhatsApp addressed them by their
        # privacy id in one message and their number in another.
        try:
            for lid, pn in list(LID_TO_PN.items()):
                old = conn.execute('SELECT unread FROM chats WHERE id = ?', (lid,)).fetchone()
                if not old:
                    continue
                conn.execute('UPDATE OR IGNORE messages SET chat = ? WHERE chat = ?', (pn, lid))
                conn.execute('DELETE FROM messages WHERE chat = ?', (lid,))
                conn.execute('DELETE FROM chats WHERE id = ?', (lid,))
                # The row that survives must take the merged conversation's newest
                # message, or the chat sits at its old timestamp with a stale preview
                # and looks like it never received anything.
                newest = conn.execute(
                    'SELECT ts, text FROM messages WHERE chat = ? ORDER BY ts DESC LIMIT 1', (pn,)).fetchone()
                if newest:
                    conn.execute('''
                        INSERT INTO chats (id, name, last, ts, unread) VALUES (?, ?, ?, ?, ?)
                        ON CONFLICT(id) DO UPDATE SET
                            last = CASE WHEN excluded.ts >= chats.ts THEN excluded.last ELSE chats.last END,
                            ts = MAX(chats.ts, excluded.ts),
                            unread = MAX(chats.unread, excluded.unread)
                    ''', (pn, pn.split('@')[0], newest['text'], newest['ts'], int(old['unread'] or 0)))
            conn.commit()
        except Exception:
            pass
        for row in conn.execute('SELECT id, name, last, ts, unread, llm, reply, auto, ack, voice FROM chats ORDER BY ts DESC'):
            chat = row['id']
            name = row['name'] or chat_name(chat)
            if name == chat_name(chat):
                name = NAMES.get(chat) or NAMES.get(resolve_lid(chat)) or name
            CHATS[chat] = {'id': chat, 'name': name, 'last': row['last'] or '',
                           'ts': row['ts'] or 0, 'unread': int(row['unread'] or 0),
                           'llm': int(row['llm'] or 0), 'reply': row['reply'] or 'off',
                           'auto': int(row['auto'] or 0), 'ack': int(row['ack'] or 0),
                           'voice': int(row['voice'] or 0)}
        rows = conn.execute('''
            SELECT chat, mid, ts, from_me, sender, text, mention_me FROM (
                SELECT *, row_number() OVER (PARTITION BY chat ORDER BY ts DESC) AS rn
                FROM messages
            ) WHERE rn <= 200 ORDER BY ts ASC
        ''').fetchall()
        for row in rows:
            MESSAGES.setdefault(row['chat'], deque(maxlen=400)).append({
                'id': row['mid'] or ('%s' % int((row['ts'] or 0) * 1000)),
                'mid': row['mid'] or '', 'mention_me': bool(row['mention_me']),
                'ts': row['ts'], 'from_me': bool(row['from_me']),
                'sender': row['sender'] or '', 'text': row['text'] or '',
            })
        n = conn.execute('SELECT count(*) FROM messages').fetchone()[0]
    finally:
        conn.close()
    print('whatsapp: loaded %d chat(s), %d message(s), %d contact(s) from %s'
          % (len(CHATS), n, len(CONTACTS), DB_PATH), flush=True)


def save_chat(c):
    """One conversation row, written from the in-memory copy so the two cannot drift."""
    conn = db()
    try:
        conn.execute('''
            INSERT INTO chats (id, name, last, ts, unread, llm, reply, auto, ack, voice)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name, last = excluded.last,
                ts = excluded.ts, unread = excluded.unread,
                llm = excluded.llm, reply = excluded.reply, auto = excluded.auto,
                ack = excluded.ack, voice = excluded.voice
        ''', (c['id'], c.get('name') or '', c.get('last') or '',
              float(c.get('ts') or 0), int(c.get('unread') or 0),
              1 if c.get('llm') else 0, c.get('reply') or 'off',
              1 if c.get('auto') else 0, 1 if c.get('ack') else 0,
              1 if c.get('voice') else 0))
        conn.commit()
    finally:
        conn.close()


def save_message(chat, mid, ts, from_me, sender, text, mention_me=False, raw=None, media=None):
    conn = db()
    try:
        conn.execute('''
            INSERT OR IGNORE INTO messages (chat, mid, ts, from_me, sender, text, mention_me, raw, media)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ''', (chat, mid or '', float(ts or 0), 1 if from_me else 0, sender or '',
              text or '', 1 if mention_me else 0, raw, media))
        # A message stored before a parser fix keeps its placeholder for ever unless a
        # later history sync is allowed to fill it in. Same message id, real text: that
        # is an upgrade, not a duplicate.
        if mid and text and not str(text).startswith('[unsupported'):
            conn.execute('''
                UPDATE messages SET text = ?, media = coalesce(?, media)
                WHERE chat = ? AND mid = ? AND (text = '' OR text IS NULL OR text LIKE '[unsupported%')
            ''', (text, media, chat, mid))
        # Our own send is stored with the label before the phone echoes it back with the
        # media key, so the row exists when the event arrives; fill in the file path.
        if mid and media:
            conn.execute('UPDATE messages SET media = coalesce(media, ?) WHERE chat = ? AND mid = ?',
                         (media, chat, mid))
        conn.commit()
    finally:
        conn.close()

# Everything the HTTP side reads, and the event handlers write. One lock keeps the
# two threads honest - neonize runs its own loop, HTTP requests come from uvicorn.
LOCK = threading.Lock()
STATE = {
    'state': 'starting',        # starting | waiting_qr | ready | disconnected | logged_out
    'me': '',                   # own JID once connected
    'phone': '',
    'qr_at': 0,
    'qr_png': b'',
    'ready_at': 0,
    'error': '',
    'messages_seen': 0,
    'history_at': 0,            # when a history sync last arrived
    'history_added': 0,         # how many messages it brought in
    'auto_enabled': True,       # Settings > Auto reply kill switch, pushed by the app
    'ack_text': DEFAULT_ACK_TEXT,
}
CHATS = {}                      # jid -> {id, name, last, ts, unread}
MESSAGES = {}                   # jid -> deque of {id, ts, from_me, sender, text}
NAMES = {}                      # jid -> name learned from a pushname or a history sync

app = FastAPI(title='poweragent whatsapp bridge')
client = None


def note_error(text):
    """Remember the last failure for /status, and say it in the log.

    Keeping it only in STATE hid a stream of real errors: "database is locked" during a
    duplicate start, and a send whose row never landed, both looked like nothing at all.
    """
    with LOCK:
        STATE['error'] = str(text)[:400]
    print('whatsapp: error - %s' % str(text)[:400], file=sys.stderr, flush=True)


def chat_name(jid, push=''):
    raw = str(jid or '')
    user = raw.split('@')[0]
    # Our own account must not be named after whatever pushname the phone last sent: the
    # note-to-self conversation showed up as "@magicalmutation", which reads like a
    # stranger in the list, the ticker and the notifications. Read without LOCK - this is
    # called from remember(), which already holds it.
    me = str(STATE.get('me') or '').split('@')[0].split(':')[0]
    if me and user.split(':')[0] == me:
        return 'Yourself'
    if push:
        return push
    if raw.endswith('@g.us'):
        return 'group ' + user
    if raw.endswith('@broadcast'):
        return 'broadcast'
    if raw.endswith('@newsletter'):
        return 'newsletter ' + user
    return user


def normalize_ts(ts):
    """WhatsApp hands some events a timestamp in seconds and others in milliseconds.
    Alex's message arrived as 1795207575000, which sorted every other conversation
    below it as if it came from the year 58,000 - the inbox looked stalled because the
    one new message was filed beyond the end of the list."""
    try:
        v = float(ts or 0)
    except Exception:
        return 0.0
    if v > 1e12:          # milliseconds
        v /= 1000.0
    if v > 1e11:          # microseconds, just in case
        v /= 1000000.0
    return v


def remember(chat, name, text, ts, from_me, sender='', mid='', mention_me=False, raw=None, media=None):
    key = resolve_lid(str(chat))
    ts = normalize_ts(ts)
    if ts <= 0:
        ts = time.time()
    with LOCK:
        MESSAGES.setdefault(key, deque(maxlen=400)).append({
            'id': mid or ('%s-%s' % (int(ts * 1000), STATE['messages_seen'])),
            'mid': mid, 'mention_me': bool(mention_me), 'media': media,
            'ts': ts, 'from_me': bool(from_me), 'sender': sender, 'text': text,
        })
        STATE['messages_seen'] += 1
        c = CHATS.get(key) or {'id': key, 'name': chat_name(key), 'unread': 0,
                               'llm': 0, 'reply': 'off'}
        if name:
            NAMES[key] = name
        c['name'] = (name or c.get('name') or NAMES.get(key) or NAMES.get(resolve_lid(key))
                     or chat_name(key))
        c['last'] = text
        c['ts'] = ts
        if not from_me:
            c['unread'] = int(c.get('unread') or 0) + 1
        CHATS[key] = c
        snapshot = dict(c)
    try:
        save_message(key, mid, ts, from_me, sender, text, mention_me, raw, media)
        save_chat(snapshot)
    except Exception as exc:
        note_error('db: %s' % exc)


def mentions_me(e2e, me_user):
    """True when a group message names this account: either an @mention in the message
    context, or the literal '@<number>' in the text. Auto-reply policies hang off this -
    '@me only' means exactly this test, not 'the word me appeared'."""
    if not me_user:
        return False
    try:
        for attr in ('extendedTextMessage', 'imageMessage', 'videoMessage', 'documentMessage'):
            part = getattr(e2e, attr, None)
            if part is None:
                continue
            ctx = getattr(part, 'contextInfo', None)
            if ctx is None:
                continue
            for j in list(getattr(ctx, 'mentionedJID', []) or []):
                if me_user in str(j):
                    return True
    except Exception:
        pass
    try:
        if me_user and ('@' + me_user) in str(text_of_inner(e2e)):
            return True
    except Exception:
        pass
    return False


def jid_str(obj):
    """A JID is a protobuf message, not a string. str() on it prints a struct dump
    ('User: "4479..." Device: 0 ...'), which is how a phone number became a 70-character
    "name" the first time round. Read the parts instead."""
    if obj is None:
        return ''
    if isinstance(obj, str):
        return obj
    user = str(getattr(obj, 'User', '') or '')
    server = str(getattr(obj, 'Server', '') or '')
    if user and server:
        return user + '@' + server
    if user:
        return user
    return str(obj).split('\n')[0].strip()


def rename(chat, name):
    """Keep a name wherever it applies. The same person can reach us as @lid (their
    privacy id) and as @s.whatsapp.net; a name learned from either belongs on both."""
    if not chat or not name:
        return
    user = chat.split('@')[0].split(':')[0]
    # Never rename our own account from a pushname: it is the note-to-self conversation.
    # No LOCK here either - remember() may already hold it.
    me = str(STATE.get('me') or '').split('@')[0].split(':')[0]
    if me and user == me:
        name = 'Yourself'
    touched = []
    family = {chat, resolve_lid(chat)}
    with LOCK:
        for other in list(CHATS.keys()) + list(family):
            if other.split('@')[0].split(':')[0] == user or other in family:
                NAMES[other] = name
                c = CHATS.get(other)
                if c is not None:
                    c['name'] = name
                    touched.append(dict(c))
        NAMES[chat] = name
    for c in touched:
        try:
            save_chat(c)
        except Exception as exc:
            note_error('db: %s' % exc)


def _field(message, name):
    """A protobuf message field is never None: reading it returns an empty message, so
    `if m.imageMessage:` is true for every message. Ask HasField instead, or every text
    becomes '[image]'."""
    try:
        if message.HasField(name):
            return getattr(message, name)
    except Exception:
        pass
    return None


def unwrap(m):
    """Read through the wrappers around a real message.

    Disappearing messages, view-once and captioned documents put the content inside
    another message; four levels covers every combination WhatsApp sends in practice.
    """
    for _ in range(4):
        inner = None
        for wrapper in ('ephemeralMessage', 'viewOnceMessage', 'viewOnceMessageV2',
                        'documentWithCaptionMessage', 'editedMessage', 'deviceSentMessage'):
            w = _field(m, wrapper)
            if w is None:
                continue
            inner = _field(w, 'message')
            if inner is not None:
                break
        if inner is None:
            break
        m = inner
    return m


def media_of(m):
    """(kind, suffix) when the message carries a downloadable file, else (None, '').

    The suffix is taken from the mime type, not invented: WhatsApp sends JPEG/WebP for
    photos, OGG/Opus for voice notes, and anything at all as a document.
    """
    m = unwrap(m)
    try:
        img = _field(m, 'imageMessage')
        if img is not None:
            return 'image', suffix_for(getattr(img, 'mimetype', '') or 'image/jpeg')
        vid = _field(m, 'videoMessage')
        if vid is not None:
            return 'video', suffix_for(getattr(vid, 'mimetype', '') or 'video/mp4')
        ptv = _field(m, 'ptvMessage')
        if ptv is not None:
            return 'video', '.mp4'
        aud = _field(m, 'audioMessage')
        if aud is not None:
            return 'audio', suffix_for(getattr(aud, 'mimetype', '') or 'audio/ogg')
        doc = _field(m, 'documentMessage')
        if doc is not None:
            name = str(getattr(doc, 'fileName', '') or '')
            return 'document', safe_ext(name) or suffix_for(getattr(doc, 'mimetype', '') or '')
        sticker = _field(m, 'stickerMessage')
        if sticker is not None:
            return 'sticker', suffix_for(getattr(sticker, 'mimetype', '') or 'image/webp')
    except Exception:
        pass
    return None, ''


MIME_SUFFIX = {
    'image/jpeg': '.jpg', 'image/jpg': '.jpg', 'image/png': '.png', 'image/webp': '.webp',
    'image/gif': '.gif', 'video/mp4': '.mp4', 'audio/ogg': '.ogg', 'audio/ogg; codecs=opus': '.ogg',
    'audio/opus': '.ogg', 'audio/mp4': '.m4a', 'audio/mpeg': '.mp3', 'audio/wav': '.wav',
    'application/pdf': '.pdf', 'text/plain': '.txt',
}


def suffix_for(mime):
    mime = (mime or '').split(';')[0].strip().lower()
    return MIME_SUFFIX.get(mime, '')


def safe_ext(name):
    ext = os.path.splitext(str(name or ''))[1].lower()
    return ext if ext and len(ext) <= 6 and re.match(r'^\.[a-z0-9]+$', ext) else ''


def text_of_inner(m):
    # The same E2E message shape arrives both live (ev.Message) and inside a history
    # sync (WebMessageInfo.message), so one reader serves both.
    try:
        if not m:
            return '[unsupported message]'
        m = unwrap(m)
        if m.conversation:
            return str(m.conversation)
        ext = _field(m, 'extendedTextMessage')
        if ext is not None and ext.text:
            return str(ext.text)
        img = _field(m, 'imageMessage')
        if img is not None:
            return '[image] ' + str(img.caption or '')
        vid = _field(m, 'videoMessage')
        if vid is not None:
            return '[video] ' + str(vid.caption or '')
        if _field(m, 'audioMessage') is not None:
            return '[voice note]'
        doc = _field(m, 'documentMessage')
        if doc is not None:
            cap = str(doc.caption or '').strip()
            return '[document] ' + str(doc.fileName or '') + ((': ' + cap) if cap else '')
        if _field(m, 'stickerMessage') is not None:
            return '[sticker]'
        if _field(m, 'locationMessage') is not None:
            return '[location]'
        if _field(m, 'contactMessage') is not None:
            return '[contact]'
        album = _field(m, 'albumMessage')
        if album is not None:
            n = int(album.expectedImageCount or 0) + int(album.expectedVideoCount or 0)
            return '[album] ' + (str(n) + ' item' + ('s' if n != 1 else '')) if n else '[album]'
        poll = _field(m, 'pollCreationMessage')
        if poll is not None:
            return '[poll] ' + str(poll.name or '')
        poll2 = _field(m, 'pollCreationMessageV3')
        if poll2 is not None:
            return '[poll] ' + str(poll2.name or '')
        reaction = _field(m, 'reactionMessage')
        if reaction is not None:
            return '[reaction] ' + str(reaction.text or '')
        live = _field(m, 'liveLocationMessage')
        if live is not None:
            return '[live location]'
        # Not a decode failure: these are real message types with their own shape - a
        # business template, a button/carousel card, an album child, or the phone's own
        # "this message is not available" marker. Labelling them keeps the inbox
        # readable and stops them looking like a parser bug.
        child = _field(m, 'associatedChildMessage')
        if child is not None:
            return text_of_inner(child.message)
        tpl = _field(m, 'templateMessage')
        if tpl is not None:
            label = ''
            for part in ('hydratedFourRowTemplate', 'fourRowTemplate', 'hydratedTemplate'):
                p = _field(tpl, part)
                if p is None:
                    continue
                for attr in ('title', 'hydratedContentText', 'content'):
                    v = str(getattr(p, attr, '') or '').strip()
                    if v:
                        label = v
                        break
                if label:
                    break
            return ('[template] ' + label) if label else '[template]'
        inter = _field(m, 'interactiveMessage')
        if inter is not None:
            body = _field(inter, 'body')
            label = str(getattr(body, 'text', '') or '').strip() if body is not None else ''
            return ('[interactive] ' + label) if label else '[interactive]'
        buttons = _field(m, 'buttonsMessage')
        if buttons is not None:
            label = str(buttons.contentText or buttons.text or '').strip()
            return ('[buttons] ' + label) if label else '[buttons]'
        lists = _field(m, 'listMessage')
        if lists is not None:
            label = str(lists.title or lists.description or '').strip()
            return ('[list] ' + label) if label else '[list]'
        reply = _field(m, 'buttonsResponseMessage')
        if reply is not None:
            label = str(reply.selectedDisplayText or '').strip()
            return ('[button reply] ' + label) if label else '[button reply]'
        list_reply = _field(m, 'listResponseMessage')
        if list_reply is not None:
            label = str(list_reply.title or '').strip()
            return ('[list reply] ' + label) if label else '[list reply]'
        event = _field(m, 'eventMessage')
        if event is not None:
            label = str(event.name or '').strip()
            return ('[event] ' + label) if label else '[event]'
        snapshot = _field(m, 'pollResultSnapshotMessage')
        if snapshot is not None:
            label = str(snapshot.name or '').strip()
            return ('[poll result] ' + label) if label else '[poll result]'
        call = _field(m, 'scheduledCallCreationMessage')
        if call is not None:
            label = str(call.title or '').strip()
            return ('[scheduled call] ' + label) if label else '[scheduled call]'
        if _field(m, 'placeholderMessage') is not None:
            return '[unavailable message]'
        invite = _field(m, 'groupInviteMessage')
        if invite is not None:
            label = str(invite.groupName or invite.caption or '').strip()
            return ('[group invite] ' + label) if label else '[group invite]'
        if _field(m, 'ptvMessage') is not None:
            return '[video note]'
        product = _field(m, 'productMessage')
        if product is not None:
            label = ''
            p = _field(product, 'product')
            if p is not None:
                label = str(getattr(p, 'title', '') or '').strip()
            return ('[product] ' + label) if label else '[product]'
        order = _field(m, 'orderMessage')
        if order is not None:
            label = str(order.orderTitle or order.message or '').strip()
            return ('[order] ' + label) if label else '[order]'
        if _field(m, 'stickerPackMessage') is not None:
            return '[sticker pack]'
        if _field(m, 'protocolMessage') is not None:
            # Key changes and history notifications, not something a person sent.
            return '[protocol]'
    except Exception:
        pass
    try:
        fields = []
        for f, v in m.ListFields():
            try:
                if v.ByteSize() > 0:
                    fields.append(f.name)
            except Exception:
                pass
        # This used to print for every undecoded row on every repair pass - thousands
        # of identical lines into the bridge log, which is exactly where a real startup
        # failure then goes to hide. WA_DEBUG brings it back for a single run.
        if os.environ.get('WA_DEBUG'):
            print('whatsapp: undecoded message carries %s' % (fields or ['nothing']), flush=True)
    except Exception:
        pass
    return '[unsupported message]'


def text_of(message):
    """Read the body from either shape the client hands us.

    A live event is a Neonize_pb2.Message envelope whose `Message` field is the E2E
    message; `ev.Message` has already unwrapped it. Unwrapping unconditionally read one
    level too deep and every *live* message became "[unsupported message]" - history
    sync decoded fine because it uses text_of_inner directly, which is why the inbox
    filled up with placeholders while the archive looked healthy. Accept both, so the
    caller's choice of ev or ev.Message cannot break it again.
    """
    try:
        inner = _field(message, 'Message')
        return text_of_inner(inner if inner is not None else message)
    except Exception as exc:
        print('whatsapp: message read failed (%s): %s' % (type(message).__name__, exc), flush=True)
        return '[unsupported message]'


HISTORY_DIR = os.path.abspath(os.path.join(HERE, '..', '..', 'jobs', 'whatsapp-history'))

MEDIA_DIR = os.path.abspath(os.path.join(HERE, '..', '..', 'workspace', 'media', 'whatsapp'))
MEDIA_QUEUE = queue.Queue(maxsize=200)     # (chat, mid, rel, event bytes) waiting to download
TRANSCRIBE = True                          # --no-transcribe, or wa.transcribe off in Settings


def media_rel(chat, mid, suffix):
    """Where a message's file lives, relative to MEDIA_DIR.

    The file is named after the message id, so downloading the same message twice cannot
    create a second copy, and the folder is the chat's own id, so one conversation's
    files can be cleared by hand when they grow.
    """
    chat_dir = re.sub(r'[^0-9A-Za-z_.-]+', '_', str(chat).split('@')[0])[:40] or 'chat'
    stem = re.sub(r'[^0-9A-Za-z_.-]+', '_', str(mid or ''))[:80] or ('t%d' % int(time.time()))
    return os.path.join(chat_dir, stem + (suffix or ''))


def media_path(rel):
    """Absolute path for a stored relative path, refusing anything outside MEDIA_DIR."""
    full = os.path.abspath(os.path.join(MEDIA_DIR, rel or ''))
    if not rel or not full.startswith(MEDIA_DIR + os.sep):
        return ''
    return full


def download_media(chat, mid, rel, blob):
    """Fetch one message's file to disk. Runs on the media thread, never on the event loop.

    neonize's download_any takes the *event* envelope, not the E2E message inside it, which
    is the same one-level trap that broke text decoding - so the bytes queued here are the
    whole event and are re-parsed before the call.
    """
    dest = media_path(rel)
    if not dest or os.path.exists(dest):
        return rel
    try:
        if client is None:
            return ''
        from neonize.proto.Neonize_pb2 import Message as Envelope
        env = Envelope.FromString(blob)
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        client.download_any(env, path=dest)
        if os.path.exists(dest):
            print('whatsapp: media saved %s (%d bytes)'
                  % (rel, os.path.getsize(dest)), flush=True)
            if rel.lower().endswith(('.ogg', '.opus', '.m4a', '.mp3', '.wav', '.aac')):
                # Transcription belongs here: the file is on disk and the message row
                # already exists, so the text is corrected in place and the page and the
                # agent see words instead of "[voice note]".
                apply_transcript(chat, mid, transcribe(dest))
            return rel
    except Exception as exc:
        note_error('media %s: %s' % (mid, str(exc)[:200]))
    try:
        if os.path.exists(dest):
            os.remove(dest)
    except OSError:
        pass
    return ''


def media_worker():
    while True:
        job = MEDIA_QUEUE.get()
        try:
            if job:
                download_media(*job)
        except Exception as exc:
            note_error('media worker: %s' % exc)
        finally:
            MEDIA_QUEUE.task_done()


WHISPER = {'model': None, 'missing': False}     # lazily loaded; one per process


def _patch_av_open():
    """faster-whisper calls av.open(..., metadata_errors='ignore'); PyAV 19 no longer takes
    that argument, so decoding dies with "open() got an unexpected keyword argument".
    Dropping it restores the strict default, which is fine for ordinary OGG/Opus notes and
    much better than pinning an old PyAV that has no wheel for this Python."""
    try:
        import av
        if getattr(av.open, '_wa_compat', False):
            return
        original = av.open

        def _open(file, *args, **kwargs):
            kwargs.pop('metadata_errors', None)
            return original(file, *args, **kwargs)

        _open._wa_compat = True
        av.open = _open
    except Exception:
        pass


def transcribe(path):
    """Local transcript for a voice note, or '' when that is not available.

    faster-whisper is used because it decodes OGG/Opus itself (PyAV bundles FFmpeg), so
    the bridge needs no external binary and no cloud call. The model is fetched once into
    workspace/models/whisper, which is git-ignored: a 141 MB file must not travel in the
    repository or the package.
    """
    if not TRANSCRIBE:
        return ''
    if WHISPER['missing']:
        return ''
    _patch_av_open()
    try:
        from faster_whisper import WhisperModel
    except Exception:
        WHISPER['missing'] = True
        print('whatsapp: transcription is off - faster-whisper is not installed in the bridge '
              'venv (pip install faster-whisper)', flush=True)
        return ''
    try:
        if WHISPER['model'] is None:
            model_dir = os.path.join(os.path.dirname(DB_PATH), '..', 'workspace', 'models', 'whisper')
            model_dir = os.path.abspath(model_dir)
            os.makedirs(model_dir, exist_ok=True)
            WHISPER['model'] = WhisperModel('base.en', device='cpu', compute_type='int8',
                                            cpu_threads=8, num_workers=1,
                                            download_root=model_dir)
            print('whatsapp: whisper base.en loaded from %s' % model_dir, flush=True)
        segments, _info = WHISPER['model'].transcribe(path, beam_size=1, vad_filter=True,
                                                      condition_on_previous_text=False)
        text = ' '.join(s.text.strip() for s in segments).strip()
        return text
    except Exception as exc:
        note_error('transcribe: %s' % str(exc)[:200])
        return ''


def apply_transcript(chat, mid, text):
    """Put a transcript where the label was, in the database and in the hot copy."""
    if not text:
        return
    value = '[voice note] ' + text
    conn = db()
    try:
        conn.execute('UPDATE messages SET text = ? WHERE chat = ? AND mid = ?', (value, chat, mid))
        conn.commit()
    except Exception as exc:
        note_error('transcript db: %s' % exc)
    finally:
        conn.close()
    with LOCK:
        for m in MESSAGES.get(chat) or ():
            if m.get('mid') == mid:
                m['text'] = value
        c = CHATS.get(chat)
        if c and c.get('ts') and any(m.get('mid') == mid for m in (MESSAGES.get(chat) or ())):
            newest = max((m for m in (MESSAGES.get(chat) or ()) if m.get('ts')),
                         key=lambda m: m['ts'], default=None)
            if newest and (newest.get('mid') == mid):
                c['last'] = value
                save_chat(dict(c))


def queue_media(chat, mid, rel, blob):
    try:
        MEDIA_QUEUE.put_nowait((chat, mid, rel, blob))
        return True
    except queue.Full:
        note_error('media queue full - not downloading %s' % mid)
        return False


def save_history_chunk(sync):
    """Write the chunk to disk before parsing it. The phone sends an archive once per
    link; if the parser has a bug, the data is gone - which is exactly what happened on
    2026-11-20, when a TypeError dropped 242 push names and every conversation. A few
    hundred KB per chunk is cheap insurance, and apply_pending_history replays them."""
    try:
        os.makedirs(HISTORY_DIR, exist_ok=True)
        name = 'sync-%d-%d.bin' % (int(time.time() * 1000), int(getattr(sync, 'chunkOrder', 0) or 0))
        path = os.path.join(HISTORY_DIR, name)
        with open(path, 'wb') as f:
            f.write(sync.SerializeToString() if hasattr(sync, 'SerializeToString') else bytes(sync))
        # Keep the folder bounded: the last 40 chunks are enough to replay a link.
        files = sorted(f for f in os.listdir(HISTORY_DIR) if f.endswith('.bin'))
        for old in files[:-40]:
            try:
                os.remove(os.path.join(HISTORY_DIR, old))
            except OSError:
                pass
        return path
    except Exception as exc:
        note_error('history archive: %s' % exc)
        return ''


def apply_pending_history():
    """Replay chunks that were saved but never applied (a crash, a bad parser, a
    restart in the middle of a link). Applied chunks are renamed to .done."""
    if not os.path.isdir(HISTORY_DIR):
        return 0
    n = 0
    for name in sorted(os.listdir(HISTORY_DIR)):
        if not name.endswith('.bin'):
            continue
        path = os.path.join(HISTORY_DIR, name)
        try:
            with open(path, 'rb') as f:
                data = f.read()
            apply_history(data)
            os.replace(path, path[:-4] + '.done')
            n += 1
        except Exception as exc:
            note_error('history replay %s: %s' % (name, exc))
    if n:
        print('whatsapp: replayed %d saved history chunk(s)' % n, flush=True)
    return n


def apply_history(payload):
    """A history sync is the phone handing over its archive: conversations, the names
    behind them, and the most recent messages in each. neonize 0.12 hands the event an
    already-parsed HistorySync; older shapes carry the raw bytes, so take both rather
    than assuming one and losing the whole archive to a TypeError."""
    from neonize.proto.waHistorySync.WAWebProtobufsHistorySync_pb2 import HistorySync

    if isinstance(payload, (bytes, bytearray)):
        sync = HistorySync.FromString(bytes(payload))
    else:
        sync = payload

    # Names first: a conversation often has none of its own, and the pushname list is
    # the only place a person's display name comes from (WhatsApp does not share the
    # phone's address book with a linked device).
    for p in sync.pushnames:
        name = str(getattr(p, 'pushname', '') or '').strip()
        jid = jid_str(getattr(p, 'ID', None))
        if jid and name:
            rename(jid, name)

    added = 0
    for conv in sync.conversations:
        # A sync can address a person by their privacy id even though every other row
        # for them is filed under the number: resolve first, or the answer lands in a
        # second, invisible conversation and only appears after the next restart's
        # merge. That is why a per-chat sync could report "1 new message" and change
        # nothing.
        chat = resolve_lid(jid_str(getattr(conv, 'ID', None)))
        if not chat:
            continue
        # Status broadcasts and channel updates are not conversations.
        if chat.endswith('@broadcast') or chat.endswith('@newsletter'):
            continue
        name = (str(getattr(conv, 'name', '') or '').strip()
                or str(getattr(conv, 'displayName', '') or '').strip())
        if name:
            rename(chat, name)

        rows = []
        for h in conv.messages:
            info = h.message
            try:
                ts = float(info.messageTimestamp or 0)
            except Exception:
                ts = 0.0
            ts = normalize_ts(ts)
            if ts <= 0:
                continue
            key = info.key
            sender = jid_str(getattr(key, 'participant', None)) or chat
            mid = str(getattr(key, 'ID', '') or '')
            rows.append((ts, bool(key.fromMe), sender, text_of_inner(info.message), mid))
        rows.sort(key=lambda r: r[0])

        unread = int(getattr(conv, 'unreadCount', 0) or 0)
        new_rows = []
        with LOCK:
            msgs = MESSAGES.setdefault(chat, deque(maxlen=400))
            # Identify a message by its id, not its timestamp. Two different messages in
            # one second are common - a bot's reply and yours, or two lines sent quickly -
            # and keying on the second threw one of them away: 1,578 of the 12,143
            # messages in the archived syncs were missing for exactly this reason
            # (2026-11-21). Timestamps are only a fallback for rows that carry no id.
            seen_mid = {m['mid'] for m in msgs if m.get('mid')}
            seen_ts = {round(m['ts'], 3) for m in msgs if not m.get('mid')}
            for ts, from_me, sender, text, mid in rows:
                known = (mid in seen_mid) if mid else (round(ts, 3) in seen_ts)
                if known:
                    # Not new, but it may carry the body we never decoded: a message
                    # stored as "[unsupported message]" is upgraded in place when a
                    # later history sync hands us the same id with real text.
                    if mid and text and not str(text).startswith('[unsupported'):
                        try:
                            save_message(chat, mid, ts, from_me, sender, text)
                        except Exception:
                            pass
                    continue
                msgs.append({'id': mid or ('%s-%s' % (int(ts * 1000), STATE['messages_seen'])),
                             'mid': mid,
                             'ts': ts, 'from_me': from_me, 'sender': sender, 'text': text})
                STATE['messages_seen'] += 1
                if mid:
                    seen_mid.add(mid)
                else:
                    seen_ts.add(round(ts, 3))
                added += 1
                new_rows.append((ts, from_me, sender, text, mid))
            c = CHATS.get(chat) or {'id': chat, 'name': chat_name(chat), 'unread': 0}
            if name:
                c['name'] = name
            elif c.get('name') in ('', None):
                c['name'] = NAMES.get(chat) or chat_name(chat)
            # The sync's unread count is the truth as the phone sees it; a live message
            # after this point only adds to it.
            c['unread'] = max(int(c.get('unread') or 0), unread)
            if rows:
                last_ts, _me, _s, last_text, _mid = rows[-1]
                if not c.get('ts') or last_ts >= float(c.get('ts') or 0):
                    c['last'] = last_text
                    c['ts'] = last_ts
            CHATS[chat] = c
            snapshot = dict(c)

        try:
            for ts, from_me, sender, text, mid in new_rows:
                save_message(chat, mid, ts, from_me, sender, text)
            save_chat(snapshot)
        except Exception as exc:
            note_error('db: %s' % exc)

    with LOCK:
        STATE['history_at'] = time.time()
        STATE['history_added'] = int(STATE.get('history_added') or 0) + added
    # What the answer actually covered, per conversation: the only way to tell "the
    # phone ignored the anchor" from "we already had that window".
    try:
        parts = []
        for c in sync.conversations:
            msgs = list(c.messages)
            if not msgs:
                continue
            lo = normalize_ts(float(min(m.message.messageTimestamp for m in msgs) or 0))
            hi = normalize_ts(float(max(m.message.messageTimestamp for m in msgs) or 0))
            parts.append('%s %s..%s (%d msg)'
                         % (jid_str(c.ID), time.strftime('%d %b %H:%M', time.localtime(lo)),
                            time.strftime('%d %b %H:%M', time.localtime(hi)), len(msgs)))
        print('whatsapp: history sync type=%d progress=%d chunk=%d %s'
              % (int(getattr(sync, 'syncType', 0) or 0), int(getattr(sync, 'progress', 0) or 0),
                 int(getattr(sync, 'chunkOrder', 0) or 0), ' | '.join(parts)), flush=True)
    except Exception:
        pass
    print('whatsapp: history sync - %d conversation(s), %d new message(s)'
          % (len(sync.conversations), added), flush=True)
    return added


def repair_messages():
    """Re-read the archive and the kept bytes, and restore what should be there.

    Three jobs, none of which needs the phone:
      1. A row whose body failed to decode has its protobuf in `raw`; decode it again.
      2. The chunks the phone sent are still on disk; replay them so a parser fix
         applies to the archive, not just to future messages.
      3. A message the archive has and the database does not is *inserted*. That is how
         the 1,578 messages lost to timestamp-keyed deduplication before 2026-11-21 came
         back: they were never missing from the phone's copy, only from ours.
    """
    from neonize.proto.waE2E.WAWebProtobufsE2E_pb2 import Message as E2EMessage
    from neonize.proto.waHistorySync.WAWebProtobufsHistorySync_pb2 import HistorySync

    upgrades = []                 # (chat, mid, text) so the hot copy is fixed too
    inserted = []                 # (chat, mid, ts, from_me, sender, text)
    scanned = 0
    conn = db()
    try:
        # 1. Rows that failed and kept their bytes.
        for row in conn.execute("SELECT rowid AS rid, chat, mid, raw FROM messages "
                                "WHERE text LIKE '[unsupported%' AND raw IS NOT NULL").fetchall():
            scanned += 1
            try:
                text = text_of_inner(E2EMessage.FromString(bytes(row['raw'])))
            except Exception:
                continue
            if text and not text.startswith('[unsupported'):
                conn.execute('UPDATE messages SET text = ?, raw = NULL WHERE rowid = ?',
                             (text, row['rid']))
                upgrades.append((row['chat'], row['mid'], text))

        # 2 + 3. The archive the phone handed over, replayed against the database.
        if os.path.isdir(HISTORY_DIR):
            for name in sorted(os.listdir(HISTORY_DIR)):
                if not (name.endswith('.bin') or name.endswith('.done')):
                    continue
                try:
                    with open(os.path.join(HISTORY_DIR, name), 'rb') as f:
                        sync = HistorySync.FromString(f.read())
                except Exception:
                    continue
                for conv in sync.conversations:
                    chat = resolve_lid(jid_str(getattr(conv, 'ID', None)))
                    if not chat:
                        continue
                    for h in conv.messages:
                        info = h.message
                        mid = str(getattr(info.key, 'ID', '') or '')
                        if not mid:
                            continue
                        scanned += 1
                        text = text_of_inner(info.message)
                        if not text or text.startswith('[unsupported'):
                            continue
                        cur = conn.execute(
                            "UPDATE messages SET text = ?, raw = NULL WHERE chat = ? AND mid = ? "
                            "AND (text IS NULL OR text = '' OR text LIKE '[unsupported%')",
                            (text, chat, mid))
                        if cur.rowcount:
                            upgrades.append((chat, mid, text))
                            continue
                        have = conn.execute('SELECT 1 FROM messages WHERE chat = ? AND mid = ?',
                                            (chat, mid)).fetchone()
                        if have:
                            continue
                        try:
                            ts = normalize_ts(float(info.messageTimestamp or 0))
                        except Exception:
                            ts = 0.0
                        if ts <= 0:
                            continue
                        sender = jid_str(getattr(info.key, 'participant', None)) or chat
                        conn.execute(
                            'INSERT OR IGNORE INTO messages '
                            '(chat, mid, ts, from_me, sender, text, mention_me, raw) '
                            'VALUES (?, ?, ?, ?, ?, ?, 0, NULL)',
                            (chat, mid, ts, 1 if info.key.fromMe else 0, sender, text))
                        inserted.append((chat, mid, ts, bool(info.key.fromMe), sender, text))
                        # The conversation must exist in the list, or a restored message
                        # would be visible only by opening a chat that is not there.
                        try:
                            conn.execute(
                                'INSERT INTO chats (id, name, last, ts, unread) '
                                'VALUES (?, ?, ?, ?, 0) ON CONFLICT(id) DO NOTHING',
                                (chat, chat_name(chat), text, ts))
                        except Exception:
                            pass
        conn.commit()
    finally:
        conn.close()

    if upgrades or inserted:
        with LOCK:
            for chat, mid, text in upgrades:
                for m in MESSAGES.get(chat) or ():
                    if mid and m.get('mid') == mid:
                        m['text'] = text
            for chat, mid, ts, from_me, sender, text in inserted:
                deque_ = MESSAGES.get(chat)
                if deque_ is None:
                    deque_ = MESSAGES.setdefault(chat, deque(maxlen=400))
                if any(m.get('mid') == mid for m in deque_):
                    continue
                deque_.append({'id': mid, 'mid': mid, 'ts': ts, 'from_me': from_me,
                               'sender': sender, 'text': text})
                c = CHATS.get(chat)
                if c is None:
                    c = {'id': chat, 'name': chat_name(chat), 'last': text, 'ts': ts,
                         'unread': 0, 'llm': 0, 'reply': 'off'}
                    CHATS[chat] = c
                if ts >= float(c.get('ts') or 0):
                    c['last'] = text
                    c['ts'] = ts
                    save_chat(dict(c))
            for chat, mid, text in upgrades:
                c = CHATS.get(chat)
                if c and str(c.get('last') or '').startswith('[unsupported'):
                    newest = max((m for m in (MESSAGES.get(chat) or ()) if m.get('ts')),
                                 key=lambda m: m['ts'], default=None)
                    if newest:
                        c['last'] = newest['text']
                        save_chat(dict(c))
    print('whatsapp: repair - %d candidate(s) re-read, %d upgraded, %d restored'
          % (scanned, len(upgrades), len(inserted)), flush=True)
    return {'scanned': scanned, 'upgraded': len(upgrades), 'restored': len(inserted)}


MERGE_MARKER = os.path.join(os.path.dirname(DB_PATH), 'whatsapp-merge-pending.json')


def backup_db(tag='pre-relink'):
    """Copy the database before an unlink.

    Unlinking wipes the archive on purpose - it belongs to the account being removed -
    and the phone only re-sends what it chooses to. A copy is what lets a re-pair *add*
    to the history instead of replacing it.
    """
    os.makedirs(os.path.dirname(DB_PATH), exist_ok=True)
    path = os.path.join(os.path.dirname(DB_PATH),
                        'whatsapp-%s-%d.db' % (tag, int(time.time())))
    src = sqlite3.connect(DB_PATH, timeout=10)
    try:
        dst = sqlite3.connect(path)
        try:
            src.backup(dst)
        finally:
            dst.close()
    finally:
        src.close()
    return path


def merge_backup(path):
    """Fold a pre-relink copy back into the live database.

    The message id is the identity, so INSERT OR IGNORE is the whole merge: nothing is
    overwritten and nothing doubles. Rows written by the old parser (a placeholder, a
    wrong label) stay as they are - repair re-reads those from the archive afterwards.
    """
    if not path or not os.path.exists(path):
        return {'merged': 0, 'chats': 0, 'path': '', 'note': 'no backup to merge'}
    conn = db()
    merged = chats = contacts = 0
    try:
        conn.execute('ATTACH DATABASE ? AS old', (path,))
        cols = {r[1] for r in conn.execute('PRAGMA old.table_info(messages)')}
        raw = 'raw' if 'raw' in cols else 'NULL'
        merged = conn.execute(
            'INSERT OR IGNORE INTO messages '
            '(chat, mid, ts, from_me, sender, text, mention_me, raw) '
            'SELECT chat, mid, ts, from_me, sender, text, coalesce(mention_me, 0), %s '
            'FROM old.messages' % raw).rowcount
        chats = conn.execute(
            "INSERT OR IGNORE INTO chats (id, name, last, ts, unread, llm, reply) "
            "SELECT id, name, last, ts, unread, coalesce(llm, 0), coalesce(reply, 'off') "
            "FROM old.chats").rowcount
        try:
            contacts = conn.execute(
                'INSERT OR IGNORE INTO contacts (jid, name, push_name, phone) '
                'SELECT jid, name, push_name, phone FROM old.contacts').rowcount
        except Exception:
            contacts = 0
        conn.execute('DETACH DATABASE old')
        conn.commit()
    finally:
        conn.close()
    print('whatsapp: merged %d message(s), %d chat(s), %d contact(s) from %s'
          % (merged, chats, contacts, os.path.basename(path)), flush=True)
    return {'merged': merged, 'chats': chats, 'contacts': contacts,
            'path': os.path.basename(path)}


def get_meta(key, default=''):
    """One fact about this archive. `account` is which phone it belongs to."""
    try:
        conn = db()
        try:
            row = conn.execute('SELECT value FROM meta WHERE key = ?', (key,)).fetchone()
            return str(row['value']) if row and row['value'] else default
        finally:
            conn.close()
    except Exception:
        return default


def set_meta(key, value):
    try:
        conn = db()
        try:
            conn.execute("INSERT INTO meta (key, value) VALUES (?, ?) "
                         "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                         (key, str(value or '')))
            conn.commit()
            return True
        finally:
            conn.close()
    except Exception as exc:
        note_error('meta %s: %s' % (key, exc))
        return False


def drop_merge_marker():
    try:
        if os.path.exists(MERGE_MARKER):
            os.remove(MERGE_MARKER)
    except OSError as exc:
        note_error('merge marker: %s' % exc)


def wipe_archive(tag='forget', keep_copy=True):
    """Empty the live tables and the in-memory caches.

    A different phone is a different account, so its page must not open on the
    previous phone's conversations. `keep_copy` writes the rows aside first - an
    account change is not a reason to destroy history, only to stop showing it.

    The history archive goes aside too. It is not history for its own sake: every
    `.bin`/`.done` chunk is replayed into the database by the repair pass, so leaving
    it would restore the previous account's messages after the wipe.
    """
    path = ''
    if keep_copy:
        try:
            path = backup_db(tag)
        except Exception as exc:
            note_error('backup %s: %s' % (tag, exc))
    conn = db()
    try:
        for table in ('messages', 'chats', 'contacts', 'drafts'):
            conn.execute('DELETE FROM %s' % table)
        conn.commit()
    except Exception as exc:
        note_error('wipe %s: %s' % (tag, exc))
    finally:
        conn.close()
    with LOCK:
        CHATS.clear()
        MESSAGES.clear()
        NAMES.clear()
        CONTACTS.clear()
    try:
        if os.path.isdir(HISTORY_DIR) and os.listdir(HISTORY_DIR):
            aside = '%s-%s-%d' % (HISTORY_DIR, tag, int(time.time()))
            os.rename(HISTORY_DIR, aside)
            os.makedirs(HISTORY_DIR, exist_ok=True)
            print('whatsapp: history archive moved aside to %s' % os.path.basename(aside), flush=True)
    except Exception as exc:
        note_error('history aside: %s' % exc)
    return path


CONTACTS = {}                   # jid -> {jid, name, pushName, phone}, refreshed on demand
LID_TO_PN = {}                  # '1737...@lid' -> '4479...@s.whatsapp.net'
STORE_DB = os.path.join(SESSION_DIR, 'device')


def read_store_contacts():
    """whatsmeow keeps a real contact table in its own SQLite store, and the
    push-name sync fills it. neonize's ContactInfo can carry the same fields but is
    populated only for some entries, so read the store read-only: it is the only place
    the names actually are. The path is opened immutable because the bridge holds the
    database open."""
    out = {}
    if not os.path.exists(STORE_DB):
        return out
    uri = 'file:' + STORE_DB.replace('\\', '/') + '?mode=ro'
    conn = None
    try:
        conn = sqlite3.connect(uri, uri=True, timeout=8)
        conn.row_factory = sqlite3.Row
        rows = conn.execute(
            'SELECT their_jid, first_name, full_name, push_name, business_name, redacted_phone '
            'FROM whatsmeow_contacts').fetchall()
    except Exception as exc:
        note_error('contact store: %s' % exc)
        return out
    finally:
        if conn is not None:
            conn.close()

    for r in rows:
        raw = r['their_jid'] or ''
        if not raw:
            continue
        # '4479...:22@s.whatsapp.net' is the same person as '4479...@s.whatsapp.net'.
        jid = re.sub(r':\d+@', '@', raw)
        name = ''
        for attr in ('full_name', 'first_name', 'push_name', 'business_name'):
            v = str(r[attr] or '').strip()
            if v:
                name = v
                break
        out[jid] = {
            'jid': jid,
            'name': name,
            'pushName': str(r['push_name'] or '').strip(),
            'phone': str(r['redacted_phone'] or '').strip() or jid.split('@')[0].split(':')[0],
        }
    return out


def read_lid_map():
    """LIDs are the privacy ids a phone can talk to us as. whatsmeow keeps the mapping
    to the real number, and without it every @lid chat is a 15-digit stranger."""
    out = {}
    if not os.path.exists(STORE_DB):
        return out
    uri = 'file:' + STORE_DB.replace('\\', '/') + '?mode=ro'
    conn = None
    try:
        conn = sqlite3.connect(uri, uri=True, timeout=8)
        conn.row_factory = sqlite3.Row
        for r in conn.execute('SELECT lid, pn FROM whatsmeow_lid_map'):
            lid, pn = str(r['lid'] or ''), str(r['pn'] or '')
            if lid and pn:
                out[lid + '@lid'] = pn + '@s.whatsapp.net'
    except Exception as exc:
        note_error('lid map: %s' % exc)
    finally:
        if conn is not None:
            conn.close()
    return out


def resolve_lid(jid):
    return LID_TO_PN.get(jid, jid)


def cache_contacts():
    """The address book the protocol actually gives us: the contact store (numbers),
    plus every name learned from a pushname or a chat. WhatsApp does not hand a linked
    device the phone's own address book, so a number with no name here has simply never
    messaged this account - that is a fact about the protocol, not a bug to fix."""
    rows = {}
    store = read_store_contacts()
    if store:
        rows.update(store)
    if client is not None:
        try:
            for c in (client.contact.get_all_contacts() or []):
                jid = jid_str(getattr(c, 'JID', None))
                if not jid:
                    continue
                name = ''
                for attr in ('FullName', 'FirstName', 'PushName', 'BusinessName'):
                    v = str(getattr(c, attr, '') or '').strip()
                    if v:
                        name = v
                        break
                r = rows.get(jid) or {
                    'jid': jid,
                    'name': '',
                    'pushName': '',
                    'phone': jid.split('@')[0].split(':')[0],
                }
                if name and not r.get('name'):
                    r['name'] = name
                rows[jid] = r
        except Exception as exc:
            note_error('contacts: %s' % exc)

    lids = read_lid_map()
    with LOCK:
        LID_TO_PN.clear()
        LID_TO_PN.update(lids)
        # A name learned for the number belongs to its LID too.
        for lid, pn in lids.items():
            src = rows.get(pn)
            if src and src.get('name'):
                rows[lid] = {'jid': lid, 'name': src['name'], 'pushName': src.get('pushName') or '',
                             'phone': src.get('phone') or pn.split('@')[0]}
        for jid, name in NAMES.items():
            r = rows.get(jid)
            if r is None:
                r = {'jid': jid, 'name': '', 'pushName': '', 'phone': jid.split('@')[0].split(':')[0]}
                rows[jid] = r
            if name:
                r['name'] = name
        changed = []
        for jid, c in CHATS.items():
            r = rows.get(jid)
            if r is None:
                r = {'jid': jid, 'name': '', 'pushName': '', 'phone': jid.split('@')[0].split(':')[0]}
                rows[jid] = r
            nm = str(c.get('name') or '').strip()
            if nm and not r['name'] and nm != chat_name(jid):
                r['name'] = nm
            # The other direction too: a name the store now knows but the chat row
            # still shows as a bare number (an @lid chat that has since been mapped).
            if (not nm or nm == chat_name(jid)) and r.get('name'):
                c['name'] = r['name']
                changed.append(dict(c))
        CONTACTS.clear()
        CONTACTS.update(rows)
        payload = list(CONTACTS.values())

    for c in changed:
        try:
            save_chat(c)
        except Exception as exc:
            note_error('db: %s' % exc)

    conn = db()
    try:
        conn.executemany('''
            INSERT INTO contacts (jid, name, push_name, phone) VALUES (?, ?, ?, ?)
            ON CONFLICT(jid) DO UPDATE SET
                name = excluded.name, push_name = excluded.push_name, phone = excluded.phone
        ''', [(r['jid'], r.get('name') or '', r.get('pushName') or '', r.get('phone') or '')
              for r in payload])
        conn.commit()
    except Exception as exc:
        note_error('contacts db: %s' % exc)
    finally:
        conn.close()
    return payload


def handle_message(ev):
    """A live message, from event to database.

    Module level rather than inside wire_events so the live path can be tested without
    a WhatsApp connection: the 2026-11-21 bug (every live message stored as
    "[unsupported message]") was invisible to any test that only exercised history
    sync, because the two paths read the body differently.
    """
    info = ev.Info
    # neonize 0.12 carries the routing in Info.MessageSource; Info itself has
    # no Chat/Sender/IsFromMe. Reading the old names returned empty strings, so
    # every arriving message was filed under a chat called "".
    src = getattr(info, 'MessageSource', None)
    chat = jid_str(getattr(src, 'Chat', None)) or jid_str(getattr(info, 'Chat', None))
    sender = jid_str(getattr(src, 'Sender', None)) or jid_str(getattr(info, 'Sender', None))
    from_me = bool(getattr(src, 'IsFromMe', False) or getattr(info, 'IsFromMe', False))
    ts = time.time()
    try:
        ts = float(getattr(info, 'Timestamp', 0) or 0) or time.time()
    except Exception:
        pass
    push = ''
    try:
        push = str(getattr(info, 'Pushname', '') or getattr(info, 'PushName', '') or '')
    except Exception:
        pass
    if not chat:
        return
    # Status updates arrive as ordinary messages on status@broadcast. They are
    # not a conversation, and filing them in the chat list put a "Lucy" status
    # where the inbox should be.
    if chat.endswith('@broadcast'):
        return
    is_group = bool(getattr(src, 'IsGroup', False))
    me_user = ''
    with LOCK:
        me_user = nice_me(STATE.get('me') or '')
    text = text_of(ev)
    if text == '[protocol]':
        # Key rotation and history notifications are not conversation.
        return
    # A message with a file gets the file queued for download and its relative path
    # stored straight away: the name is derived from the message id, so the row is
    # correct before the bytes arrive and a retry writes to the same place.
    mid = str(getattr(info, 'ID', '') or '')
    kind, suffix = media_of(ev.Message)
    media = ''
    if kind and mid:
        media = media_rel(chat, mid, suffix)
    # Keep the event bytes for anything we could not read *or* that has a file: a failed
    # decode can be retried against them, and so can a media download that 404'd.
    raw = None
    if text.startswith('[unsupported') or kind:
        try:
            raw = ev.SerializeToString()
        except Exception:
            raw = None
    remember(chat, push if (not from_me and push) else '', text,
             ts, from_me, sender, mid,
             mention_me=(is_group and mentions_me(ev.Message, me_user)),
             raw=raw, media=media or None)
    # A chat marked "ack" gets one canned line instead of an LLM draft. Only
    # inbound, only live (history import does not come through here), and the
    # helper decides whether this chat is a conversation instead.
    if not from_me:
        schedule_ack(chat, mid, is_group)
    if kind and mid and raw:
        queue_media(chat, mid, media, raw)


def wire_events(cl):
    # neonize 0.12 exposes the QR through `client.event.qr(handler)` (the handler gets
    # the raw QR payload as bytes); everything else is the decorator form.
    def on_qr(_client, data_qr):
        code = ''
        try:
            code = data_qr.decode('utf-8', 'replace') if isinstance(data_qr, (bytes, bytearray)) else str(data_qr)
        except Exception:
            code = str(data_qr)
        png = b''
        if code:
            try:
                buf = io.BytesIO()
                segno.make_qr(code).save(buf, kind='png', scale=6, border=2)
                png = buf.getvalue()
            except Exception as exc:
                note_error('qr render: %s' % exc)
        with LOCK:
            STATE['state'] = 'waiting_qr'
            STATE['qr_png'] = png
            STATE['qr_at'] = time.time()
        print('whatsapp: QR ready (%d chars) - open /whatsapp and scan' % len(code), flush=True)

    try:
        cl.event.qr(on_qr)
    except Exception as exc:
        note_error('qr hook: %s' % exc)

    @cl.event(ConnectedEv)
    def on_connected(cl, ev):
        me = ''
        try:
            info = cl.get_me()
            me = jid_str(getattr(info, 'JID', None)) or str(getattr(info, 'JID', '') or '')
        except Exception:
            pass
        with LOCK:
            STATE['state'] = 'ready'
            STATE['me'] = me
            STATE['ready_at'] = time.time()
            STATE['qr_png'] = b''
            STATE['error'] = ''
        print('whatsapp: connected as %s' % me, flush=True)
        cur = nice_me(me)
        # Which phone owns this archive. A different number is a different account:
        # its page must not open on the previous phone's conversations, so the rows
        # are copied aside and the live tables emptied before anything is imported.
        # This is the automatic version of the "start fresh" button; both matter,
        # because a relink is not the only way to pair a different phone.
        try:
            if cur:
                prev = get_meta('account')
                if prev and prev != cur:
                    path = wipe_archive('account-change', keep_copy=True)
                    drop_merge_marker()
                    print('whatsapp: this phone is %s but the archive belonged to %s - '
                          'starting clean (previous copy: %s)'
                          % (cur, prev, os.path.basename(path) or 'none'), flush=True)
                set_meta('account', cur)
        except Exception as exc:
            note_error('account check: %s' % exc)
        # A relink of the same phone cleared nothing: put the copy back now that there
        # is a session to attach it to. A relink that turns out to be a different
        # number is not merged at all - it would restore the conversations the check
        # above just cleared.
        try:
            if os.path.exists(MERGE_MARKER):
                path = ''
                marker = {}
                try:
                    with open(MERGE_MARKER, encoding='utf-8') as f:
                        marker = json.load(f) or {}
                    path = marker.get('path') or ''
                except Exception:
                    marker = {}
                wanted = nice_me(marker.get('account') or '')
                if wanted and cur and wanted != cur:
                    skipped = MERGE_MARKER.replace('.json', '-skipped-%d.json' % int(time.time()))
                    try:
                        os.replace(MERGE_MARKER, skipped)
                    except OSError:
                        drop_merge_marker()
                    print('whatsapp: the pre-relink copy belongs to %s, this phone is %s - '
                          'not merged (copy kept as %s)'
                          % (wanted, cur, os.path.basename(skipped)), flush=True)
                else:
                    res = merge_backup(path)
                    load_db()
                    try:
                        os.remove(MERGE_MARKER)
                    except OSError:
                        pass
                    print('whatsapp: pre-relink archive merged back (%d messages)'
                          % int(res.get('merged') or 0), flush=True)
        except Exception as exc:
            note_error('merge back: %s' % exc)
        # The contact store is filled by the sync that follows a link; read it now so
        # the address book is populated on the first connect after pairing.
        try:
            cache_contacts()
        except Exception as exc:
            note_error('contacts: %s' % exc)

    @cl.event(DisconnectedEv)
    def on_disconnected(cl, ev):
        with LOCK:
            STATE['state'] = 'disconnected'
        print('whatsapp: disconnected', flush=True)

    @cl.event(LoggedOutEv)
    def on_logged_out(cl, ev):
        with LOCK:
            STATE['state'] = 'logged_out'
            STATE['me'] = ''
        # The phone removed this device, so the stored credentials are dead. Left in
        # place, the next attempt reconnects with them and reports logged_out for ever
        # instead of showing a QR. Clear them now; "new code" then pairs from scratch.
        try:
            for name in os.listdir(SESSION_DIR):
                p = os.path.join(SESSION_DIR, name)
                if os.path.isfile(p):
                    os.remove(p)
        except Exception as exc:
            note_error('logged-out session: %s' % exc)
        print('whatsapp: logged out (the device was unlinked) - credentials cleared, '
              'a new code will pair again', flush=True)

    @cl.event(MessageEv)
    def on_message(cl, ev):
        try:
            handle_message(ev)
        except Exception as exc:
            note_error('message: %s' % exc)

    @cl.event(ReceiptEv)
    def on_receipt(cl, ev):
        # A read receipt is the moment to clear the unread count for that chat.
        try:
            src = getattr(ev, 'MessageSource', None)
            chat = jid_str(getattr(src, 'Chat', None)) or jid_str(getattr(ev, 'Chat', None))
            if chat and chat in CHATS:
                with LOCK:
                    CHATS[chat]['unread'] = 0
                    snap = dict(CHATS[chat])
                save_chat(snap)
        except Exception:
            pass

    @cl.event(HistorySyncEv)
    def on_history(cl, ev):
        # ev.Data is the HistorySync message itself in neonize 0.12 (it parsed the
        # protobuf before dispatch); raw bytes are accepted too. Save it before parsing
        # so a bug in the parser cannot lose the archive again.
        try:
            data = getattr(ev, 'Data', None)
            if data is None:
                return
            path = ''
            try:
                path = save_history_chunk(data)
            except Exception as exc:
                note_error('history archive: %s' % exc)
            apply_history(data)
            # Mark it applied now, not at the next start: otherwise every chunk is
            # replayed once more after a restart for nothing.
            if path and path.endswith('.bin'):
                try:
                    os.replace(path, path[:-4] + '.done')
                except OSError:
                    pass
        except Exception as exc:
            note_error('history sync: %s' % exc)

    @cl.event(PushNameEv)
    def on_pushname(cl, ev):
        try:
            jid = jid_str(getattr(ev, 'JID', None)) or jid_str(getattr(ev, 'JIDAlt', None))
            name = str(getattr(ev, 'NewPushName', '') or '').strip()
            if jid and name:
                rename(jid, name)
        except Exception:
            pass

    @cl.event(ContactSyncEv)
    def on_contact_sync(cl, ev):
        # The phone's address book does not travel to a linked device, but its contact
        # list does, and this is the event that says it changed. Refreshing the cache
        # here means a rename on the phone shows up without a restart.
        try:
            cache_contacts()
        except Exception:
            pass


def start_client():
    """Start (or restart) the neonize client in its own thread and reset the QR state.
    A QR is only good for about twenty seconds; if nobody scans it the client can sit
    there emitting nothing, so 'ask for a new code' has to be an explicit action."""
    global client, CLIENT_THREAD
    try:
        if client is not None:
            try:
                client.stop()
            except Exception:
                pass
            client = None
    except Exception:
        pass
    with LOCK:
        STATE['state'] = 'starting'
        STATE['qr_png'] = b''
        STATE['qr_at'] = 0
        STATE['error'] = ''
    CLIENT_THREAD = threading.Thread(target=run_client, daemon=True)
    CLIENT_THREAD.start()


LINK_NAME = 'PowerAgent'          # what the phone shows under Linked devices


def device_props():
    """The name WhatsApp lists for this linked device, and how much history to ask for.

    The name comes from DeviceProps.os and is baked in at pair time - changing it later
    needs an unlink and a fresh scan, which is why it is a named constant.

    The history quota is the same deal, and it is the reason some conversations arrive
    with a year and others with only their last message: a linked device advertises how
    much archive it wants *when it pairs*, and WhatsApp answers with a slice capped by
    it (that is what the 1.3 MB chunks are). `requireFullSync` alone did not raise the
    cap; these do. They take effect on the next pairing, so an existing session keeps
    the quota it was created with until it is unlinked and scanned again.
    """
    props = DeviceProps()
    try:
        props.os = LINK_NAME
        props.platformType = 7          # DESKTOP
        props.requireFullSync = True
        cfg = props.historySyncConfig
        cfg.fullSyncDaysLimit = 3650          # ten years, not the default window
        cfg.fullSyncSizeMbLimit = 1024        # the cap that actually binds
        cfg.storageQuotaMb = 2048
        cfg.recentSyncDaysLimit = 30          # recent chunk, refreshed monthly
        cfg.inlineInitialPayloadInE2EeMsg = True
    except Exception as exc:
        note_error('device props: %s' % exc)
    return props


def run_client():
    global client
    try:
        client = NewClient(os.path.join(SESSION_DIR, 'device'), props=device_props())
        wire_events(client)
        print('whatsapp: connecting (session in %s)' % SESSION_DIR, flush=True)
        client.connect()
    except Exception as exc:
        note_error('connect: %s' % exc)
        with LOCK:
            STATE['state'] = 'disconnected'
        print('whatsapp: connect failed: %s' % exc, file=sys.stderr, flush=True)


@app.get('/health')
def health():
    with LOCK:
        return {'ok': True, 'state': STATE['state'], 'pid': os.getpid()}


def startup_housekeeping():
    """Replay archived chunks and re-read undecoded bodies, behind the server.

    Both passes walk the entire archive (17k messages here), and doing that before
    uvicorn binds made a large account look like a dead bridge: the dashboard retried
    the start, each retry was another process before the port existed, and they all
    queued on the same database. Twenty seconds of delay lets the client connect and
    the QR appear first; nothing here is needed to answer /health or /chats.
    """
    time.sleep(20)
    try:
        apply_pending_history()
    except Exception as exc:
        print('whatsapp: history replay failed: %s' % exc, file=sys.stderr)
    try:
        repair_messages()
    except Exception as exc:
        print('whatsapp: repair failed: %s' % exc, file=sys.stderr)


def nice_me(raw):
    """The page only needs the number. Depending on how the device is read this can be
    a protobuf dump ('User: "4479..." RawAgent: 0 ...') or a plain JID string, so
    handle both rather than printing a struct or a server suffix.

    The device suffix is dropped too (`4479...:21@s.whatsapp.net`). This value is also
    the account key that decides whether an archive belongs to this phone, so a
    reconnect that reports the same number with a device part must not look like a
    different account and wipe the page.
    """
    text = str(raw or '').strip()
    m = re.search(r'"(\d+)(?::\d+)?"', text)
    if not m:
        m = re.search(r'\b(\d{6,})(?::\d+)?@', text)
    if m:
        return m.group(1)
    first = text.split('\n')[0].strip()
    first = first.split('@')[0].split(':')[0]
    return first[:40]


@app.get('/status')
def status():
    try:
        conn = db()
        try:
            chats = conn.execute('SELECT count(*) FROM chats').fetchone()[0]
            messages = conn.execute('SELECT count(*) FROM messages').fetchone()[0]
            contacts = conn.execute('SELECT count(*) FROM contacts').fetchone()[0]
            undecoded = conn.execute(
                "SELECT count(*) FROM messages WHERE text LIKE '[unsupported%'").fetchone()[0]
        finally:
            conn.close()
    except Exception:
        chats, messages, contacts, undecoded = len(CHATS), STATE['messages_seen'], len(CONTACTS), 0
    with LOCK:
        return {
            'ok': True,
            'state': STATE['state'],
            'me': nice_me(STATE['me']),
            'qr': bool(STATE['qr_png']),
            'qrAt': STATE['qr_at'],
            'readyAt': STATE['ready_at'],
            'error': STATE['error'],
            'chats': chats,
            'messages': messages,
            'historyAt': STATE['history_at'],
            'historyAdded': STATE['history_added'],
            'contacts': contacts,
            'undecoded': undecoded,
            'ffprobe': bool(has_ffprobe()),
        }


@app.get('/qr.png')
def qr_png():
    with LOCK:
        png = STATE['qr_png']
    if not png:
        raise HTTPException(status_code=404, detail='no QR right now')
    return Response(content=png, media_type='image/png', headers={'cache-control': 'no-store'})


def request_restart(delay=2.0):
    """Leave this process shortly so a new one can own the client.

    neonize cannot replace its client inside a running process. After a second
    NewClient (which is what start_client does), the socket still connects and history
    still arrives, but every call that addresses the client by uuid fails with "client
    not found for the given uuid" - sends and history sync included. That is not obvious
    from the page, which looks connected. Replacing a live client therefore means
    replacing the process; the module waits for the port and starts a fresh one.
    """
    def _bye():
        time.sleep(delay)
        print('whatsapp: leaving so the client can be replaced by a fresh process', flush=True)
        os._exit(0)
    threading.Thread(target=_bye, daemon=True).start()


@app.post('/reconnect')
def reconnect():
    """Ask for a fresh QR, or reconnect after a drop. Safe to call repeatedly."""
    with LOCK:
        live = STATE['state'] == 'ready'
    if live:
        # A live client is replaced by a new process, never by a new object.
        request_restart()
        return {'ok': True, 'state': 'restarting'}
    start_client()
    return {'ok': True, 'state': 'starting'}


QR_PAGE = """<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>poweragent - link WhatsApp</title>
<style>
 body{margin:0;min-height:100vh;display:grid;place-items:center;background:#0b141a;color:#e9edef;
      font-family:"Segoe UI",system-ui,sans-serif}
 .card{background:#111b21;border:1px solid #22303a;border-radius:16px;padding:26px 30px;text-align:center;
       max-width:460px;box-shadow:0 30px 70px -40px #000}
 h1{font:600 12px/1 "Segoe UI",sans-serif;letter-spacing:.14em;text-transform:uppercase;color:#8696a0;margin:0 0 4px}
 p{margin:6px 0 14px;font-size:13px;color:#8696a0;line-height:1.5}
 .qr{width:300px;height:300px;background:#fff;border-radius:12px;padding:10px;margin:0 auto;
     display:grid;place-items:center}
 .qr img{width:280px;height:280px;image-rendering:pixelated;display:block}
 .row{display:flex;gap:10px;justify-content:center;margin-top:16px}
 button{background:#00a884;color:#0b141a;border:0;border-radius:10px;padding:10px 16px;
        font:600 13px "Segoe UI",sans-serif;cursor:pointer}
 button.ghost{background:transparent;color:#8696a0;border:1px solid #22303a}
 .st{margin-top:12px;font:11px ui-monospace,Consolas,monospace;color:#8696a0}
 .ok{color:#00d68f}
 #linked{display:none}
 #linked .tick{width:74px;height:74px;border-radius:50%;background:rgba(0,214,143,.14);
   border:2px solid #00d68f;display:grid;place-items:center;margin:6px auto 14px;font-size:34px;color:#00d68f}
 #linked .who{font:600 18px/1.3 "Segoe UI",sans-serif;color:#e9edef;margin:0 0 4px}
 #linked a{display:inline-block;margin-top:14px;color:#00a884;font-size:13px;text-decoration:none}
 #linked a:hover{text-decoration:underline}
 .hidden{display:none!important}
</style></head><body>
<div class="card">
  <div id="linking">
    <h1>link this device</h1>
    <p>WhatsApp on your phone &rarr; <b>Settings &rarr; Linked devices &rarr; Link a device</b>,
       then point it at this code. The code changes every twenty seconds; if it looks dead,
       press <b>new code</b>.</p>
    <div class="qr"><img id="qr" alt="QR code"></div>
    <div class="row">
      <button id="fresh">new code</button>
      <button id="reload" class="ghost">reload image</button>
    </div>
  </div>
  <div id="linked">
    <h1>whatsapp</h1>
    <div class="tick">&#10003;</div>
    <div class="who" id="me">linked</div>
    <p id="counts"></p>
    <a href="/" id="again">open the link page again</a>
  </div>
  <div class="st" id="st">checking&hellip;</div>
</div>
<script>
let wasReady = false;
function stamp() { return '?t=' + Date.now(); }
function showLinked(s) {
  document.getElementById('linking').classList.add('hidden');
  document.getElementById('linked').style.display = 'block';
  document.getElementById('me').textContent = s.me ? ('+ ' + s.me) : 'linked';
  document.getElementById('counts').textContent =
    s.chats + ' chat(s) and ' + s.messages + ' message(s) since the bridge started.';
  const el = document.getElementById('st');
  el.textContent = 'ready';
  el.className = 'st ok';
}
async function refreshImage() {
  const img = document.getElementById('qr');
  img.onerror = () => { img.style.visibility = 'hidden'; };
  img.onload = () => { img.style.visibility = 'visible'; };
  img.src = '/qr.png' + stamp();
}
async function poll() {
  let s = null;
  try { s = await fetch('/status', { cache: 'no-store' }).then(r => r.json()); } catch (e) {}
  const el = document.getElementById('st');
  if (!s) { el.textContent = 'bridge not answering'; return; }
  if (s.state === 'ready') { wasReady = true; showLinked(s); return; }
  if (wasReady) {
    // It was linked and is not now (dropped or unlinked): put the QR screen back
    // rather than leaving a "linked" card that is no longer true.
    wasReady = false;
    document.getElementById('linked').style.display = 'none';
    document.getElementById('linking').classList.remove('hidden');
  }
  el.textContent = s.state + (s.error ? '  ·  ' + s.error : '');
  el.className = 'st';
  const age = s.qrAt ? (Date.now() / 1000 - s.qrAt) : 999;
  if (!s.qr || age > 40) {
    el.textContent = s.state + '  ·  asking for a new code…';
    try { await fetch('/reconnect', { method: 'POST' }); } catch (e) {}
    setTimeout(refreshImage, 2500);
  }
}
document.getElementById('fresh').onclick = async () => {
  document.getElementById('st').textContent = 'asking for a new code…';
  try { await fetch('/reconnect', { method: 'POST' }); } catch (e) {}
  setTimeout(refreshImage, 2500);
};
document.getElementById('reload').onclick = refreshImage;
refreshImage();
poll();
setInterval(poll, 3000);
setInterval(() => { if (!wasReady) refreshImage(); }, 15000);
</script>
</body></html>
"""


@app.get('/')
def qr_page():
    return Response(content=QR_PAGE, media_type='text/html; charset=utf-8',
                    headers={'cache-control': 'no-store'})


@app.get('/contacts')
def contacts():
    """The contact store plus every name learned so far, for modules\\contacts."""
    rows = cache_contacts()
    return {'ok': True, 'contacts': rows, 'count': len(rows)}


@app.get('/chats')
def chats():
    conn = db()
    try:
        rows = conn.execute(
            'SELECT id, name, last, ts, unread, llm, reply, auto, ack, voice FROM chats ORDER BY ts DESC LIMIT 100').fetchall()
    finally:
        conn.close()
    return {'ok': True, 'chats': [dict(r) for r in rows]}


@app.get('/messages')
def messages(chat: str = Query(..., min_length=1), limit: int = 400, before: float = 0):
    # Read from the database, not the in-memory deque: the page must be able to scroll
    # back through history that predates this run of the bridge. `before` is the oldest
    # timestamp the page already holds, so a scroll can ask for the page before it -
    # without that, a conversation only ever showed its newest 400 messages and looked
    # like the rest had never arrived.
    limit = max(1, min(2000, int(limit or 400)))
    conn = db()
    try:
        sql = ('SELECT mid, ts, from_me, sender, text, mention_me, media, about FROM messages '
               'WHERE chat = ?')
        args = [chat]
        if before and float(before) > 0:
            sql += ' AND ts < ?'
            args.append(float(before))
        sql += ' ORDER BY ts DESC LIMIT ?'
        args.append(limit)
        rows = conn.execute(sql, args).fetchall()
    finally:
        conn.close()
    out = [{'id': r['mid'] or str(int((r['ts'] or 0) * 1000)),
            'mid': r['mid'] or '', 'mention_me': bool(r['mention_me']),
            'ts': r['ts'], 'from_me': bool(r['from_me']),
            'sender': r['sender'] or '', 'text': r['text'] or '',
            'media': r['media'] or '', 'about': r['about'] or ''}
           for r in reversed(rows)]
    return {'ok': True, 'chat': chat, 'messages': out, 'has_more': len(rows) >= limit}


class AboutBody(BaseModel):
    chat: str
    mid: str
    about: str


@app.post('/message/about')
def message_about(body: AboutBody):
    """Remember a description of one message's file.

    The dashboard's vision model writes it (the bridge has no model of its own), and
    keeping it here means an image is analysed once: every later read, reply context
    and draft sees the same sentence instead of a bare path.
    """
    chat = body.chat.strip()
    mid = body.mid.strip()
    if not chat or not mid:
        raise HTTPException(status_code=400, detail='chat and mid are required')
    text = (body.about or '').strip()
    if len(text) > 2000:
        text = text[:2000]
    conn = db()
    try:
        conn.execute('UPDATE messages SET about = ? WHERE chat = ? AND mid = ?', (text, chat, mid))
        conn.commit()
        row = conn.execute('SELECT about FROM messages WHERE chat = ? AND mid = ?', (chat, mid)).fetchone()
    finally:
        conn.close()
    if row is None:
        raise HTTPException(status_code=404, detail='no such message')
    return {'ok': True, 'chat': chat, 'mid': mid, 'about': row['about'] or ''}


@app.get('/media')
def media_file(path: str = Query(..., min_length=1)):
    """Serve one downloaded file. The path is relative to MEDIA_DIR and cannot escape it,
    so a crafted chat id cannot turn this into "read any file on the machine"."""
    full = media_path(path)
    if not full or not os.path.isfile(full):
        raise HTTPException(status_code=404, detail='no such media')
    return FileResponse(full)



class GroupCreateBody(BaseModel):
    name: str
    participants: list = []


@app.post('/group/create')
def group_create(body: GroupCreateBody):
    """Create a named group and invite participants by phone digits.

    Used by AgentLink so remote agent traffic lives in a clearly named
    group ("AgentLink - debbie and zai") instead of a personal DM.
    """
    if client is None or not body.name.strip():
        raise HTTPException(status_code=400, detail='name is required')
    with LOCK:
        if STATE['state'] != 'ready':
            raise HTTPException(status_code=409, detail='not connected (%s)' % STATE['state'])
    try:
        jids = []
        for raw in body.participants or []:
            digits = ''.join(ch for ch in str(raw) if ch.isdigit())
            if len(digits) >= 7:
                jids.append(build_jid(digits))
        info = client.create_group(body.name.strip()[:100], jids)
        jid = jid_str(getattr(info, 'JID', None)) or str(getattr(info, 'JID', '') or '')
        name = ''
        try:
            name = str(info.GroupName.Name or '')
        except Exception:
            pass
        if jid:
            remember(jid, name or body.name.strip(), '', time.time(), True, '', '')
        return {'ok': True, 'jid': jid, 'name': name or body.name.strip(),
                'participants': [str(x) for x in (body.participants or [])]}
    except Exception as exc:
        note_error('group/create: %s' % exc)
        raise HTTPException(status_code=500, detail=str(exc)[:300])


@app.get('/groups')
def groups():
    if client is None:
        raise HTTPException(status_code=400, detail='not started')
    with LOCK:
        if STATE['state'] != 'ready':
            raise HTTPException(status_code=409, detail='not connected (%s)' % STATE['state'])
    try:
        out = []
        for info in client.get_joined_groups() or []:
            jid = jid_str(getattr(info, 'JID', None)) or str(getattr(info, 'JID', '') or '')
            name = ''
            try:
                name = str(info.GroupName.Name or '')
            except Exception:
                pass
            out.append({'jid': jid, 'name': name})
        return {'ok': True, 'groups': out}
    except Exception as exc:
        note_error('groups: %s' % exc)
        raise HTTPException(status_code=500, detail=str(exc)[:300])


class MediaBody(BaseModel):
    chat: str
    mid: str


@app.post('/media/fetch')
def media_fetch(body: MediaBody):
    """Download a message's file now, from the event bytes kept when it arrived.

    The row is written first and the download happens after, so a file that failed then
    (offline, rate limited, the phone was asleep) can be fetched again instead of being
    lost for ever.
    """
    if client is None:
        raise HTTPException(status_code=409, detail='not connected')
    conn = db()
    try:
        row = conn.execute('SELECT raw, media FROM messages WHERE chat = ? AND mid = ?',
                           (body.chat, body.mid)).fetchone()
    finally:
        conn.close()
    if row is None:
        raise HTTPException(status_code=404, detail='no such message')
    if row['media'] and os.path.isfile(media_path(row['media'])):
        return {'ok': True, 'media': row['media'], 'cached': True}
    if not row['raw']:
        raise HTTPException(status_code=409, detail='no bytes kept for that message - it was stored before media was archived')
    rel = row['media'] or media_rel(body.chat, body.mid, '')
    got = download_media(body.chat, body.mid, rel, bytes(row['raw']))
    if not got:
        raise HTTPException(status_code=502, detail='the phone did not serve that file - it may be too old')
    conn = db()
    try:
        conn.execute('UPDATE messages SET media = ? WHERE chat = ? AND mid = ?',
                     (got, body.chat, body.mid))
        conn.commit()
    finally:
        conn.close()
    with LOCK:
        for m in MESSAGES.get(body.chat) or ():
            if m.get('mid') == body.mid:
                m['media'] = got
    return {'ok': True, 'media': got}


class DraftBody(BaseModel):
    chat: str
    text: str
    reply_to: str = ''
    model: str = ''
    # The app decides this (per-chat auto tick AND the global wa.autoSend), but the
    # bridge re-checks every gate before scheduling and again before sending.
    auto: bool = False


# ---- auto-send ------------------------------------------------------------
# A draft is sent by the bridge only when the chat has BOTH the LLM tick and the
# auto tick, its reply mode allows it, it is not a group, fewer than
# AUTO_MAX_PER_HOUR auto-sends went to it in the last hour, and the cancel window
# has passed. The model never calls send; the bridge does, and it logs every
# decision. The app's audit log covers the agent's tool calls.

def is_group_chat(chat):
    return '@g.us' in (chat or '')


def log_auto(conn, chat, draft_id, action, detail=''):
    ts = time.time()
    try:
        conn.execute('INSERT INTO auto_log (ts, chat, draft, action, detail) VALUES (?, ?, ?, ?, ?)',
                     (ts, chat or '', int(draft_id or 0), action, (detail or '')[:500]))
    except Exception:
        pass
    try:
        line = '%s  %-9s %-30s %s\n' % (time.strftime('%Y-%m-%d %H:%M:%S', time.localtime(ts)),
                                        action, chat or '', (detail or '')[:300])
        try:
            if os.path.getsize(AUTO_LOG_PATH) > 2 * 1024 * 1024:
                os.replace(AUTO_LOG_PATH, AUTO_LOG_PATH + '.1')
        except OSError:
            pass
        with open(AUTO_LOG_PATH, 'a', encoding='utf-8') as fh:
            fh.write(line)
    except Exception:
        pass


def auto_block_reason(conn, chat, kind='reply'):
    if not STATE.get('auto_enabled', True):
        return 'auto-send is off in Settings > Auto reply'
    if is_group_chat(chat):
        return 'group chats never auto-send'
    row = conn.execute('SELECT llm, reply, auto, ack FROM chats WHERE id = ?', (chat,)).fetchone()
    if row is None:
        return 'no such chat'
    if kind == 'ack':
        # An acknowledgement is not a reply: it exists for chats the LLM does not
        # handle, so llm/auto/reply do not apply. The ack tick is its own gate.
        if not row['ack']:
            return 'ack is off for this chat'
        return ''
    if not row['llm']:
        return 'LLM is off for this chat'
    if not row['auto']:
        return 'auto-send is off for this chat'
    if (row['reply'] or 'off') not in ('all', 'mention', 'admin'):
        return 'reply mode is off'
    return ''


def auto_sends_last_hour(conn, chat):
    cutoff = time.time() - 3600
    return conn.execute("SELECT count(*) FROM auto_log WHERE chat = ? AND action = 'sent' AND ts >= ?",
                        (chat, cutoff)).fetchone()[0]


def auto_grace():
    """How long a draft waits before the bridge sends it by itself.

    Settings > Auto reply > Cancel window pushes this in; 60 is the default. Clamped so
    a bad value cannot make the loop spin (1) or park a reply for a day (3600).
    """
    try:
        g = int(STATE.get('auto_grace') or AUTO_GRACE_SECONDS)
    except Exception:
        g = AUTO_GRACE_SECONDS
    return max(1, min(3600, g))


def schedule_ack(chat, mid, is_group):
    """Queue the canned acknowledgement for one inbound message.

    Only for a chat marked ack and not run as a conversation (llm + reply on): a
    conversation chat gets the model's draft instead, so the two cannot double-
    answer. The ack becomes an ordinary auto draft, which means the cancel
    window, the hourly cap, the activity log and the page's draft strip all apply
    without a second path.
    """
    if not chat or is_group or not mid:
        return
    if not STATE.get('auto_enabled', True):
        return
    if is_group_chat(chat):
        return
    conn = db()
    try:
        row = conn.execute('SELECT ack, llm, reply FROM chats WHERE id = ?', (chat,)).fetchone()
        if row is None or not row['ack']:
            return
        if int(row['llm'] or 0) == 1 and (row['reply'] or 'off') != 'off':
            return
        exists = conn.execute(
            "SELECT id FROM drafts WHERE chat = ? AND reply_to = ? AND status = 'pending'",
            (chat, mid)).fetchone()
        if exists:
            return
        if auto_sends_last_hour(conn, chat) >= AUTO_MAX_PER_HOUR:
            log_auto(conn, chat, 0, 'refused', 'ack: hourly cap reached')
            conn.commit()
            return
        now = time.time()
        grace = auto_grace()
        text = str(STATE.get('ack_text') or DEFAULT_ACK_TEXT).strip() or DEFAULT_ACK_TEXT
        cur = conn.execute(
            'INSERT INTO drafts (chat, reply_to, text, created, model, status, auto, send_after, kind) '
            'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
            (chat, mid, text, now, 'ack', 'pending', 1, now + grace, 'ack'))
        log_auto(conn, chat, int(cur.lastrowid or 0), 'scheduled', 'ack in %ds' % grace)
        conn.commit()
    except Exception as exc:
        note_error('ack: %s' % exc)
    finally:
        conn.close()


def call_with_timeout(fn, seconds):
    """Run fn() and give up after `seconds`; re-raise what it raised.

    A websocket that has gone stale can swallow send_message forever. That used to
    happen inside the auto-send loop while it held LOCK, so one stuck message froze
    the whole bridge: /status, /chats and the page all timed out, and the draft stayed
    pending with nothing in the log. A bounded call leaves the bridge responsive and
    lets the loop mark the draft failed with a reason.
    """
    box = {}

    def run():
        try:
            box['value'] = fn()
        except BaseException as exc:   # noqa: BLE001 - surfaced to the caller
            box['error'] = exc

    worker = threading.Thread(target=run, daemon=True)
    worker.start()
    worker.join(seconds)
    if worker.is_alive():
        raise TimeoutError('no answer in %ds' % seconds)
    if 'error' in box:
        raise box['error']
    return box.get('value')


def send_text(chat, text):
    """Send one message to one chat through the live client. No database work here:
    it runs in the timeout thread, and a sqlite3 connection belongs to its own thread."""
    user = chat.split('@')[0].split(':')[0]
    server = chat.split('@')[1] if '@' in chat else 's.whatsapp.net'
    return client.send_message(build_jid(user, server), text)


def auto_loop():
    """The only place an auto-send leaves the machine. A thread, like the client,
    so a slow send cannot stall the API."""
    while True:
        try:
            if client is not None and STATE.get('state') == 'ready':
                conn = db()
                try:
                    due = conn.execute(
                        "SELECT id, chat, text, send_after, kind FROM drafts "
                        "WHERE status = 'pending' AND auto = 1 AND send_after > 0 AND send_after <= ?",
                        (time.time(),)).fetchall()
                    for row in due:
                        reason = auto_block_reason(conn, row['chat'], row['kind'] or 'reply')
                        if reason:
                            conn.execute("UPDATE drafts SET status = 'blocked' WHERE id = ?", (row['id'],))
                            log_auto(conn, row['chat'], row['id'], 'blocked', reason)
                            conn.commit()
                            continue
                        if auto_sends_last_hour(conn, row['chat']) >= AUTO_MAX_PER_HOUR:
                            conn.execute("UPDATE drafts SET status = 'blocked' WHERE id = ?", (row['id'],))
                            log_auto(conn, row['chat'], row['id'], 'blocked', 'hourly cap reached')
                            conn.commit()
                            continue
                        # No LOCK around the network call, and a ceiling on how long it
                        # may take: a dead socket must fail one draft, not freeze the
                        # bridge for every endpoint.
                        try:
                            resp = call_with_timeout(lambda: send_text(row['chat'], row['text']), 45)
                            mid = str(getattr(resp, 'ID', '') or '')
                            remember(row['chat'], '', row['text'], time.time(), True, '', mid)
                            conn.execute("UPDATE drafts SET status = 'sent' WHERE id = ?", (row['id'],))
                            conn.commit()
                            log_auto(conn, row['chat'], row['id'], 'sent', 'message ' + mid)
                            # The hourly cap counts these rows, so an uncommitted 'sent'
                            # made the 3/hour ceiling invisible. Commit the log too.
                            conn.commit()
                        except Exception as exc:
                            try:
                                conn.rollback()
                                conn.execute("UPDATE drafts SET status = 'failed' WHERE id = ?", (row['id'],))
                                log_auto(conn, row['chat'], row['id'], 'failed', str(exc)[:300])
                                conn.commit()
                            except Exception:
                                pass
                finally:
                    conn.close()
        except Exception as exc:
            note_error('auto-send loop: %s' % exc)
        time.sleep(2)


@app.get('/drafts')
def drafts(chat: str = '', status: str = 'pending'):
    """Composed replies waiting for a decision. `pending` by default: that is the inbox of
    things the agent wants to say and has not said."""
    conn = db()
    try:
        sql = ('SELECT id, chat, reply_to, text, created, model, status, auto, send_after, kind FROM drafts '
               'WHERE status = ?')
        args = [status or 'pending']
        if chat.strip():
            sql += ' AND chat = ?'
            args.append(chat.strip())
        sql += ' ORDER BY created DESC LIMIT 200'
        rows = conn.execute(sql, args).fetchall()
    finally:
        conn.close()
    out = [{'id': r['id'], 'chat': r['chat'], 'name': chat_name(r['chat']),
            'reply_to': r['reply_to'] or '', 'text': r['text'],
            'created': r['created'], 'model': r['model'] or '', 'status': r['status'],
            'auto': int(r['auto'] or 0), 'send_after': float(r['send_after'] or 0),
            'kind': r['kind'] or 'reply'}
           for r in rows]
    return {'ok': True, 'drafts': out, 'count': len(out), 'grace': auto_grace(),
            'max_per_hour': AUTO_MAX_PER_HOUR}


@app.post('/draft')
def draft(body: DraftBody):
    """Save a composed reply. Replaces an unsent draft for the same message rather than
    stacking three attempts, so the page never shows the same answer twice.

    With `auto`, the draft is also scheduled: the bridge sends it after the cancel
    window (Settings > Auto reply, 60 s by default) unless it is cancelled, and only if
    the chat still passes every gate at that moment. The gates are checked here too, so
    a caller cannot schedule an auto-send for a chat that is not marked for it.
    """
    chat = body.chat.strip()
    text = body.text.strip()
    if not chat or not text:
        raise HTTPException(status_code=400, detail='chat and text are required')
    conn = db()
    try:
        conn.execute("UPDATE drafts SET status = 'replaced' "
                     "WHERE chat = ? AND coalesce(reply_to,'') = ? AND status = 'pending'",
                     (chat, body.reply_to.strip()))
        auto = 0
        send_after = 0.0
        if body.auto:
            reason = auto_block_reason(conn, chat)
            if reason:
                log_auto(conn, chat, 0, 'refused', reason)
            else:
                auto = 1
                send_after = time.time() + auto_grace()
        cur = conn.execute('INSERT INTO drafts (chat, reply_to, text, created, model, status, auto, send_after) '
                           "VALUES (?, ?, ?, ?, ?, 'pending', ?, ?)",
                           (chat, body.reply_to.strip(), text, time.time(), body.model.strip(), auto, send_after))
        draft_id = int(cur.lastrowid)
        if auto:
            log_auto(conn, chat, draft_id, 'scheduled',
                     'auto-send in %ds' % auto_grace())
        conn.commit()
    finally:
        conn.close()
    return {'ok': True, 'id': draft_id, 'auto': auto, 'send_after': send_after,
            'grace': auto_grace()}


class DraftRef(BaseModel):
    id: int


@app.post('/draft/send')
def draft_send(body: DraftRef):
    """Send one draft. This is the only place a composed reply reaches a person, and it
    only runs because someone pressed send."""
    if client is None:
        raise HTTPException(status_code=409, detail='not connected')
    conn = db()
    try:
        row = conn.execute('SELECT id, chat, text, status FROM drafts WHERE id = ?',
                           (body.id,)).fetchone()
    finally:
        conn.close()
    if row is None:
        raise HTTPException(status_code=404, detail='no such draft')
    if row['status'] != 'pending':
        raise HTTPException(status_code=409, detail='that draft is already ' + str(row['status']))
    with LOCK:
        if STATE['state'] != 'ready':
            raise HTTPException(status_code=409, detail='not connected (%s)' % STATE['state'])
    chat = row['chat']
    try:
        resp = call_with_timeout(lambda: send_text(chat, row['text']), 45)
    except TimeoutError:
        raise HTTPException(status_code=504, detail='the phone did not acknowledge the send in 45s - '
                                                    'the bridge is still up, so try again')
    except Exception as exc:
        note_error('draft send: %s' % exc)
        raise HTTPException(status_code=500, detail=str(exc)[:300])
    mid = str(getattr(resp, 'ID', '') or '')
    remember(chat, '', row['text'], time.time(), True, '', mid)
    conn = db()
    try:
        conn.execute("UPDATE drafts SET status = 'sent' WHERE id = ?", (body.id,))
        conn.commit()
    finally:
        conn.close()
    return {'ok': True, 'to': chat, 'id': mid}


@app.post('/draft/discard')
def draft_discard(body: DraftRef):
    conn = db()
    try:
        conn.execute("UPDATE drafts SET status = 'discarded' WHERE id = ? AND status = 'pending'",
                     (body.id,))
        conn.commit()
    finally:
        conn.close()
    return {'ok': True}


@app.post('/draft/cancel')
def draft_cancel(body: DraftRef):
    """Stop a scheduled auto-send before the cancel window closes. The draft stays on
    the page as an ordinary pending draft, so the operator can still send it by hand."""
    conn = db()
    try:
        row = conn.execute('SELECT chat, auto FROM drafts WHERE id = ?', (body.id,)).fetchone()
        if row is None:
            raise HTTPException(status_code=404, detail='no such draft')
        conn.execute("UPDATE drafts SET auto = 0, send_after = 0, status = 'pending' "
                     "WHERE id = ? AND status = 'pending'", (body.id,))
        log_auto(conn, row['chat'], body.id, 'cancelled', 'auto-send cancelled before the window closed')
        conn.commit()
    finally:
        conn.close()
    return {'ok': True, 'id': body.id}


@app.get('/auto/activity')
def auto_activity(limit: int = 50):
    """What the bridge did on its own, newest first, with a 24-hour summary. This is
    separate from the app's audit log: an auto-send happens without a tool call."""
    limit = max(1, min(500, int(limit or 50)))
    conn = db()
    try:
        rows = conn.execute('SELECT ts, chat, draft, action, detail FROM auto_log '
                            'ORDER BY id DESC LIMIT ?', (limit,)).fetchall()
        since = time.time() - 86400
        counts = {r['action']: r['n'] for r in conn.execute(
            'SELECT action, count(*) AS n FROM auto_log WHERE ts >= ? GROUP BY action', (since,)).fetchall()}
    finally:
        conn.close()
    out = [{'ts': r['ts'], 'chat': r['chat'] or '', 'name': chat_name(r['chat']) if r['chat'] else '',
            'draft': r['draft'] or 0, 'action': r['action'] or '', 'detail': r['detail'] or ''}
           for r in rows]
    return {'ok': True, 'events': out, 'summary': counts, 'grace': auto_grace(),
            'max_per_hour': AUTO_MAX_PER_HOUR, 'log': AUTO_LOG_PATH}


class AutoConfigBody(BaseModel):
    enabled: bool | None = None
    ack_text: str | None = None
    grace: int | None = None


@app.post('/auto/config')
def auto_config(body: AutoConfigBody):
    """Settings > Auto reply, pushed into the bridge.

    The bridge is the only thing that sends, so it has to know the kill switch,
    the acknowledgement text and how long the cancel window is. The app pushes them
    when /status is read and the values have changed, which also repairs a bridge
    that restarted.
    """
    with LOCK:
        if body.enabled is not None:
            STATE['auto_enabled'] = bool(body.enabled)
        if body.ack_text is not None and body.ack_text.strip():
            STATE['ack_text'] = body.ack_text.strip()[:500]
        if body.grace is not None:
            STATE['auto_grace'] = max(1, min(3600, int(body.grace)))
        enabled = bool(STATE.get('auto_enabled', True))
        ack_text = str(STATE.get('ack_text') or DEFAULT_ACK_TEXT)
    return {'ok': True, 'enabled': enabled, 'ack_text': ack_text, 'grace': auto_grace()}


@app.get('/auto/contacts')
def auto_contacts(limit: int = 200):
    """Every chat that is in scope for replying, with activity metrics.

    This is the management view behind Settings > Auto reply: which chats are
    ticked, what has actually been sent and received, and how much of it the
    bridge did on its own. One grouped query per table rather than four per
    chat, because the page asks for this on every tick.
    """
    limit = max(1, min(500, int(limit or 200)))
    now = time.time()
    day = now - 86400
    week = now - 7 * 86400
    conn = db()
    try:
        rows = conn.execute(
            "SELECT id, name, llm, reply, auto, ack, ts FROM chats "
            "WHERE llm = 1 OR auto = 1 OR ack = 1 OR (reply IS NOT NULL AND reply <> 'off') "
            "ORDER BY ts DESC LIMIT ?", (limit,)).fetchall()
        msg = {}
        try:
            for r in conn.execute(
                    'SELECT chat, '
                    'SUM(CASE WHEN from_me = 0 THEN 1 ELSE 0 END) AS incoming, '
                    'SUM(CASE WHEN from_me = 1 THEN 1 ELSE 0 END) AS outgoing, '
                    'SUM(CASE WHEN from_me = 0 AND ts >= ? THEN 1 ELSE 0 END) AS incoming24, '
                    'SUM(CASE WHEN from_me = 1 AND ts >= ? THEN 1 ELSE 0 END) AS outgoing24, '
                    'MAX(ts) AS last_ts FROM messages GROUP BY chat', (day, day)).fetchall():
                msg[r['chat']] = r
        except Exception:
            msg = {}
        auto = {}
        try:
            for r in conn.execute(
                    "SELECT chat, "
                    "SUM(CASE WHEN action = 'sent' THEN 1 ELSE 0 END) AS sent_total, "
                    "SUM(CASE WHEN action = 'sent' AND ts >= ? THEN 1 ELSE 0 END) AS sent24, "
                    "SUM(CASE WHEN action = 'sent' AND ts >= ? THEN 1 ELSE 0 END) AS sent7, "
                    "SUM(CASE WHEN action = 'cancelled' AND ts >= ? THEN 1 ELSE 0 END) AS cancelled24, "
                    "MAX(CASE WHEN action = 'sent' THEN ts END) AS last_sent "
                    "FROM auto_log GROUP BY chat", (day, week, day)).fetchall():
                auto[r['chat']] = r
        except Exception:
            auto = {}
        pending = {}
        try:
            for r in conn.execute(
                    "SELECT chat, COUNT(*) AS n FROM drafts WHERE status = 'pending' GROUP BY chat").fetchall():
                pending[r['chat']] = int(r['n'] or 0)
        except Exception:
            pending = {}
    finally:
        conn.close()

    contacts = []
    for r in rows:
        chat = r['id']
        m = msg.get(chat)
        a = auto.get(chat)
        contacts.append({
            'id': chat,
            'name': r['name'] or chat_name(chat),
            'llm': int(r['llm'] or 0),
            'reply': r['reply'] or 'off',
            'auto': int(r['auto'] or 0),
            'ack': int(r['ack'] or 0),
            'group': 1 if is_group_chat(chat) else 0,
            'incoming': int(m['incoming'] or 0) if m else 0,
            'outgoing': int(m['outgoing'] or 0) if m else 0,
            'incoming24': int(m['incoming24'] or 0) if m else 0,
            'outgoing24': int(m['outgoing24'] or 0) if m else 0,
            'last_ts': float(m['last_ts'] or r['ts'] or 0) if m else float(r['ts'] or 0),
            'auto_sent': int(a['sent_total'] or 0) if a else 0,
            'auto_sent24': int(a['sent24'] or 0) if a else 0,
            'auto_sent7': int(a['sent7'] or 0) if a else 0,
            'auto_cancelled24': int(a['cancelled24'] or 0) if a else 0,
            'last_sent': float(a['last_sent'] or 0) if a else 0,
            'pending': int(pending.get(chat, 0)),
        })

    summary = {
        'contacts': len(contacts),
        'auto': sum(1 for c in contacts if c['auto']),
        'ack': sum(1 for c in contacts if c['ack']),
        'llm': sum(1 for c in contacts if c['llm']),
        'incoming24': sum(c['incoming24'] for c in contacts),
        'outgoing24': sum(c['outgoing24'] for c in contacts),
        'auto_sent24': sum(c['auto_sent24'] for c in contacts),
        'auto_sent7': sum(c['auto_sent7'] for c in contacts),
        'pending': sum(c['pending'] for c in contacts),
        'cancelled24': sum(c['auto_cancelled24'] for c in contacts),
    }
    return {'ok': True, 'contacts': contacts, 'summary': summary, 'grace': auto_grace(),
            'max_per_hour': AUTO_MAX_PER_HOUR}


@app.get('/reply/candidates')
def reply_candidates(limit: int = 20):
    """Chats the agent is allowed to answer, where the last word was theirs.

    A candidate needs four things: the chat is tagged for the LLM (`llm=1`, the master
    switch), its reply mode is not off, its newest message came from the other side, and
    there is no unsent draft for that message. The last two stop a loop - the agent never
    answers itself and never drafts twice for one message id; the first two stop it
    writing into a conversation nobody asked it to touch.

    `admin` is not here on purpose: that chat is a task inbox for /admin/candidates and
    the admin-chat routine, and answering it twice would send small talk as well as the
    real reply.
    """
    conn = db()
    try:
        rows = conn.execute('''
            SELECT c.id AS chat, c.name AS name, c.reply AS reply, c.llm AS llm,
                   m.mid AS mid, m.ts AS ts, m.text AS text, m.media AS media
            FROM chats c
            JOIN messages m ON m.chat = c.id
            WHERE c.llm = 1
              AND c.reply IN ('all', 'mention')
              AND m.ts = (SELECT max(ts) FROM messages WHERE chat = c.id)
              AND m.from_me = 0
              AND NOT EXISTS (
                    SELECT 1 FROM drafts d
                    WHERE d.chat = c.id AND d.status = 'pending'
                      AND coalesce(d.reply_to, '') = coalesce(m.mid, '')
              )
            ORDER BY m.ts DESC
            LIMIT ?
        ''', (max(1, min(100, int(limit or 20))),)).fetchall()
    finally:
        conn.close()
    out = [{'chat': r['chat'], 'name': r['name'] or chat_name(r['chat']),
            'reply': r['reply'], 'llm': int(r['llm'] or 0), 'mid': r['mid'] or '',
            'ts': r['ts'], 'text': r['text'] or '', 'media': r['media'] or ''}
           for r in rows]
    return {'ok': True, 'candidates': out, 'count': len(out)}


@app.get('/admin/candidates')
def admin_candidates(limit: int = 10):
    """The operator's own chat, waiting for a task.

    Same shape as /reply/candidates but only `reply='admin'`: the admin-chat routine
    reads one, does what it says with the comms bot's tools, and saves the answer as a
    draft. Deliberately absent from /reply/candidates, which is the small-talk writer -
    one inbound message must not produce both a real answer and "Got it.".
    """
    conn = db()
    try:
        rows = conn.execute('''
            SELECT c.id AS chat, c.name AS name, c.reply AS reply, c.llm AS llm,
                   m.mid AS mid, m.ts AS ts, m.text AS text, m.media AS media
            FROM chats c
            JOIN messages m ON m.chat = c.id
            WHERE c.llm = 1
              AND c.reply = 'admin'
              AND m.ts = (SELECT max(ts) FROM messages WHERE chat = c.id)
              AND m.from_me = 0
              AND NOT EXISTS (
                    SELECT 1 FROM drafts d
                    WHERE d.chat = c.id AND d.status = 'pending'
                      AND coalesce(d.reply_to, '') = coalesce(m.mid, '')
              )
            ORDER BY m.ts DESC
            LIMIT ?
        ''', (max(1, min(50, int(limit or 10))),)).fetchall()
    finally:
        conn.close()
    out = [{'chat': r['chat'], 'name': r['name'] or chat_name(r['chat']),
            'mid': r['mid'] or '', 'ts': r['ts'], 'text': r['text'] or '',
            'media': r['media'] or ''}
           for r in rows]
    return {'ok': True, 'candidates': out, 'count': len(out)}


class FlagsBody(BaseModel):
    chat: str
    llm: bool | None = None
    reply: str | None = None      # off | all | mention
    auto: bool | None = None      # auto-send, only ever with llm on
    ack: bool | None = None       # canned acknowledgement, for non-LLM chats
    voice: bool | None = None     # answer by voice note (Piper), independently


@app.post('/chat/flags')
def chat_flags(body: FlagsBody):
    """Mark a conversation for the agent: whether it is in scope for the LLM, how a
    reply should be triggered, and whether a draft may be sent automatically. The
    auto tick is a second gate on top of the LLM tick - turning LLM off clears it,
    and turning auto on with LLM off is refused rather than stored."""
    chat = body.chat.strip()
    if not chat:
        raise HTTPException(status_code=400, detail='chat is required')
    if body.reply is not None and body.reply not in ('off', 'all', 'mention', 'admin'):
        raise HTTPException(status_code=400, detail="reply must be off, all, mention or admin")
    with LOCK:
        c = CHATS.get(chat)
        if c is None:
            c = {'id': chat, 'name': chat_name(chat), 'last': '', 'ts': 0, 'unread': 0,
                 'llm': 0, 'reply': 'off', 'auto': 0, 'ack': 0, 'voice': 0}
        if body.llm is not None:
            c['llm'] = 1 if body.llm else 0
            if not body.llm:
                c['auto'] = 0          # one master switch, two gates
        if body.reply is not None:
            c['reply'] = body.reply
            if body.reply == 'off':
                c['auto'] = 0
        if body.auto is not None:
            c['auto'] = 1 if (body.auto and c.get('llm')) else 0
        if body.ack is not None:
            # Independent of the other three on purpose: it exists for the chats
            # the LLM does not answer, so it must survive llm=0 and reply=off.
            c['ack'] = 1 if body.ack else 0
        if body.voice is not None:
            # Answer by voice note. Independent too: a chat the agent answers can be
            # spoken, and so can a chat that only gets drafts.
            c['voice'] = 1 if body.voice else 0
        CHATS[chat] = c
        snapshot = dict(c)
    save_chat(snapshot)
    return {'ok': True, 'chat': chat, 'llm': int(snapshot.get('llm') or 0),
            'reply': snapshot.get('reply') or 'off', 'auto': int(snapshot.get('auto') or 0),
            'ack': int(snapshot.get('ack') or 0), 'voice': int(snapshot.get('voice') or 0)}


@app.get('/chat/flags')
def chat_flags_get(chat: str = Query(..., min_length=1)):
    """One chat's policy, for callers that must decide before drafting without
    pulling the whole list (the app's 100-chat window hides quiet conversations)."""
    row = None
    conn = db()
    try:
        row = conn.execute('SELECT id, name, llm, reply, auto, ack, voice FROM chats WHERE id = ?', (chat,)).fetchone()
    finally:
        conn.close()
    if row is None:
        raise HTTPException(status_code=404, detail='no such chat')
    return {'ok': True, 'chat': row['id'], 'name': row['name'] or chat_name(row['id']),
            'llm': int(row['llm'] or 0), 'reply': row['reply'] or 'off', 'auto': int(row['auto'] or 0),
            'ack': int(row['ack'] or 0), 'voice': int(row['voice'] or 0)}


class SendBody(BaseModel):
    to: str
    text: str


@app.post('/send')
def send(body: SendBody):
    if client is None or not body.to.strip() or not body.text.strip():
        raise HTTPException(status_code=400, detail='to and text are required')
    with LOCK:
        if STATE['state'] != 'ready':
            raise HTTPException(status_code=409, detail='not connected (%s)' % STATE['state'])
    try:
        jid = body.to.strip()
        resp = client.send_message(jid, body.text)
        # Keep the id the phone assigned: it is the anchor a later history sync needs
        # to page back over messages we failed to decode.
        mid = str(getattr(resp, 'ID', '') or '')
        remember(jid, '', body.text, time.time(), True, '', mid)
        return {'ok': True, 'to': jid, 'id': mid}
    except Exception as exc:
        note_error('send: %s' % exc)
        raise HTTPException(status_code=500, detail=str(exc)[:300])


class MediaBody(BaseModel):
    to: str
    data: str = ''          # base64 of the file, for a browser upload
    path: str = ''          # or a file already on this machine (the agent's route)
    name: str = ''          # original filename, used for the extension
    caption: str = ''


def ensure_ffprobe():
    """Put ffprobe on PATH for neonize, including when it was installed after this process
    started. `winget install Gyan.FFmpeg` writes the user PATH, but a running process keeps
    the environment it was born with - so the bridge would keep insisting ffmpeg is missing
    until a reboot. Look in the winget package folder directly and prepend it.
    """
    import glob
    import shutil
    found = shutil.which('ffprobe')
    if found:
        return os.path.dirname(found)
    roots = []
    local = os.environ.get('LOCALAPPDATA') or ''
    if local:
        roots.append(os.path.join(local, 'Microsoft', 'WinGet', 'Packages'))
        roots.append(os.path.join(local, 'Microsoft', 'WinGet', 'Links'))
    for root in roots:
        if not os.path.isdir(root):
            continue
        hits = glob.glob(os.path.join(root, 'Gyan.FFmpeg*', '**', 'bin', 'ffprobe.exe'), recursive=True)
        hits += glob.glob(os.path.join(root, 'ffprobe.exe'))
        if hits:
            bin_dir = os.path.dirname(hits[0])
            os.environ['PATH'] = bin_dir + os.pathsep + os.environ.get('PATH', '')
            print('whatsapp: ffprobe found at %s' % bin_dir, flush=True)
            return bin_dir
    return ''


def has_ffprobe():
    """neonize builds an audio message by asking ffprobe for its duration, and it does that
    after uploading: without ffprobe you get a FileNotFoundError and an orphaned upload.
    Check first so the page can say what is missing."""
    try:
        return bool(ensure_ffprobe())
    except Exception:
        return False


IMAGE_EXT = ('.jpg', '.jpeg', '.png', '.gif', '.webp', '.bmp')
AUDIO_EXT = ('.ogg', '.opus', '.m4a', '.mp3', '.wav', '.aac')


@app.post('/send-media')
def send_media(body: MediaBody):
    """Send an image, a document, or a voice note. The browser posts base64; the agent can
    post a path, because it runs on the same machine. One route for all of them keeps the
    page and wa_send from growing separate copies of the same logic."""
    if client is None or not body.to.strip():
        raise HTTPException(status_code=400, detail='to is required')
    if not body.data and not body.path:
        raise HTTPException(status_code=400, detail='data (base64) or path is required')
    with LOCK:
        if STATE['state'] != 'ready':
            raise HTTPException(status_code=409, detail='not connected (%s)' % STATE['state'])
    try:
        if body.path:
            with open(body.path, 'rb') as f:
                raw = f.read()
            name = body.name or os.path.basename(body.path)
        else:
            import base64
            payload = body.data.split(',', 1)[-1]
            raw = base64.b64decode(payload)
            name = body.name or 'upload'
        if len(raw) > 16 * 1024 * 1024:
            raise HTTPException(status_code=413, detail='file is larger than 16 MB')
        jid = body.to.strip()
        low = name.lower()
        if low.endswith(AUDIO_EXT) and not has_ffprobe():
            raise HTTPException(
                status_code=409,
                detail='voice notes need ffmpeg installed (neonize reads the duration with ffprobe); '
                       'run install.ps1 -Deps, or send the file as a document instead')
        resp = None
        if low.endswith(IMAGE_EXT):
            resp = client.send_image(jid, raw, caption=body.caption or '')
            text = '[image] ' + (body.caption or '')
        elif low.endswith(AUDIO_EXT):
            # ptt is the "hold to talk" voice note: WhatsApp shows a waveform and a play
            # button instead of a file attachment. neonize does not transcode, so the file
            # must already be OGG/Opus for the phone to treat it as a note.
            resp = client.send_audio(jid, raw, ptt=low.endswith(('.ogg', '.opus', '.m4a')))
            text = '[voice note] ' + (body.caption or '')
        else:
            resp = client.send_document(jid, raw, caption=body.caption or '', filename=name)
            text = '[document] ' + name
        mid = str(getattr(resp, 'ID', '') or '')
        # Keep our own copy and record it, so the picture appears in the thread straight
        # away (the phone never echoes our own message back to this device, so there is
        # nothing to download) and the agent can point a model at what it just sent.
        media = ''
        try:
            ext = os.path.splitext(name)[1].lower() or ''
            if mid and ext:
                media = media_rel(jid, mid, ext)
                dest = media_path(media)
                if dest:
                    os.makedirs(os.path.dirname(dest), exist_ok=True)
                    with open(dest, 'wb') as f:
                        f.write(raw)
        except Exception as exc:
            note_error('send-media copy: %s' % exc)
            media = ''
        if media and low.endswith(AUDIO_EXT):
            apply_transcript(jid, mid, transcribe(media_path(media)))
        remember(jid, '', text, time.time(), True, '', mid, media=media or None)
        return {'ok': True, 'to': jid, 'name': name, 'bytes': len(raw), 'id': mid, 'media': media}
    except HTTPException:
        raise
    except Exception as exc:
        note_error('send-media: %s' % exc)
        raise HTTPException(status_code=500, detail=str(exc)[:300])


class SyncBody(BaseModel):
    chat: str = ''          # empty = every known conversation
    count: int = 30
    anchor: str = 'oldest'  # oldest | newest - which message the phone pages back from
    mid: str = ''           # explicit anchor id, so the phone's semantics can be probed
    mid_from_me: bool = False
    mid_ts: float = 0


@app.post('/sync')
def sync_history(body: SyncBody):
    """Ask the phone for older messages. WhatsApp keeps no server-side archive for a
    linked device, so the only way back is to re-anchor on the oldest message we hold
    and let the phone answer with the ones before it. The answer arrives later as a
    HistorySync event, so this returns what it asked for, not what it got.

    The anchor is read from the database, not from the in-memory window: that window
    keeps the last 400 messages *by arrival*, so in a long conversation its oldest
    entry is the 400th newest and anchoring there pages forward, not back.
    """
    if client is None:
        raise HTTPException(status_code=409, detail='not connected')
    with LOCK:
        if STATE['state'] != 'ready':
            raise HTTPException(status_code=409, detail='not connected (%s)' % STATE['state'])
        targets = [body.chat] if body.chat.strip() else [c['id'] for c in CHATS.values()][:12]
        count = max(1, min(200, int(body.count or 30)))

    asked = []
    skipped = []
    for chat in targets:
        user = chat.split('@')[0].split(':')[0]
        server = chat.split('@')[1] if '@' in chat else 's.whatsapp.net'
        anchor = None
        if body.mid.strip() and body.chat.strip():
            anchor = {'mid': body.mid.strip(), 'from_me': bool(body.mid_from_me),
                      'ts': float(body.mid_ts or 0)}
        else:
            conn = db()
            try:
                order = 'DESC' if body.anchor == 'newest' else 'ASC'
                row = conn.execute(
                    "SELECT mid, from_me, ts FROM messages WHERE chat = ? AND coalesce(mid,'') <> '' "
                    "ORDER BY ts %s LIMIT 1" % order, (chat,)).fetchone()
            finally:
                conn.close()
            if row is not None:
                anchor = {'mid': row['mid'], 'from_me': bool(row['from_me']), 'ts': float(row['ts'])}
        if anchor is None:
            # Nothing stored for this chat yet. Ask anyway, with an empty anchor: the
            # phone may answer with the recent history of that conversation, and if it
            # ignores the request the cost is one no-op.
            if not body.chat.strip():
                skipped.append(chat + ' (no message id to anchor on)')
                continue
            try:
                client.request_history_sync(build_jid(user, server), '',
                                            False, int(time.time()), count)
                asked.append(chat)
                print('whatsapp: sync asked %s (no anchor, count %d)' % (chat, count), flush=True)
            except Exception as exc:
                skipped.append(chat + ': ' + str(exc)[:90])
            continue
        try:
            client.request_history_sync(build_jid(user, server), anchor['mid'],
                                        anchor['from_me'], int(anchor['ts']), count)
            asked.append(chat)
            print('whatsapp: sync asked %s anchor=%s fromMe=%s ts=%d count=%d'
                  % (chat, anchor['mid'], anchor['from_me'], int(anchor['ts']), count), flush=True)
        except Exception as exc:
            skipped.append(chat + ': ' + str(exc)[:90])
    return {'ok': True, 'asked': asked, 'skipped': skipped, 'count': count,
            'note': 'the phone answers asynchronously; refresh the conversation in a few seconds'}


@app.post('/repair')
def repair():
    """Re-decode placeholders from bytes already on disk. Idempotent, and the reason a
    parser fix no longer needs the phone to re-send anything."""
    try:
        return {'ok': True, **repair_messages()}
    except Exception as exc:
        raise HTTPException(status_code=500, detail=str(exc)[:300])


class ChatBody(BaseModel):
    chat: str


@app.post('/markread')
def mark_read(body: ChatBody):
    if client is None:
        raise HTTPException(status_code=409, detail='not connected')
    try:
        client.mark_read(body.chat)
    except Exception:
        pass
    with LOCK:
        if body.chat in CHATS:
            CHATS[body.chat]['unread'] = 0
            snap = dict(CHATS[body.chat])
        else:
            snap = None
    if snap:
        try:
            save_chat(snap)
        except Exception as exc:
            note_error('db: %s' % exc)
    return {'ok': True}


@app.post('/logout')
def logout(keep=False):
    """Unlink the device, and - unless `keep` - throw the archive away.

    A plain unlink means the account is gone, so its conversations must go too: leaving
    them would show the next phone's page the previous account's messages. A relink is
    the same account coming back with a larger history quota, so it keeps the rows and
    lets the new archive add to them.
    """
    global client
    try:
        if client is not None:
            client.logout()
    except Exception as exc:
        note_error('logout: %s' % exc)
    try:
        if client is not None:
            client.stop()
    except Exception:
        pass
    client = None
    # Remove the stored device as well: after an unlink its credentials are revoked,
    # and a fresh NewClient must pair rather than try to reuse a dead session (which
    # would sit at 'connecting' instead of showing a QR).
    try:
        for name in os.listdir(SESSION_DIR):
            p = os.path.join(SESSION_DIR, name)
            if os.path.isfile(p):
                os.remove(p)
    except Exception as exc:
        note_error('logout session: %s' % exc)
    with LOCK:
        STATE['state'] = 'logged_out'
        STATE['me'] = ''
        STATE['qr_png'] = b''
        if not keep:
            CHATS.clear()
            MESSAGES.clear()
            NAMES.clear()
            CONTACTS.clear()
    if keep:
        print('whatsapp: unlinked, archive kept for the next pairing', flush=True)
        request_restart()
        return {'ok': True, 'kept': True}
    # The archive belongs to the account that was just unlinked: leaving it behind
    # would show the next phone's page the previous account's conversations. The
    # history chunks go aside too - the repair pass replays them, so deleting only
    # the rows would put them back on the next start.
    wipe_archive('unlink', keep_copy=False)
    try:
        conn = db()
        try:
            conn.execute("DELETE FROM meta WHERE key = 'account'")
            conn.commit()
        finally:
            conn.close()
    except Exception:
        pass
    request_restart()
    return {'ok': True}


@app.post('/relink')
def relink():
    """Unlink, keep a copy, and ask for a fresh QR.

    How much history a linked device is allowed to import is decided at pairing - the
    phone answers with an archive capped by the quota the client advertises. Changing
    that quota therefore needs a new pairing, not a new request: this unlinks, keeps the
    database aside, and merges it back once the new session connects.
    """
    path = ''
    # Remember which phone the copy belongs to *before* logout clears STATE: a relink
    # with a different number must not merge the previous account's archive back.
    account = ''
    try:
        account = nice_me(STATE['me'])
    except Exception:
        account = ''
    if not account:
        account = get_meta('account')
    try:
        path = backup_db('pre-relink')
    except Exception as exc:
        raise HTTPException(status_code=500, detail='could not copy the archive: %s' % exc)
    logout(keep=True)             # unlink + clear the session, but keep the archive
    try:
        with open(MERGE_MARKER, 'w', encoding='utf-8') as f:
            json.dump({'path': path, 'at': time.time(), 'account': account}, f)
    except Exception as exc:
        note_error('relink marker: %s' % exc)
    # logout(keep=True) has already asked the process to leave; the replacement starts
    # with an empty session dir, so it prints a QR. Do not create a second client here:
    # an in-process replacement cannot be addressed afterwards.
    return {'ok': True, 'backup': os.path.basename(path), 'restart': True,
            'note': 'scan the QR from Linked devices; the copy is merged back when the phone connects'}


@app.post('/forget')
def forget():
    """Empty the archive without unlinking.

    The case this exists for: a different phone is about to be paired, or has just
    been. Unlinking alone leaves the previous account's conversations in the
    database, and a pending relink copy would put them back. This empties the live
    tables, drops any pending merge and forgets which account owned the archive, so
    the next pairing imports only its own history. A copy is written to
    jobs\\whatsapp-forget-<ts>.db first - this stops showing the rows, it does not
    destroy them.
    """
    path = wipe_archive('forget', keep_copy=True)
    drop_merge_marker()
    try:
        conn = db()
        try:
            conn.execute("DELETE FROM meta WHERE key = 'account'")
            conn.commit()
        finally:
            conn.close()
    except Exception as exc:
        note_error('forget meta: %s' % exc)
    print('whatsapp: archive cleared (copy: %s) - the next pairing starts clean'
          % (os.path.basename(path) or 'none'), flush=True)
    return {'ok': True, 'copy': os.path.basename(path), 'kept': True}


@app.post('/merge')
def merge():
    """Merge the newest pre-relink copy by hand, for when the automatic one did not run."""
    path = ''
    try:
        with open(MERGE_MARKER, encoding='utf-8') as f:
            path = (json.load(f) or {}).get('path') or ''
    except Exception:
        path = ''
    if not path:
        candidates = sorted(
            (os.path.join(os.path.dirname(DB_PATH), n)
             for n in os.listdir(os.path.dirname(DB_PATH))
             if n.startswith('whatsapp-pre-relink-') and n.endswith('.db')),
            key=os.path.getmtime)
        path = candidates[-1] if candidates else ''
    res = merge_backup(path)
    try:
        load_db()
    except Exception as exc:
        note_error('merge reload: %s' % exc)
    return {'ok': True, **res}


@app.on_event('startup')
def _start_client_when_listening():
    """Connect only after the port is bound. See the note in main(): a second copy must
    never reach WhatsApp, or it replaces the first one's stream and leaves a dead socket
    behind a 'ready' status."""
    threading.Thread(target=run_client, daemon=True).start()
    threading.Thread(target=startup_housekeeping, daemon=True).start()
    # An auto-send scheduled before a restart is dropped, not fired late: nobody is
    # watching for it and the conversation may have moved on.
    try:
        conn = db()
        try:
            n = conn.execute("UPDATE drafts SET status = 'cancelled' "
                             "WHERE status = 'pending' AND auto = 1 AND send_after > 0").rowcount
            if n:
                log_auto(conn, '', 0, 'cancelled',
                         '%d pending auto-send(s) dropped by a restart' % n)
                conn.commit()
        finally:
            conn.close()
    except Exception:
        pass
    threading.Thread(target=auto_loop, daemon=True).start()


def main():
    global TRANSCRIBE
    ap = argparse.ArgumentParser()
    ap.add_argument('--port', type=int, default=8120)
    ap.add_argument('--host', default='127.0.0.1')
    ap.add_argument('--no-transcribe', action='store_true',
                    help='do not transcribe voice notes (wa.transcribe off in Settings)')
    args = ap.parse_args()
    TRANSCRIBE = not args.no_transcribe

    # Two copies are easy to start (the dashboard revives a stopped bridge while a
    # scheduled task or a script starts another). The loser used to run the whole
    # startup - archive replay included - against a database the winner was writing,
    # which surfaced as "database is locked" and a bind error a minute later. Leave
    # before touching anything.
    try:
        import socket
        probe = socket.socket()
        try:
            probe.settimeout(0.5)
            busy = probe.connect_ex((args.host, args.port)) == 0
        finally:
            probe.close()
        if busy:
            print('whatsapp: port %d is already owned by a running bridge - leaving'
                  % args.port, flush=True)
            return
    except Exception:
        pass

    # Rehydrate before the client connects, so the first /chats from the page is not
    # an empty list while the archive sits on disk.
    try:
        load_db()
    except Exception as exc:
        print('whatsapp: could not read %s: %s' % (DB_PATH, exc), file=sys.stderr)
    # Chunks saved by a previous run that never made it into the database, and the
    # repair pass, both walk the whole archive. They used to run here - before uvicorn
    # bound the port - so a large account looked like a dead bridge for long enough
    # that the dashboard started another copy, and another. startup_housekeeping runs
    # them behind the server instead.
    # Two download threads: one slow file must not hold up the next message, and the
    # event handler itself must never wait on a download.
    for _ in range(2):
        threading.Thread(target=media_worker, daemon=True).start()
    # ffmpeg may have been installed after this shell was born; put ffprobe on PATH now so
    # a voice note can be sent without restarting the whole desktop.
    try:
        ensure_ffprobe()
    except Exception:
        pass

    # The client is started by the startup hook above, not here. Two copies can be launched
    # in the same instant (the dashboard revives a stopped bridge while a task starts
    # another); both would connect as the same device and WhatsApp kicks one with "stream
    # replaced", leaving the survivor with a dead socket that still reports "ready" - so
    # every send then fails with "websocket not connected". Starting the client only once
    # the port is actually bound means the loser never connects at all.
    import uvicorn
    uvicorn.run(app, host=args.host, port=args.port, log_level='warning')


if __name__ == '__main__':
    main()
