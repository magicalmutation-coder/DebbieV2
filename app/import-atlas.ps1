# import-atlas.ps1
#
# Turn the Shades atlas page into data the app can use.
#
#   pwsh -File .\import-atlas.ps1                  # fetch, extract, write data\shades-atlas.json
#   pwsh -File .\import-atlas.ps1 -File atlas.html # use a saved copy instead of the network
#   pwsh -File .\import-atlas.ps1 -Seed            # also write the rooms into jobs\memories.db
#
# The page carries the whole world as two inline constants:
#   const DATA = { rooms: [...], conns: [...], notes: [...] }
# A room is [id, name, x, y, width, height, extra]; a connection is
# [from, to, startDir, endDir, startType, endType, oneWay]; a note is [x, y, text].
#
# Two corrections to the usual reading of that format, both measured against the
# real data rather than assumed:
#   * the direction field is a 16-point compass index (0=N, 1=NNE, 2=NE, ...),
#     not just the eight mains;
#   * IN/OUT/UP/DOWN are the TYPE field (1..4), and the direction field is noise
#     whenever the type is set - which is the only place odd codes appear.
#
# Nothing here decides what the room text means; it only makes the graph, plus the
# derived things that are cheap and true (components, dead ends, nearest-landmark
# regions).

param(
    [string]$Source = 'https://shades.thestrongs.org/shades_atlas.html',
    [string]$File = '',
    [string]$Out = '',
    [switch]$Seed,
    [string]$World = 'games.world.co.uk:23'
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
if (-not $Out) { $Out = Join-Path $root 'data\shades-atlas.json' }

$dirNames = @('n', 'nne', 'ne', 'ene', 'e', 'ese', 'se', 'sse', 's', 'ssw', 'sw', 'wsw', 'w', 'wnw', 'nw', 'nnw')
# The atlas page carries the mapper's typos. The game prints the real name, and a
# room is looked up by name everywhere, so fix the ones we have met in play here
# rather than teach every caller to cope.
$nameFixes = @{
    'mAd kings room' = 'Mad Kings Room'
    'natural cavern' = 'Natural Cavern'
}
# An ARRAY, not a hashtable: JSON numbers arrive as Int64 and a hashtable keyed by
# Int32 does not match them, so every lookup silently fell through to the compass
# name and an UP exit was recorded as "wnw".
$kindNames = @('', 'in', 'out', 'up', 'down')

# Rooms that mark a region. The atlas does not store areas: its own UI lets the
# operator draw them and keeps them in localStorage. These are the landmarks the
# hand-off named; every other room is coloured by the landmark it is nearest to
# when walking, which is a hint about where you are, not a claim about the map.
# The game's own room names are untidy ("In the Black Tower", "By the lava pit",
# " Entrance to ...Emporium."), so each entry carries the label to show and the
# words to find it by.
$landmarks = @(
    @{ label = 'Lost in Darkness';      match = 'Lost in Darkness' }
    @{ label = 'Entrance Tunnel';       match = 'Entrance Tunnel' }
    @{ label = 'Rat Shrine';            match = 'Rat Shrine' }
    @{ label = 'Drawbridge';            match = 'Drawbridge' }
    @{ label = 'Castle Courtyard';      match = 'Castle Courtyard' }
    @{ label = 'The Kings Bedroom';     match = 'Kings BEdroom' }
    @{ label = 'Black Tower';           match = 'In the Black Tower (Sirens)' }
    @{ label = 'Singing Pillars';       match = 'Shrine above the pillars' }
    @{ label = 'Ruined City';           match = 'Entrance to Ruined City' }
    @{ label = 'Lordants Arena';        match = 'Lordants Arena' }
    @{ label = 'Death-Maze';            match = 'In the Death-Maze' }
    @{ label = 'Ambushbug';             match = "Entrance to Ambushbug's Chaos Emporium" }
    @{ label = 'Hermits';               match = 'Hermits Living Room' }
    @{ label = 'Frozen God';            match = 'Before the Frozen God' }
    @{ label = 'Lava Pit';              match = 'By the lava pit' }
    @{ label = 'Mansion';               match = 'Main Gate to Mansion' }
    @{ label = 'Shifting Sands';        match = 'Amidst the Shifting Sands 5' }
    @{ label = 'Moats Bank';            match = 'Moats Bank' }
    @{ label = 'City';                  match = 'Mocad Lane' }
)

function Normalize-RoomName {
    # Trim, collapse runs of spaces, drop a trailing full stop, case-fold. The
    # atlas has "Entrance to Death-Maze." and " Entrance to ...Emporium." - the
    # game's own text, not a mistake to fix in the data.
    param([string]$Name)
    $s = [string]$Name
    if (-not $s) { return '' }
    $s = ($s -replace '\s+', ' ').Trim()
    $s = $s.TrimEnd('.')
    return $s.ToLowerInvariant()
}

function Get-JsObjectText {
    # The DATA literal is JSON apart from being a JS statement, but it is 64 KB on
    # one line: find its closing brace by counting, ignoring braces in strings.
    param([string]$Text, [int]$Start)

    $depth = 0
    $inStr = $false
    $esc = $false
    for ($i = $Start; $i -lt $Text.Length; $i++) {
        $c = $Text[$i]
        if ($inStr) {
            if ($esc) { $esc = $false; continue }
            if ($c -eq '\') { $esc = $true; continue }
            if ($c -eq '"') { $inStr = $false }
            continue
        }
        if ($c -eq '"') { $inStr = $true; continue }
        if ($c -eq '{') { $depth++; continue }
        if ($c -eq '}') {
            $depth--
            if ($depth -eq 0) { return $Text.Substring($Start, $i - $Start + 1) }
        }
    }
    return ''
}

function Get-DirName {
    param([int]$Code)
    if ($Code -ge 0 -and $Code -lt $dirNames.Count) { return $dirNames[$Code] }
    return ''
}

Write-Host 'atlas: loading source'
if ($File) {
    if (-not (Test-Path -LiteralPath $File)) { throw "no such file: $File" }
    $html = [System.IO.File]::ReadAllText($File)
} else {
    $resp = Invoke-WebRequest $Source -UseBasicParsing -TimeoutSec 60
    $html = [string]$resp.Content
}
if (-not $html) { throw 'the page came back empty' }

$dataAt = $html.IndexOf('const DATA')
if ($dataAt -lt 0) { throw 'the page has no "const DATA" - did it change shape?' }
$jsonText = Get-JsObjectText $html ($html.IndexOf('{', $dataAt))
if (-not $jsonText) { throw 'could not find the end of the DATA literal' }
$raw = $jsonText | ConvertFrom-Json
Write-Host ("atlas: rooms={0} conns={1} notes={2}" -f @($raw.rooms).Count, @($raw.conns).Count, @($raw.notes).Count)

# The almanac is a separate constant: creatures and items compiled from play logs.
# Fields come from the page's own table headers - a creature is
# [name, power, value, maxStamina, sightings] and an item is
# [name, description, weight, value, rooms[], lowConfidence].
$items = New-Object System.Collections.Generic.List[object]
$creatures = New-Object System.Collections.Generic.List[object]
$almanacAt = $html.IndexOf('const ALMANAC')
if ($almanacAt -ge 0) {
    $almanacText = Get-JsObjectText $html ($html.IndexOf('{', $almanacAt))
    if ($almanacText) {
        $almanac = $almanacText | ConvertFrom-Json
        foreach ($it in @($almanac.items)) {
            if (-not $it -or $it.Count -lt 5) { continue }
            $items.Add([pscustomobject]@{
                name      = [string]$it[0]
                desc      = [string]$it[1]
                weight    = $(if ($null -ne $it[2]) { [int]$it[2] } else { -1 })
                value     = $(if ($null -ne $it[3]) { [int]$it[3] } else { -1 })
                rooms     = [object[]]@($it[4] | ForEach-Object { [string]$_ })
                lowConf   = [bool]$it[5]
            })
        }
        foreach ($c in @($almanac.creatures)) {
            if (-not $c -or $c.Count -lt 5) { continue }
            $creatures.Add([pscustomobject]@{
                name       = [string]$c[0]
                power      = [int]$c[1]
                value      = [int]$c[2]
                maxStamina = [int]$c[3]
                seen       = [int]$c[4]
            })
        }
    }
}
Write-Host ("atlas: items={0} creatures={1}" -f $items.Count, $creatures.Count)

# ---- rooms -------------------------------------------------------------------
$rooms = New-Object System.Collections.Generic.List[object]
$byId = @{}
foreach ($r in @($raw.rooms)) {
    if (-not $r -or $r.Count -lt 6) { continue }
    $nm = [string]$r[1]
    $fixKey = $nm.ToLowerInvariant()
    if ($nameFixes.ContainsKey($fixKey)) { $nm = [string]$nameFixes[$fixKey] }
    $room = [pscustomobject]@{
        id    = [int]$r[0]
        name  = $nm
        x     = [int]$r[2]
        y     = [int]$r[3]
        w     = [int]$r[4]
        h     = [int]$r[5]
        extra = [string]$r[6]
    }
    $rooms.Add($room)
    $byId[$room.id] = $room
}

# ---- links -------------------------------------------------------------------
# endDir/endType describe the way back INTO the from-room, so a two-way link gives
# both sides a direction. oneWay links only give the from-side one.
$links = New-Object System.Collections.Generic.List[object]
foreach ($c in @($raw.conns)) {
    if (-not $c -or $c.Count -lt 7) { continue }
    $from = [int]$c[0]
    $to = [int]$c[1]
    if (-not $byId.ContainsKey($from) -or -not $byId.ContainsKey($to)) { continue }
    $startType = [int]$c[4]
    $endType = [int]$c[5]
    $dir = ''
    if ($startType -ge 1 -and $startType -le 4) { $dir = $kindNames[$startType] }
    if (-not $dir) { $dir = Get-DirName ([int]$c[2]) }
    $back = ''
    if ($endType -ge 1 -and $endType -le 4) { $back = $kindNames[$endType] }
    if (-not $back) { $back = Get-DirName ([int]$c[3]) }
    $links.Add([pscustomobject]@{
        from    = $from
        to      = $to
        dir     = $dir
        back    = $back
        oneWay  = [bool]$c[6]
    })
}

# ---- notes -------------------------------------------------------------------
# A note is a free-map annotation at a coordinate. Attaching it to the nearest
# room inside one room-width is useful; anything further out stays free-floating.
$notes = New-Object System.Collections.Generic.List[object]
foreach ($n in @($raw.notes)) {
    if (-not $n -or $n.Count -lt 3) { continue }
    $nx = [int]$n[0]; $ny = [int]$n[1]
    $near = $null
    $best = [double]::MaxValue
    foreach ($r in $rooms) {
        $dx = [double]($r.x - $nx); $dy = [double]($r.y - $ny)
        $d = [Math]::Sqrt($dx * $dx + $dy * $dy)
        if ($d -lt $best) { $best = $d; $near = $r }
    }
    $notes.Add([pscustomobject]@{
        x    = $nx
        y    = $ny
        text = [string]$n[2]
        room = $(if ($near -and $best -le 220) { [int]$near.id } else { 0 })
        dist = [int][Math]::Round($best)
    })
}

# ---- graph -------------------------------------------------------------------
$adj = @{}
foreach ($r in $rooms) { $adj[$r.id] = New-Object System.Collections.Generic.List[object] }
foreach ($l in $links) {
    $adj[$l.from].Add([pscustomobject]@{ to = $l.to; dir = $l.dir; oneWay = $l.oneWay })
    if (-not $l.oneWay) {
        $backDir = $l.back
        if (-not $backDir) { $backDir = '' }
        $adj[$l.to].Add([pscustomobject]@{ to = $l.from; dir = $backDir; oneWay = $l.oneWay })
    }
}

# Components: which rooms are reachable from which, ignoring direction (a MUD is
# walked in both directions; a one-way link does not make a room unreachable).
$undirected = @{}
foreach ($r in $rooms) { $undirected[$r.id] = New-Object System.Collections.Generic.List[int] }
foreach ($l in $links) {
    $undirected[$l.from].Add($l.to)
    if (-not $l.oneWay) { $undirected[$l.to].Add($l.from) }
}

$componentOf = @{}
$componentCount = 0
$componentSizes = @()
foreach ($r in $rooms) {
    if ($componentOf.ContainsKey($r.id)) { continue }
    $componentCount++
    $size = 0
    $queue = New-Object System.Collections.Generic.Queue[int]
    $queue.Enqueue($r.id)
    $componentOf[$r.id] = $componentCount
    while ($queue.Count -gt 0) {
        $cur = $queue.Dequeue()
        $size++
        foreach ($nxt in $undirected[$cur]) {
            if (-not $componentOf.ContainsKey($nxt)) {
                $componentOf[$nxt] = $componentCount
                $queue.Enqueue($nxt)
            }
        }
    }
    $componentSizes += $size
}
$mainRooms = 0
if ($componentSizes.Count) { $mainRooms = [int](($componentSizes | Measure-Object -Maximum).Maximum) }

# Regions: multi-source breadth-first search from each landmark room, so every room
# belongs to the landmark you would reach first on foot.
$regionOf = @{}
$regionName = @{}
$multi = New-Object System.Collections.Generic.Queue[object]
$byNormName = @{}
foreach ($r in $rooms) {
    $k = Normalize-RoomName $r.name
    if (-not $byNormName.ContainsKey($k)) { $byNormName[$k] = $r }
}
foreach ($lm in $landmarks) {
    $key = Normalize-RoomName $lm.match
    $hit = $null
    if ($byNormName.ContainsKey($key)) {
        $hit = $byNormName[$key]
    } else {
        # fall back to a contains match, so a name with a typo still anchors
        $found = @($rooms | Where-Object { (Normalize-RoomName $_.name).Contains($key) } | Select-Object -First 1)
        if ($found.Count) { $hit = $found[0] }
    }
    if (-not $hit) { Write-Host ("atlas: landmark not found: {0} ({1})" -f $lm.label, $lm.match); continue }
    $id = [int]$hit.id
    if ($regionOf.ContainsKey($id)) { continue }
    $regionOf[$id] = $lm.label
    $regionName[$id] = $lm.label
    $multi.Enqueue([pscustomobject]@{ id = $id; origin = $lm.label })
}
while ($multi.Count -gt 0) {
    $cur = $multi.Dequeue()
    foreach ($nxt in $undirected[[int]$cur.id]) {
        if ($regionOf.ContainsKey($nxt)) { continue }
        $regionOf[$nxt] = $cur.origin
        $multi.Enqueue([pscustomobject]@{ id = $nxt; origin = $cur.origin })
    }
}

# ---- assemble ----------------------------------------------------------------
$roomOut = New-Object System.Collections.Generic.List[object]
$dupeCount = @{}
foreach ($r in $rooms) { $dupeCount[$r.name] = 1 + $(if ($dupeCount.ContainsKey($r.name)) { $dupeCount[$r.name] } else { 0 }) }
$landmarkIds = @{}
foreach ($k in $regionName.Keys) { $landmarkIds[[int]$k] = $true }
$deadEnds = 0
foreach ($r in $rooms) {
    $outs = $adj[$r.id].Count
    if ($outs -le 1) { $deadEnds++ }
    $roomOut.Add([pscustomobject]@{
        id        = $r.id
        name      = $r.name
        x         = $r.x
        y         = $r.y
        w         = $r.w
        h         = $r.h
        extra     = $r.extra
        area      = $(if ($regionOf.ContainsKey($r.id)) { [string]$regionOf[$r.id] } else { '' })
        landmark  = [bool]$landmarkIds.ContainsKey([int]$r.id)
        component = [int]$componentOf[$r.id]
        deadEnd   = [bool]($outs -le 1)
        dupe      = [bool]($dupeCount[$r.name] -gt 1)
    })
}

# ---- hand-written knowledge --------------------------------------------------
# Keys, the game's own commands and the recorded mysteries are NOT in the page:
# they come from a file the operator edits. Merged here so shades-atlas.json stays
# the one thing the app reads.
$keys = @()
$commands = @()
$mysteries = @()
$mechanics = @()
$actions = @()
$knowledgePath = Join-Path $root 'data\shades-knowledge.json'
if (Test-Path -LiteralPath $knowledgePath) {
    try {
        $k = [System.IO.File]::ReadAllText($knowledgePath) | ConvertFrom-Json
        $keys = @($k.keys)
        $commands = @($k.commands)
        $mysteries = @($k.mysteries)
        $mechanics = @($k.mechanics)
        $actions = @($k.actions)
        Write-Host ("atlas: knowledge keys={0} commands={1} mechanics={2} mysteries={3}" -f $keys.Count, $commands.Count, $mechanics.Count, $mysteries.Count)
    } catch {
        Write-Host ('atlas: could not read ' + $knowledgePath + ' - ' + $_.Exception.Message)
    }
}

$dataset = [pscustomobject]@{
    source    = $Source
    fetched   = (Get-Date).ToString('yyyy-MM-dd')
    world     = $World
    rooms     = [object[]]$roomOut.ToArray()
    links     = [object[]]$links.ToArray()
    notes     = [object[]]$notes.ToArray()
    items     = [object[]]$items.ToArray()
    creatures = [object[]]$creatures.ToArray()
    keys      = [object[]]$keys
    commands  = [object[]]$commands
    mechanics = [object[]]$mechanics
    actions   = [object[]]$actions
    mysteries = [object[]]$mysteries
    stats     = [pscustomobject]@{
        rooms      = $rooms.Count
        links      = $links.Count
        notes      = $notes.Count
        items      = $items.Count
        creatures  = $creatures.Count
        keys       = $keys.Count
        commands   = $commands.Count
        mysteries  = $mysteries.Count
        oneWay     = @($links | Where-Object { $_.oneWay }).Count
        components = $componentCount
        mainRooms  = $mainRooms
        deadEnds   = $deadEnds
        duplicateNames = @($roomOut | Where-Object { $_.dupe }).Count
        areas      = @($regionName.Values | Sort-Object -Unique).Count
    }
}

# A re-import rebuilds the atlas from the page, so the mapper's spelling comes back
# with it. Every correction the game has taught (data\shades-room-renames.json,
# written by modules\atlas when a walk proved a different spelling) is re-applied
# here, so "Empty Pasageway" stays "Empty Passageway" across imports.
$renamesPath = Join-Path $PSScriptRoot 'data\shades-room-renames.json'
if (Test-Path -LiteralPath $renamesPath) {
    try {
        $renames = @([System.IO.File]::ReadAllText($renamesPath) | ConvertFrom-Json)
        $applied = 0
        foreach ($rn in $renames) {
            if (-not $rn -or -not $rn.id -or -not $rn.to) { continue }
            $hit = @($dataset.rooms | Where-Object { [int]$_.id -eq [int]$rn.id })
            if ($hit.Count -ne 1) { continue }
            if (([string]$hit[0].name).ToLowerInvariant() -eq ([string]$rn.to).ToLowerInvariant()) { continue }
            $hit[0].name = [string]$rn.to
            $applied++
        }
        if ($applied) { Write-Host ("atlas: re-applied {0} learned room name(s)" -f $applied) }
    } catch { }
}

$dir = Split-Path -Parent $Out
if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
$json = ConvertTo-Json -InputObject $dataset -Depth 8 -Compress:$false
[System.IO.File]::WriteAllText($Out, $json, (New-Object System.Text.UTF8Encoding($false)))
Write-Host ("atlas: wrote {0} ({1:N0} KB)" -f $Out, ((Get-Item -LiteralPath $Out).Length / 1KB))
Write-Host ("atlas: components={0} (main {1} rooms) dead-ends={2} oneWay={3} duplicate-name rooms={4} areas={5}" -f `
    $dataset.stats.components, $dataset.stats.mainRooms, $dataset.stats.deadEnds, `
    $dataset.stats.oneWay, $dataset.stats.duplicateNames, $dataset.stats.areas)
if (-not $Seed) {
    Write-Host 'atlas: pass -Seed to copy the unambiguous rooms into jobs\memories.db'
    exit 0
}

# ---- seed mud_rooms ----------------------------------------------------------
# mud_rooms is keyed by room NAME because that is what the model can read off the
# screen. 27 names in this atlas belong to several rooms ("Under the Black tower"
# is 26 of them), so seeding those would merge them into one point on the in-game
# map. Only rooms whose name is unique go in; a link that touches an ambiguous
# room is dropped rather than pointing at the wrong one.
$uniqueName = @{}
foreach ($r in $roomOut) { if (-not $r.dupe) { $uniqueName[$r.id] = $r.name } }

$exitsByRoom = @{}
foreach ($l in $links) {
    if (-not $uniqueName.ContainsKey($l.from)) { continue }
    if (-not $uniqueName.ContainsKey($l.to)) { continue }
    $d = $l.dir
    if (-not $d) { continue }
    if (-not $exitsByRoom.ContainsKey($l.from)) { $exitsByRoom[$l.from] = New-Object System.Collections.Generic.List[string] }
    $exitsByRoom[$l.from].Add($d + '=' + $uniqueName[$l.to])
    if (-not $l.oneWay) {
        $bd = $l.back
        if ($bd) {
            if (-not $exitsByRoom.ContainsKey($l.to)) { $exitsByRoom[$l.to] = New-Object System.Collections.Generic.List[string] }
            $exitsByRoom[$l.to].Add($bd + '=' + $uniqueName[$l.from])
        }
    }
}

$exe = Join-Path $root 'vendor\sqlite\sqlite3.exe'
$db = Join-Path $root 'jobs\memories.db'
if (-not (Test-Path -LiteralPath $exe)) {
    $cmd = Get-Command 'sqlite3' -ErrorAction SilentlyContinue
    if ($cmd) { $exe = $cmd.Source } else { throw "sqlite3 is missing (vendor binary absent and not on PATH)" }
}
if (-not (Test-Path -LiteralPath $db)) { throw "no memories.db - start the app once first" }

function SqlText([string]$s) { return "'" + ($s -replace "'", "''") + "'" }

$values = New-Object System.Collections.Generic.List[string]
$now = [double][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
foreach ($r in $roomOut) {
    if (-not $uniqueName.ContainsKey($r.id)) { continue }
    $exits = ''
    if ($exitsByRoom.ContainsKey($r.id)) { $exits = (@($exitsByRoom[$r.id] | Sort-Object -Unique) -join ',') }
    $noteBits = @('[atlas]')
    if ($r.area) { $noteBits += $r.area }
    if ($r.extra) {
        $extra = ($r.extra -replace '\s+', ' ').Trim()
        if ($extra.Length -gt 300) { $extra = $extra.Substring(0, 300) }
        $noteBits += ('- ' + $extra)
    }
    $notes = $noteBits -join ' '
    $values.Add('(' + (SqlText $World) + ',' + (SqlText $r.name) + ',' + (SqlText $exits) + ',' + (SqlText $notes) + ',' + $now + ')')
}

# Insert in blocks: one statement per row would be 400 round trips.
$batch = 100
$inserted = 0
for ($i = 0; $i -lt $values.Count; $i += $batch) {
    $slice = $values.GetRange($i, [Math]::Min($batch, $values.Count - $i))
    # An atlas is a hint: a live observation (rows without [atlas]) must win, so the
    # upsert only fills a row that does not exist yet.
    $sql = 'INSERT INTO mud_rooms (world, room, exits, notes, at) VALUES ' + ($slice -join ',') +
        ' ON CONFLICT(world, room) DO UPDATE SET ' +
        "exits = CASE WHEN mud_rooms.notes LIKE '[atlas]%' THEN excluded.exits ELSE mud_rooms.exits END, " +
        "notes = CASE WHEN mud_rooms.notes LIKE '[atlas]%' THEN excluded.notes ELSE mud_rooms.notes END, " +
        'at = CASE WHEN mud_rooms.notes LIKE ''[atlas]%'' THEN excluded.at ELSE mud_rooms.at END;'
    $sql | & $exe $db 2>&1 | Out-Null
    $inserted += $slice.Count
}
$count = (& $exe $db ("SELECT COUNT(*) FROM mud_rooms WHERE world = " + (SqlText $World) + ";") 2>&1 | Out-String).Trim()
Write-Host ("atlas: seeded {0} rooms into mud_rooms for {1} (table now holds {2})" -f $inserted, $World, $count)
