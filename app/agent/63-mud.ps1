# agent\63-mud.ps1
#
# Memory for a text world: rooms, exits, and the things that are worth knowing.
#
# Be clear about what this is. The model does not learn: its weights never change.
# What improves is a map and a notebook that persist between sessions and are put
# in front of it the next time - which is the part that makes a MUD agent stop
# walking into the same wall twice.
#
# Rooms live in memories.db (a table, because "which room had the shop" is a query)
# and tips live in the ordinary memories table, scoped to project "mud:<world>".
# Both are durable: nothing can rebuild them from a transcript.

function Get-MudWorldKey {
    param([string]$World)

    $w = ([string]$World).Trim()
    if (-not $w) { return '' }
    # Accept "host:port", "host 23", or a bare host; normalise the separator so the
    # same game is one world however it was typed.
    $w = $w -replace '\s+', ':'
    $w = $w -replace '::+', ':'
    return $w
}

function Initialize-MudStore {
    param($A)

    if (-not (Get-SqliteExe $A)) { return $false }
    $sql = @'
PRAGMA journal_mode = WAL;
CREATE TABLE IF NOT EXISTS mud_rooms (
    world TEXT NOT NULL,
    room  TEXT NOT NULL,
    exits TEXT NOT NULL DEFAULT '',
    notes TEXT NOT NULL DEFAULT '',
    at    REAL NOT NULL DEFAULT 0,
    PRIMARY KEY (world, room)
);
'@
    $null = Invoke-MemorySql $A $sql
    return $true
}

function Save-MudRoom {
    param($A, [string]$World, [string]$Room, [string]$Exits = '', [string]$Notes = '')

    if (-not (Get-SqliteExe $A)) { return $false }
    [void](Initialize-MudStore $A)
    $sql = 'INSERT INTO mud_rooms (world, room, exits, notes, at) VALUES (' +
        (ConvertTo-SqlText $World) + ',' + (ConvertTo-SqlText $Room) + ',' +
        (ConvertTo-SqlText $Exits) + ',' + (ConvertTo-SqlText $Notes) + ',' +
        (ConvertTo-SqlText (Now-Unix)) + ')' +
        ' ON CONFLICT(world, room) DO UPDATE SET ' +
        'exits = CASE WHEN excluded.exits <> '''' THEN excluded.exits ELSE mud_rooms.exits END, ' +
        'notes = CASE WHEN excluded.notes <> '''' THEN excluded.notes ELSE mud_rooms.notes END, ' +
        'at = excluded.at;'
    $null = Invoke-MemorySql $A $sql
    return $true
}

function Get-MudRooms {
    param($A, [string]$World, [int]$Limit = 40)

    if (-not (Get-SqliteExe $A)) { return @() }
    [void](Initialize-MudStore $A)
    $sql = 'SELECT world, room, exits, notes, at FROM mud_rooms WHERE world = ' + (ConvertTo-SqlText $World) +
        ' ORDER BY at DESC LIMIT ' + [int][Math]::Max(1, $Limit) + ';'
    return @(Invoke-MemorySql $A $sql -Json)
}

function Get-MudTools {
    @(
        [pscustomobject]@{
            name        = 'mud_recall'
            policy      = 'allow'
            description = 'What you already know about a text world (MUD/BBS): the rooms mapped so far and notes about quests, shops, dangers or commands. Call this BEFORE typing into a world you have visited, and pass the same world string (host:port) every time.'
            parameters  = @{
                type = 'object'
                properties = @{
                    world = @{ type = 'string'; description = 'host:port, e.g. games.world.co.uk:23' }
                    query = @{ type = 'string'; description = 'Words to look for in the notes, optional' }
                    limit = @{ type = 'integer'; description = 'How many rooms and notes, default 40' }
                }
                required = @('world')
            }
            handler     = 'Invoke-MudRecall'
        }
        [pscustomobject]@{
            name        = 'mud_map'
            policy      = 'allow'
            description = 'Record one room and its exits, or list the rooms already recorded when called without a room. Do this as you explore: a map written down survives the session, the model''s memory does not.'
            parameters  = @{
                type = 'object'
                properties = @{
                    world = @{ type = 'string'; description = 'host:port' }
                    room  = @{ type = 'string'; description = 'Room name as the game prints it; omit to list' }
                    exits = @{ type = 'string'; description = 'Exits, e.g. "n,e,down" or the game''s own line' }
                    notes = @{ type = 'string'; description = 'What is here: shop, guard, water, quest giver' }
                }
                required = @('world')
            }
            handler     = 'Invoke-MudMap'
        }
        [pscustomobject]@{
            name        = 'mud_note'
            policy      = 'allow'
            description = 'Save one durable fact about a world: a quest step, a working command, a danger, a price, a death not to repeat. Keep it short and concrete; it is read back with mud_recall.'
            parameters  = @{
                type = 'object'
                properties = @{
                    world = @{ type = 'string'; description = 'host:port' }
                    text  = @{ type = 'string'; description = 'The fact, one or two sentences' }
                    kind  = @{ type = 'string'; description = 'note, quest, danger, command, or shop' }
                    tags  = @{ type = 'string'; description = 'Space-separated keywords' }
                }
                required = @('world', 'text')
            }
            handler     = 'Invoke-MudNote'
        }
    )
}

function Invoke-MudRecall {
    param($A, $Job, $ArgsObj)

    $world = ''
    if ($ArgsObj -and $ArgsObj.world) { $world = Get-MudWorldKey ([string]$ArgsObj.world) }
    if (-not $world) { return 'mud_recall needs a world, e.g. {"world":"games.world.co.uk:23"}' }

    $limit = 40
    if ($ArgsObj -and $ArgsObj.limit) { $limit = [Math]::Min(100, [Math]::Max(1, [int]$ArgsObj.limit)) }

    $rooms = @(Get-MudRooms $A $world $limit)

    $q = ''
    if ($ArgsObj -and $ArgsObj.query) { $q = [string]$ArgsObj.query }
    $notes = @()
    try {
        $project = 'mud:' + $world
        if ($q.Trim()) { $notes = @(Find-AgentMemory $A -Query $q -Project $project -Limit 12) }
        else { $notes = @(List-AgentMemory $A -Limit 12 -Project $project) }
    } catch { }

    if (-not $rooms.Count -and -not $notes.Count) {
        return ("nothing recorded for " + $world + " yet. Explore, then mud_map the rooms and mud_note what you learn.")
    }

    $out = @("what you know about " + $world + ":")
    if ($rooms.Count) {
        # Do not dump everything. With the atlas seeded into mud_rooms this was
        # 400 rows of notes in one tool result - tens of thousands of prompt tokens
        # in a single step, which is what made a step take minutes.
        $shown = @($rooms | Select-Object -First 12)
        $out += ''
        $out += ("rooms: {0} recorded; the 12 most recent are listed. The rest are in the atlas - use atlas_search or atlas_route to find them." -f $rooms.Count)
        foreach ($r in $shown) {
            $line = '- ' + [string]$r.room
            if ($r.exits) { $line += '  exits: ' + [string]$r.exits }
            $note = ([string]$r.notes -replace '\s+', ' ').Trim()
            if ($note -like '[atlas]*') { $note = 'atlas hint' }
            if ($note -and $note.Length -gt 120) { $note = $note.Substring(0, 120) + '...' }
            if ($note) { $line += '  (' + $note + ')' }
            $out += $line
        }
    }
    if ($notes.Count) {
        $out += ''
        $out += "notes ($($notes.Count)):"
        foreach ($n in @($notes | Select-Object -First 8)) {
            $text = ([string]$n.text -replace '\s+', ' ').Trim()
            if ($text.Length -gt 180) { $text = $text.Substring(0, 180) + '...' }
            $out += ('- [' + [string]$n.kind + '] ' + $text)
        }
    }
    return ($out -join "`n")
}

function Invoke-MudMap {
    param($A, $Job, $ArgsObj)

    $world = ''
    if ($ArgsObj -and $ArgsObj.world) { $world = Get-MudWorldKey ([string]$ArgsObj.world) }
    if (-not $world) { return 'mud_map needs a world, e.g. {"world":"games.world.co.uk:23"}' }

    $room = ''
    if ($ArgsObj -and $ArgsObj.room) { $room = ([string]$ArgsObj.room).Trim() }
    if (-not $room) {
        $existing = @(Get-MudRooms $A $world 60)
        if (-not $existing.Count) { return "no rooms recorded for $world yet" }
        $out = @("$($existing.Count) room(s) in " + $world + ":")
        foreach ($r in $existing) {
            $line = '- ' + [string]$r.room
            if ($r.exits) { $line += '  exits: ' + [string]$r.exits }
            if ($r.notes) { $line += '  (' + [string]$r.notes + ')' }
            $out += $line
        }
        return ($out -join "`n")
    }

    $exits = ''
    $notes = ''
    if ($ArgsObj.exits) { $exits = [string]$ArgsObj.exits }
    if ($ArgsObj.notes) { $notes = [string]$ArgsObj.notes }
    $ok = Save-MudRoom $A $world $room $exits $notes
    if (-not $ok) { return 'could not save the room (jobs\memories.db unavailable)' }
    Write-ConsoleLine ('mud  mapped ' + $world + ' / ' + $room) -Kind debug
    return ('mapped ' + $room + ' in ' + $world + $(if ($exits) { ' (exits: ' + $exits + ')' } else { '' }))
}

function Invoke-MudNote {
    param($A, $Job, $ArgsObj)

    $world = ''
    if ($ArgsObj -and $ArgsObj.world) { $world = Get-MudWorldKey ([string]$ArgsObj.world) }
    if (-not $world) { return 'mud_note needs a world, e.g. {"world":"games.world.co.uk:23"}' }

    $text = ''
    if ($ArgsObj -and $ArgsObj.text) { $text = [string]$ArgsObj.text }
    if (-not $text.Trim()) { return 'mud_note needs text' }

    $kind = 'note'
    if ($ArgsObj.kind) { $kind = [string]$ArgsObj.kind }
    $tags = ''
    if ($ArgsObj.tags) { $tags = [string]$ArgsObj.tags }

    $id = Save-AgentMemory -A $A -Text $text -Project ('mud:' + $world) -Kind $kind -Tags $tags -Job ([string]$Job.id)
    if ($id -le 0) { return 'could not save the note (jobs\memories.db unavailable)' }
    return ('saved note #' + $id + ' about ' + $world)
}
