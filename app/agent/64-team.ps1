# agent\64-team.ps1
#
# The crew feed: one conversation the operator and every bot share, a sidebar of
# small boards beside it, and the addressing grammar that makes the composer do
# the work (@bot, @team, @all, !kudos, a question mark).
#
# Deliberately one store. A board, a cell and a direct message are *channel kinds*
# on team_messages, not three new tables: `board:<slug>`, `cell:<id>`,
# `dm:<slug>`. The alternative is a second message store that drifts from the
# first, and this repo has already paid for that lesson twice.
#
# Kudos is the one thing that is not a message. It is a small table so a bot can
# be counted without parsing prose, and the feed gets a line as well.

function Initialize-TeamExtras {
    # Created on use rather than in the run-store schema: the store's schema is
    # read by other code, and a table nothing else knows about belongs here.
    param($A)

    if (-not $A -or -not (Get-SqliteExe $A)) { return $false }
    $sql = @'
CREATE TABLE IF NOT EXISTS team_kudos (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  at REAL NOT NULL,
  bot TEXT NOT NULL,
  by_name TEXT NOT NULL DEFAULT '',
  reason TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS kudos_bot ON team_kudos(bot, at);
'@
    try { $null = Invoke-Sqlite $A $sql } catch { return $false }
    return $true
}

function Get-TeamBoardsPath {
    param($A)
    $dir = Join-Path $A.Root 'jobs'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return (Join-Path $dir 'team-boards.json')
}

function Get-TeamBoards {
    # Boards that exist: the ones written down, plus any that already has a line
    # (so a board created by the agent or by an old build is not invisible).
    param($A)

    $out = @()
    $seen = @{}
    $path = Get-TeamBoardsPath $A
    if (Test-Path -LiteralPath $path) {
        try {
            foreach ($b in @(Get-Content -LiteralPath $path -Raw | ConvertFrom-Json)) {
                if (-not $b -or -not $b.slug) { continue }
                $seen[[string]$b.slug] = $true
                $out += [pscustomobject]@{ slug = [string]$b.slug; label = [string]$b.label; created = [string]$b.created }
            }
        } catch { }
    }
    try {
        foreach ($row in @(Invoke-Sqlite $A "SELECT DISTINCT channel FROM team_messages WHERE channel LIKE 'board:%';" -Json)) {
            $slug = ([string]$row.channel) -replace '^board:', ''
            if (-not $slug -or $seen.ContainsKey($slug)) { continue }
            $out += [pscustomobject]@{ slug = $slug; label = $slug; created = '' }
        }
    } catch { }
    return @($out)
}

function New-TeamBoard {
    param($A, [string]$Name)

    $label = ([string]$Name).Trim()
    if (-not $label) { throw 'a board needs a name' }
    $slug = ($label.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
    if (-not $slug) { throw 'that name has no letters or digits in it' }
    $boards = @(Get-TeamBoards $A)
    foreach ($b in $boards) { if ($b.slug -eq $slug) { return $b } }
    $boards += [pscustomobject]@{ slug = $slug; label = $label; created = (Get-Date).ToString('s') }
    try {
        ConvertTo-Json -InputObject @($boards) -Depth 4 | Set-Content -LiteralPath (Get-TeamBoardsPath $A) -Encoding UTF8
    } catch { throw ('could not save the board list: ' + $_.Exception.Message) }
    return [pscustomobject]@{ slug = $slug; label = $label; created = (Get-Date).ToString('s') }
}

function Get-TeamKudos {
    param($A, [int]$Limit = 200)

    if (-not (Initialize-TeamExtras $A)) { return @() }
    try {
        return @(Invoke-Sqlite $A ('SELECT id, at, bot, by_name, reason FROM team_kudos ORDER BY id DESC LIMIT ' + [int][Math]::Max(1, $Limit) + ';') -Json)
    } catch { return @() }
}

function Add-TeamKudos {
    param($A, [string]$Bot, [string]$Reason, [string]$By = 'you')

    if (-not (Initialize-TeamExtras $A)) { return $null }
    $member = $null
    try { $member = Get-CrewMember -A $A -Key $Bot } catch { }
    if (-not $member) { throw ('no bot called ' + $Bot) }
    $r = ([string]$Reason -replace '\s+', ' ').Trim()
    if ($r.Length -gt 240) { $r = $r.Substring(0, 240) }
    $sql = 'INSERT INTO team_kudos (at, bot, by_name, reason) VALUES (' +
        (ConvertTo-SqlText (Now-Unix)) + ',' +
        (ConvertTo-SqlText ([string]$member.slug)) + ',' +
        (ConvertTo-SqlText $By) + ',' +
        (ConvertTo-SqlText $r) + ');'
    try { $null = Invoke-Sqlite $A $sql } catch { return $null }
    return [pscustomobject]@{ bot = [string]$member.name; slug = [string]$member.slug; reason = $r }
}

function Get-CrewChannelKind {
    # What a channel id means, so one list can render boards, cells and DMs
    # without a second registry.
    param([string]$Channel)

    $c = [string]$Channel
    if ($c -eq 'main' -or -not $c) { return 'main' }
    if ($c -like 'board:*') { return 'board' }
    if ($c -like 'cell:*') { return 'cell' }
    if ($c -like 'dm:*') { return 'dm' }
    if ($c -like 'crew:*') { return 'crew' }
    return 'other'
}

function Get-CrewFeedMessages {
    # The last lines of one channel, oldest first, with `after` for polling so a
    # 2-second refresh sends one row rather than the whole room.
    param($A, [string]$Channel = 'main', [int]$Limit = 120, [int]$After = 0)

    if (-not (Get-SqliteExe $A)) { return @() }
    [void](Initialize-RunStore $A)
    $where = @()
    if ($Channel) { $where += ('channel = ' + (ConvertTo-SqlText $Channel)) }
    if ($After -gt 0) { $where += ('id > ' + [int]$After) }
    $sql = 'SELECT id, at, job, channel, name, to_name, text FROM team_messages'
    if ($where.Count) { $sql += ' WHERE ' + ($where -join ' AND ') }
    $sql += ' ORDER BY id DESC LIMIT ' + [int][Math]::Max(1, $Limit) + ';'
    $rows = @(Invoke-Sqlite $A $sql -Json)
    # Descending for the LIMIT, ascending for the reader.
    $out = @()
    for ($i = $rows.Count - 1; $i -ge 0; $i--) { $out += $rows[$i] }
    return @($out)
}

function Get-CrewFeedState {
    # Everything the feed page needs in one answer: the room, the sidebar, and
    # the roster. One call, because six calls that can disagree is how a sidebar
    # starts showing a board the feed does not have.
    param($A, [string]$Channel = 'main', [int]$After = 0, [int]$Limit = 120, $S = $null)

    $channels = @()
    try { $channels = @(Get-TeamChannels -A $A -Minutes 10080) } catch { }

    # Per-channel preview, for the sidebar rows.
    $preview = @{}
    $counts = @{}
    foreach ($c in $channels) {
        $counts[[string]$c.channel] = [int]$c.n
    }
    try {
        $recent = @(Invoke-Sqlite $A "SELECT channel, text, at, name FROM team_messages WHERE id IN (SELECT MAX(id) FROM team_messages GROUP BY channel);" -Json)
        foreach ($r in $recent) { $preview[[string]$r.channel] = $r }
    } catch { }

    $kudos = @(Get-TeamKudos $A 120)
    $kudosBy = @{}
    foreach ($k in $kudos) {
        $s = [string]$k.bot
        $kudosBy[$s] = 1 + [int]($kudosBy[$s])
    }

    $crew = @()
    try {
        foreach ($m in @(Get-Crew -A $A)) {
            if (-not $m.enabled) { continue }
            $lines = @()
            foreach ($row in @($recent | Where-Object { [string]$_.name -eq [string]$m.name })) { $lines += (([string]$row.text)) }
            $crew += [pscustomobject]@{
                slug    = [string]$m.slug
                name    = [string]$m.name
                role    = [string]$m.role
                avatar  = [string]$m.avatar
                blurb   = [string]$m.blurb
                handles = [string]$m.handles
                learned = @([string]$m.learned -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 10)
                kudos   = [int]($kudosBy[[string]$m.slug])
                room    = ('crew:' + [string]$m.slug)
                last    = $(if ($lines.Count) { [string]$lines[0] } else { '' })
            }
        }
    } catch { }

    $boards = @(Get-TeamBoards $A)
    $boardRows = @()
    foreach ($b in $boards) {
        $ch = 'board:' + $b.slug
        $p = $preview[$ch]
        $boardRows += [pscustomobject]@{
            slug = $b.slug; label = $b.label; channel = $ch
            n = [int]($counts[$ch]); last = $(if ($p) { [string]$p.at } else { '' })
            preview = $(if ($p) { [string]$p.text } else { '' })
        }
    }
    $cells = @()
    $dms = @()
    foreach ($c in $channels) {
        $id = [string]$c.channel
        $kind = Get-CrewChannelKind $id
        $p = $preview[$id]
        $row = [pscustomobject]@{ channel = $id; n = [int]$c.n; last = [string]$c.last
            preview = $(if ($p) { [string]$p.text } else { '' }) }
        if ($kind -eq 'cell') { $cells += $row }
        elseif ($kind -eq 'dm') { $dms += $row }
    }

    # Playbooks: one file per successful run, named after what it did.
    $playbooks = @()
    $pbDir = Join-Path $A.Root 'skills'
    if (Test-Path -LiteralPath $pbDir) {
        foreach ($f in @(Get-ChildItem -LiteralPath $pbDir -Filter 'runbook-*.md' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 12)) {
            $title = $f.BaseName -replace '^runbook-', ''
            try {
                $head = Get-Content -LiteralPath $f.FullName -TotalCount 4 -ErrorAction SilentlyContinue
                foreach ($h in @($head)) { if ($h -match '^#\s+(.+)$') { $title = $Matches[1].Trim(); break } }
            } catch { }
            $playbooks += [pscustomobject]@{ file = $f.Name; title = $title; at = $f.LastWriteTime.ToString('s') }
        }
    }

    # Alerts: runs that ended badly, which is the only thing worth interrupting a
    # chat for. Approvals are already on the bell.
    $alerts = @()
    try {
        $alerts = @(Invoke-Sqlite $A "SELECT id, objective, status, updated FROM runs WHERE status IN ('failed','stopped') ORDER BY updated DESC LIMIT 6;" -Json)
    } catch { }

    $routines = @()
    # The app root, not jobs\: that is where Write-Routines puts it, and reading
    # somewhere else made the sidebar say "no routines" while the scheduler ran
    # them.
    $sched = Join-Path $A.Root 'schedules.json'
    if (Test-Path -LiteralPath $sched) {
        try {
            $doc = Get-Content -LiteralPath $sched -Raw | ConvertFrom-Json
            # {"_comment": "...", "schedules": [...]} - the list is a property, so
            # iterating the document itself yields the comment, not the routines.
            $rows = @($(if ($doc -and $doc.schedules) { $doc.schedules } else { $doc }))
            foreach ($r in $rows) {
                if (-not $r -or -not $r.name) { continue }
                $routines += [pscustomobject]@{
                    id = [string]$r.name
                    name = [string]$r.objective
                    label = [string]$r.name
                    agent = [string]$r.agent; enabled = [bool]$r.enabled
                    when = ('every ' + [int]$r.every_minutes + ' min')
                    category = [string]$r.category
                }
            }
        } catch { }
    }

    $running = 0
    try {
        foreach ($j in @($A.Jobs)) { if ([string]$j.status -eq 'running') { $running++ } }
    } catch { }

    # What the composer should send with an addressed line. Chosen the same way a
    # run would choose it, so the feed does not need a model picker of its own.
    $model = ''
    $engine = 'ollama'
    $me = ''
    if ($S) {
        try { $model = [string](Get-ConfigValue $S 'model.tools') } catch { }
        if (-not $model) { try { $model = [string](Get-ConfigValue $S 'model.chat') } catch { } }
        try { $me = [string](Get-ConfigValue $S 'agent.name') } catch { }
    }

    return [pscustomobject]@{
        ok       = $true
        at       = (Get-Date).ToString('s')
        channel  = $Channel
        kind     = (Get-CrewChannelKind $Channel)
        messages = [object[]](Get-CrewFeedMessages -A $A -Channel $Channel -Limit $Limit -After $After)
        channels = [object[]]$channels
        crew     = [object[]]$crew
        boards   = [object[]]$boardRows
        cells    = [object[]]$cells
        dms      = [object[]]$dms
        kudos    = [object[]]$kudos
        playbooks = [object[]]$playbooks
        alerts   = [object[]]$alerts
        routines = [object[]]$routines
        running  = $running
        me        = $me
        defaults = [pscustomobject]@{ model = $model; engine = $engine }
    }
}

function Stop-CrewRuns {
    # Halt everything the crew is doing right now. The feed's Stop button: a
    # swarm that will not stop is worse than one that never started, and a run
    # notices `cancelled` between steps.
    param($A)

    $n = 0
    foreach ($j in @($A.Jobs)) {
        if (-not $j) { continue }
        if ([string]$j.status -notin @('running', 'queued', 'waiting_approval')) { continue }
        try {
            $j.cancelled = $true
            if ($j.gate) { try { $j.gate.Set() } catch { } }
            $n++
        } catch { }
    }
    return $n
}

function Split-TeamAddress {
    # What the composer's first word means. Returns kind = kudos | team | all |
    # bot | question | say, plus the target and the rest of the line.
    #
    # The grammar is deliberately tiny and strict: `@` and `!` at the start of the
    # line, nothing clever in the middle, so a normal sentence containing an @ is
    # still just a sentence.
    param([string]$Text)

    $t = ([string]$Text).Trim()
    if (-not $t) { return [pscustomobject]@{ kind = 'empty'; target = ''; task = '' } }

    if ($t -match '^!kudos\s+(\S+)\s*(.*)$') {
        return [pscustomobject]@{ kind = 'kudos'; target = $Matches[1]; task = $Matches[2].Trim() }
    }
    if ($t -match '^@(team|all|crew)\s+(.+)$') {
        $k = $Matches[1].ToLowerInvariant()
        if ($k -eq 'crew') { $k = 'team' }
        return [pscustomobject]@{ kind = $k; target = $k; task = $Matches[2].Trim() }
    }
    if ($t -match '^@([A-Za-z0-9_-]+)\s+(.+)$') {
        return [pscustomobject]@{ kind = 'bot'; target = $Matches[1]; task = $Matches[2].Trim() }
    }
    if ($t.EndsWith('?')) { return [pscustomobject]@{ kind = 'question'; target = ''; task = $t } }
    return [pscustomobject]@{ kind = 'say'; target = ''; task = $t }
}

function Add-OperatorLine {
    # A line from the person, not from a run. It has no job id and belongs to no
    # team, which is exactly why it is not Add-TeamMessage: that one derives a
    # name and a room from a job, and inventing a fake job to satisfy it is how a
    # feed ends up with rows that point nowhere.
    param($A, [string]$Channel = 'main', [string]$Name = 'you', [string]$Text = '', [string]$To = '')

    $t = ([string]$Text -replace '\s+', ' ').Trim()
    if (-not $t) { return $null }
    if ($t.Length -gt 400) { $t = $t.Substring(0, 400) + '...' }
    if (-not (Get-SqliteExe $A)) { return $null }
    [void](Initialize-RunStore $A)
    $sql = 'INSERT INTO team_messages (at, job, team, channel, name, to_job, to_name, text) VALUES (' +
        (ConvertTo-SqlText (Now-Unix)) + ',' +
        (ConvertTo-SqlText '') + ',' +
        (ConvertTo-SqlText '') + ',' +
        (ConvertTo-SqlText $Channel) + ',' +
        (ConvertTo-SqlText $Name) + ',' +
        (ConvertTo-SqlText '') + ',' +
        (ConvertTo-SqlText ([string]$To)) + ',' +
        (ConvertTo-SqlText $t) + ');' + "`nSELECT last_insert_rowid() AS id;"
    $id = 0
    try {
        $rows = @(Invoke-Sqlite $A $sql -Json)
        if ($rows.Count -and $rows[0].id) { $id = [int]$rows[0].id }
    } catch { return $null }
    return [pscustomobject]@{ id = $id; at = (Now-Unix); channel = $Channel; name = $Name; text = $t; to_name = [string]$To }
}

function Send-CrewFeedLine {
    # One post from the operator. Writes the line, then does whatever the address
    # asked for. A run that is started posts its own lines as it works, so the
    # feed is the record without anyone having to remember to write one.
    param($A, $S, [string]$Channel = 'main', [string]$Text = '', [string]$Model = '', [string]$Engine = '')

    if (-not $A) { throw 'the agent is not available' }
    if (-not $Channel) { $Channel = 'main' }
    $said = Split-TeamAddress $Text
    if ($said.kind -eq 'empty') { throw 'nothing to send' }

    # The operator is a member of the room with a name, not a null sender.
    $me = 'you'
    try { $n = [string](Get-ConfigValue $S 'agent.name'); if ($n.Trim()) { $me = $n.Trim() } } catch { }

    $posted = $null
    $runId = ''
    $note = ''

    switch ($said.kind) {
        'kudos' {
            $k = Add-TeamKudos -A $A -Bot $said.target -Reason $said.task -By $me
            if (-not $k) { throw ('could not record kudos for ' + $said.target) }
            $posted = Add-OperatorLine -A $A -Name $me -Text ('kudos to ' + $k.bot + ': ' + $k.reason) -Channel $Channel
            $note = ('kudos to ' + $k.bot)
        }
        'say' {
            $posted = Add-OperatorLine -A $A -Name $me -Text $said.task -Channel $Channel
            $note = 'posted'
        }
        'question' {
            $posted = Add-OperatorLine -A $A -Name $me -Text $said.task -Channel $Channel
            # A question is a run: routing decides who answers, which is the whole
            # point of having handles.
            if (-not $Model.Trim()) { throw 'pick a model in the composer first - a question starts a run' }
            $r = Start-AgentJob $S ([pscustomobject]@{
                objective = $said.task
                model     = $Model
                engine    = $Engine
            })
            $runId = [string]$r.id
            $note = ('asked the crew - run ' + $runId)
        }
        'bot' {
            $member = $null
            try { $member = Get-CrewMember -A $A -Key $said.target } catch { }
            if (-not $member) { throw ('no bot called ' + $said.target) }
            $posted = Add-OperatorLine -A $A -Name $me -Text ($member.name + ' - ' + $said.task) -To $member.name -Channel $Channel
            if (-not $Model.Trim()) { throw 'pick a model in the composer first - addressing a bot starts a run' }
            $r = Start-AgentJob $S ([pscustomobject]@{
                objective = $said.task
                model     = $Model
                engine    = $Engine
                agent     = [string]$member.slug
            })
            $runId = [string]$r.id
            $note = ($member.name + ' is on it - run ' + $runId)
        }
        default {
            # team / all: one foreman run, routed by the cue scorer. A real swarm
            # is the delegation path inside a run, not something a chat line
            # should quietly fan out into ten model calls.
            $posted = Add-OperatorLine -A $A -Name $me -Text $said.task -Channel $Channel
            if (-not $Model.Trim()) { throw 'pick a model in the composer first - addressing the team starts a run' }
            $r = Start-AgentJob $S ([pscustomobject]@{
                objective = $said.task
                model     = $Model
                engine    = $Engine
            })
            $runId = [string]$r.id
            $note = $(if ($said.kind -eq 'all') { 'the foreman will decide who - run ' + $runId } else { 'the team has it - run ' + $runId })
        }
    }

    return [pscustomobject]@{
        ok      = $true
        kind    = $said.kind
        note    = $note
        run     = $runId
        message = $posted
        channel = $Channel
    }
}
