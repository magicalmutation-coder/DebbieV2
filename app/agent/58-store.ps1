# agent\58-store.ps1
#
# The run store: SQLite, one row per run, in jobs\runs.db.
#
# Why a database
# --------------
# Transcripts stay as JSON files - they are the durable record and they are easy
# to read, copy and grep. But a *list* of runs must not be built by loading every
# transcript: that made the Library show only what happened to be in memory (25 of
# 84), made "delete all" a lie, and made every poll carry the whole list. A list is
# a query, so it lives in SQLite and a transcript is read only when opened.
#
# No .NET interop and no native loader games: this drives the official sqlite3.exe
# (vendor\sqlite\sqlite3.exe, installed by deps.ps1). The database is derived data -
# Repair-JobIndex rebuilds it from the transcripts if it is missing or damaged - so
# losing it costs a few seconds, never a run.
#
# Concurrency: job loops run in separate runspaces and can write at the same time.
# SQLite handles that with its own locking (busy timeout set below), and every
# statement is a single UPSERT, so nobody read-modify-writes a whole file.

function Get-SqliteExe {
    # Vendored copy first, then PATH. '' means the store is unavailable and the
    # app falls back to reading the transcripts (slow, but never empty).
    param($A)

    if ($A) {
        $local = Join-Path (Join-Path $A.Root 'vendor\sqlite') 'sqlite3.exe'
        if (Test-Path -LiteralPath $local) { return $local }
    }
    $cmd = Get-Command 'sqlite3' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return ''
}

function Get-RunStorePath {
    param($A)
    return (Join-Path $A.JobsDir 'runs.db')
}

function ConvertTo-SqlText {
    # One value, quoted for SQLite. Doubling the quote is the whole of SQLite's
    # escaping; newlines and unicode pass through untouched.
    param($Value)

    if ($null -eq $Value) { return 'NULL' }
    if ($Value -is [bool]) { if ($Value) { return '1' } else { return '0' } }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal]) {
        return ([string]$Value)
    }
    $s = [string]$Value
    return ("'" + ($s -replace "'", "''") + "'")
}

function Invoke-Sqlite {
    # Run one or more statements against the store. Returns the rows for -Json.
    # '' statements are ignored, so callers can build a script in pieces.
    param($A, [string]$Sql, [switch]$Json)

    $exe = Get-SqliteExe $A
    if (-not $exe -or -not $Sql.Trim()) { return @() }

    $db = Get-RunStorePath $A
    # busy timeout: a second writer waits instead of failing with "database is
    # locked", which on a 600 ms poll would otherwise show as a random empty list.
    $prefix = ".timeout 5000`n.bail off`n"
    $script = $prefix + $Sql

    $argList = @($db)
    if ($Json) { $argList += '-json' }

    $out = ''
    try {
        $out = ($script | & $exe @argList 2>&1 | Out-String)
    } catch {
        $out = ''
    }
    if (-not $Json) { return @() }
    $out = $out.Trim()
    if (-not $out) { return @() }
    try {
        return @($out | ConvertFrom-Json)
    } catch {
        return @()
    }
}

function Initialize-RunStore {
    # Schema, created on first use. WAL keeps a reader (the dashboard) from blocking
    # a writer (a finishing run).
    param($A)

    if (-not (Get-SqliteExe $A)) { return $false }
    $sql = @'
PRAGMA journal_mode = WAL;
CREATE TABLE IF NOT EXISTS runs (
    id          TEXT PRIMARY KEY,
    objective   TEXT NOT NULL DEFAULT '',
    project     TEXT NOT NULL DEFAULT '',
    schedule    TEXT NOT NULL DEFAULT '',
    workDir     TEXT NOT NULL DEFAULT '',
    status      TEXT NOT NULL DEFAULT '',
    model       TEXT NOT NULL DEFAULT '',
    engine      TEXT NOT NULL DEFAULT '',
    created     REAL NOT NULL DEFAULT 0,
    started     REAL NOT NULL DEFAULT 0,
    ended       REAL NOT NULL DEFAULT 0,
    step        INTEGER NOT NULL DEFAULT 0,
    maxSteps    INTEGER NOT NULL DEFAULT 0,
    tokensIn    INTEGER NOT NULL DEFAULT 0,
    tokensOut   INTEGER NOT NULL DEFAULT 0,
    finishWhy   TEXT NOT NULL DEFAULT '',
    secondModel TEXT NOT NULL DEFAULT '',
    verdict     TEXT NOT NULL DEFAULT '',
    review      TEXT NOT NULL DEFAULT '',
    updated     REAL NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS runs_created ON runs(created);
CREATE INDEX IF NOT EXISTS runs_project ON runs(project);
CREATE TABLE IF NOT EXISTS team_messages (
    id      INTEGER PRIMARY KEY AUTOINCREMENT,
    at      REAL NOT NULL DEFAULT 0,
    job     TEXT NOT NULL DEFAULT '',
    team    TEXT NOT NULL DEFAULT '',
    channel TEXT NOT NULL DEFAULT 'main',
    name    TEXT NOT NULL DEFAULT '',
    to_job  TEXT NOT NULL DEFAULT '',
    to_name TEXT NOT NULL DEFAULT '',
    text    TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS team_at ON team_messages(at);
CREATE INDEX IF NOT EXISTS team_team ON team_messages(team, at);
CREATE INDEX IF NOT EXISTS team_channel ON team_messages(channel, at);
CREATE TABLE IF NOT EXISTS route_log (
    id        INTEGER PRIMARY KEY AUTOINCREMENT,
    at        REAL NOT NULL DEFAULT 0,
    objective TEXT NOT NULL DEFAULT '',
    suggested TEXT NOT NULL DEFAULT '',
    score     INTEGER NOT NULL DEFAULT 0,
    cues      TEXT NOT NULL DEFAULT '',
    chosen    TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS route_at ON route_log(at);
'@
    $null = Invoke-Sqlite $A $sql
    # A database written before channels existed has the table without the column.
    # ALTER is the only portable way to add it, and it fails harmlessly once it is
    # there - which is why this is a guarded attempt rather than a schema version.
    try { $null = Invoke-Sqlite $A "ALTER TABLE team_messages ADD COLUMN channel TEXT NOT NULL DEFAULT 'main';" } catch { }
    try { $null = Invoke-Sqlite $A "ALTER TABLE runs ADD COLUMN schedule TEXT NOT NULL DEFAULT '';" } catch { }

    # Rows written before the column existed are still in the list. A run whose
    # objective is a routine's objective was started by that routine, so it can be
    # labelled now: one idempotent pass, comparing the first 120 characters because the
    # stored objective is normalised and truncated at 400. Without this the run list
    # would only stop filling up from today, and the backlog of game ticks would stay.
    try {
        $schedPath = Join-Path $A.Root 'schedules.json'
        if (Test-Path -LiteralPath $schedPath) {
            $doc = Get-Content -LiteralPath $schedPath -Raw -ErrorAction Stop | ConvertFrom-Json
            foreach ($r in @($doc.schedules)) {
                if (-not $r -or -not $r.name -or -not $r.objective) { continue }
                $obj = ([string]$r.objective -replace '\s+', ' ').Trim()
                if (-not $obj) { continue }
                $key = $obj.Substring(0, [Math]::Min(120, $obj.Length))
                $sqlU = "UPDATE runs SET schedule=" + (ConvertTo-SqlText ([string]$r.name)) +
                    " WHERE schedule='' AND substr(objective,1,120)=" + (ConvertTo-SqlText $key) + ";"
                $null = Invoke-Sqlite $A $sqlU
            }
        }
    } catch { }
    return $true
}

function ConvertTo-JobIndexEntry {
    # The fields a list row needs. Deliberately no steps and no messages: those are
    # what made the old summary expensive.
    param($Job)

    $objective = ([string]$Job.objective -replace '\s+', ' ').Trim()
    if ($objective.Length -gt 400) { $objective = $objective.Substring(0, 400) }
    return [pscustomobject]@{
        id          = [string]$Job.id
        objective   = $objective
        project     = [string]$Job.project
        schedule    = [string]$Job.schedule
        workDir     = [string]$Job.workDir
        status      = [string]$Job.status
        model       = [string]$Job.model
        engine      = [string]$Job.engine
        created     = [double]$Job.created
        started     = [double]$Job.started
        ended       = [double]$Job.ended
        step        = [int]$Job.step
        maxSteps    = [int]$Job.maxSteps
        tokensIn    = [int]$Job.tokensIn
        tokensOut   = [int]$Job.tokensOut
        finishWhy   = [string]$Job.finishWhy
        secondModel = [string]$Job.secondModel
        verdict     = $(if ($Job.secondOpinion) { [string]$Job.secondOpinion.verdict } else { '' })
        review      = $(if ($Job.review) { [string]$Job.review.verdict } else { '' })
        updated     = (Now-Unix)
    }
}

function Set-JobIndexEntry {
    # Upsert one run. Called from Save-AgentJob, so the store tracks a run as it
    # progresses without anyone scanning a folder.
    param($A, $Job)

    if (-not $A -or -not $Job -or -not $Job.id) { return }
    if ($Job.deleted) { return }

    $e = ConvertTo-JobIndexEntry $Job
    $sql = @"
INSERT INTO runs (id, objective, project, schedule, workDir, status, model, engine, created, started, ended, step, maxSteps, tokensIn, tokensOut, finishWhy, secondModel, verdict, review, updated)
VALUES ($(ConvertTo-SqlText $e.id), $(ConvertTo-SqlText $e.objective), $(ConvertTo-SqlText $e.project), $(ConvertTo-SqlText $e.schedule), $(ConvertTo-SqlText $e.workDir), $(ConvertTo-SqlText $e.status), $(ConvertTo-SqlText $e.model), $(ConvertTo-SqlText $e.engine), $(ConvertTo-SqlText $e.created), $(ConvertTo-SqlText $e.started), $(ConvertTo-SqlText $e.ended), $(ConvertTo-SqlText $e.step), $(ConvertTo-SqlText $e.maxSteps), $(ConvertTo-SqlText $e.tokensIn), $(ConvertTo-SqlText $e.tokensOut), $(ConvertTo-SqlText $e.finishWhy), $(ConvertTo-SqlText $e.secondModel), $(ConvertTo-SqlText $e.verdict), $(ConvertTo-SqlText $e.review), $(ConvertTo-SqlText $e.updated))
ON CONFLICT(id) DO UPDATE SET
    objective=excluded.objective, project=excluded.project, schedule=excluded.schedule, workDir=excluded.workDir,
    status=excluded.status, model=excluded.model, engine=excluded.engine,
    created=excluded.created, started=excluded.started, ended=excluded.ended,
    step=excluded.step, maxSteps=excluded.maxSteps,
    tokensIn=excluded.tokensIn, tokensOut=excluded.tokensOut,
    finishWhy=excluded.finishWhy, secondModel=excluded.secondModel,
    verdict=excluded.verdict, review=excluded.review, updated=excluded.updated;
"@
    $null = Invoke-Sqlite $A $sql
}

function Get-JobIndex {
    # id -> summary, oldest first. This is a query, not a folder scan.
    param($A)

    $map = [ordered]@{}
    if (-not (Get-SqliteExe $A)) { return Get-JobIndexFromTranscripts $A }

    $rows = Invoke-Sqlite $A 'SELECT * FROM runs ORDER BY created ASC;' -Json
    foreach ($r in $rows) {
        if (-not $r.id) { continue }
        $map[[string]$r.id] = [pscustomobject]@{
            id          = [string]$r.id
            objective   = [string]$r.objective
            project     = [string]$r.project
            workDir     = [string]$r.workDir
            status      = [string]$r.status
            model       = [string]$r.model
            engine      = [string]$r.engine
            created     = [double]$r.created
            started     = [double]$r.started
            ended       = [double]$r.ended
            step        = [int]$r.step
            maxSteps    = [int]$r.maxSteps
            tokensIn    = [int]$r.tokensIn
            tokensOut   = [int]$r.tokensOut
            finishWhy   = [string]$r.finishWhy
            secondModel = [string]$r.secondModel
            verdict     = [string]$r.verdict
            review      = [string]$r.review
            updated     = [double]$r.updated
        }
    }
    return $map
}

function Get-JobIndexFromTranscripts {
    # Fallback only: sqlite3.exe missing. Reads the transcripts so the Library is
    # never empty, and says so once in the log. Repair-JobIndex files everything
    # into SQLite as soon as the tool is there.
    param($A)

    $map = [ordered]@{}
    if (-not (Test-Path -LiteralPath $A.JobsDir)) { return $map }
    try {
        [System.IO.File]::AppendAllText((Join-Path $A.Root 'jobs\save-errors.log'),
            ((Get-Date).ToString('HH:mm:ss') + " sqlite3.exe not found - listing runs from transcripts (run deps.ps1 -Install)`r`n"))
    } catch { }

    $files = @(Get-ChildItem -LiteralPath $A.JobsDir -Filter 'job_*.json' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 300)
    foreach ($f in $files) {
        $job = ConvertFrom-AgentJobFile $A $f.FullName
        if (-not $job) { continue }
        $map[[string]$job.id] = ConvertTo-JobIndexEntry $job
    }
    return $map
}

function Remove-JobIndexEntry {
    param($A, [string[]]$Ids)

    $list = @()
    foreach ($id in (To-Array $Ids)) {
        if ($id) { $list += (ConvertTo-SqlText $id) }
    }
    if (-not $list.Count) { return }
    $null = Invoke-Sqlite $A ('DELETE FROM runs WHERE id IN (' + ($list -join ',') + ');')
}

function ConvertFrom-AgentJobFile {
    # One transcript file into a job object. Used by the lazy loader and by the
    # rebuild, so the parsing rules live in exactly one place.
    param($A, [string]$Path)

    try {
        $o = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json
    } catch { return $null }
    if (-not $o -or -not $o.id) { return $null }

    try {
        $job = [hashtable]::Synchronized(@{
            id          = [string]$o.id
            seq         = 0
            objective   = [string]$o.objective
            model       = [string]$o.model
            engine      = [string]$o.engine
            host        = [string]$o.host
            system      = $(if ($o.system) { [string]$o.system } else { '' })
            status      = [string]$o.status
            created     = [double]$o.created
            started     = [double]$o.started
            ended       = [double]$o.ended
            steps       = [System.Collections.Generic.List[object]]::new()
            messages    = [System.Collections.Generic.List[object]]::new()
            step        = [int]$o.step
            maxSteps    = $(if ($o.maxSteps) { [int]$o.maxSteps } else { 12 })
            maxSeconds  = $(if ($o.maxSeconds) { [int]$o.maxSeconds } else { 300 })
            tokensIn    = [int]$o.tokensIn
            tokensOut   = [int]$o.tokensOut
            error       = [string]$o.error
            finishWhy   = [string]$o.finishWhy
            pending     = $null
            plan        = $(if ($o.plan) { $o.plan } else { $null })
            review      = $(if ($o.review) { $o.review } else { $null })
            goal        = [bool]$o.goal
            nudges      = $(if ($null -ne $o.nudges) { [int]$o.nudges } else { 0 })
            goalExtends = $(if ($null -ne $o.goalExtends) { [int]$o.goalExtends } else { 0 })
            project     = $(if ($o.project) { [string]$o.project } else { '' })
            schedule    = $(if ($o.schedule) { [string]$o.schedule } else { '' })
            crew        = $(if ($o.crew) { [string]$o.crew } else { '' })
            crewName    = $(if ($o.crewName) { [string]$o.crewName } else { '' })
            workDir     = $(if ($o.workDir) { [string]$o.workDir } else { '' })
            parent      = $(if ($o.parent) { [string]$o.parent } else { '' })
            depth       = $(if ($null -ne $o.depth) { [int]$o.depth } else { 0 })
            trimmed     = $(if ($null -ne $o.trimmed) { [int]$o.trimmed } else { 0 })
            contextLimit = $(if ($null -ne $o.contextLimit) { [int]$o.contextLimit } else { 0 })
            contextUsed = $(if ($null -ne $o.contextUsed) { [int]$o.contextUsed } else { 0 })
            decision    = $null
            gate        = $null
            cancelled   = $false
            live        = ''
            liveThink   = ''
            attachments = @(To-Array $o.attachments)
            autoApprove = [bool]$o.autoApprove
            autoCount   = [int]$o.autoCount
        })

        # Older files may hold a nested array from a bad write; flatten one level
        # so a restored run is still continuable.
        foreach ($s in (To-Array $o.steps)) {
            if ($s -is [System.Array]) { foreach ($inner in $s) { $job.steps.Add($inner) } }
            else { $job.steps.Add($s) }
        }
        foreach ($m in (To-Array $o.messages)) {
            if ($m -is [System.Array]) { foreach ($inner in $m) { $job.messages.Add($inner) } }
            else { $job.messages.Add($m) }
        }
        return $job
    } catch {
        return $null
    }
}

function Repair-JobIndex {
    # Bring the store up to date with the transcripts, once per start:
    #   - a row for every transcript on disk (so older runs are listed),
    #   - a status a killed process left "running" marked stopped,
    #   - rows whose transcript is gone removed.
    param($A, [int]$Limit = 500)

    if (-not (Initialize-RunStore $A)) {
        # No sqlite3.exe: the fallback in Get-JobIndex reads transcripts, so there
        # is nothing to repair and nothing to lose.
        return 0
    }

    $known = Get-JobIndex $A
    if (-not (Test-Path -LiteralPath $A.JobsDir)) { return 0 }

    $files = @(Get-ChildItem -LiteralPath $A.JobsDir -Filter 'job_*.json' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First $Limit)

    $added = 0
    $script = New-Object System.Text.StringBuilder

    # Correct the transcripts themselves, not just the index. A run view reads the
    # file rather than the row, and the crew bar above the tabs trusts the file, so a
    # transcript left saying "running" with no process behind it shows an agent
    # "working" for ever and replays its last line as though it were happening now.
    # The pid is the test: the loop writes its own pid, so a file whose pid is gone
    # belongs to a process that died.
    foreach ($f in $files) {
        $job = $null
        try { $job = ConvertFrom-AgentJobFile $A $f.FullName } catch { continue }
        if (-not $job) { continue }
        if ([string]$job.status -notin @('running', 'queued', 'waiting_approval')) { continue }
        $ownerPid = 0
        try { $ownerPid = [int]$job.livePid } catch { }
        if ($ownerPid -gt 0 -and (Get-Process -Id $ownerPid -ErrorAction SilentlyContinue)) { continue }
        $job.status    = 'stopped'
        $job.finishWhy = 'the app stopped while this run was live'
        $job.livePid   = 0
        $job.live      = ''
        $job.liveThink = ''
        if (-not $job.ended -or [double]$job.ended -le 0) { $job.ended = Now-Unix }
        try { [void](Save-AgentJob $A $job) } catch { }
    }

    foreach ($f in $files) {
        $id = [string]$f.BaseName
        if (-not $known.Contains($id)) {
            $job = ConvertFrom-AgentJobFile $A $f.FullName
            if (-not $job) { continue }
            if ([string]$job.status -in @('running', 'queued', 'waiting_approval')) {
                $job.status = 'stopped'
                $job.finishWhy = 'server restarted'
            }
            $e = ConvertTo-JobIndexEntry $job
            [void]$script.AppendLine("INSERT OR REPLACE INTO runs (id, objective, project, schedule, workDir, status, model, engine, created, started, ended, step, maxSteps, tokensIn, tokensOut, finishWhy, secondModel, verdict, review, updated) VALUES ($(ConvertTo-SqlText $e.id), $(ConvertTo-SqlText $e.objective), $(ConvertTo-SqlText $e.project), $(ConvertTo-SqlText $e.schedule), $(ConvertTo-SqlText $e.workDir), $(ConvertTo-SqlText $e.status), $(ConvertTo-SqlText $e.model), $(ConvertTo-SqlText $e.engine), $(ConvertTo-SqlText $e.created), $(ConvertTo-SqlText $e.started), $(ConvertTo-SqlText $e.ended), $(ConvertTo-SqlText $e.step), $(ConvertTo-SqlText $e.maxSteps), $(ConvertTo-SqlText $e.tokensIn), $(ConvertTo-SqlText $e.tokensOut), $(ConvertTo-SqlText $e.finishWhy), $(ConvertTo-SqlText $e.secondModel), $(ConvertTo-SqlText $e.verdict), $(ConvertTo-SqlText $e.review), $(ConvertTo-SqlText $e.updated));")
            $added++
        } elseif ([string]$known[$id].status -in @('running', 'queued', 'waiting_approval')) {
            $sql = "UPDATE runs SET status='stopped', finishWhy='server restarted' WHERE id=$(ConvertTo-SqlText $id);"
            [void]$script.AppendLine($sql)
        }
    }
    if ($script.Length -gt 0) { $null = Invoke-Sqlite $A $script.ToString() }

    # Rows whose transcript is gone (deleted outside the app, or moved by the
    # retention setting into archive\). Ask the same lookup the rest of the code
    # uses: it knows that a routine id with a space is stored sanitised, and a raw
    # path check was dropping "routine-games tick" on every restart.
    $gone = @()
    foreach ($id in @($known.Keys)) {
        if (-not (Get-AgentJobFile $A ([string]$id))) {
            $gone += (ConvertTo-SqlText $id)
        }
    }
    if ($gone.Count) {
        $null = Invoke-Sqlite $A ('DELETE FROM runs WHERE id IN (' + ($gone -join ',') + ');')
    }

    return $added
}

function Get-RunStoreStatus {
    # What the Apps tab and the Help tab show: is the store there, how big is it.
    param($A)

    $exe = Get-SqliteExe $A
    if (-not $exe) {
        return [pscustomobject]@{ ok = $false; tool = ''; version = ''; runs = 0; db = ''; sizeKB = 0 }
    }
    $version = ''
    try { $version = ((& $exe '-version') -split ' ')[0] } catch { }
    $runs = 0
    try {
        $rows = Invoke-Sqlite $A 'SELECT count(*) AS n FROM runs;' -Json
        if ($rows -and $rows.Count) { $runs = [int]$rows[0].n }
    } catch { }
    $db = Get-RunStorePath $A
    $size = 0
    if (Test-Path -LiteralPath $db) { $size = [math]::Round((Get-Item -LiteralPath $db).Length / 1KB, 1) }
    return [pscustomobject]@{ ok = $true; tool = $exe; version = $version; runs = $runs; db = $db; sizeKB = $size }
}

# --------------------------------------------------------------------------
# team chat
# --------------------------------------------------------------------------
# A run's "team" is its top-level ancestor. Two siblings can talk to each other
# and to their parent; a solo run is a team of one, which is why the tool is not
# refused outside a family.

function Get-TeamName {
    # The same deterministic naming as the Team room (ui.html teamName): a funky
    # name from the run id, and a child takes its parent's surname so a family
    # reads together. Keep the two word lists in step with ui.html.
    #
    # -Crew wins: a crew member has a real name in crew.json, and the feed should
    # say "Sprocket Cogspanner" rather than a hash of the run that carried it. The
    # name is passed in (the job carries it) instead of being looked up here, so
    # this stays a pure function with no dependency on the agent state.
    param([string]$JobId, [string]$ParentId = '', [string]$CrewName = '')

    if ($CrewName) { return [string]$CrewName }

    $first = @('Zara', 'Boris', 'Nibbles', 'Pip', 'Professor', 'Baron', 'Sable', 'Quill',
               'Mango', 'Bramble', 'Watt', 'Juniper', 'Sprocket', 'Vex', 'Tilly', 'Onyx', 'Waffle', 'Nova')
    $last = @('Quickspark', 'Brassbolt', 'Thistledown', 'Bytewhisker', 'Cogspanner',
              'Moonpetal', 'Static', 'Tinker', 'Glowworm', 'Rustwhistle', 'Pocketgear', 'Fizzlewick')

    $hash = {
        param([string]$s)
        [uint64]$h = 0
        foreach ($ch in $s.ToCharArray()) {
            $h = ([uint64]($h * 31 + [uint64][int][char]$ch)) % [uint64]4294967296
        }
        return $h
    }

    $h = & $hash ([string]$JobId)
    $sur = $(if ($ParentId) { & $hash ([string]$ParentId) } else { $h })
    $i = [int]($h % [uint64]$first.Count)
    $j = [int]($sur % [uint64]$last.Count)
    return ($first[$i] + ' ' + $last[$j])
}

function Get-TeamRoot {
    # Walk parent links up to the top of this family. Depth is capped at one in
    # practice; the guard is for a corrupted transcript.
    param($A, $Job)

    $id = [string]$Job.id
    $parent = [string]$Job.parent
    $guard = 0
    while ($parent -and $guard -lt 8) {
        $id = $parent
        $found = $null
        foreach ($j in (To-Array $A.Jobs)) { if ([string]$j.id -eq $parent) { $found = $j; break } }
        if (-not $found) { break }
        $parent = [string]$found.parent
        $guard++
    }
    return $id
}

function Add-TeamMessage {
    # One line in the team feed. Text only, 400 chars: this is a chat line, not a
    # transcript. $To may be a job id or a name; both are stored so a reader can
    # show "A -> B".
    param($A, $Job, [string]$Text, [string]$To = '', [string]$Channel = '')

    $t = ([string]$Text -replace '\s+', ' ').Trim()
    if (-not $t) { return $null }
    if ($t.Length -gt 400) { $t = $t.Substring(0, 400) + '...' }
    if (-not (Get-SqliteExe $A)) { return $null }

    $team = Get-TeamRoot $A $Job
    # A channel is where the line is *read*, and it is derived rather than passed:
    # a crew member talks in its own room (crew:<slug>), helpers inherit that room
    # from the parent's slug, and everything else goes to the main room where the
    # foreman and the bots can all see it. -Channel overrides for a deliberate cross-post.
    if (-not $Channel) {
        $Channel = $(if ($Job.crew) { 'crew:' + [string]$Job.crew } else { 'main' })
    }
    $name = Get-TeamName ([string]$Job.id) ([string]$Job.parent) ([string]$Job.crewName)
    $toJob = ''
    $toName = ''
    if ($To.Trim()) {
        $hit = $null
        foreach ($j in (To-Array $A.Jobs)) { if ([string]$j.id -eq $To.Trim()) { $hit = $j; break } }
        if ($hit) {
            $toJob = [string]$hit.id
            $toName = Get-TeamName $toJob ([string]$hit.parent) ([string]$hit.crewName)
        } else {
            $toName = $To.Trim()
        }
    }

    $sql = 'INSERT INTO team_messages (at, job, team, channel, name, to_job, to_name, text) VALUES (' +
        (ConvertTo-SqlText (Now-Unix)) + ',' +
        (ConvertTo-SqlText ([string]$Job.id)) + ',' +
        (ConvertTo-SqlText $team) + ',' +
        (ConvertTo-SqlText $Channel) + ',' +
        (ConvertTo-SqlText $name) + ',' +
        (ConvertTo-SqlText $toJob) + ',' +
        (ConvertTo-SqlText $toName) + ',' +
        (ConvertTo-SqlText $t) + ');' + "`nSELECT last_insert_rowid() AS id;"
    $rows = @(Invoke-Sqlite $A $sql -Json)
    $id = 0
    if ($rows.Count -and $rows[0].id) { $id = [int]$rows[0].id }
    return [pscustomobject]@{
        id = $id; at = (Now-Unix); job = [string]$Job.id; team = $team; channel = $Channel; name = $name
        to_job = $toJob; to_name = $toName; text = $t
    }
}

function Get-TeamMessages {
    param($A, [string]$Team = '', [int]$Minutes = 60, [int]$Limit = 80, [string]$Channel = '')

    if (-not (Get-SqliteExe $A)) { return @() }
    [void](Initialize-RunStore $A)
    $since = (Now-Unix) - ([double][Math]::Max(1, $Minutes) * 60)
    $where = @('at >= ' + (ConvertTo-SqlText $since))
    if ($Team.Trim()) { $where += ('team = ' + (ConvertTo-SqlText $Team.Trim())) }
    if ($Channel.Trim()) { $where += ('channel = ' + (ConvertTo-SqlText $Channel.Trim())) }
    $sql = 'SELECT id, at, job, team, channel, name, to_job, to_name, text FROM team_messages WHERE ' +
        ($where -join ' AND ') + ' ORDER BY id DESC LIMIT ' + [int][Math]::Max(1, $Limit) + ';'
    return @(Invoke-Sqlite $A $sql -Json)
}

function Add-CrewRouteLog {
    # One row per delegation: what the router suggested, what the foreman actually
    # asked, and the cues behind the suggestion. Seven days is kept, because this is
    # evidence for tuning `handles`, not a permanent record.
    param($A, [string]$Objective, [string]$Suggested, [int]$Score, [string]$Cues, [string]$Chosen)

    if (-not (Get-SqliteExe $A)) { return 0 }
    [void](Initialize-RunStore $A)
    $obj = ([string]$Objective -replace '\s+', ' ').Trim()
    if ($obj.Length -gt 200) { $obj = $obj.Substring(0, 200) + '...' }
    $sql = 'INSERT INTO route_log (at, objective, suggested, score, cues, chosen) VALUES (' +
        (ConvertTo-SqlText (Now-Unix)) + ',' +
        (ConvertTo-SqlText $obj) + ',' +
        (ConvertTo-SqlText $Suggested) + ',' +
        (ConvertTo-SqlText $Score) + ',' +
        (ConvertTo-SqlText $Cues) + ',' +
        (ConvertTo-SqlText $Chosen) + ');' +
        "`nDELETE FROM route_log WHERE at < " + (ConvertTo-SqlText ((Now-Unix) - 7 * 86400)) + ';' +
        "`nSELECT last_insert_rowid() AS id;"
    $rows = @(Invoke-Sqlite $A $sql -Json)
    if ($rows.Count -and $rows[0].id) { return [int]$rows[0].id }
    return 0
}

function Get-CrewRouteLog {
    # Recent decisions, newest first, plus a per-bot count and how often the foreman
    # ignored the suggestion - the only number that says whether the router is useful.
    param($A, [int]$Days = 7)

    if (-not (Get-SqliteExe $A)) { return [pscustomobject]@{ rows = @(); byBot = @(); disagreements = 0 } }
    [void](Initialize-RunStore $A)
    $since = (Now-Unix) - ([double][math]::Max(1, $Days) * 86400)
    $rows = @(Invoke-Sqlite $A ('SELECT id, at, objective, suggested, score, cues, chosen FROM route_log WHERE at >= ' +
        (ConvertTo-SqlText $since) + ' ORDER BY id DESC LIMIT 300;') -Json)
    $byBot = @{}
    $disagree = 0
    foreach ($r in $rows) {
        $k = $(if ($r.chosen) { [string]$r.chosen } else { '(none)' })
        if (-not $byBot.ContainsKey($k)) { $byBot[$k] = 0 }
        $byBot[$k] = $byBot[$k] + 1
        if ($r.suggested -and $r.chosen -and [string]$r.suggested -ne [string]$r.chosen) { $disagree++ }
    }
    $summary = @()
    foreach ($k in $byBot.Keys) { $summary += [pscustomobject]@{ bot = $k; n = $byBot[$k] } }
    return [pscustomobject]@{
        rows          = @($rows)
        byBot         = @($summary | Sort-Object -Property n -Descending)
        disagreements = $disagree
        days          = $Days
    }
}

function Get-TeamChannels {
    # The rooms that exist right now, with how much was said in each - the channel
    # bar in the Team room, and the dot on a bot's face that says "it has been
    # talking".
    param($A, [int]$Minutes = 1440)

    if (-not (Get-SqliteExe $A)) { return @() }
    [void](Initialize-RunStore $A)
    $since = (Now-Unix) - ([double][Math]::Max(1, $Minutes) * 60)
    $sql = "SELECT channel, COUNT(*) AS n, MAX(at) AS last FROM team_messages WHERE at >= " +
        (ConvertTo-SqlText $since) + " GROUP BY channel ORDER BY channel;"
    return @(Invoke-Sqlite $A $sql -Json)
}