# agent\65-proposals.ps1
#
# The crew is full of opinions: "this tool would be better if…", "that page is
# missing…". They arrive as team lines and learned lessons and then rot, because
# nothing reads them. This is the loop that turns one into work.
#
# One rule shapes the whole file: **nothing is built until the operator approves
# it.** A run that edits this app's own harness on a bot's suggestion, with no
# review, is how a helpful idea becomes an unreviewed core change.
#
# Storage is a small table beside the runs (`proposals`), not a file: a proposal
# has a status and a run id, and both change while the app is running.

function Initialize-Proposals {
    param($A)

    if (-not $A -or -not (Get-SqliteExe $A)) { return $false }
    $sql = @'
CREATE TABLE IF NOT EXISTS proposals (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  at REAL NOT NULL,
  bot TEXT NOT NULL,
  kind TEXT NOT NULL DEFAULT 'improvement',
  title TEXT NOT NULL,
  body TEXT NOT NULL DEFAULT '',
  target TEXT NOT NULL DEFAULT '',
  status TEXT NOT NULL DEFAULT 'open',
  run TEXT NOT NULL DEFAULT '',
  decided_at REAL
);
CREATE INDEX IF NOT EXISTS proposals_status ON proposals(status, at);
'@
    try { $null = Invoke-Sqlite $A $sql } catch { return $false }
    return $true
}

function Get-ProposalKinds { return @('improvement', 'bug', 'app', 'doc') }

function Get-Proposals {
    # Newest first. `Status` empty means every status.
    param($A, [string]$Status = 'open', [int]$Limit = 60)

    if (-not (Initialize-Proposals $A)) { return @() }
    $where = @()
    if ($Status.Trim()) { $where += ('status = ' + (ConvertTo-SqlText $Status.Trim())) }
    $sql = 'SELECT id, at, bot, kind, title, body, target, status, run, decided_at FROM proposals'
    if ($where.Count) { $sql += ' WHERE ' + ($where -join ' AND ') }
    $sql += ' ORDER BY id DESC LIMIT ' + [int][Math]::Max(1, $Limit) + ';'
    try { return @(Invoke-Sqlite $A $sql -Json) } catch { return @() }
}

function Get-ProposalCount {
    param($A, [string]$Status = 'open')

    if (-not (Initialize-Proposals $A)) { return 0 }
    try {
        $rows = @(Invoke-Sqlite $A ('SELECT COUNT(*) AS n FROM proposals WHERE status = ' + (ConvertTo-SqlText $Status) + ';') -Json)
        if ($rows.Count) { return [int]$rows[0].n }
    } catch { }
    return 0
}

function Save-Proposal {
    # A bot's idea - or the operator's. Refused when the author already has three
    # open, so one enthusiastic model cannot fill the list, and de-duplicated on
    # the title so the same idea is not filed twice in different words.
    param($A, $Job, [string]$Kind, [string]$Title, [string]$Body, [string]$Target, [string]$Bot = '')

    if (-not (Initialize-Proposals $A)) { return $null }
    $t = ([string]$Title -replace '\s+', ' ').Trim()
    if (-not $t) { return $null }
    if ($t.Length -gt 120) { $t = $t.Substring(0, 120) }
    $b = ([string]$Body).Trim()
    if ($b.Length -gt 1200) { $b = $b.Substring(0, 1200) }
    $k = ([string]$Kind).Trim().ToLowerInvariant()
    if ($k -notin (Get-ProposalKinds)) { $k = 'improvement' }
    $tg = ([string]$Target -replace '\s+', ' ').Trim()
    if ($tg.Length -gt 120) { $tg = $tg.Substring(0, 120) }

    $bot = $(if ($Bot) { $Bot } else { 'foreman' })
    if (-not $Bot -and $Job -and $Job.crew) { $bot = [string]$Job.crew }

    # Same bot, same title, still open: answer with the one that exists.
    $open = @(Get-Proposals -A $A -Status 'open' -Limit 200)
    $mine = @($open | Where-Object { [string]$_.bot -eq $bot })
    foreach ($p in $open) {
        if (([string]$p.title).ToLowerInvariant() -eq $t.ToLowerInvariant()) {
            return [pscustomobject]@{ ok = $true; duplicate = $true; id = [int]$p.id; title = [string]$p.title; bot = [string]$p.bot }
        }
    }
    if ($mine.Count -ge 3) {
        throw ('you already have ' + $mine.Count + ' open proposals - wait for a decision before adding another')
    }

    $sql = 'INSERT INTO proposals (at, bot, kind, title, body, target, status) VALUES (' +
        (ConvertTo-SqlText (Now-Unix)) + ',' +
        (ConvertTo-SqlText $bot) + ',' +
        (ConvertTo-SqlText $k) + ',' +
        (ConvertTo-SqlText $t) + ',' +
        (ConvertTo-SqlText $b) + ',' +
        (ConvertTo-SqlText $tg) + ',' +
        (ConvertTo-SqlText 'open') + ');' + "`nSELECT last_insert_rowid() AS id;"
    $rows = @(Invoke-Sqlite $A $sql -Json)
    $id = 0
    if ($rows.Count -and $rows[0].id) { $id = [int]$rows[0].id }
    return [pscustomobject]@{ ok = $true; duplicate = $false; id = $id; title = $t; bot = $bot; kind = $k }
}

function Set-ProposalStatus {
    param($A, [int]$Id, [string]$Status, [string]$Run = '')

    if ($Id -le 0) { throw 'which proposal?' }
    $s = ([string]$Status).Trim().ToLowerInvariant()
    if ($s -notin @('open', 'approved', 'rejected', 'done')) { throw ('unknown status "' + $s + '"') }
    if (-not (Initialize-Proposals $A)) { throw 'the run store is not available' }
    # An UPDATE that matches nothing still "succeeds", so a bad id used to answer
    # ok=true and leave the page believing it had decided something.
    $exists = @(Get-Proposals -A $A -Status '' -Limit 500 | Where-Object { [int]$_.id -eq $Id })
    if (-not $exists.Count) { throw ('no proposal #' + $Id) }
    $sql = 'UPDATE proposals SET status=' + (ConvertTo-SqlText $s) +
        ', run=' + (ConvertTo-SqlText ([string]$Run)) +
        ', decided_at=' + (ConvertTo-SqlText (Now-Unix)) +
        ' WHERE id=' + [int]$Id + ';'
    try { $null = Invoke-Sqlite $A $sql } catch { throw $_.Exception.Message }
    return [pscustomobject]@{ ok = $true; id = $Id; status = $s; run = [string]$Run }
}

function Invoke-ProposeTool {
    # propose: how a bot files an idea instead of mentioning it in passing.
    param($A, $Job, $ArgsObj)

    $title = ''
    $body = ''
    $kind = 'improvement'
    $target = ''
    if ($ArgsObj) {
        $title = [string]$ArgsObj.title
        $body = [string]$ArgsObj.body
        $kind = [string]$ArgsObj.kind
        $target = [string]$ArgsObj.target
    }
    if (-not $title.Trim()) { return 'propose needs a title: one line that says what to change' }
    try {
        $r = Save-Proposal -A $A -Job $Job -Kind $kind -Title $title -Body $body -Target $target
    } catch {
        return ('proposal not recorded: ' + $_.Exception.Message)
    }
    if (-not $r) { return 'proposal not recorded - the run store is not available' }
    if ($r.duplicate) { return ('already proposed as #' + $r.id + ' ("' + $r.title + '") - waiting for a decision') }
    return ('proposal #' + $r.id + ' recorded: "' + $r.title + '". The operator decides; do not implement it yourself.')
}

function Get-ProposalTitleFromBody {
    # A proposal's title should read like a piece of work, not like the meeting
    # line it came from. "I'm good, Tamara; I'm shipping code, need nothing, and
    # suggest we automate the deployment checks." becomes "Automate the deployment
    # checks" - the clause after the cue word, which is the only part anybody
    # wants to see in a list.
    param([string]$Text)

    $t = ([string]$Text -replace '\s+', ' ').Trim()
    if (-not $t) { return '' }
    $out = ''
    if ($t -match '(?i)\b(?:suggest(?:s|ed|ing)?|recommend(?:s|ed)?)\s+(?:that\s+)?(?:we\s+|i\s+)?(.+)$') {
        $out = $Matches[1]
    } elseif ($t -match '(?i)\bshould\s+(?:we\s+)?(.+)$') {
        $out = $Matches[1]
    } elseif ($t -match '(?i)\b(?:worth adding|next improvement|could add)\s*[:\-]?\s*(.+)$') {
        $out = $Matches[1]
    } else {
        $out = ($t -split '(?<=[.!?])\s+')[0]
    }
    $out = ($out -split '(?<=[.!?])\s+')[0].Trim().TrimEnd('.', ',', ';', ':')
    if (-not $out) { $out = $t }
    $out = $out.Substring(0, 1).ToUpperInvariant() + $(if ($out.Length -gt 1) { $out.Substring(1) } else { '' })
    if ($out.Length -gt 118) { $out = $out.Substring(0, 118).TrimEnd() }
    return $out
}

function Repair-ProposalTitles {
    # One-off/again-any-time: re-derive the titles of open proposals from their
    # bodies. The first import titled them with the whole opening sentence, so the
    # queue read like a list of greetings.
    param($A)

    $rows = @(Get-Proposals -A $A -Status 'open' -Limit 200)
    $fixed = 0
    foreach ($p in $rows) {
        $want = Get-ProposalTitleFromBody ([string]$p.body)
        if (-not $want) { continue }
        if ($want -eq [string]$p.title) { continue }
        try {
            $null = Invoke-Sqlite $A ('UPDATE proposals SET title=' + (ConvertTo-SqlText $want) + ' WHERE id=' + [int]$p.id + ';')
            $fixed++
        } catch { }
    }
    # Re-titling can make two rows identical when the old titles were the greeting
    # sentence: the de-duplication ran before the titles were any good. Keep the
    # oldest of each and drop the rest.
    $merged = 0
    $seen = @{}
    foreach ($p in @(Get-Proposals -A $A -Status 'open' -Limit 200 | Sort-Object { [int]$_.id })) {
        $key = ([string]$p.title).ToLowerInvariant() -replace '[^a-z0-9 ]', ''
        $key = $key.Trim()
        if (-not $key) { continue }
        if ($seen.ContainsKey($key)) {
            try {
                $null = Invoke-Sqlite $A ('DELETE FROM proposals WHERE id=' + [int]$p.id + ';')
                $merged++
            } catch { }
        } else {
            $seen[$key] = $true
        }
    }
    return [pscustomobject]@{ retitled = $fixed; merged = $merged }
}

function Find-ProposalCandidates {
    # What the crew has already said, mined from recent runs.
    #
    # The queue was empty on day one for a reason worth naming: bots have been
    # suggesting improvements all along, but as ordinary paragraphs in an answer,
    # and the `propose` tool did not exist to catch them. This reads the last few
    # transcripts and pulls out the paragraphs that read like a suggestion, so the
    # operator sees the ideas that already exist instead of being told to wait for
    # new ones.
    #
    # It only *finds* them. Nothing is approved and nothing is stored until
    # Import-ProposalCandidates is called.
    param($A, [int]$Runs = 30, [int]$Max = 12)

    if (-not $A -or -not $A.Root) { return @() }
    $dir = Join-Path $A.Root 'jobs'
    if (-not (Test-Path -LiteralPath $dir)) { return @() }

    $pattern = '(?i)(would be better|would help|i''d (suggest|recommend|add)|suggest(s|ed|ing)?\b|' +
        'should (add|have|be able)|is missing|missing a|consider (adding|using)|recommend(ed)?\b|' +
        'worth adding|next improvement|needs a (parameter|route|setting)|could (add|gain|use))'

    $out = @()
    $seen = @{}

    # The other two places a bot writes something: the room, and its own lessons.
    # A suggestion said out loud in chat is exactly the thing that used to rot.
    try {
        $rows = @(Invoke-Sqlite $A "SELECT name, text, channel FROM team_messages WHERE length(text) > 35 ORDER BY id DESC LIMIT 400;" -Json)
        $slugByName = @{}
        try { foreach ($m in @(Get-Crew -A $A)) { if ($m.name) { $slugByName[([string]$m.name).ToLowerInvariant()] = [string]$m.slug } } } catch { }
        foreach ($row in $rows) {
            $text = ([string]$row.text -replace '\s+', ' ').Trim()
            if ($text.Length -lt 35 -or $text.Length -gt 700) { continue }
            if ($text -notmatch $pattern) { continue }
            $key = ($text.ToLowerInvariant() -replace '[^a-z0-9 ]', '').Trim()
            if (-not $key -or $seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            $bot = 'foreman'
            $nm = ([string]$row.name).ToLowerInvariant()
            if ($slugByName.ContainsKey($nm)) { $bot = $slugByName[$nm] }
            $title = Get-ProposalTitleFromBody $text
            $out += [pscustomobject]@{ title = $title; body = $text; bot = $bot; run = ''; about = 'said in ' + [string]$row.channel }
            if ($out.Count -ge $Max) { return @($out) }
        }
    } catch { }

    try {
        foreach ($m in @(Get-Crew -A $A)) {
            foreach ($line in @([string]$m.learned -split "`n")) {
                $text = ([string]$line -replace '\s+', ' ').Trim()
                if ($text.Length -lt 35 -or $text.Length -gt 700) { continue }
                if ($text -notmatch $pattern) { continue }
                $key = ($text.ToLowerInvariant() -replace '[^a-z0-9 ]', '').Trim()
                if (-not $key -or $seen.ContainsKey($key)) { continue }
                $seen[$key] = $true
                $title = Get-ProposalTitleFromBody $text
                $out += [pscustomobject]@{ title = $title; body = $text; bot = [string]$m.slug; run = ''; about = 'learned' }
                if ($out.Count -ge $Max) { return @($out) }
            }
        }
    } catch { }

    $files = @(Get-ChildItem -LiteralPath $dir -Filter 'job_*.json' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First ([Math]::Max(1, $Runs)))

    foreach ($f in $files) {
        $doc = $null
        try { $doc = Get-Content -LiteralPath $f.FullName -Raw -ErrorAction Stop | ConvertFrom-Json } catch { continue }
        if (-not $doc -or -not $doc.messages) { continue }
        $bot = $(if ($doc.crew) { [string]$doc.crew } else { 'foreman' })
        $objective = [string]$doc.objective
        foreach ($m in @($doc.messages)) {
            if (-not $m -or [string]$m.role -ne 'assistant') { continue }
            $text = [string]$m.content
            if (-not $text -or $text.Length -lt 40) { continue }
            foreach ($para in @($text -split "(`r?`n){2,}")) {
                $p = ([string]$para -replace '\s+', ' ').Trim()
                if ($p.Length -lt 40 -or $p.Length -gt 700) { continue }
                if ($p -notmatch $pattern) { continue }
                if ($p -match '^\s*(\||-{3,}|Step \d)') { continue }
                $title = Get-ProposalTitleFromBody $p
                $key = ($title.ToLowerInvariant() -replace '[^a-z0-9 ]', '').Trim()
                if (-not $key -or $seen.ContainsKey($key)) { continue }
                $seen[$key] = $true
                $out += [pscustomobject]@{
                    title = $title
                    body  = $p
                    bot   = $bot
                    run   = [string]$doc.id
                    about = $objective
                }
                if ($out.Count -ge $Max) { return @($out) }
            }
        }
    }
    return @($out)
}

function Import-ProposalCandidates {
    # Store the mined candidates as proposals. Save-Proposal still enforces its
    # three-open-per-bot cap and de-duplication, so a busy transcript cannot turn
    # into forty rows - which is the point of the cap.
    param($A, [int]$Max = 12)

    $cand = @(Find-ProposalCandidates -A $A -Max $Max)
    $created = 0
    $skipped = 0
    $why = @()
    foreach ($c in $cand) {
        $job = [pscustomobject]@{ id = [string]$c.run; crew = $(if ($c.bot -eq 'foreman') { '' } else { [string]$c.bot }) }
        try {
            $r = Save-Proposal -A $A -Job $job -Kind 'improvement' -Title $c.title -Body $c.body -Target ''
            if ($r -and -not $r.duplicate) { $created++ } else { $skipped++ }
        } catch {
            $skipped++
            $why += $_.Exception.Message
        }
    }
    # Titles mined before this helper existed read like a list of greetings; fix
    # them on every scan, which is idempotent, and collapse the duplicates that
    # the good titles expose.
    $fixed = 0
    $merged = 0
    try { $m = Repair-ProposalTitles -A $A; $fixed = [int]$m.retitled; $merged = [int]$m.merged } catch { }
    return [pscustomobject]@{ candidates = $cand.Count; created = $created; skipped = $skipped; retitled = $fixed; merged = $merged; reason = (@($why | Select-Object -Unique) -join '; ') }
}

function Update-Proposal {
    # Edit a proposal that is still open. The point of the queue is that the idea
    # is yours to shape before it becomes work: "hold a meeting" becomes "hold one
    # every day" because the operator said so, not because they had to reject it
    # and file it again.
    param($A, [int]$Id, [string]$Title, [string]$Body, [string]$Kind, [string]$Target)

    if ($Id -le 0) { throw 'which proposal?' }
    if (-not (Initialize-Proposals $A)) { throw 'the run store is not available' }
    $rows = @(Get-Proposals -A $A -Status '' -Limit 500 | Where-Object { [int]$_.id -eq $Id })
    if (-not $rows.Count) { throw ('no proposal #' + $Id) }
    $p = $rows[0]
    if ([string]$p.status -ne 'open') { throw ('proposal #' + $Id + ' is ' + $p.status + ' - only an open one can be edited') }

    $t = $(if ($Title -and $Title.Trim()) { $Title.Trim() } else { [string]$p.title })
    if ($t.Length -gt 120) { $t = $t.Substring(0, 120) }
    $b = $(if ($null -ne $Body) { [string]$Body } else { [string]$p.body })
    $b = $b.Trim()
    if ($b.Length -gt 1200) { $b = $b.Substring(0, 1200) }
    $k = $(if ($Kind -and $Kind.Trim()) { $Kind.Trim().ToLowerInvariant() } else { [string]$p.kind })
    if ($k -notin (Get-ProposalKinds)) { $k = 'improvement' }
    $tg = $(if ($null -ne $Target) { [string]$Target } else { [string]$p.target })
    $tg = ($tg -replace '\s+', ' ').Trim()
    if ($tg.Length -gt 120) { $tg = $tg.Substring(0, 120) }

    $sql = 'UPDATE proposals SET ' +
        'title=' + (ConvertTo-SqlText $t) + ',' +
        'body=' + (ConvertTo-SqlText $b) + ',' +
        'kind=' + (ConvertTo-SqlText $k) + ',' +
        'target=' + (ConvertTo-SqlText $tg) +
        ' WHERE id=' + [int]$Id + ';'
    try { $null = Invoke-Sqlite $A $sql } catch { throw $_.Exception.Message }
    return [pscustomobject]@{ ok = $true; id = $Id; title = $t; body = $b; kind = $k; target = $tg }
}

function Update-ProposalOutcome {
    # Called when a run reaches a terminal status. If that run was started by an
    # approved proposal, the row gets its outcome and the proposing bot gets one
    # learned line - the feedback that turns "I suggest" into "I know".
    param($A, $Job)

    if (-not $A -or -not $Job -or -not $Job.id) { return $false }
    if (-not (Initialize-Proposals $A)) { return $false }
    $id = [string]$Job.id
    $rows = @()
    try { $rows = @(Invoke-Sqlite $A ('SELECT id, bot, title, status, run FROM proposals WHERE run = ' + (ConvertTo-SqlText $id) + ' AND status = ' + (ConvertTo-SqlText 'approved') + ' LIMIT 1;') -Json) } catch { return $false }
    if (-not $rows.Count) { return $false }
    $p = $rows[0]

    $done = ([string]$Job.status -eq 'done')
    $status = $(if ($done) { 'done' } else { 'rejected' })
    $verdict = $(if ($done) { 'done' } else { [string]$Job.status })
    $why = ''
    if (-not $done) {
        $why = [string]$Job.error
        if (-not $why) { $why = [string]$Job.finishWhy }
        if (-not $why) { $why = 'the run did not finish' }
        if ($why.Length -gt 160) { $why = $why.Substring(0, 160) }
    }
    try {
        # 'failed' is not a status the table uses for a decided row; a run that did
        # not do the job leaves the proposal rejected with the reason in the note.
        [void](Set-ProposalStatus -A $A -Id ([int]$p.id) -Status $status -Run $id)
    } catch { return $false }

    try {
        $member = $null
        if ([string]$p.bot -and [string]$p.bot -ne 'you' -and [string]$p.bot -ne 'foreman') {
            $member = Get-CrewMemberBySlug -A $A -Slug ([string]$p.bot)
        }
        if ($member) {
            # Save-CrewLesson writes one template line from the run itself
            # ("<objective> - done (completed) in N step(s)"). The objective IS the
            # proposal, so the lesson already reads as "proposed X - done", and it
            # cannot lie the way a generated paragraph could.
            [void](Save-CrewLesson -A $A -Job $Job -Slug ([string]$member.slug) -Who ([string]$member.name))
        }
    } catch { }
    return $true
}

function Get-ProposalTargetBot {
    # Which bot should carry out an approved proposal. The target names an app
    # when the bot knew one, and an app can own its bot (crew.json `from`), so the
    # honest answer is usually "the bot that owns that app"; otherwise coder.
    param($A, $Target, [string]$Fallback = 'coder')

    $t = ([string]$Target).ToLowerInvariant()
    if ($t) {
        try {
            foreach ($m in @(Get-Crew -A $A)) {
                if (-not $m) { continue }
                if ([string]$m.from -and $t.Contains([string]$m.from)) { return [string]$m.slug }
                if ($t.Contains([string]$m.slug)) { return [string]$m.slug }
            }
        } catch { }
    }
    return $Fallback
}

Export-ModuleMember -Function @(
    'Initialize-Proposals', 'Get-Proposals', 'Get-ProposalCount', 'Save-Proposal',
    'Set-ProposalStatus', 'Invoke-ProposeTool', 'Get-ProposalTargetBot', 'Get-ProposalKinds',
    'Find-ProposalCandidates', 'Import-ProposalCandidates', 'Get-ProposalTitleFromBody',
    'Repair-ProposalTitles'
)
