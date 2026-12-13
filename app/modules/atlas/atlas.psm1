# modules\atlas\atlas.psm1
#
# The Shades world as a graph, loaded from data\shades-atlas.json (written by
# import-atlas.ps1 from the atlas page itself).
#
# What this is for: the map the agent builds while playing is what it has SEEN.
# The atlas is what the world looks like when nobody is standing in it - 515 rooms,
# 685 links, plus the almanac's items and creatures. Keeping them apart matters:
# an atlas is a hint about a room you have not reached, and a live observation
# always wins over it.
#
# The data is id-keyed and read-only, so unlike terminal sessions it can live in
# module scope and be read straight from a job runspace: no HTTP hop needed.

$script:AppRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$script:HttpModule = Join-Path $script:AppRoot 'http.psm1'
if (Test-Path -LiteralPath $script:HttpModule) {
    Import-Module $script:HttpModule -Force -DisableNameChecking -WarningAction SilentlyContinue
}

# Token/cost accounting (usage.psm1 at the app root): one JSONL row per
# model call. A module is its own scope, so it imports it itself.
$script:UsageModule = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'usage.psm1'
if (Test-Path -LiteralPath $script:UsageModule) {
    Import-Module $script:UsageModule -Force -DisableNameChecking -WarningAction SilentlyContinue
}

$script:Data = $null
$script:DataStamp = ''

$script:DirNames = @('n', 'nne', 'ne', 'ene', 'e', 'ese', 'se', 'sse', 's', 'ssw', 'sw', 'wsw', 'w', 'wnw', 'nw', 'nnw')

function Get-AtlasPath {
    return (Join-Path $script:AppRoot 'data\shades-atlas.json')
}

function Get-AtlasData {
    # One load per runspace, re-read when the file changes. The file is ~256 KB and
    # ConvertFrom-Json on it costs a fraction of a second, so caching matters, and
    # a stale cache after re-running import-atlas.ps1 would be a puzzle.
    param([switch]$Force)

    $path = Get-AtlasPath
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    $stamp = ''
    try { $stamp = (Get-Item -LiteralPath $path).LastWriteTimeUtc.Ticks.ToString() } catch { }
    # The learned-exits file changes the graph too, so it belongs in the cache key:
    # without it, a link learned a minute ago is invisible until the next restart.
    try {
        $learnedStamp = Join-Path $script:AppRoot 'data\shades-learned-exits.json'
        if (Test-Path -LiteralPath $learnedStamp) {
            $stamp += '|' + (Get-Item -LiteralPath $learnedStamp).LastWriteTimeUtc.Ticks.ToString()
        }
    } catch { }
    if (-not $Force -and $script:Data -and $stamp -eq $script:DataStamp) { return $script:Data }

    $raw = $null
    try { $raw = [System.IO.File]::ReadAllText($path) | ConvertFrom-Json } catch { return $null }
    if (-not $raw) { return $null }

    # The game's spelling wins. When a walk lands in a room and the name the game
    # prints differs from the atlas's spelling by a letter or two, the terminal
    # queues that pair in data\shades-room-name-fixes.json. It is applied here, on the
    # next load: the room is renamed, the atlas file is rewritten, the change is kept
    # in data\shades-room-renames.json, and the queue entry is dropped. Ambiguous
    # pairs are kept, not guessed - two rooms one letter apart are different rooms.
    $fixPath = Join-Path $script:AppRoot 'data\shades-room-name-fixes.json'
    if (Test-Path -LiteralPath $fixPath) {
        try {
            $fixes = @()
            try { $fixes = @([System.IO.File]::ReadAllText($fixPath) | ConvertFrom-Json) } catch { $fixes = @() }
            $renamed = 0
            $pending = @()
            foreach ($fix in $fixes) {
                if (-not $fix) { continue }
                $printed = ([string]$fix.printed -replace '\s+', ' ').Trim()
                $old = ([string]$fix.atlas -replace '\s+', ' ').Trim()
                if (-not $printed -or -not $old -or ((Normalize-AtlasName $printed) -eq (Normalize-AtlasName $old))) { continue }
                $targets = @($raw.rooms | Where-Object { (Normalize-AtlasName $_.name) -eq (Normalize-AtlasName $old) })
                $clash = @($raw.rooms | Where-Object { (Normalize-AtlasName $_.name) -eq (Normalize-AtlasName $printed) })
                if ($targets.Count -ne 1 -or $clash.Count) { $pending += $fix; continue }
                $targets[0].name = $printed
                $renamed++
                try {
                    $histPath = Join-Path $script:AppRoot 'data\shades-room-renames.json'
                    $hist = @()
                    if (Test-Path -LiteralPath $histPath) { $hist = @([System.IO.File]::ReadAllText($histPath) | ConvertFrom-Json) }
                    $hist = @($hist) + [pscustomobject]@{ id = [int]$targets[0].id; from = $old; to = $printed; at = [DateTime]::UtcNow.ToString('o') }
                    [System.IO.File]::WriteAllText($histPath, ($hist | ConvertTo-Json -Depth 5 -AsArray))
                } catch { }
            }
            if ($renamed -gt 0) {
                $tmpPath = $path + '.tmp'
                [System.IO.File]::WriteAllText($tmpPath, ($raw | ConvertTo-Json -Depth 8))
                Move-Item -LiteralPath $tmpPath -Destination $path -Force
                try { $stamp = (Get-Item -LiteralPath $path).LastWriteTimeUtc.Ticks.ToString() } catch { }
            }
            if ($pending.Count) {
                try { [System.IO.File]::WriteAllText($fixPath, ($pending | ConvertTo-Json -Depth 5)) } catch { }
            } else {
                try { Remove-Item -LiteralPath $fixPath -Force } catch { }
            }
        } catch { }
    }

    $byId = @{}
    foreach ($r in @($raw.rooms)) { $byId[[int]$r.id] = $r }

    # Directed adjacency: what you can type in this room and where it goes.
    $out = @{}
    foreach ($r in @($raw.rooms)) { $out[[int]$r.id] = New-Object System.Collections.Generic.List[object] }
    foreach ($l in @($raw.links)) {
        $from = [int]$l.from; $to = [int]$l.to
        if (-not $out.ContainsKey($from) -or -not $out.ContainsKey($to)) { continue }
        $out[$from].Add([pscustomobject]@{ to = $to; dir = [string]$l.dir; oneWay = [bool]$l.oneWay })
        if (-not [bool]$l.oneWay) {
            $back = [string]$l.back
            $out[$to].Add([pscustomobject]@{ to = $from; dir = $back; oneWay = $false })
        }
    }

    # Both directions, for "is there a way at all" questions and components.
    $both = @{}
    foreach ($r in @($raw.rooms)) { $both[[int]$r.id] = New-Object System.Collections.Generic.List[int] }
    foreach ($l in @($raw.links)) {
        $from = [int]$l.from; $to = [int]$l.to
        if (-not $both.ContainsKey($from) -or -not $both.ContainsKey($to)) { continue }
        $both[$from].Add($to)
        if (-not [bool]$l.oneWay) { $both[$to].Add($from) }
    }

    # One entry per name (the first room wins); the list of names, not a List of
    # rooms, because `@($list)[0]` throws "Argument types do not match" here
    # (REFERENCE 8.2) and this lookup is on the page's hot path.
    $byName = @{}
    foreach ($r in @($raw.rooms)) {
        $key = Normalize-AtlasName $r.name
        if ($key -and -not $byName.ContainsKey($key)) { $byName[$key] = $r }
    }

    # Trust the game over the map. Every EXITS read records "from this room, direction D
    # leads to room R". The NEWEST observation per room+direction is the truth: the atlas
    # link for that direction is dropped if it disagrees, and the learned one is added if
    # the map has none. Older rows are stale attribution (a read taken while the session
    # still thought it was in the previous room) and must not be replayed - that is how
    # 'Lost in Darkness -s-> Narrow Trail' got into the graph.
    $learnedFrom = @{}
    $learnedPath = Join-Path $script:AppRoot 'data\shades-learned-exits.json'
    if (Test-Path -LiteralPath $learnedPath) {
        try {
            foreach ($le in @([System.IO.File]::ReadAllText($learnedPath) | ConvertFrom-Json)) {
                $fk = Normalize-AtlasName $le.from
                $tk = Normalize-AtlasName $le.to
                $d = ([string]$le.dir).ToLowerInvariant()
                if (-not $fk -or -not $tk -or -not $d) { continue }
                $at = [string]$le.at
                if (-not $learnedFrom.ContainsKey($fk)) { $learnedFrom[$fk] = @{} }
                if ($learnedFrom[$fk].ContainsKey($d)) {
                    $prev = [string]$learnedFrom[$fk][$d].at
                    if ($at -le $prev) { continue }
                }
                $learnedFrom[$fk][$d] = [pscustomobject]@{ to = $tk; at = $at }
            }
        } catch { }
    }
    if ($learnedFrom.Count) {
        foreach ($fid in @($out.Keys)) {
            $room = $byId[[int]$fid]
            if (-not $room) { continue }
            $rk = Normalize-AtlasName $room.name
            if (-not $rk -or -not $learnedFrom.ContainsKey($rk)) { continue }
            $pairs = $learnedFrom[$rk]
            # Keep an atlas edge only when it agrees with the newest reading.
            $keep = @($out[$fid] | Where-Object {
                    $d = ([string]$_.dir).ToLowerInvariant()
                    # No learned reading for this direction yet: the atlas edge stands.
                    # Only a direction the GAME has spoken about can be contradicted.
                    if (-not $pairs.ContainsKey($d)) { return $true }
                    $want = [string]$pairs[$d].to
                    $got = Normalize-AtlasName ([string]$byId[[int]$_.to].name)
                    return ($got -eq $want -or $got.Contains($want) -or $want.Contains($got))
                })
            $out[$fid] = New-Object System.Collections.Generic.List[object]
            foreach ($e in $keep) { $out[$fid].Add($e) }
            # And add the readings the map was missing.
            foreach ($d in @($pairs.Keys)) {
                $toKey = [string]$pairs[$d].to
                $toRoom = $byName[$toKey]
                if (-not $toRoom) { continue }
                $tid = [int]$toRoom.id
                $have = $false
                foreach ($e in $out[$fid]) { if (([string]$e.dir) -ieq $d) { $have = $true; break } }
                if ($have) { continue }
                $out[$fid].Add([pscustomobject]@{ to = $tid; dir = $d; oneWay = $true; learned = $true })
            }
        }
    }

    # Rebuild the undirected graph from the FINAL directed one, for every room at once.
    # Doing it per room (from that room's outgoing edges only) silently dropped every
    # neighbour that had been added by the OTHER endpoint - Entrance Tunnel has only
    # incoming atlas edges, so its list emptied and the 'any' pass could no longer walk
    # into it, reporting two connected rooms as different components.
    $both = @{}
    foreach ($r in @($raw.rooms)) { $both[[int]$r.id] = New-Object System.Collections.Generic.List[int] }
    foreach ($fid in @($out.Keys)) {
        foreach ($e in $out[$fid]) {
            $tid2 = [int]$e.to
            if (-not $both.ContainsKey($tid2)) { continue }
            if (-not $both[$fid].Contains($tid2)) { $both[$fid].Add($tid2) }
            if (-not $both[$tid2].Contains([int]$fid)) { $both[$tid2].Add([int]$fid) }
        }
    }


    $items = @($raw.items)
    $itemsByRoom = @{}
    foreach ($it in $items) {
        foreach ($rn in @($it.rooms)) {
            $key = Normalize-AtlasName $rn
            if (-not $key) { continue }
            if (-not $itemsByRoom.ContainsKey($key)) { $itemsByRoom[$key] = @() }
            $itemsByRoom[$key] = @($itemsByRoom[$key]) + @([string]$it.name)
        }
    }

    $notesByRoom = @{}
    foreach ($n in @($raw.notes)) {
        $rid = [int]$n.room
        if ($rid -le 0) { continue }
        if (-not $notesByRoom.ContainsKey($rid)) { $notesByRoom[$rid] = @() }
        $notesByRoom[$rid] = @($notesByRoom[$rid]) + @([string]$n.text)
    }

    $script:Data = [pscustomobject]@{
        raw        = $raw
        byId       = $byId
        byName     = $byName
        out        = $out
        both       = $both
        itemsByRoom = $itemsByRoom
        notesByRoom = $notesByRoom
        stamp      = $stamp
    }
    $script:DataStamp = $stamp
    return $script:Data
}

function Normalize-AtlasName {
    # Game room names are untidy: " Entrance to Ambushbug's Chaos Emporium.",
    # "DEATH      Deadly Swamp", "Amidst the Shifting Sands 3". Trim, collapse the
    # runs of spaces, drop a trailing full stop, case-fold - the same name typed by
    # a person or read off the screen then finds the room.
    param([string]$Name)

    $s = [string]$Name
    if (-not $s) { return '' }
    $s = ($s -replace '\s+', ' ').Trim()
    $s = $s.TrimEnd('.')
    return $s.ToLowerInvariant()
}

function Get-AtlasEditDistance {
    # Levenshtein, 1-D. The mapper's spelling and the game's spelling differ by a
    # letter far more often than by meaning ("Empty Pasageway" / "Empty Passageway"),
    # and this is what lets a route start from the name the game actually printed.
    param([string]$A, [string]$B)

    if ($null -eq $A) { $A = '' }
    if ($null -eq $B) { $B = '' }
    $n = $A.Length; $m = $B.Length
    if ($n -eq 0) { return $m }
    if ($m -eq 0) { return $n }
    $prev = New-Object 'int[]' ($m + 1)
    $cur = New-Object 'int[]' ($m + 1)
    for ($j = 0; $j -le $m; $j++) { $prev[$j] = $j }
    for ($i = 1; $i -le $n; $i++) {
        $cur[0] = $i
        $ca = $A[$i - 1]
        for ($j = 1; $j -le $m; $j++) {
            $cost = 0
            if ($ca -ne $B[$j - 1]) { $cost = 1 }
            $v = $prev[$j] + 1
            if (($cur[$j - 1] + 1) -lt $v) { $v = $cur[$j - 1] + 1 }
            if (($prev[$j - 1] + $cost) -lt $v) { $v = $prev[$j - 1] + $cost }
            $cur[$j] = $v
        }
        $tmp = $prev; $prev = $cur; $cur = $tmp
    }
    return [int]$prev[$m]
}

function Find-AtlasRoomFuzzy {    # A near miss, and only a near miss: two rooms one letter apart are different
    # rooms, so an ambiguous answer is no answer. Short names are excluded - "Kitchen"
    # and "Kitchens" are two real rooms, not a typo.
    param($Data, [string]$Key)

    if (-not $Data -or -not $Key) { return $null }
    $lk = (Normalize-AtlasName $Key) -replace '[^a-z0-9]', ''
    if ($lk.Length -lt 8) { return $null }
    $near = @()
    foreach ($r in @($Data.raw.rooms)) {
        $name = (Normalize-AtlasName $r.name) -replace '[^a-z0-9]', ''
        if ($name.Length -lt 8) { continue }
        if ([Math]::Abs($name.Length - $lk.Length) -gt 2) { continue }
        $d = Get-AtlasEditDistance $name $lk
        if ($d -eq 0 -or $d -gt 2) { continue }
        $max = [Math]::Max($name.Length, $lk.Length)
        if (($d / [double]$max) -gt 0.2) { continue }
        $near += [pscustomobject]@{ room = $r; d = $d }
    }
    if (-not $near.Count) { return $null }
    $sorted = @($near | Sort-Object d)
    if ($sorted.Count -gt 1 -and $sorted[0].d -eq $sorted[1].d) { return $null }
    return $sorted[0].room
}

function Find-AtlasRoom {
    # By id, then by name: exact, then "starts with", then "contains". A tie is
    # settled by the shortest name, which is the one the game is most likely to
    # mean ("lava pit" -> "By the lava pit" rather than "DEATH In the lava pit").
    param($Data, [string]$Key)

    if (-not $Data -or -not $Key) { return $null }
    $k = $Key.Trim()
    $n = 0
    if ([int]::TryParse($k, [ref]$n)) {
        if ($Data.byId.ContainsKey($n)) { return $Data.byId[$n] }
    }
    $lk = Normalize-AtlasName $k
    if (-not $lk) { return $null }
    if ($Data.byName.ContainsKey($lk)) { return $Data.byName[$lk] }

    $best = $null
    $bestScore = 99
    $bestLen = [int]::MaxValue
    foreach ($r in @($Data.raw.rooms)) {
        $name = Normalize-AtlasName $r.name
        if (-not $name) { continue }
        $score = 99
        if ($name -eq $lk) { $score = 0 }
        elseif ($name.StartsWith($lk)) { $score = 1 }
        elseif ($name.Contains($lk)) { $score = 2 }
        else { continue }
        $len = $name.Length
        if ($score -lt $bestScore -or ($score -eq $bestScore -and $len -lt $bestLen)) {
            $best = $r; $bestScore = $score; $bestLen = $len
        }
    }
    if ($best) { return $best }
    # Nothing contained the key at all. That is usually the mapper's spelling versus
    # the game's ("Empty Pasageway" / "Empty Passageway"), and refusing to route from
    # it stalls every errand planned from that room.
    return (Find-AtlasRoomFuzzy $Data $k)
}

function Find-AtlasRooms {
    # Every room whose name contains the words. Cheap scan; 515 rooms.
    param($Data, [string]$Query, [int]$Limit = 25)

    if (-not $Data -or -not $Query) { return @() }
    $q = Normalize-AtlasName $Query
    if (-not $q) { return @() }
    $hits = @()
    foreach ($r in @($Data.raw.rooms)) {
        # The room's own `extra` field carries the actions and hints ("Jump East",
        # "Rusty Key Needed"), so a search has to look there too or the single most
        # useful thing about a room is invisible.
        if ((Normalize-AtlasName $r.name).Contains($q) -or ([string]$r.extra).ToLowerInvariant().Contains($q)) { $hits += $r }
        if ($hits.Count -ge $Limit) { break }
    }
    return $hits
}

function Get-AtlasKnowledge {
    # Mechanics, keys, commands and mysteries are the operator's notes, not the
    # atlas page's data, so they are read from data\shades-knowledge.json every
    # time it changes and can be edited in the app. The copy merged into
    # shades-atlas.json is only a fallback for a package that shipped without the
    # knowledge file.
    param($Data)

    $path = Join-Path $script:AppRoot 'data\shades-knowledge.json'
    if (Test-Path -LiteralPath $path) {
        try {
            $stamp = (Get-Item -LiteralPath $path).LastWriteTimeUtc.Ticks.ToString()
            if ($script:Knowledge -and $script:KnowledgeStamp -eq $stamp) { return $script:Knowledge }
            $k = [System.IO.File]::ReadAllText($path) | ConvertFrom-Json
            $script:Knowledge = [pscustomobject]@{
                mechanics = [object[]]@($k.mechanics)
                keys      = [object[]]@($k.keys)
                commands  = [object[]]@($k.commands)
                actions   = [object[]]@($k.actions)
                mysteries = [object[]]@($k.mysteries)
            }
            $script:KnowledgeStamp = $stamp
            return $script:Knowledge
        } catch { }
    }
    if ($Data) {
        return [pscustomobject]@{
            mechanics = [object[]]@($Data.raw.mechanics)
            keys      = [object[]]@($Data.raw.keys)
            commands  = [object[]]@($Data.raw.commands)
            actions   = [object[]]@($Data.raw.actions)
            mysteries = [object[]]@($Data.raw.mysteries)
        }
    }
    return [pscustomobject]@{ mechanics = @(); keys = @(); commands = @(); actions = @(); mysteries = @() }
}

function Get-BadAtlasEdges {
    # Links the game has contradicted: written by the walker when a step landed in a
    # different room than the atlas promised ("expected Clearing in Forest, got Forest
    # at Base of Cliff"). Keyed by name, not id, because ids change when the atlas is
    # re-imported. Routing skips these instead of walking into the same wall twice.
    $path = Join-Path $script:AppRoot 'data\shades-bad-edges.json'
    $map = @{}
    if (-not (Test-Path -LiteralPath $path)) { return $map }
    try {
        foreach ($r in @([System.IO.File]::ReadAllText($path) | ConvertFrom-Json)) {
            # One strike is not enough: a stale read can name the previous room, and
            # recording that once blocked a perfectly good link. Two independent
            # contradictions is a pattern.
            $n = 1
            if ($r.PSObject.Properties.Name -contains 'n') { $n = [int]$r.n }
            if ($n -lt 2) { continue }
            $from = ([string]$r.from).ToLowerInvariant() -replace '[^a-z0-9]', ''
            $to = ([string]$r.to).ToLowerInvariant() -replace '[^a-z0-9]', ''
            $dir = ([string]$r.dir).ToLowerInvariant()
            if ($from -and $dir -and $to) { $map[$from + '|' + $dir + '|' + $to] = $true }
        }
    } catch { }
    return $map
}

function Get-AtlasRoute {
    # Breadth-first over the directed graph, so the answer is "type this, then
    # this". If there is no directed path, try again ignoring direction and say so:
    # a one-way link still means the rooms are next to each other.
    param($Data, [int]$FromId, [int]$ToId, [string[]]$Avoid = @())

    if (-not $Data) { return $null }
    if ($FromId -eq $ToId) { return [pscustomobject]@{ ok = $true; steps = @(); distance = 0; note = 'same room' } }

    # Rooms to avoid (dangerous ones, when stamina is low). Never avoid the start
    # or the destination - refusing to go anywhere is worse than walking past a
    # place where something bit us.
    $avoidIds = @()
    if ($Avoid.Count) {
        $avoidSet = @{}
        foreach ($a in $Avoid) { $avoidSet[$a.Trim().ToLowerInvariant()] = $true }
        foreach ($r in @($Data.raw.rooms)) {
            $nk = (([string]$r.name).ToLowerInvariant() -replace '[^a-z0-9]', '')
            if ($avoidSet.ContainsKey($nk)) { $avoidIds += [int]$r.id }
        }
    }

    # Four attempts, best first: a directed path that avoids duplicated room names, then
    # a directed one that allows them, then the undirected fallbacks. The strict pass is
    # what turns a maze route into a clean one; the permissive passes keep the world
    # connected, because the mapper's graph often only reaches the forest through a
    # duplicated name.
    foreach ($cfg in @(
            @{ pass = 'directed'; strict = $true; allowDeath = $false },
            @{ pass = 'directed'; strict = $false; allowDeath = $false },
            @{ pass = 'any'; strict = $true; allowDeath = $false },
            @{ pass = 'any'; strict = $false; allowDeath = $false },
            # Last resort: a DEATH-marked room as a waypoint. Its only purpose is the
            # places whose sole door IS one - the Mansion is entered from "DEATH
            # Perilous Bridge" and nowhere else, so refusing it strands seventy rooms.
            @{ pass = 'any'; strict = $false; allowDeath = $true })) {
        $pass = [string]$cfg.pass
        $strict = [bool]$cfg.strict
        $allowDeath = [bool]$cfg.allowDeath
        $graph = $(if ($pass -eq 'directed') { $Data.out } else { $Data.both })
        $bad = Get-BadAtlasEdges
        # Rooms whose name is shared by several rooms ("Large Branch" five times,
        # "Under the Black tower" twenty-six) cannot be identified by name, so a route
        # *through* one is guesswork: the atlas's exits belong to whichever instance the
        # mapper clicked, and the walk arrives at another. They may still be a
        # destination (the caller asked for that room); they must not be a waypoint.
        $dup = @{}
        try {
            foreach ($grp in @($Data.byId.Values | Group-Object { (([string]$_.name).ToLowerInvariant() -replace '[^a-z0-9]', '') })) {
                if ($grp.Count -gt 1 -and $grp.Name) { $dup[$grp.Name] = $grp.Count }
            }
        } catch { }
        $prev = @{}
        $via = @{}
        $seen = @{ $FromId = $true }
        $queue = New-Object System.Collections.Generic.Queue[int]
        $queue.Enqueue($FromId)
        $found = $false
        while ($queue.Count -gt 0 -and -not $found) {
            $cur = $queue.Dequeue()
            foreach ($edge in $graph[$cur]) {
                if ($pass -eq 'directed') {
                    $next = [int]$edge.to; $dir = [string]$edge.dir
                    # The game understands eight compass points plus in/out/up/down
                    # (EXITS prints exactly those). The atlas has one "ese" link, a
                    # mapper's click between grid points; sending "ese" answers
                    # "I didn't understand that", so leave such a link out and let
                    # the route find another way round.
                    if ($dir -and $dir -notmatch '^(?i)(n|s|e|w|ne|nw|se|sw|in|out|up|down)$') { continue }
                    # Rooms the mapper marked DEATH are traps: routing through one
                    # killed the character on the way to Treacherous Swamp ("DEATH Deadly
                    # Swamp"). Never route into them. The mixed-case "Death-Maze"
                    # rooms are not traps, so this test is case-sensitive.
                    $nextRoom = $Data.byId[$next]
                    # DEATH rooms are traps, but the destination may legitimately be one
                    # (the girl has been seen at "Perilous Bridge", which the atlas only
                    # knows as "DEATH Perilous Bridge"). Never route *through* one; allow
                    # it when it is the room actually asked for.
                    if (-not $allowDeath -and $nextRoom -and ([string]$nextRoom.name) -match '\bDEATH\b' -and $next -ne $ToId) { continue }
                    if ($strict -and $next -ne $ToId -and $dup.Count) {
                        $nk = ([string]$nextRoom.name).ToLowerInvariant() -replace '[^a-z0-9]', ''
                        if ($dup.ContainsKey($nk)) { continue }
                    }
                    if ($bad.Count) {
                        $fromName = ([string]$Data.byId[$cur].name).ToLowerInvariant() -replace '[^a-z0-9]', ''
                        $toName = ([string]$nextRoom.name).ToLowerInvariant() -replace '[^a-z0-9]', ''
                        # A specific bearing, or '*' meaning "these two rooms are not
                        # joined this way at all" - the maze's identically named rooms
                        # have no such exit in any direction.
                        if ($bad.ContainsKey($fromName + '|' + $dir.ToLowerInvariant() + '|' + $toName) -or
                            $bad.ContainsKey($fromName + '|*|' + $toName)) { continue }
                    }
                    if ($avoidIds.Count -and $next -ne $ToId -and ($avoidIds -contains $next)) { continue }
                }
                else {
                    $next = [int]$edge; $dir = ''
                    # The undirected fallback must avoid traps too, or "the rooms are
                    # next door" becomes a walk into Deadly Swamp.
                    $nextRoom = $Data.byId[$next]
                    if (-not $allowDeath -and $nextRoom -and ([string]$nextRoom.name) -match '\bDEATH\b' -and $next -ne $ToId) { continue }
                    # ... and the same duplicated-name rule: a room that several rooms
                    # share cannot be a corridor in either pass.
                    if ($strict -and $next -ne $ToId -and $dup.Count) {
                        $nk2 = ([string]$nextRoom.name).ToLowerInvariant() -replace '[^a-z0-9]', ''
                        if ($dup.ContainsKey($nk2)) { continue }
                    }
                    if ($avoidIds.Count -and $next -ne $ToId -and ($avoidIds -contains $next)) { continue }
                }
                if ($seen.ContainsKey($next)) { continue }
                $seen[$next] = $true
                $prev[$next] = $cur
                $via[$next] = $dir
                if ($next -eq $ToId) { $found = $true; break }
                $queue.Enqueue($next)
            }
        }
        if (-not $found) { continue }

        $ids = @()
        $walk = $ToId
        while ($walk -ne $FromId) { $ids = @($walk) + $ids; $walk = [int]$prev[$walk] }
        $ids = @($FromId) + $ids

        $steps = @()
        for ($i = 1; $i -lt $ids.Count; $i++) {
            $fromRoom = $Data.byId[[int]$ids[$i - 1]]
            $toRoom = $Data.byId[[int]$ids[$i]]
            $steps += [pscustomobject]@{
                n     = $i
                dir   = $(if ($pass -eq 'directed') { [string]$via[[int]$ids[$i]] } else { '' })
                from  = [string]$fromRoom.name
                to    = [string]$toRoom.name
                toId  = [int]$toRoom.id
            }
        }
        if ($pass -eq 'any') {
            # The rooms are next door but the atlas never recorded which compass point
            # leads there. Hand the path back with empty directions: the walker asks the
            # GAME for its exits at each step (Resolve-DirectionByExits) and walks it.
            return [pscustomobject]@{
                ok       = $true
                distance = ($ids.Count - 1)
                steps    = [object[]]$steps
                oneWay   = $true
                note     = 'no directions in the atlas for these links - the walker will use the room''s own EXITS'
            }
        }
        return [pscustomobject]@{
            ok       = $true
            distance = ($ids.Count - 1)
            steps    = [object[]]$steps
            oneWay   = $false
            note     = ''
        }
    }
    return [pscustomobject]@{ ok = $false; error = 'no route between those rooms - they are in different components, or one of them is unknown' }
}

function Get-AtlasRoomView {
    # What is here: exits with where they lead, notes, matching almanac items, and
    # the region it was assigned to.
    param($Data, $Room)

    if (-not $Data -or -not $Room) { return $null }
    $id = [int]$Room.id
    $exits = @()
    foreach ($e in $Data.out[$id]) {
        $target = $Data.byId[[int]$e.to]
        $exits += [pscustomobject]@{
            dir    = [string]$e.dir
            to     = [string]$target.name
            toId   = [int]$target.id
            oneWay = [bool]$e.oneWay
        }
    }
    $byNameKey = Normalize-AtlasName $Room.name
    $items = @()
    if ($Data.itemsByRoom.ContainsKey($byNameKey)) { $items = @($Data.itemsByRoom[$byNameKey]) }
    $notes = @()
    if ($Data.notesByRoom.ContainsKey($id)) { $notes = @($Data.notesByRoom[$id]) }

    return [pscustomobject]@{
        id        = $id
        name      = [string]$Room.name
        area      = [string]$Room.area
        component = [int]$Room.component
        deadEnd   = [bool]$Room.deadEnd
        x         = [int]$Room.x
        y         = [int]$Room.y
        exits     = [object[]]$exits
        items     = [object[]]$items
        notes     = [object[]]$notes
        extra     = [string]$Room.extra
    }
}

function Get-AtlasMapPayload {
    param($Data)

    $rooms = @()
    foreach ($r in @($Data.raw.rooms)) {
        $rooms += [pscustomobject]@{
            id = [int]$r.id; name = [string]$r.name
            x = [int]$r.x; y = [int]$r.y; w = [int]$r.w; h = [int]$r.h
            area = [string]$r.area; c = [int]$r.component
            lm = $(if ($r.landmark) { 1 } else { 0 })
            de = $(if ($r.deadEnd) { 1 } else { 0 })
            dup = $(if ($r.dupe) { 1 } else { 0 })
        }
    }
    $links = @()
    foreach ($l in @($Data.raw.links)) {
        $links += [pscustomobject]@{ f = [int]$l.from; t = [int]$l.to; d = [string]$l.dir; b = [string]$l.back; o = $(if ($l.oneWay) { 1 } else { 0 }) }
    }
    $notes = @()
    foreach ($n in @($Data.raw.notes)) {
        $notes += [pscustomobject]@{ x = [int]$n.x; y = [int]$n.y; t = [string]$n.text; r = [int]$n.room }
    }
    return [pscustomobject]@{
        ok      = $true
        world   = [string]$Data.raw.world
        source  = [string]$Data.raw.source
        fetched = [string]$Data.raw.fetched
        stats   = $Data.raw.stats
        rooms   = [object[]]$rooms
        links   = [object[]]$links
        notes   = [object[]]$notes
    }
}

function ConvertTo-AtlasExport {
    # DOT, GraphML and Mermaid are three ways to look at the same graph in a tool
    # that draws graphs properly. Room names are the labels; the id is the key.
    param($Data, [string]$Format)

    $rooms = @($Data.raw.rooms)
    $links = @($Data.raw.links)
    $fmt = ([string]$Format).ToLowerInvariant()

    if ($fmt -eq 'dot') {
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine('digraph shades {')
        [void]$sb.AppendLine('  graph [label="Shades atlas", labelloc=t, fontname="Segoe UI"];')
        [void]$sb.AppendLine('  node [shape=box, fontname="Segoe UI", fontsize=9];')
        foreach ($r in $rooms) {
            $label = ([string]$r.name).Replace('"', '\"')
            [void]$sb.AppendLine(('  r{0} [label="{1}", tooltip="{2}"];' -f $r.id, $label, $r.area))
        }
        foreach ($l in $links) {
            $style = $(if ($l.oneWay) { ' [label="{0}", style=dashed]' -f $l.dir } else { '' })
            [void]$sb.AppendLine(('  r{0} -> r{1}{2};' -f $l.from, $l.to, $style))
        }
        [void]$sb.AppendLine('}')
        return $sb.ToString()
    }
    if ($fmt -eq 'mermaid') {
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine('flowchart LR')
        foreach ($r in $rooms) {
            $label = ([string]$r.name).Replace('"', '#quot;')
            if ($r.area) { $label = $label + ' (' + $r.area + ')' }
            [void]$sb.AppendLine(('  r{0}["{1}"]' -f $r.id, $label))
        }
        foreach ($l in $links) {
            if ($l.oneWay) { [void]$sb.AppendLine(('  r{0} -.->|{1}| r{2}' -f $l.from, $l.dir, $l.to)) }
            else { [void]$sb.AppendLine(('  r{0} -->|{1}| r{2}' -f $l.from, $l.dir, $l.to)) }
        }
        return $sb.ToString()
    }
    if ($fmt -eq 'graphml') {
        $esc = { param($s) return ([string]$s).Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;').Replace('"', '&quot;') }
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine('<?xml version="1.0" encoding="UTF-8"?>')
        [void]$sb.AppendLine('<graphml xmlns="http://graphml.graphdrawing.org/xmlns">')
        [void]$sb.AppendLine('  <key id="name" for="node" attr.name="name" attr.type="string"/>')
        [void]$sb.AppendLine('  <key id="area" for="node" attr.name="area" attr.type="string"/>')
        [void]$sb.AppendLine('  <key id="dir" for="edge" attr.name="dir" attr.type="string"/>')
        [void]$sb.AppendLine('  <key id="oneWay" for="edge" attr.name="oneWay" attr.type="boolean"/>')
        [void]$sb.AppendLine('  <graph id="shades" edgedefault="directed">')
        foreach ($r in $rooms) {
            [void]$sb.AppendLine(('    <node id="r{0}"><data key="name">{1}</data><data key="area">{2}</data></node>' -f $r.id, (& $esc $r.name), (& $esc $r.area)))
        }
        foreach ($l in $links) {
            [void]$sb.AppendLine(('    <edge source="r{0}" target="r{1}"><data key="dir">{2}</data><data key="oneWay">{3}</data></edge>' -f $l.from, $l.to, (& $esc $l.dir), $(
                if ($l.oneWay) { 'true' } else { 'false' })))
        }
        [void]$sb.AppendLine('  </graph>')
        [void]$sb.AppendLine('</graphml>')
        return $sb.ToString()
    }
    return ''
}

function Get-ArtSlug {
    # One file per room, named after the room so the folder is readable: lower case,
    # anything that is not a letter or digit becomes a dash, runs collapsed. The page
    # uses the same rule, so a picture dropped in by hand is found without a config.
    param([string]$Name)

    $s = [string]$Name
    if (-not $s) { return '' }
    $s = $s.ToLowerInvariant()
    $s = ($s -replace '[^a-z0-9]+', '-').Trim('-')
    if ($s.Length -gt 60) { $s = $s.Substring(0, 60).Trim('-') }
    return $s
}

function Invoke-AtlasArtPrompt {
    # A sentence a picture could be drawn from: the room's name, its region and the
    # operator's notes, handed to the same local model the MUD coach uses. This is
    # deliberately the local model - the question is "what does this place look like"
    # and nothing here should leave the machine.
    param($Data, [string]$Room, [int]$Seconds = 120)

    if (-not $Room) { return [pscustomobject]@{ ok = $false; error = 'room is required' } }
    $cfgPath = Join-Path $script:AppRoot 'ollamamon.settings.json'
    $hostUrl = 'http://127.0.0.1:11434'
    $model = ''
    $configured = ''
    try {
        if (Test-Path -LiteralPath $cfgPath) {
            $file = [System.IO.File]::ReadAllText($cfgPath) | ConvertFrom-Json
            if ($file.config.'engine.ollamaHost') { $hostUrl = [string]$file.config.'engine.ollamaHost' }
            if ($file.config.PSObject.Properties.Name -contains 'mud.advisorModel') { $configured = [string]$file.config.'mud.advisorModel' }
        }
    } catch { }
    if ($configured -match '^(?i)(off|none|no|disabled)$') {
        return [pscustomobject]@{ ok = $false; error = 'the coach model is switched off in Settings > MUD login' }
    }
    # Ask what is actually installed before using a name from the settings: a tag that
    # has been renamed answers 404, and "the model did not answer" is a worse message
    # than naming the model that was used instead.
    $installed = @()
    try {
        $tags = Invoke-RestMethod (($hostUrl.TrimEnd('/')) + '/api/tags') -TimeoutSec 5
        $installed = @($tags.models | ForEach-Object { [string]$_.name } | Where-Object { $_ })
    } catch { }
    if ($configured -and $configured.Trim()) {
        $want = $configured.Trim()
        if (-not $installed.Count -or ($installed -contains $want)) { $model = $want }
    }
    # A model tuned on this world describes it better than a general one and answers far
    # faster (2 s against 23 s on this machine), so it wins when it is installed.
    if (-not $model -or $installed.Count) {
        $tuned = @($installed | Where-Object { $_ -match '(?i)(shades|mythos)' })
        if ($tuned.Count) { $model = $tuned[0] }
    }
    if (-not $model) {
        if ($installed -contains 'gemma4:latest') { $model = 'gemma4:latest' }
        elseif (@($installed | Where-Object { $_ -match '(?i)^gemma4:' }).Count) { $model = @($installed | Where-Object { $_ -match '(?i)^gemma4:' })[0] }
        elseif ($installed.Count) { $model = $installed[0] }
    }
    if (-not $model) { return [pscustomobject]@{ ok = $false; error = 'no local model is installed' } }

    $found = Find-AtlasRoom $Data $Room
    $area = ''
    $extra = ''
    $name = $Room
    if ($found) {
        $name = [string]$found.name
        if ($found.area) { $area = [string]$found.area }
        if ($found.extra) { $extra = [string]$found.extra }
    }
    $printed = Get-RoomText $name
    if ($printed) {
        if ($printed.Length -gt 600) { $printed = $printed.Substring(0, 600) }
        $extra = ($extra + ' ' + $printed).Trim()
    }
    $prompt = @"
Describe one picture of a location from a dark 1980s British text adventure called Shades.
The whole game is a grim fantasy world of ruined castles, caverns, forests, moors and a derelict city. There are no cars, streetlamps, neon signs, warehouses, factories or anything modern.
Location: $name
Region: $area
Notes: $extra
Write one sentence, at most 30 words, saying what the viewer sees: light, weather, rock or buildings, what is underfoot. No game rules, no commands, no quotes.
"@
    $body = @{
        model = $model
        stream = $false
        think = $false
        options = @{ num_ctx = 4096; num_predict = 90; temperature = 0.7 }
        messages = @(
            @{ role = 'system'; content = 'You describe places for an illustrator. One sentence, no preamble.' }
            @{ role = 'user'; content = $prompt }
        )
    } | ConvertTo-Json -Depth 6
    $artSw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $r = Invoke-RestMethod ($hostUrl.TrimEnd('/') + '/api/chat') -Method Post -Body $body -ContentType 'application/json' -TimeoutSec $Seconds
        $artSw.Stop()
        $text = [string]$r.message.content
        if (-not $text) { $text = [string]$r.message.thinking }
        $text = ($text -replace '\s+', ' ').Trim()
        if ($text.Length -gt 400) { $text = $text.Substring(0, 400) }
        try {
            $au = Get-ModelUsageFields $r
            [void](Write-TokenUsage -Model $model -Provider 'ollama' -Source 'atlas-art-prompt' `
                -PromptTokens $au.prompt_tokens -CompletionTokens $au.completion_tokens -CachedTokens $au.cached_tokens `
                -PromptChars $prompt.Length -CompletionChars $text.Length `
                -DurationMs $artSw.ElapsedMilliseconds -Ok ([bool]$text))
        } catch { }
        if (-not $text) { return [pscustomobject]@{ ok = $false; error = 'the model said nothing'; model = $model } }
        return [pscustomobject]@{ ok = $true; room = $name; model = $model; text = $text }
    } catch {
        return [pscustomobject]@{ ok = $false; error = $_.Exception.Message; model = $model }
    }
}

function Invoke-AtlasArtGenerate {
    # Draw the room with a local ComfyUI and keep the file: one prompt in, one PNG in
    # data\shades-art\<slug>.png, which is what the map card already knows how to show.
    # The graph is the smallest stock txt2img chain (checkpoint, positive, negative,
    # latent, sampler, decode, save) so it works on a bare ComfyUI install with no
    # custom nodes; the checkpoint is whatever the server says it has.
    param($Data, [string]$Room, [string]$Prompt = '', [int]$Seconds = 300)

    if (-not $Room) { return [pscustomobject]@{ ok = $false; error = 'room is required' } }

    $cfgPath = Join-Path $script:AppRoot 'ollamamon.settings.json'
    $hostUrl = 'http://127.0.0.1:8188'
    try {
        if (Test-Path -LiteralPath $cfgPath) {
            $file = [System.IO.File]::ReadAllText($cfgPath) | ConvertFrom-Json
            if ($file.config.PSObject.Properties.Name -contains 'mud.artHost') {
                $v = [string]$file.config.'mud.artHost'
                if ($v) { $hostUrl = $v }
            }
        }
    } catch { }
    if (-not $hostUrl -or $hostUrl -match '^(?i)(off|none|no|disabled)$') {
        return [pscustomobject]@{ ok = $false; error = 'no picture service is configured (Settings > MUD login > Picture service)' }
    }
    $hostUrl = $hostUrl.TrimEnd('/')

    try { $null = Invoke-RestMethod ($hostUrl + '/system_stats') -TimeoutSec 8 }
    catch { return [pscustomobject]@{ ok = $false; error = 'ComfyUI is not answering at ' + $hostUrl } }

    $ckpt = ''
    try {
        $info = Invoke-RestMethod ($hostUrl + '/object_info/CheckpointLoaderSimple') -TimeoutSec 15
        $list = @($info.CheckpointLoaderSimple.input.required.ckpt_name[0])
        if ($list.Count) { $ckpt = [string]$list[0] }
    } catch { }
    if (-not $ckpt) {
        return [pscustomobject]@{ ok = $false; error = 'ComfyUI has no checkpoint installed (put a .safetensors in its models\checkpoints folder)' }
    }

    $found = Find-AtlasRoom $Data $Room
    $name = $Room
    $area = ''
    if ($found) { $name = [string]$found.name; if ($found.area) { $area = [string]$found.area } }
    $scene = $Prompt
    if (-not $scene) {
        $printed = Get-RoomText $name
        if ($printed) { $scene = $printed } else { $scene = ('a scene at ' + $name + $(if ($area) { ', in ' + $area } else { '' })) }
    }

    # One style for every room, and the same one the page's own sketch uses: ink
    # outlines, flat washes, paper. Without that the map fights itself.
    $positive = ($scene.Trim() + [char]10 +
        'dark fantasy gamebook illustration, ink outlines with flat washes, muted teal and amber, paper texture, 1980s British text adventure, grim, no text')
    $negative = 'photo, photorealistic, 3d render, modern, text, watermark, logo, signature, blurry, low quality'

    $seed = [Math]::Abs(([int][char]$name.Substring(0, 1) * 7919) + [Math]::Abs($name.GetHashCode()) % 100000)
    $graph = [ordered]@{
        '4' = @{ class_type = 'CheckpointLoaderSimple'; inputs = @{ ckpt_name = $ckpt } }
        '6' = @{ class_type = 'CLIPTextEncode'; inputs = @{ text = $positive; clip = @('4', 1) } }
        '7' = @{ class_type = 'CLIPTextEncode'; inputs = @{ text = $negative; clip = @('4', 1) } }
        '5' = @{ class_type = 'EmptyLatentImage'; inputs = @{ width = 768; height = 512; batch_size = 1 } }
        '3' = @{ class_type = 'KSampler'; inputs = @{
                seed = $seed; steps = 24; cfg = 6.5; sampler_name = 'euler'; scheduler = 'normal'; denoise = 1.0
                model = @('4', 0); positive = @('6', 0); negative = @('7', 0); latent_image = @('5', 0)
            }
        }
        '8' = @{ class_type = 'VAEDecode'; inputs = @{ samples = @('3', 0); vae = @('4', 2) } }
        '9' = @{ class_type = 'SaveImage'; inputs = @{ filename_prefix = 'shades'; images = @('8', 0) } }
    }
    $clientId = [guid]::NewGuid().ToString()
    $body = @{ prompt = $graph; client_id = $clientId } | ConvertTo-Json -Depth 12
    $queued = $null
    try { $queued = Invoke-RestMethod ($hostUrl + '/prompt') -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 30 }
    catch { return [pscustomobject]@{ ok = $false; error = 'ComfyUI refused the job: ' + $_.Exception.Message } }
    $promptId = ''
    if ($queued -and $queued.prompt_id) { $promptId = [string]$queued.prompt_id }
    if (-not $promptId) { return [pscustomobject]@{ ok = $false; error = 'ComfyUI did not return a job id' } }

    $image = $null
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 900
        try {
            $hist = Invoke-RestMethod ($hostUrl + '/history/' + $promptId) -TimeoutSec 15
            $entry = $hist.$promptId
            if ($entry -and $entry.outputs) {
                foreach ($nodeId in @($entry.outputs.PSObject.Properties.Name)) {
                    $out = $entry.outputs.$nodeId
                    if ($out -and $out.images -and @($out.images).Count) { $image = @($out.images)[0]; break }
                }
                if ($image) { break }
                if ($entry.status -and $entry.status.status_str -eq 'error') {
                    return [pscustomobject]@{ ok = $false; error = 'ComfyUI failed the job: ' + [string]$entry.status.messages }
                }
            }
        } catch { }
    }
    if (-not $image) { return [pscustomobject]@{ ok = $false; error = ('no picture after ' + $Seconds + 's - is the model loaded?') } }

    $dir = Join-Path $script:AppRoot 'data\shades-art'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $slug = Get-ArtSlug $name
    $target = Join-Path $dir ($slug + '.png')
    $view = $hostUrl + '/view?filename=' + [uri]::EscapeDataString([string]$image.filename) +
        '&subfolder=' + [uri]::EscapeDataString([string]$image.subfolder) +
        '&type=' + [uri]::EscapeDataString([string]$image.type)
    try {
        Invoke-WebRequest $view -OutFile $target -TimeoutSec 60
    } catch {
        return [pscustomobject]@{ ok = $false; error = 'could not fetch the picture: ' + $_.Exception.Message }
    }
    $size = 0
    try { $size = (Get-Item -LiteralPath $target).Length } catch { }
    if ($size -lt 1000) { return [pscustomobject]@{ ok = $false; error = 'the picture file came back empty' } }
    return [pscustomobject]@{ ok = $true; room = $name; path = $target; bytes = $size; checkpoint = $ckpt; prompt = $positive }
}

function Get-RoomText {
    # The last description the game printed for a room, kept by modules\terminal.
    # It is better prose than a small model writes, so it leads the art prompt.
    param([string]$Name)

    if (-not $Name) { return '' }
    $path = Join-Path $script:AppRoot 'data\shades-room-text.json'
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    try {
        $store = [System.IO.File]::ReadAllText($path) | ConvertFrom-Json
        if (-not $store) { return '' }
        $p = $store.PSObject.Properties | Where-Object { $_.Name -eq $Name } | Select-Object -First 1
        if ($p) { return [string]$p.Value.text }
    } catch { }
    return ''
}

function Invoke-ModuleRoute {
    # /api/modules/atlas/* - the Atlas page and anything else that wants the graph.
    # Named Invoke-ModuleRoute because that is the name the router looks for in
    # every feature module (features.psm1, Invoke-FeatureRoutes).
    param($S, $Ctx, [string]$Path, [string]$Method, $Body = $null)

    if ($Path -notlike '/api/modules/atlas/*') { return $false }

    $action = $Path.Substring('/api/modules/atlas/'.Length).Trim('/')
    $data = Get-AtlasData

    if (-not $data) {
        if ($action -eq 'export') { Send-TextResponse $Ctx 404 'text/plain; charset=utf-8' 'no atlas data - run import-atlas.ps1' }
        else { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'no atlas data - run: pwsh -File .\import-atlas.ps1' }) 404 }
        return $true
    }

    $q = ''
    try { $q = [string]$Ctx.Request.QueryString['q'] } catch { }

    switch ("$Method $action") {
        'GET map' {
            Send-JsonResponse $Ctx (Get-AtlasMapPayload $data)
            return $true
        }
        'GET stats' {
            $deadEnds = @($data.raw.rooms | Where-Object { $_.deadEnd } | ForEach-Object { [pscustomobject]@{ id = $_.id; name = $_.name; area = $_.area } })
            $areas = @($data.raw.rooms | Where-Object { $_.area } | Group-Object { $_.area } |
                Sort-Object Count -Descending | ForEach-Object { [pscustomobject]@{ area = $_.Name; rooms = $_.Count } })
            $comps = @($data.raw.rooms | Group-Object { $_.component } | Sort-Object Count -Descending |
                ForEach-Object { [pscustomobject]@{ component = [int]$_.Name; rooms = $_.Count } })
            $kb = Get-AtlasKnowledge $data
            # The counts for the operator's notes come from the knowledge file, not
            # from the copy merged in at import time - otherwise an edit shows in the
            # world panel while the counter still says "21 mysteries".
            $stats = [pscustomobject]@{}
            if ($data.raw.stats) {
                foreach ($p in $data.raw.stats.PSObject.Properties) {
                    $stats | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value -Force
                }
            }
            $stats | Add-Member -NotePropertyName keys -NotePropertyValue @($kb.keys).Count -Force
            $stats | Add-Member -NotePropertyName commands -NotePropertyValue @($kb.commands).Count -Force
            $stats | Add-Member -NotePropertyName mechanics -NotePropertyValue @($kb.mechanics).Count -Force
            $stats | Add-Member -NotePropertyName actions -NotePropertyValue @($kb.actions).Count -Force
            $stats | Add-Member -NotePropertyName mysteries -NotePropertyValue @($kb.mysteries).Count -Force
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok       = $true
                stats    = $stats
                areas    = [object[]]$areas
                components = [object[]]$comps
                deadEnds = [object[]]$deadEnds
                items    = @($data.raw.items).Count
                creatures = @($data.raw.creatures).Count
                keys     = [object[]]$kb.keys
                commands = [object[]]$kb.commands
                mechanics = [object[]]$kb.mechanics
                actions  = [object[]]$kb.actions
                mysteries = [object[]]$kb.mysteries
            })
            return $true
        }
        'POST knowledge' {
            # The operator's notes, saved from the page. Validate before writing:
            # a broken knowledge file would take the whole panel's world section
            # down, and the next edit would be made on top of the damage.
            $raw = ''
            if ($Body -and $null -ne $Body.json) { $raw = [string]$Body.json }
            if (-not $raw.Trim()) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'nothing to save' }) 400
                return $true
            }
            $parsed = $null
            try { $parsed = $raw | ConvertFrom-Json } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = ('that is not valid JSON: ' + $_.Exception.Message) }) 400
                return $true
            }
            foreach ($name in @('mechanics', 'keys', 'commands', 'mysteries')) {
                $field = $parsed.PSObject.Properties[$name]
                if ($field -and $null -ne $field.Value -and -not ($field.Value -is [array])) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = ($name + ' must be a list') }) 400
                    return $true
                }
            }
            $path = Join-Path $script:AppRoot 'data\shades-knowledge.json'
            try {
                [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $parsed -Depth 8),
                    (New-Object System.Text.UTF8Encoding($false)))
                $script:Knowledge = $null
                $script:KnowledgeStamp = ''
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 500
                return $true
            }
            $kb = Get-AtlasKnowledge $data
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok = $true
                mechanics = [object[]]$kb.mechanics
                actions = [object[]]$kb.actions
                keys = [object[]]$kb.keys
                commands = [object[]]$kb.commands
                mysteries = [object[]]$kb.mysteries
            })
            return $true
        }
        'GET room' {
            $key = ''
            try { $key = [string]$Ctx.Request.QueryString['id'] } catch { }
            if (-not $key) { try { $key = [string]$Ctx.Request.QueryString['name'] } catch { } }
            $room = Find-AtlasRoom $data $key
            if (-not $room) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'no such room' }) 404
                return $true
            }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; room = (Get-AtlasRoomView $data $room) })
            return $true
        }
        'GET search' {
            $limit = 25
            try { if ($Ctx.Request.QueryString['limit']) { $limit = [Math]::Min(200, [Math]::Max(1, [int]$Ctx.Request.QueryString['limit'])) } } catch { }
            $rooms = @()
            $ql2 = ''
            if ($q) { $ql2 = $q.ToLowerInvariant() }
            foreach ($r in (Find-AtlasRooms $data $q $limit)) {
                # Show why a room matched when it was the extra field, not the name.
                $hint = ''
                $ex = ([string]$r.extra -replace '\s+', ' ').Trim()
                if ($ql2 -and $ex -and -not (Normalize-AtlasName $r.name).Contains($ql2)) {
                    $hint = $ex
                    if ($hint.Length -gt 120) { $hint = $hint.Substring(0, 120) + '...' }
                }
                $rooms += [pscustomobject]@{ id = [int]$r.id; name = [string]$r.name; area = [string]$r.area; deadEnd = [bool]$r.deadEnd; hint = $hint }
            }
            $items = @()
            $creatures = @()
            $keys = @()
            if ($q) {
                $ql = $q.ToLowerInvariant()
                $items = @($data.raw.items | Where-Object { ([string]$_.name).ToLowerInvariant().Contains($ql) } |
                    Select-Object -First $limit | ForEach-Object {
                        [pscustomobject]@{ name = $_.name; value = $_.value; weight = $_.weight; rooms = [object[]]$_.rooms }
                    })
                $creatures = @($data.raw.creatures | Where-Object { ([string]$_.name).ToLowerInvariant().Contains($ql) } |
                    Select-Object -First $limit | ForEach-Object {
                        [pscustomobject]@{ name = $_.name; power = $_.power; value = $_.value; maxStamina = $_.maxStamina }
                    })
                $keys = @($data.raw.keys | Where-Object {
                        (([string]$_.key) + ' ' + [string]$_.unlocks).ToLowerInvariant().Contains($ql)
                    } | Select-Object -First $limit | ForEach-Object {
                        [pscustomobject]@{ key = $_.key; foundIn = $_.foundIn; unlocks = $_.unlocks }
                    })
                # Mechanics, actions and mysteries are the operator's notes, and are
                # exactly what a model needs mid-game ("how is score earned?",
                # "how do I get past the crystal wall?"). Search them.
                $kb = Get-AtlasKnowledge $data
                $notes = @(@($kb.mechanics) + @($kb.actions) + @($kb.mysteries) | Where-Object {
                        (([string]$_.what) + ' ' + [string]$_.detail + ' ' + [string]$_.action + ' ' + [string]$_.title + ' ' + [string]$_.known).ToLowerInvariant().Contains($ql)
                    } | Select-Object -First $limit | ForEach-Object {
                        [pscustomobject]@{
                            what   = $(if ($_.action) { [string]$_.action } elseif ($_.what) { [string]$_.what } else { [string]$_.title })
                            detail = $(if ($_.action) { [string]$_.what } elseif ($_.detail) { [string]$_.detail } else { [string]$_.known })
                        }
                    })
            }
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok = $true; q = $q
                rooms = [object[]]$rooms
                items = [object[]]$items
                creatures = [object[]]$creatures
                keys = [object[]]$keys
                notes = [object[]]$notes
            })
            return $true
        }
        'GET route' {
            $fromKey = ''
            $toKey = ''
            $avoid = ''
            $safe = $false
            try { $fromKey = [string]$Ctx.Request.QueryString['from'] } catch { }
            try { $toKey = [string]$Ctx.Request.QueryString['to'] } catch { }
            try { $avoid = [string]$Ctx.Request.QueryString['avoid'] } catch { }
            try { if ($Ctx.Request.QueryString['safe'] -eq '1') { $safe = $true } } catch { }
            $from = Find-AtlasRoom $data $fromKey
            $to = Find-AtlasRoom $data $toKey
            if (-not $from -or -not $to) {
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok = $false
                    error = $(if (-not $from) { 'unknown starting room: ' + $fromKey } else { 'unknown destination: ' + $toKey })
                }) 400
                return $true
            }
            $avoidList = @()
            if ($avoid) { $avoidList = @($avoid -split ',') }
            # When the caller is short on stamina, avoid rooms where something has
            # killed or chased us before. The danger file lives in the same AppRoot,
            # so the atlas can read it directly instead of being told which rooms.
            if ($safe) {
                $dPath = Join-Path $script:AppRoot 'data\shades-danger.json'
                if (Test-Path -LiteralPath $dPath) {
                    try {
                        foreach ($dr in @([System.IO.File]::ReadAllText($dPath) | ConvertFrom-Json)) {
                            if ([string]$dr.room) { $avoidList += [string]$dr.room }
                        }
                    } catch { }
                }
            }
            $route = Get-AtlasRoute $data ([int]$from.id) ([int]$to.id) $avoidList
            $route | Add-Member -NotePropertyName from -NotePropertyValue ([pscustomobject]@{ id = $from.id; name = $from.name }) -Force
            $route | Add-Member -NotePropertyName to -NotePropertyValue ([pscustomobject]@{ id = $to.id; name = $to.name }) -Force
            Send-JsonResponse $Ctx $route
            return $true
        }
        'GET text' {
            # The room description the game last printed, kept by the terminal.
            $room = ''
            try { $room = [string]$Ctx.Request.QueryString['room'] } catch { }
            $t = Get-RoomText $room
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = [bool]$t; room = $room; text = $t })
            return $true
        }
        'GET art' {
            # Room art: a picture on disk for the map card. The page asks for the
            # current room; an empty file list is a normal answer (nothing drawn yet)
            # and the page falls back to its own sketch.
            $room = ''
            try { $room = [string]$Ctx.Request.QueryString['room'] } catch { }
            $dir = Join-Path $script:AppRoot 'data\shades-art'
            if (-not $room) {
                $names = @()
                if (Test-Path -LiteralPath $dir) {
                    foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue)) {
                        if ($f.Extension -notmatch '(?i)^\.(png|jpe?g|webp|gif)$') { continue }
                        $names += [System.IO.Path]::GetFileNameWithoutExtension($f.Name)
                    }
                }
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; count = @($names).Count; rooms = [object[]]$names })
                return $true
            }
            $slug = Get-ArtSlug $room
            if (-not $slug) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'room is required' }) 400
                return $true
            }
            foreach ($ext in @('.png', '.jpg', '.jpeg', '.webp')) {
                $path = Join-Path $dir ($slug + $ext)
                if (Test-Path -LiteralPath $path) {
                    $type = 'image/png'
                    if ($ext -eq '.jpg' -or $ext -eq '.jpeg') { $type = 'image/jpeg' }
                    elseif ($ext -eq '.webp') { $type = 'image/webp' }
                    Send-StaticFile $Ctx $path $type
                    return $true
                }
            }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'no art for ' + $room; slug = $slug }) 404
            return $true
        }
        'POST art/prompt' {
            # "Describe this room for a picture": the local model, not a cloud one.
            # The room may arrive in the body or the query string - the page sends the
            # query form, which does not depend on the request body being read.
            $room = ''
            if ($Body -and $Body.room) { $room = [string]$Body.room }
            if (-not $room) { try { $room = [string]$Ctx.Request.QueryString['room'] } catch { } }
            $r = Invoke-AtlasArtPrompt -Data $data -Room $room
            Send-JsonResponse $Ctx $r
            return $true
        }
        'POST art/draw' {
            # One picture, drawn by the local ComfyUI, saved where the card looks for it.
            $room = ''
            if ($Body -and $Body.room) { $room = [string]$Body.room }
            if (-not $room) { try { $room = [string]$Ctx.Request.QueryString['room'] } catch { } }
            $prompt = ''
            if ($Body -and $Body.prompt) { $prompt = [string]$Body.prompt }
            $r = Invoke-AtlasArtGenerate -Data $data -Room $room -Prompt $prompt
            Send-JsonResponse $Ctx $r
            return $true
        }
        'POST art/draw/batch' {
            # Draw several rooms in one call: the card asks about one, a night's batch
            # fills a region. Bounded, sequential and honest about each failure.
            $rooms = @()
            if ($Body -and $Body.rooms) { $rooms = @($Body.rooms) }
            if (-not $rooms.Count) { try { if ($Ctx.Request.QueryString['rooms']) { $rooms = @(([string]$Ctx.Request.QueryString['rooms']) -split ',') } } catch { } }
            $rooms = @($rooms | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
            if (-not $rooms.Count) { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'rooms is required' }) 400; return $true }
            if ($rooms.Count -gt 12) { $rooms = @($rooms | Select-Object -First 12) }
            $results = @()
            foreach ($r in $rooms) {
                $one = Invoke-AtlasArtGenerate -Data $data -Room $r
                $results += [pscustomobject]@{ room = $one.room; ok = [bool]$one.ok; path = $one.path; error = $one.error; bytes = $one.bytes }
            }
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok = [bool](@($results | Where-Object { $_.ok }).Count)
                drawn = @($results | Where-Object { $_.ok }).Count
                failed = @($results | Where-Object { -not $_.ok }).Count
                results = [object[]]$results
            })
            return $true
        }
        'GET export' {
            $format = 'dot'
            try { if ($Ctx.Request.QueryString['format']) { $format = [string]$Ctx.Request.QueryString['format'] } } catch { }
            $text = ConvertTo-AtlasExport $data $format
            if (-not $text) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'format must be dot, graphml or mermaid' }) 400
                return $true
            }
            $type = $(if ($format -eq 'graphml') { 'application/xml; charset=utf-8' } else { 'text/plain; charset=utf-8' })
            Send-TextResponse $Ctx 200 $type $text
            return $true
        }
        default {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'unknown atlas action' }) 404
            return $true
        }
    }
}

# ---- agent tools --------------------------------------------------------------

function Get-AtlasTools {
    @(
        [pscustomobject]@{
            name        = 'atlas_route'
            policy      = 'allow'
            description = 'Walking directions between two rooms in the Shades world, from the atlas (what has been explored before), not from what you can see now. Accepts room names or atlas ids. Use it before wandering: it answers "how do I get from the Castle to the Lava Pit" as a list of one-word commands.'
            parameters  = @{
                type = 'object'
                properties = @{
                    from = @{ type = 'string'; description = 'Starting room name or id' }
                    to   = @{ type = 'string'; description = 'Destination room name or id' }
                }
                required = @('from', 'to')
            }
            handler     = 'Invoke-AtlasRouteTool'
        }
        [pscustomobject]@{
            name        = 'atlas_search'
            policy      = 'allow'
            description = 'Search the atlas by name: rooms, items (with the rooms they have been found in and their value) and creatures (power, value, best stamina seen). Use it when the game mentions a place or an object you have not seen.'
            parameters  = @{
                type = 'object'
                properties = @{
                    q     = @{ type = 'string'; description = 'Words to look for in a room, item or creature name' }
                    limit = @{ type = 'integer'; description = 'How many of each, default 12' }
                }
                required = @('q')
            }
            handler     = 'Invoke-AtlasSearchTool'
        }
        [pscustomobject]@{
            name        = 'atlas_room'
            policy      = 'allow'
            description = 'Everything the atlas knows about one room: its exits and where each leads, the region it belongs to, items recorded there, and any notes left on the map (puzzles, keys, dangers).'
            parameters  = @{
                type = 'object'
                properties = @{ room = @{ type = 'string'; description = 'Room name or atlas id' } }
                required = @('room')
            }
            handler     = 'Invoke-AtlasRoomTool'
        }
    )
}

function Invoke-AtlasRouteTool {
    param($A, $Job, $ArgsObj)

    $from = ''
    $to = ''
    if ($ArgsObj) {
        if ($ArgsObj.from) { $from = [string]$ArgsObj.from }
        if ($ArgsObj.to) { $to = [string]$ArgsObj.to }
    }
    if (-not $from -or -not $to) { return 'atlas_route needs from and to' }

    $data = Get-AtlasData
    if (-not $data) { return 'no atlas data - run: pwsh -File .\import-atlas.ps1' }
    $a = Find-AtlasRoom $data $from
    $b = Find-AtlasRoom $data $to
    if (-not $a) { return ('no room called "' + $from + '" in the atlas; try atlas_search') }
    if (-not $b) { return ('no room called "' + $to + '" in the atlas; try atlas_search') }

    $route = Get-AtlasRoute $data ([int]$a.id) ([int]$b.id)
    if (-not $route.ok) { return [string]$route.error }
    if ($route.distance -eq 0) { return ('you are already in ' + $a.name) }

    $lines = @()
    $lines += ('{0} -> {1}: {2} step(s)' -f $a.name, $b.name, $route.distance)
    if ($route.note) { $lines += ('note: ' + $route.note) }
    foreach ($s in @($route.steps)) {
        if ($s.dir) { $lines += ('{0}. {1}  ->  {2}' -f $s.n, $s.dir, $s.to) }
        else { $lines += ('{0}. (adjacent, direction unrecorded)  ->  {1}' -f $s.n, $s.to) }
    }
    return ($lines -join "`n")
}

function Invoke-AtlasSearchTool {
    param($A, $Job, $ArgsObj)

    $q = ''
    $limit = 12
    if ($ArgsObj) {
        if ($ArgsObj.q) { $q = [string]$ArgsObj.q }
        if ($ArgsObj.limit) { $limit = [Math]::Min(60, [Math]::Max(1, [int]$ArgsObj.limit)) }
    }
    if (-not $q) { return 'atlas_search needs something to look for' }

    $data = Get-AtlasData
    if (-not $data) { return 'no atlas data - run: pwsh -File .\import-atlas.ps1' }

    $ql = $q.ToLowerInvariant()
    $out = @()
    $rooms = @(Find-AtlasRooms $data $q $limit)
    if ($rooms.Count) {
        $out += ('rooms ({0}):' -f $rooms.Count)
        foreach ($r in $rooms) {
            $out += ('  ' + $r.name + '  [id ' + $r.id + $(if ($r.area) { ', ' + $r.area } else { '' }) + ']')
        }
    }
    $items = @($data.raw.items | Where-Object { ([string]$_.name).ToLowerInvariant().Contains($ql) } | Select-Object -First $limit)
    if ($items.Count) {
        $out += ('items ({0}):' -f $items.Count)
        foreach ($it in $items) {
            $val = $(if ([int]$it.value -ge 0) { 'value ' + $it.value } else { 'value unknown' })
            $where = $(if (@($it.rooms).Count) { ' - found in: ' + (@($it.rooms) -join '; ') } else { '' })
            $out += ('  ' + $it.name + ' (' + $val + ')' + $where)
        }
    }
    $creatures = @($data.raw.creatures | Where-Object { ([string]$_.name).ToLowerInvariant().Contains($ql) } | Select-Object -First $limit)
    if ($creatures.Count) {
        $out += ('creatures ({0}):' -f $creatures.Count)
        foreach ($c in $creatures) {
            $out += ('  ' + $c.name + ' (power ' + $c.power + ', value ' + $c.value + ', best stamina seen ' + $c.maxStamina + ')')
        }
    }
    $keys = @($data.raw.keys | Where-Object { (([string]$_.key) + ' ' + [string]$_.unlocks).ToLowerInvariant().Contains($ql) } | Select-Object -First $limit)
    if ($keys.Count) {
        $out += ('keys ({0}):' -f $keys.Count)
        foreach ($k in $keys) {
            $out += ('  ' + $k.key + ' - found in: ' + $(if ($k.foundIn) { $k.foundIn } else { 'unknown' }) + '; unlocks: ' + $k.unlocks)
        }
    }
    # The operator's notes: mechanics, special actions and puzzles. This is where
    # "how is score earned" and "how do I get past the crystal wall" live, so a
    # search has to reach them or the agent cannot learn what the human wrote down.
    $kb = Get-AtlasKnowledge $null
    $known = @(@($kb.mechanics) + @($kb.actions) + @($kb.mysteries) | Where-Object {
            (([string]$_.what) + ' ' + [string]$_.detail + ' ' + [string]$_.action + ' ' + [string]$_.title + ' ' + [string]$_.known).ToLowerInvariant().Contains($ql)
        } | Select-Object -First $limit)
    if ($known.Count) {
        $out += ('what is known ({0}):' -f $known.Count)
        foreach ($h in $known) {
            $name = $(if ($h.action) { [string]$h.action } elseif ($h.what) { [string]$h.what } else { [string]$h.title })
            $body = $(if ($h.action) { [string]$h.what } elseif ($h.detail) { [string]$h.detail } else { [string]$h.known })
            if ($body.Length -gt 220) { $body = $body.Substring(0, 220) + '...' }
            $out += ('  ' + $name + ': ' + $body)
        }
    }
    if (-not $out.Count) { return ('nothing in the atlas matches "' + $q + '"') }
    return ($out -join "`n")
}
function Invoke-AtlasRoomTool {
    param($A, $Job, $ArgsObj)

    $key = ''
    if ($ArgsObj -and $ArgsObj.room) { $key = [string]$ArgsObj.room }
    if (-not $key) { return 'atlas_room needs a room name or id' }

    $data = Get-AtlasData
    if (-not $data) { return 'no atlas data - run: pwsh -File .\import-atlas.ps1' }
    $room = Find-AtlasRoom $data $key
    if (-not $room) { return ('no room called "' + $key + '" in the atlas; try atlas_search') }

    $view = Get-AtlasRoomView $data $room
    $out = @()
    $out += ($view.name + '  [id ' + $view.id + $(if ($view.area) { ', ' + $view.area } else { '' }) + ']')
    if ($view.deadEnd) { $out += 'a dead end on the atlas' }
    if (@($view.exits).Count) {
        $out += 'exits:'
        foreach ($e in @($view.exits)) {
            $out += ('  ' + $(if ($e.dir) { $e.dir } else { '?' }) + ' -> ' + $e.to + $(if ($e.oneWay) { ' (one way)' } else { '' }))
        }
    } else { $out += 'no exits recorded' }
    if (@($view.items).Count) { $out += ('items found here: ' + (@($view.items) -join ', ')) }
    if (@($view.notes).Count) {
        $out += 'notes on the map:'
        foreach ($n in @($view.notes)) { $out += ('  ' + $n) }
    }
    if ($view.extra) {
        $extra = ($view.extra -replace '\s+', ' ').Trim()
        if ($extra.Length -gt 600) { $extra = $extra.Substring(0, 600) + '...' }
        $out += ('the atlas records: ' + $extra)
    }
    return ($out -join "`n")
}

Export-ModuleMember -Function @(
    'Invoke-ModuleRoute', 'Get-AtlasTools', 'Get-AtlasData', 'Get-AtlasPath',
    'Get-AtlasKnowledge',
    'Get-AtlasRoute', 'Find-AtlasRoom', 'Find-AtlasRooms', 'Get-AtlasRoomView',
    'Normalize-AtlasName',
    'Get-AtlasMapPayload', 'ConvertTo-AtlasExport',
    'Invoke-AtlasRouteTool', 'Invoke-AtlasSearchTool', 'Invoke-AtlasRoomTool'
)
