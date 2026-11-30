# agent\55-sessions.ps1
#
# Session library tools and the speak tool.
#
# Dot-sourced into agent-core.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

function Get-JobLibraryPath {
    param($A)
    return (Join-Path $A.JobsDir 'library.json')
}

function Get-JobLibrary {
    # job id -> @{ project; note; tags }. Kept beside the job files rather than
    # inside them so tagging a run never rewrites its transcript.
    param($A)

    $map = @{}
    $path = Get-JobLibraryPath $A
    if (-not (Test-Path -LiteralPath $path)) { return $map }
    try {
        $o = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json
        foreach ($p in $o.PSObject.Properties) { $map[$p.Name] = $p.Value }
    } catch {
        # A corrupt library must not take the agent down: start empty, keep the
        # broken file for inspection.
        Write-Audit $A $null 'library' 'read' 'allow' ("library.json unreadable: " + $_.Exception.Message) 1
    }
    return $map
}

function Save-JobLibrary {
    param($A, $Map)

    $obj = [ordered]@{}
    foreach ($k in $Map.Keys) { $obj[$k] = $Map[$k] }
    $path = Get-JobLibraryPath $A
    try {
        ConvertTo-Json -InputObject $obj -Depth 6 | Set-Content -LiteralPath $path -Encoding utf8 -ErrorAction Stop
        return $true
    } catch { return $false }
}

function Set-JobLibraryEntry {
    param($A, [string]$Id, [string]$Project, [string]$Note, $Tags = $null, [string]$Folder)

    if (-not $Id) { throw 'job id is required' }
    $map = Get-JobLibrary $A
    $entry = $map[$Id]
    if (-not $entry) { $entry = [pscustomobject]@{ project = ''; note = ''; tags = @(); folder = '' } }

    if ($PSBoundParameters.ContainsKey('Project')) { $entry = $entry | Select-Object *, @{n='project';e={$Project}} -ExcludeProperty project }
    if ($PSBoundParameters.ContainsKey('Note'))    { $entry = $entry | Select-Object *, @{n='note';e={$Note}}       -ExcludeProperty note }
    # The folder is what makes a project pickable later: a run pointed at
    # D:\work\thing has no workspace\<name> to fall back on.
    if ($PSBoundParameters.ContainsKey('Folder'))  { $entry = $entry | Select-Object *, @{n='folder';e={$Folder}}   -ExcludeProperty folder }
    if ($null -ne $Tags) {
        $list = @()
        foreach ($t in (To-Array $Tags)) { $t = ([string]$t).Trim(); if ($t) { $list += $t } }
        $entry = $entry | Select-Object *, @{n='tags';e={$list}} -ExcludeProperty tags
    }
    $entry | Add-Member -NotePropertyName at -NotePropertyValue (Now-Unix) -Force

    $map[$Id] = $entry
    [void](Save-JobLibrary $A $map)

    $job = Get-AgentJob $A $Id
    if ($job) { $job.project = [string]$entry.project }

    # The run list is a query now, so filing a run has to reach the store as well
    # as library.json, or the picker would disagree with the Library.
    if ($PSBoundParameters.ContainsKey('Project')) {
        try {
            $null = Invoke-Sqlite $A ("UPDATE runs SET project=" + (ConvertTo-SqlText $Project) + " WHERE id=" + (ConvertTo-SqlText $Id) + ";")
        } catch { }

        # And the transcript, because that is what a restart loads. Filing in
        # library.json + the store only was a lie the next load undid: the chat
        # came back under its old project, and continuing it wrote that old
        # project back over the row. A live run is the one exception - its own
        # loop is writing the same file, and two writers truncate a transcript;
        # it saves the in-memory change itself at the end of the current step.
        # Status, not just livePid: a run that failed before the loop cleared the
        # marker still said "live", and then the filing never reached the record.
        $live = ($job -and $job.livePid -and ([int]$job.livePid -eq $PID) -and
                 ([string]$job.status -in @('queued', 'running', 'waiting_approval')))
        if ($job -and -not $live) {
            try { Save-AgentJob $A $job } catch { }
        }
    }
    return $entry
}

function Set-AgentJobProject {
    # File an existing chat under another project, or under none ($Project = '').
    # A run's project is not decoration: the transcript, the Library row, the run
    # list and the excerpts added to a continuation's system prompt all read it.
    param($A, [string]$Id, [string]$Project)

    if (-not $A) { throw 'the agent is not available' }
    $id2 = ([string]$Id).Trim()
    if (-not $id2) { throw 'job id is required' }

    $job = Get-AgentJob $A $id2
    if (-not $job) { throw "no such run: $id2" }
    if ($job.deleted) { throw "that run was deleted: $id2" }

    $name = ([string]$Project).Trim()
    # A project name is a folder name (Get-ProjectFolderName) and a JSON string.
    # Whitespace is collapsed rather than refused; control characters are refused,
    # because they break a folder and a transcript in ways that are invisible.
    $name = ($name -replace '\s+', ' ')
    if ($name -match '[\x00-\x1f]' -or $name -match '["<>|]') {
        throw 'a project name cannot contain quotes, < > | or control characters'
    }

    # Set-JobLibraryEntry owns the three places the value lives. It skips the
    # transcript write while the run is live; the loop persists the change itself.
    $entry = Set-JobLibraryEntry -A $A -Id $id2 -Project $name
    $live = [bool]($job.livePid -and ([int]$job.livePid -eq $PID) -and
                    ([string]$job.status -in @('queued', 'running', 'waiting_approval')))

    return [pscustomobject]@{
        id      = [string]$job.id
        project = [string]$entry.project
        workDir = [string]$job.workDir
        running = $live
        # The run's own history was put in front of the model when it started, so
        # a refile changes what is filed, not what this run has already read.
        note    = $(if ($live) { 'filed now; this run keeps the context it started with, and the next one reads the new project' } else { '' })
    }
}

function Get-JobProjects {
    # Every project in use, with its run count, the folder its newest run worked in
    # and when. This is what GROUP BY is for: one query, no rows in PowerShell.
    param($A)

    if (Get-SqliteExe $A) {
        $sql = "SELECT project, count(*) AS jobs, max(created) AS lastAt FROM runs GROUP BY project ORDER BY project;"
        $rows = @(Invoke-Sqlite $A $sql -Json)
        $out = @()
        foreach ($r in $rows) {
            $name = [string]$r.project
            if (-not $name) { $name = 'unfiled' }
            # The folder of the newest run in that project, for the picker tooltip.
            $folder = ''
            if ($name -ne 'unfiled') {
                $one = @(Invoke-Sqlite $A ("SELECT workDir FROM runs WHERE project=" + (ConvertTo-SqlText $name) + " AND workDir <> '' ORDER BY created DESC LIMIT 1;") -Json)
                if ($one.Count -and $one[0].workDir) { $folder = [string]$one[0].workDir }
            }
            $out += [pscustomobject]@{
                name   = $name
                jobs   = [int]$r.jobs
                folder = $folder
                lastAt = [double]$r.lastAt
            }
        }
        return @($out | Sort-Object { $_.name -ne 'unfiled' }, name)
    }

    # No sqlite3.exe: the fallback reads transcripts, so count them in PowerShell.
    $counts = [ordered]@{}
    $folder = @{}
    $lastAt = @{}
    $index = Get-JobIndexFromTranscripts $A
    foreach ($id in @($index.Keys)) {
        $e = $index[$id]
        $name = 'unfiled'
        if ($e -and $e.project) { $name = [string]$e.project }

        if ($counts.Contains($name)) { $counts[$name] = [int]$counts[$name] + 1 }
        else { $counts[$name] = 1 }

        if ($name -ne 'unfiled' -and $e -and $e.workDir) {
            $at = [double]$e.created
            if (-not $lastAt.ContainsKey($name) -or $at -gt [double]$lastAt[$name]) {
                $lastAt[$name] = $at
                $folder[$name] = [string]$e.workDir
            }
        }
    }

    $out = @()
    foreach ($k in $counts.Keys) {
        $out += [pscustomobject]@{
            name   = $k
            jobs   = [int]$counts[$k]
            folder = [string]$folder[$k]
            lastAt = [double]$lastAt[$k]
        }
    }
    return @($out | Sort-Object { $_.name -ne 'unfiled' }, name)
}
function Get-JobFileDirectories {
    # Live transcripts first, then the archive\ folder the retention setting
    # moves older runs into.
    param($A)

    $dirs = @($A.JobsDir)
    $archive = Join-Path $A.JobsDir 'archive'
    if (Test-Path -LiteralPath $archive) { $dirs += $archive }
    return ,([object[]]$dirs)
}

function Find-SessionFile {
    param($A, [string]$Id)

    if (-not $Id) { return $null }
    $safe = ($Id -replace '[^A-Za-z0-9._-]', '')
    foreach ($dir in (Get-JobFileDirectories $A)) {
        $exact = Join-Path $dir ($safe + '.json')
        if (Test-Path -LiteralPath $exact) { return $exact }
    }
    # Accept a bare suffix like "225201_41" as long as it matches one file.
    $hits = @()
    foreach ($dir in (Get-JobFileDirectories $A)) {
        $hits += @(Get-ChildItem -LiteralPath $dir -Filter ('*' + $safe + '.json') -File -ErrorAction SilentlyContinue)
    }
    if ($hits.Count -eq 1) { return $hits[0].FullName }
    return $null
}

function Invoke-SessionList {
    param($A, $ArgsObj)

    $limit = 15
    if ($ArgsObj.limit) { $limit = [Math]::Min(60, [Math]::Max(1, [int]$ArgsObj.limit)) }
    $wantProject = ''
    if ($ArgsObj.project) { $wantProject = ([string]$ArgsObj.project).Trim() }
    $wantStatus = ''
    if ($ArgsObj.status) { $wantStatus = ([string]$ArgsObj.status).Trim() }
    $q = ''
    if ($ArgsObj.query) { $q = ([string]$ArgsObj.query).Trim() }
    $map = Get-JobLibrary $A

    # Candidates come from the store (id, project, status, created, objective, step)
    # - reading every transcript just to print a header was the slow way to do this.
    $cand = @()
    if (Get-SqliteExe $A) {
        $sql = "SELECT id, objective, project, status, created, step, model FROM runs"
        $where = @()
        if ($wantProject) { $where += ('project = ' + (ConvertTo-SqlText $wantProject)) }
        if ($wantStatus)  { $where += ('status = ' + (ConvertTo-SqlText $wantStatus)) }
        if ($q) {
            $like = ConvertTo-SqlText ('%' + $q + '%')
            $where += ('(objective LIKE ' + $like + ' OR id LIKE ' + $like + ' OR model LIKE ' + $like + ')')
        }
        if ($where.Count) { $sql += ' WHERE ' + ($where -join ' AND ') }
        $sql += (' ORDER BY created DESC LIMIT ' + [Math]::Max($limit * 4, 40) + ';')
        $cand = @(Invoke-Sqlite $A $sql -Json)
    }

    if (-not $cand.Count -and -not (Get-SqliteExe $A)) {
        # Fallback: the store is unavailable, so the headers come from the files.
        foreach ($dir in (Get-JobFileDirectories $A)) {
            foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter 'job_*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 200)) {
                $o = $null
                try { $o = Get-Content -LiteralPath $f.FullName -Raw -ErrorAction Stop | ConvertFrom-Json } catch { continue }
                $proj = 'unfiled'
                $entry = $map[[string]$o.id]
                if ($entry -and $entry.project) { $proj = [string]$entry.project }
                if ($wantProject -and $proj -ne $wantProject) { continue }
                $cand += [pscustomobject]@{
                    id = [string]$o.id; objective = [string]$o.objective; project = $proj
                    status = [string]$o.status; created = [double]$o.created; step = [int]$o.step; model = [string]$o.model
                }
            }
        }
        $cand = @($cand | Sort-Object -Property created -Descending)
    }

    if (-not $cand.Count) {
        if ($wantProject) {
            return "no sessions in project '$wantProject' (projects: " +
                   ((Get-JobProjects $A | ForEach-Object { $_.name }) -join ', ') + ')'
        }
        return 'no previous sessions yet'
    }

    $lines = @()
    foreach ($c in $cand) {
        if ($lines.Count -ge $limit) { break }
        $id = [string]$c.id
        $project = 'unfiled'
        if ($c.project) { $project = [string]$c.project }
        $objective = [string]$c.objective
        if ($objective.Length -gt 110) { $objective = $objective.Substring(0, 110) + '...' }
        $when = if ($c.created) { ([DateTimeOffset]::FromUnixTimeSeconds([long]$c.created)).ToLocalTime().ToString('MM-dd HH:mm') } else { '?' }
        $note = ''
        $entry = $map[$id]
        if ($entry -and $entry.note) { $note = '  # ' + [string]$entry.note }
        $lines += ("{0}  {1}  {2,-7} {3,3} step  [{4}]  {5}{6}" -f $id, $when, [string]$c.status, [int]$c.step, $project, $objective, $note)
    }

    $more = ''
    if ($cand.Count -gt $lines.Count) {
        $more = "`n($($cand.Count - $lines.Count) more not shown; raise limit, or filter by project / query)"
    }
    return ("$($lines.Count) session(s), newest first:`n" + ($lines -join "`n") + $more)
}

function Invoke-SessionRead {
    param($A, $Job, $ArgsObj)

    $id = [string]$ArgsObj.id
    $path = Find-SessionFile $A $id
    if (-not $path) {
        $proj = @(Get-JobProjects $A | ForEach-Object { $_.name })
        return ("no session matches '$id'. Projects available: " + ($proj -join ', ') +
                ". Use session_list to find the id.")
    }

    $o = $null
    try { $o = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json }
    catch { return "could not read $([System.IO.Path]::GetFileName($path)): $($_.Exception.Message)" }

    $full = [bool]$ArgsObj.full
    $resultLimit = if ($full) { 2000 } else { 400 }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("SESSION $($o.id)")
    [void]$sb.AppendLine("objective: $($o.objective)")
    [void]$sb.AppendLine("status: $($o.status)  steps: $($o.step)  model: $($o.model)  finish: $($o.finishWhy)")
    if ($o.goal) { [void]$sb.AppendLine('goal mode: yes') }
    if ($o.plan) {
        $done = [int]$o.plan.done
        [void]$sb.AppendLine('plan:')
        $i = 0
        foreach ($item in (To-Array $o.plan.items)) {
            $mark = if ($i -lt $done) { '[x]' } else { '[ ]' }
            [void]$sb.AppendLine("  $mark $item")
            $i++
        }
    }
    [void]$sb.AppendLine('steps:')
    foreach ($s in (To-Array $o.steps)) {
        if ($s -is [System.Array]) { foreach ($inner in $s) { $s = $inner; break } }
        switch ([string]$s.kind) {
            'tool' {
                $args = ([string]$s.args) -replace "`r?`n", ' '
                if ($args.Length -gt 200) { $args = $args.Substring(0, 200) + '...' }
                $res = ([string]$s.result) -replace "`r?`n", ' / '
                if ($res.Length -gt $resultLimit) { $res = $res.Substring(0, $resultLimit) + '...' }
                [void]$sb.AppendLine("  [tool] $($s.tool) $args -> $res")
            }
            'assistant' {
                $text = ([string]$s.text) -replace "`r?`n", ' '
                if ($text.Length -gt 300) { $text = $text.Substring(0, 300) + '...' }
                if ($text.Trim()) { [void]$sb.AppendLine("  [says] $text") }
            }
            default {
                if ($s.text) { [void]$sb.AppendLine("  [note] $($s.text)") }
            }
        }
    }
    if ($o.review) { [void]$sb.AppendLine("review: $($o.review.verdict)") }

    $text = $sb.ToString()
    if ($text.Length -gt 16000) { $text = $text.Substring(0, 16000) + "`n... (truncated; pass full=true for longer tool output)" }
    return (Clip-Text $text 16000)
}

function Invoke-SessionTag {
    param($A, $ArgsObj)

    $id = [string]$ArgsObj.id
    $file = Find-SessionFile $A $id
    if (-not $file) { return "no session matches '$id'" }
    $real = [System.IO.Path]::GetFileNameWithoutExtension($file)

    $params = @{ A = $A; Id = $real }
    if ($null -ne $ArgsObj.project) { $params.Project = [string]$ArgsObj.project }
    if ($null -ne $ArgsObj.note)    { $params.Note = [string]$ArgsObj.note }
    if ($null -ne $ArgsObj.tags)    { $params.Tags = $ArgsObj.tags }
    $entry = Set-JobLibraryEntry @params
    return ("$real -> project '$($entry.project)'" +
            $(if ($entry.note) { ", note '$($entry.note)'" } else { '' }) +
            $(if ((To-Array $entry.tags).Count -gt 0) { ", tags " + ((To-Array $entry.tags) -join ', ') } else { '' }))
}

function Invoke-SpeakTool {
    # Speech is decoration: it must never fail a run, so every path returns a
    # sentence rather than throwing.
    #
    # This used to build its own SpeechSynthesizer, which meant choosing Piper in
    # Settings changed everything except the one place the agent could ask to
    # speak. It goes through Invoke-Speech now, so the engine choice, the voice
    # and the fallback are the same wherever speech is asked for.
    param($A, $ArgsObj)

    $text = [string]$ArgsObj.text
    if (-not $text.Trim()) { return 'nothing to say' }
    $cfg = $A.Speak
    if (-not $cfg -or -not $cfg.Enabled) { return 'speech is off in settings (Voice tab)' }

    $settings = $A.Settings
    if (-not $settings) { return 'speech is not wired to settings in this run' }
    # A run is the main agent unless it belongs to a crew member, and the main
    # agent's voice is identity: Settings > Identity > Main agent voice. Piper
    # voice ids mean nothing to SAPI, so only Piper takes the override; SAPI
    # already reads voice.voice.
    $main = [string]$cfg.MainVoice
    if ($main -and [string]$cfg.Engine -eq 'piper') {
        return (Invoke-Speech -S $settings -Text $text -Voice $main)
    }
    return (Invoke-Speech -S $settings -Text $text)
}

