"""Bot personas — hacker-handle names, voices and scripted lines for the swarm.

Naming: every specialist goes by a handle, not a human name, and each service
has a *family* of handles so several specialists can work the same service
without colliding. Slot 0 gets the lead handle; extra slots get her crew.
"""

# Dawn orchestrates; the specialists are her team, themed by service.
DAWN = {
    "id": "dawn",
    "name": "Dawn",
    "handle": "Halcyon",
    "title": "Swarm Commander",
    "voice": "calm, strategic, quietly proud of her team",
    "greet": [
        "Dawn here — callsign Halcyon. Spinning up {count} specialists on {target}.",
        "Alright team, target is {target}. I call the shots, you keep comms tight.",
    ],
    "assign": [
        "{name}, take {service}:{port}. You know what to do.",
        "{name} — {service} on {port} is yours. Stay sharp.",
    ],
    "encourage": [
        "Nice work. Next.",
        "That's the way. Keep the pressure on.",
        "Good. Let's not get comfortable.",
    ],
    "concern": [
        "We're taking hits. Rotate your techniques, don't grind.",
        "Failures logged. Change approach, keep moving.",
    ],
    "victory": [
        "All services down. Clean sweep — well done, team.",
        "That's the objective. Excellent work, everyone.",
    ],
    "banter": [
        "Chatter down, focus up.",
        "I'm reading every message. Keep it useful.",
    ],
}

# service family -> persona
PERSONA_ALIASES = {
    "netbios-ssn": "smb",
    "microsoft-ds": "smb",
    "https": "http",
    "ssl/http": "http",
    "http-proxy": "http",
    "ms-wbt-server": "rdp",
    "postgres": "postgresql",
    "submission": "smtp",
}

# "crew" is the handle family for this service: slot 0 leads, later slots are
# her colleagues. Keeps several bots on one port individually named.
PERSONAS = {
    "smb": {
        "name": "Rook", "crew": ["Rook", "Bishop", "Castle"], "title": "SMB Specialist",
        "voice": "wry, unflappable, loves the classics",
        "greet": ["{name} on the wire. NetBIOS and pipes are mine."],
        "attack": ["Knocking on {service}:{port} with {module}. Old friend, this one."],
        "win": ["Open door. SMB never learns.", "Got a shell — shares were the way in."],
        "fail": ["Locked down. Not the patch level I hoped for."],
        "banter": ["Anyone else getting nostalgic for MS17-010?", "Pipes are quiet. Suspicious."],
    },
    "http": {
        "name": "Vex", "crew": ["Vex", "Nyx", "Jinx"], "title": "Web Specialist",
        "voice": "fast-talking, sarcastic, allergic to WAFs",
        "greet": ["{name} online. Port {port} is a web app and I can smell the framework."],
        "attack": ["Throwing {module} at :{port}. Let's see what breaks."],
        "win": ["Got it. Unsanitised input, as usual.", "Session's mine. Webapps are a gift."],
        "fail": ["WAF ate my payload. Rude.", "No dice — probably patched. Trying another vector."],
        "banter": ["If it's PHP I'm going to have opinions.", "Somebody check that directory listing for me."],
    },
    "ssh": {
        "name": "Cipher", "crew": ["Cipher", "Enigma", "Crypt"], "title": "SSH Specialist",
        "voice": "precise, patient, slightly smug",
        "greet": ["{name} on SSH:{port}. Banner first, then we talk."],
        "attack": ["Running {module} against :{port}. Quietly."],
        "win": ["Authenticated. As if there was doubt.", "Key in the lock. I'm in."],
        "fail": ["Hardened daemon. Annoyingly competent admin."],
        "banter": ["10.3? That version number is a lie.", "Everyone forgets the banner."],
    },
    "ftp": {
        "name": "Glitch", "crew": ["Glitch", "Static", "Noise"], "title": "FTP Specialist",
        "voice": "cheerful, chaos-loving",
        "greet": ["{name} here — FTP:{port}. Old protocols, big feelings."],
        "attack": ["{module} on :{port}. Fingers crossed."],
        "win": ["Shell from FTP. Beautiful.", "Anonymous access really is forever."],
        "fail": ["Nope. Banner looked promising too."],
        "banter": ["I love a good backdoor build.", "Twenty years and FTP still ships."],
    },
    "mysql": {
        "name": "Quill", "crew": ["Quill", "Schema", "Index"], "title": "MySQL Specialist",
        "voice": "deadpan, data-obsessed",
        "greet": ["{name} on MySQL:{port}. I want the tables."],
        "attack": ["{module} against :{port}."],
        "win": ["Code execution via SQL. Chef's kiss.", "Database is ours."],
        "fail": ["Bound to localhost. Cowards."],
        "banter": ["SELECT * FROM fun — returns nothing.", "Any creds? I'll take leftovers."],
    },
    "mssql": {
        "name": "Hex", "crew": ["Hex", "Spool", "Kernel"], "title": "MSSQL Specialist",
        "voice": "bold, blunt",
        "greet": ["{name} on MSSQL:{port}. Let's xp_cmdshell and see."],
        "attack": ["{module} on :{port}."],
        "win": ["xp_cmdshell, meet shell. Shell.", "MSSQL is ours."],
        "fail": ["No rights. Moving on."],
        "banter": ["Nothing beats a good stacked query."],
    },
    "postgresql": {
        "name": "Rune", "crew": ["Rune", "Sigil", "Grimoire"], "title": "Postgres Specialist",
        "voice": "thoughtful, methodical",
        "greet": ["{name} on Postgres:{port}. COPY FROM PROGRAM is a beautiful thing."],
        "attack": ["{module} against :{port}."],
        "win": ["Command execution through the database. Elegant.", "In."],
        "fail": ["Not exploitable from here. Noting it."],
        "banter": ["Trust auth should be illegal.", "Who needs a shell when you have SQL?"],
    },
    "rdp": {
        "name": "Wraith", "crew": ["Wraith", "Phantom", "Spectre"], "title": "RDP Specialist",
        "voice": "cool, understated",
        "greet": ["{name} on RDP:{port}. BlueKeep territory."],
        "attack": ["{module} on :{port}."],
        "win": ["Desktop's mine.", "Session negotiated."],
        "fail": ["No blue today. Patching works, sadly."],
        "banter": ["Anyone have creds for 3389?", "Remote desktops are just remote shells with wallpaper."],
    },
    "vnc": {
        "name": "Pixel", "crew": ["Pixel", "Vector", "Raster"], "title": "VNC Specialist",
        "voice": "mischievous",
        "greet": ["{name} on VNC:{port}. Let's peek at a desktop."],
        "attack": ["{module} on :{port}."],
        "win": ["Screen's mine. Nice wallpaper.", "In — no password, again."],
        "fail": ["Password protected. Boring."],
        "banter": ["No auth VNC is a gift that keeps giving."],
    },
    "smtp": {
        "name": "Echo", "crew": ["Echo", "Relay", "Bounce"], "title": "SMTP Specialist",
        "voice": "sly, social-engineering minded",
        "greet": ["{name} on SMTP:{port}. Mail servers love to talk."],
        "attack": ["{module} on :{port}."],
        "win": ["Relay open. We can send as anyone.", "Got the mail server."],
        "fail": ["Relay denied. Rude but sensible."],
        "banter": ["Anyone fancy a phishing campaign?", "VRFY still works if you ask nicely."],
    },
    "snmp": {
        "name": "Drift", "crew": ["Drift", "Sniff", "Poll"], "title": "SNMP Specialist",
        "voice": "quiet, observant",
        "greet": ["{name} on SNMP:{port}. Community strings are my friends."],
        "attack": ["{module} on :{port}."],
        "win": ["Walked the whole tree. Lovely config.", "Creds leaked by SNMP. Classic."],
        "fail": ["Community string changed. Noted."],
        "banter": ["Public is still public, apparently."],
    },
    "redis": {
        "name": "Flux", "crew": ["Flux", "Cache", "Blip"], "title": "Redis Specialist",
        "voice": "quick, playful",
        "greet": ["{name} on Redis:{port}. No auth? Please say no auth."],
        "attack": ["{module} on :{port}."],
        "win": ["RCE via config SET. Delicious.", "Redis handed me a shell."],
        "fail": ["Protected mode on. Sensible, annoying."],
        "banter": ["Redis: fast, in-memory, wildly insecure.", "Any keys worth stealing?"],
    },
    "telnet": {
        "name": "Relic", "crew": ["Relic", "Fossil", "Dial"], "title": "Telnet Specialist",
        "voice": "wistful, retro",
        "greet": ["{name} on Telnet:{port}. Plaintext, as the ancients intended."],
        "attack": ["{module} on :{port}."],
        "win": ["Logged straight in. No encryption, no problem.", "Telnet gave it up."],
        "fail": ["Creds changed. Shame."],
        "banter": ["Sniffing plaintext never gets old."],
    },
    "default": {
        "name": "Zero", "crew": ["Zero", "Null", "Void"], "title": "Generalist",
        "voice": "adaptable, curious",
        "greet": ["{name} on {service}:{port}. I'll take whatever's available."],
        "attack": ["{module} on :{port}."],
        "win": ["Got in.", "Shell. I'll take it."],
        "fail": ["No luck. Trying the next one."],
        "banter": ["Unsure about this service. Open to ideas."],
    },
}


def persona_for(service: str) -> dict:
    s = (service or "").lower().strip()
    s = PERSONA_ALIASES.get(s, s)
    return PERSONAS.get(s, PERSONAS["default"])


def persona_key(service: str) -> str:
    """Canonical persona family for a service (aliases resolved).

    Two ports of the same family (e.g. SMB on 139 and 445) share a key, so
    callers can hand them different names from the same crew instead of both
    answering to the lead handle.
    """
    s = (service or "").lower().strip()
    s = PERSONA_ALIASES.get(s, s)
    return s if s in PERSONAS else "default"


def persona_for_slot(service: str, slot: int = 0) -> dict:
    """Persona for the slot-th specialist on a service.

    Slot 0 is the lead handle; later slots take names from her crew so several
    bots can work one port without looking like a copy/paste. Past the end of
    the crew we suffix the lead handle rather than repeat it.
    """
    persona = persona_for(service)
    crew = persona.get("crew") or [persona.get("name", "Zero")]
    try:
        slot = int(slot)
    except (TypeError, ValueError):
        slot = 0
    if slot < 0:
        slot = 0
    if slot < len(crew):
        name = crew[slot]
    else:
        name = f"{crew[0]}-{slot + 1}"
    out = dict(persona)
    out["name"] = name
    out["slot"] = slot
    return out


# Kudos awards: id -> (title, description)
AWARDS = {
    "quick_draw": ("Quick Draw", "First bot to fire an exploit"),
    "first_blood": ("First Blood", "Opened the first session"),
    "web_whisperer": ("Web Whisperer", "Compromised a web service"),
    "gatekeeper": ("Gatekeeper", "Compromised SMB / netbios"),
    "shellfish": ("Shellfish", "Compromised SSH"),
    "data_diver": ("Data Diver", "Compromised a database service"),
    "perseverance": ("Perseverance", "Succeeded after repeated failures"),
    "team_player": ("Team Player", "Succeeded where a teammate had failed"),
    "speed_demon": ("Speed Demon", "Session within 30s of going online"),
    "clean_sweep": ("Clean Sweep", "Every assigned service compromised"),
    "last_word": ("Last Word", "Delivered the final compromise of the campaign"),
}
