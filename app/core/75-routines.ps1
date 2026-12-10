# core\75-routines.ps1
#
# Routines are schedules.json plus a little state: the last time each one ran and
# how it ended, so the Routines page can show "last run" and the matrix can show
# its result. The scheduler (80-router) already reads schedules.json; this file
# only reads/writes it and the sidecar, so the two never disagree about shape.

function Get-RoutineRoot {
    # Accepts either the settings object ($S.Agent) or the agent state ($A.Root),
    # because the HTTP routes have $S and the agent tool has $A.
    param($S)
    if (-not $S) { return '' }
    if ($S.Agent) { return [string]$S.Agent.Root }
    if ($S.Root) { return [string]$S.Root }
    return ''
}

function Get-RoutineFile {
    param($S)
    $root = Get-RoutineRoot $S
    if (-not $root) { return '' }
    return (Join-Path $root 'schedules.json')
}

function Get-RoutineStatePath {
    param($S)
    $root = Get-RoutineRoot $S
    if (-not $root) { return '' }
    return (Join-Path $root 'routines-state.json')
}

function Test-RoutineTrigger {
    # Decide whether a routine's trigger has fired since $Since (unix seconds).
    # Kinds: whatsapp (a chat matching `from` has an unread message newer than
    # $Since), mail (an unread message from `from` / subject `contains` newer than
    # $Since) and calendar (an event matching `contains` starts within `within`
    # minutes). Returns $true only on a real hit; a missing bridge or a Graph
    # error reads as "no".
    param($S, $Trigger, [double]$Since)

    if (-not $Trigger) { return $false }
    $kind = ([string]$Trigger.kind).ToLowerInvariant()
    $from = ([string]$Trigger.from).Trim().ToLowerInvariant()
    $contains = ([string]$Trigger.contains).Trim().ToLowerInvariant()

    if ($kind -eq 'whatsapp') {
        $port = 8120
        try { $port = [int](Get-ConfigValue $S 'wa.port') } catch { }
        if ($port -lt 1024 -or $port -gt 65535) { $port = 8120 }
        try {
            $r = Invoke-RestMethod -Uri ("http://127.0.0.1:{0}/chats" -f $port) -TimeoutSec 5
            $chats = @($r.chats)
            foreach ($c in $chats) {
                $name = ([string]$c.name).ToLowerInvariant()
                $id = ([string]$c.id).ToLowerInvariant()
                if ($from -and $name.IndexOf($from) -lt 0 -and $id.IndexOf($from) -lt 0) { continue }
                if ([int]$c.unread -le 0) { continue }
                if ([double]$c.ts -le $Since) { continue }
                if ($contains -and ([string]$c.last).ToLowerInvariant().IndexOf($contains) -lt 0) { continue }
                return $true
            }
        } catch { }
        return $false
    }

    if ($kind -eq 'mail') {
        try {
            $sinceIso = [DateTimeOffset]::FromUnixTimeSeconds([long]$Since).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')
            $path = '/me/messages?$filter=' + [System.Uri]::EscapeDataString('isRead eq false and receivedDateTime ge ' + $sinceIso) +
                '&$select=id,subject,from,receivedDateTime&$top=25'
            # Invoke-CoreGraph, not Invoke-Graph: the module is imported into
            # features.psm1's scope, so the bare name was a command-not-found that
            # this catch turned into "no hit" - every mail trigger was dead.
            $r = Invoke-CoreGraph -S $S -Path $path
            foreach ($m in @($r.value)) {
                $sender = ''
                if ($m.from -and $m.from.emailAddress) { $sender = [string]$m.from.emailAddress.address + ' ' + [string]$m.from.emailAddress.name }
                if ($from -and $sender.ToLowerInvariant().IndexOf($from) -lt 0) { continue }
                if ($contains -and ([string]$m.subject).ToLowerInvariant().IndexOf($contains) -lt 0) { continue }
                return $true
            }
        } catch { }
        return $false
    }

    if ($kind -eq 'calendar') {
        $within = 15
        try { if ($Trigger.within) { $within = [math]::Max(1, [math]::Min(1440, [int]$Trigger.within)) } } catch { }
        try {
            $start = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            $end = (Get-Date).ToUniversalTime().AddMinutes($within).ToString('yyyy-MM-ddTHH:mm:ssZ')
            $path = '/me/calendarView?startDateTime=' + [System.Uri]::EscapeDataString($start) +
                '&endDateTime=' + [System.Uri]::EscapeDataString($end) + '&$select=id,subject,start'
            $r = Invoke-CoreGraph -S $S -Path $path
            foreach ($e in @($r.value)) {
                if ($contains -and ([string]$e.subject).ToLowerInvariant().IndexOf($contains) -lt 0) { continue }
                return $true
            }
        } catch { }
        return $false
    }

    return $false
}

function Get-MatrixFile {
    # The ticker is routine state, not source. An isolated instance must not write
    # into the operator's ticker: a self-test's first mail poll posts a baseline line
    # into the live header, and so does a second dashboard started with its own
    # POWERAGENT_JOBS_DIR (observed 19:05, "Mail: 2622 unread"). With that variable
    # set the file lives in that folder; otherwise it stays in data\matrix.json,
    # which is where the live ticker has always been - moving it would lose the
    # lines already there for no gain.
    param($S)
    $jobs = [string]$env:POWERAGENT_JOBS_DIR
    if ($jobs) {
        if (-not (Test-Path -LiteralPath $jobs)) { New-Item -ItemType Directory -Path $jobs -Force | Out-Null }
        return (Join-Path $jobs 'matrix.json')
    }
    $root = Get-RoutineRoot $S
    if (-not $root) { return '' }
    $dir = Join-Path $root 'data'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return (Join-Path $dir 'matrix.json')
}

function Add-MatrixItem {
    # Apps, routines and the agent can put one line in the header ticker. Kept to
    # the newest 40 so a chatty app cannot grow the file for ever.
    #
    # -App names the speaker, and Settings > App output can mute that app's ticker
    # (core\76-app-output.ps1). Omit it for the operator's own actions and for the
    # agent's summary - those are not an app talking.
    param($S, [string]$Text, [string]$Level = '', [string]$App = '')

    if (-not (Test-AppOutput $S $App 'ticker')) { return $null }
    $text = ([string]$Text -replace '\s+', ' ').Trim()
    if (-not $text) { return $null }
    $path = Get-MatrixFile $S
    if (-not $path) { return $null }
    $list = @()
    try {
        if (Test-Path -LiteralPath $path) { $list = @((Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).items) }
    } catch { }
    # The same sentence within fifteen minutes is not new information. A game tick that
    # announces "your turn" every five minutes filled the header with one line repeated,
    # and a notification you learn to ignore is worse than none. The window is short
    # enough that a genuinely repeated event (the same alarm twice) still gets through.
    $cut = (Now-Sec) - 900
    foreach ($old in @($list)) {
        if (-not $old) { continue }
        if ([string]$old.text -ne $text) { continue }
        if ([double]$old.at -lt $cut) { continue }
        return $null
    }
    $item = [pscustomobject]@{ at = (Now-Sec); text = $text; level = ([string]$Level).ToLowerInvariant() }
    $list = @($list) + $item
    if ($list.Count -gt 40) { $list = @($list[($list.Count - 40)..($list.Count - 1)]) }
    try { [System.IO.File]::WriteAllText($path, ([pscustomobject]@{ items = [object[]]$list } | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false))) } catch { }
    return $item
}

function Get-MatrixItems {
    param($S, [int]$Minutes = 30)
    $path = Get-MatrixFile $S
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return @() }
    try {
        $items = @((Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).items)
        $cut = (Now-Sec) - ([math]::Max(1, $Minutes) * 60)
        return @($items | Where-Object { [double]$_.at -ge $cut })
    } catch { return @() }
}

function Invoke-SkillSaveTool {
    # skill_save: write skills\<name>.md. Kept beside the routines helpers so the
    # agent tool and the Skills page write the same folder.
    param($A, $ArgsObj)
    $name = ''
    if ($ArgsObj) { $name = ([string]$ArgsObj.name).Trim() -replace '[^\w.-]', '' }
    $text = ''
    if ($ArgsObj -and $null -ne $ArgsObj.text) { $text = [string]$ArgsObj.text }
    if (-not $name) { return 'skill_save needs a name' }
    if (-not $text.Trim()) { return 'skill_save needs the text of the skill' }
    $root = Get-RoutineRoot $A
    if (-not $root) { return 'the skills folder is not available' }
    $dir = Join-Path $root 'skills'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $file = Join-Path $dir ($name + '.md')
    try {
        [System.IO.File]::WriteAllText($file, $text, (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        return ('could not write the skill: ' + $_.Exception.Message)
    }
    return ('skill saved: skills\' + $name + '.md - run_skill can run it by that name now.')
}

function Invoke-RoutineSaveTool {
    # routine_save: the LLM's way to add or update a routine. Kept in this file so
    # it reads and writes the same schedules.json the Routines page does.
    param($A, $ArgsObj)
    $name = ''
    $objective = ''
    if ($ArgsObj) { $name = [string]$ArgsObj.name; $objective = [string]$ArgsObj.objective }
    if (-not $name.Trim()) { return 'routine_save needs a name' }
    if (-not $objective.Trim()) { return 'routine_save needs an objective (the task)' }
    $list = @(Read-Routines $A)
    $every = 60
    if ($ArgsObj -and $ArgsObj.every_minutes) { $every = [math]::Max(1, [int]$ArgsObj.every_minutes) }
    $entry = [pscustomobject]@{
        name          = $name.Trim()
        every_minutes = $every
        objective     = $objective.Trim()
        model         = ''
        enabled       = [bool]$(if ($ArgsObj -and $null -ne $ArgsObj.enabled) { $ArgsObj.enabled } else { $false })
        offload       = $false
        matrix        = [bool]$(if ($ArgsObj -and $null -ne $ArgsObj.matrix) { $ArgsObj.matrix } else { $false })
        category      = [string]$(if ($ArgsObj -and $ArgsObj.category) { $ArgsObj.category } else { '' })
        agent         = [string]$(if ($ArgsObj -and $ArgsObj.agent) { $ArgsObj.agent } else { '' })
    }
    if ($ArgsObj -and $ArgsObj.trigger) { $entry | Add-Member -NotePropertyName trigger -NotePropertyValue $ArgsObj.trigger -Force }
    $found = $false
    $out = @()
    foreach ($e in $list) {
        if ((Get-RoutineKey $e) -eq $entry.name) { $out += $entry; $found = $true } else { $out += $e }
    }
    if (-not $found) { $out += $entry }
    $ok = Write-Routines $A $out
    if (-not $ok) { return 'could not write schedules.json' }
    return ('routine saved: ' + $entry.name + ' - ' + ($(if ($entry.enabled) { 'enabled' } else { 'not enabled' })) + ', every ' + $every + ' minutes.')
}

function Read-Routines {
    param($S)
    $path = Get-RoutineFile $S
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return @() }
    try {
        $doc = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($doc -and $doc.schedules) {
            # One routine per name, first wins. A duplicate in this file ran twice on
            # the sampler, and three of them kept reappearing whatever cleaned the
            # list - so the reader refuses to see two, and the scheduler cannot run
            # the same routine twice however the file got that way.
            $seen = @{}
            $out = @()
            foreach ($r in @($doc.schedules)) {
                if (-not $r) { continue }
                $k = ([string]$r.name).Trim()
                if (-not $k) { continue }
                if ($seen.ContainsKey($k)) { continue }
                $seen[$k] = $true
                $out += $r
            }
            return @($out)
        }
    } catch { }
    return @()
}

function Write-Routines {
    param($S, $List)
    $path = Get-RoutineFile $S
    if (-not $path) { return $false }
    $doc = [pscustomobject]@{
        _comment = 'Runs started automatically on a timer. every_minutes is checked on the 10-second sampler tick. Unattended runs have no one to approve an ask tool: notify is allow, mail_send and calendar_add are ask and only fire when Yolo is on.'
        schedules = [object[]]@($List)
    }
    try {
        $json = $doc | ConvertTo-Json -Depth 8
        [System.IO.File]::WriteAllText($path, $json, [System.Text.UTF8Encoding]::new($false))
        return $true
    } catch { return $false }
}

function Read-RoutineState {
    param($S)
    $path = Get-RoutineStatePath $S
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return [pscustomobject]@{} }
    try { return (Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json) } catch { return [pscustomobject]@{} }
}

function Save-RoutineState {
    param($S, $State)
    $path = Get-RoutineStatePath $S
    if (-not $path) { return }
    try { [System.IO.File]::WriteAllText($path, ($State | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false)) } catch { }
}

function Get-RoutineKey {
    param($Routine)
    $n = ''
    if ($Routine) { $n = [string]$Routine.name }
    if (-not $n.Trim() -and $Routine) { $n = ([string]$Routine.objective).Substring(0, [Math]::Min(40, ([string]$Routine.objective).Length)) }
    return $n.Trim()
}

function Invoke-RoutineAction {
    # A routine whose work is one tool call: `action` names the tool. Runs it
    # directly - no model, no job, no place in the run list - and records the
    # outcome on the routine so the Routines page still tells the truth.
    #
    # This exists because "games tick" was a scheduled *run* every five minutes
    # whose whole objective was "call games_tick": 288 model calls a day to make
    # one tool call, and 288 entries in the run list that the automation filter
    # then had to hide.
    param($S, $Entry)

    $key = Get-RoutineKey $Entry
    $toolName = [string]$Entry.action
    $at = Now-Sec
    $status = 'ok'
    $text = ''
    $job = $null
    try {
        if (-not $toolName) { throw 'no action tool named' }
        $tool = Get-ToolByName $toolName
        # Feature tools (games_tick is one) live on the agent state, not in the
        # built-in list, so resolve the same way the dispatcher does.
        if (-not $tool -and $S.Agent -and $S.Agent.FeatureTools) {
            foreach ($ft in @($S.Agent.FeatureTools)) {
                if ($ft.name -eq $toolName) { $tool = $ft; break }
            }
        }
        if (-not $tool) { throw ('no such tool: ' + $toolName) }
        # An unattended call has nobody to approve an ask tool, and silence is
        # worse than a refusal: say why in one line and leave the routine red.
        if ([string]$tool.policy -ne 'allow') {
            throw ($toolName + ' has policy ' + [string]$tool.policy + '; an unattended routine can only run an allow tool')
        }
        # A python app's tool has no PowerShell handler, so it is dispatched the
        # same way the agent's own call would be.
        $app = [string]$tool.pythonApp
        if ($app) {
            $text = [string](Invoke-PyAppTool $S.Agent $app $toolName $Entry.actionArgs)
        } else {
            $eng = [string]$S.Backend
            if (-not $S.Engines.ContainsKey($eng)) { $eng = 'ollama' }
            # One run per routine, not one per tick. The id is the routine's name,
            # and an existing run is reopened so the list shows a single "games tick"
            # that keeps its history instead of a new entry every five minutes.
            $routineId = 'routine-' + $key
            $job = $null
            try { $job = Get-AgentJob $S.Agent $routineId } catch { $job = $null }
            if (-not $job) {
                $job = New-AgentJob -A $S.Agent -Objective ('routine: ' + $key) -Model '' -Engine $eng `
                    -Host_ ([string]$S.Engines[$eng].host) -System '' -MaxSteps 1 -MaxSeconds 180 `
                    -AutoApprove $true -Tools ([string]$Entry.profile)
                $job.id = $routineId
            } else {
                # The row is this tick, not the history of every tick. Without the
                # reset a five-minute routine turns one entry into a transcript
                # with a step per tick and 288 a day. A transcript read back from
                # disk has arrays, not Lists, so replace rather than Clear().
                $job.steps = [System.Collections.Generic.List[object]]::new()
                $job.messages = [System.Collections.Generic.List[object]]::new()
            }
            $job.schedule = $key
            $job.objective = 'routine: ' + $key
            $job.status = 'running'
            $job.step = 0
            $job.tokensIn = 0
            $job.tokensOut = 0
            $job.error = ''
            $job.finishWhy = ''
            $job.started = Now-Sec
            $job.ended = 0
            # File it where the machine's own work lives, so it is not an unsorted
            # chat beside the operator's conversations.
            if (-not [string]$job.project) { $job.project = 'Automated' }
            $text = [string](Invoke-AgentTool $S.Agent $job $toolName $Entry.actionArgs)
        }
        if ($text -match '^tool error:|^unknown tool:|^unimplemented tool:') { $status = 'failed' }
    } catch {
        $status = 'failed'
        $text = $_.Exception.Message
    }

    $snippet = ([string]$text -replace '\s+', ' ').Trim()
    if ($snippet.Length -gt 200) { $snippet = $snippet.Substring(0, 200) + '...' }

    # The run exists to be opened. A tool call leaves no step of its own, so the
    # transcript was an empty box with a status; write the one thing that happened.
    # Add-AgentStep is not exported by the agent module, and this file runs in the
    # core module, so the step is added here - to a List, because a transcript read
    # back from disk carries arrays.
    if ($job) {
        try {
            if (-not ($job.steps -is [System.Collections.Generic.List[object]])) {
                $job.steps = [System.Collections.Generic.List[object]]::new()
            }
            $line = $snippet
            if ($line.Length -gt 300) { $line = $line.Substring(0, 300) + '...' }
            $job.steps.Add([pscustomobject]@{
                i    = 0
                kind = 'note'
                text = ($toolName + ': ' + $(if ($line) { $line } else { 'no output' }))
            })
            $job.ended = Now-Sec
            $job.status = $(if ($status -eq 'ok') { 'done' } else { 'failed' })
            $job.error = $(if ($status -eq 'ok') { '' } else { $line })
            [void](Save-AgentJob $S.Agent $job)
        } catch { }
    }

    $S.ScheduleState[$key] = $at
    try {
        $rs = Read-RoutineState $S
        $rs | Add-Member -NotePropertyName $key -NotePropertyValue ([pscustomobject]@{
            lastAt = $at; status = $status; jobId = ''; result = $snippet
        }) -Force
        Save-RoutineState $S $rs
    } catch { }
    # One terminal line, at info: this is the replacement for a whole run, so it
    # must be visible without turning on debug.
    try { Write-ConsoleLine ('routine {0}: {1} -> {2}{3}' -f $key, $toolName, $status, $(if ($snippet) { '  ' + $snippet } else { '' })) } catch { }

    return [pscustomobject]@{ ok = ($status -eq 'ok'); status = $status; result = $snippet }
}

function Get-RoutineView {
    # schedules + the sidecar's last-run facts. Newest run in the store that has
    # the same objective is a fallback when the sidecar predates this entry.
    param($S)
    $list = @(Read-Routines $S)
    $state = Read-RoutineState $S
    $jobs = @()
    try { $jobs = @((Get-AgentSummary $S.Agent -Limit 0).jobs) } catch { }
    $out = @()
    foreach ($r in $list) {
        $key = Get-RoutineKey $r
        $st = $null
        try { if ($state -and $state.PSObject.Properties[$key]) { $st = $state.PSObject.Properties[$key].Value } } catch { }
        # A run interrupted by a restart keeps its "running" status on disk - the
        # loop that would have written the outcome is gone. Without this the page
        # claims a routine has been busy since Tuesday. A routine never runs longer
        # than its own MaxSeconds (15 minutes), so half an hour is unambiguous.
        if ($st -and [string]$st.status -in @('running', 'queued')) {
            $last = 0.0
            try { $last = [double]$st.lastAt } catch { }
            if ($last -gt 0 -and (([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) - $last) -gt 1800) {
                $st = [pscustomobject]@{
                    lastAt = $last; status = 'interrupted'; jobId = [string]$st.jobId
                    ok = $false; streak = [int]$(if ($null -ne $st.streak) { $st.streak } else { 0 })
                    error = 'the run was interrupted by a restart'; ended = 0
                }
            }
        }
        if (-not $st) {
            $obj = [string]$r.objective
            $hit = @($jobs | Where-Object { [string]$_.objective -eq (($obj -replace '\s+', ' ').Trim()) } | Sort-Object created -Descending | Select-Object -First 1)
            if ($hit.Count) {
                $st = [pscustomobject]@{ lastAt = [double]$hit[0].created; status = [string]$hit[0].status; jobId = [string]$hit[0].id }
            }
        }
        $out += [pscustomobject]@{
            name          = [string]$r.name
            every_minutes = [int]$(if ($r.every_minutes) { $r.every_minutes } else { 60 })
            objective     = [string]$r.objective
            model         = [string]$r.model
            enabled       = [bool]$r.enabled
            offload       = [bool]$r.offload
            matrix        = [bool]$r.matrix
            category      = [string]$r.category
            agent         = [string]$r.agent
            # Read by the scheduler: `task` picks the model seat, `precheck` skips a
            # run when the work queue is empty, `profile` is the tool set. Any of the
            # three missing from this view is erased by the next list-wide save.
            task          = [string]$r.task
            precheck      = [string]$r.precheck
            profile       = [string]$r.profile
            scope         = [string]$r.scope
            trigger       = $r.trigger
            # A routine that is a single tool call: `action` names it, `actionArgs`
            # is its argument bag. Read by the scheduler; carried through the save
            # path below or a list-wide save from the page would erase it.
            action        = [string]$r.action
            actionArgs    = $r.actionArgs
            cooldown_minutes = [int]$(if ($r.cooldown_minutes) { $r.cooldown_minutes } else { 5 })
            lastAt        = [double]$(if ($st) { $st.lastAt } else { 0 })
            lastStatus    = [string]$(if ($st) { $st.status } else { '' })
            lastJob       = [string]$(if ($st) { $st.jobId } else { '' })
            # How the routine has been going: a broken routine must not look like a
            # quiet one. Written by Set-RoutineOutcome (agent\22-outcomes.ps1).
            failStreak    = [int]$(if ($st -and $null -ne $st.streak) { $st.streak } else { 0 })
            lastError     = [string]$(if ($st -and $st.error) { $st.error } else { '' })
        }
    }
    return @($out)
}
