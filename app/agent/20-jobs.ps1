# agent\20-jobs.ps1
#
# Per-job state, persistence, the job view the API returns.
#
# Dot-sourced into agent-core.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

# --------------------------------------------------------------------------
# per-job state and persistence
# --------------------------------------------------------------------------

function New-AgentState {
    param([string]$Root, [string]$Workspace, [string]$JobsDir = '')

    $root_ = $Root
    $jobsDir = $JobsDir
    if (-not $jobsDir) { $jobsDir = Join-Path $root_ 'jobs' }
    if (-not (Test-Path -LiteralPath $jobsDir)) { New-Item -ItemType Directory -Path $jobsDir | Out-Null }
    if (-not (Test-Path -LiteralPath $Workspace)) { New-Item -ItemType Directory -Path $Workspace | Out-Null }

    return [hashtable]::Synchronized(@{
        Root        = $root_
        Workspace   = $Workspace
        Profile     = 'full'
        ReviewEnabled = $true
        ObserveMax  = 6000
        PersonaName = 'operator'
        # Log and history limits come from settings (logs.maxMb / logs.keep /
        # logs.historyLimit) and are applied by Apply-AgentConfig.
        LogMaxBytes = 5242880
        LogKeep     = 5
        HistoryLimit = 500
        FeatureTools = @()
        FeatureModulePaths = @()
        Speak       = @{ Enabled = $true; Engine = 'sapi'; Voice = ''; Rate = 0; Volume = 100; SpeakAnswers = $false }
        Plugins     = $null
        Jobs        = [System.Collections.Generic.List[object]]::new()
        Seq         = 0
        AuditPath   = (Join-Path $jobsDir 'audit.log')
        JobsDir     = $jobsDir
        Settings    = $null
        Handle      = $null          # job -> PowerShell handle, for cancel
        LastError   = ''
    })
}

function Save-AgentAttachments {
    # Turns browser-supplied attachments into (a) text folded into the prompt,
    # (b) OpenAI image parts, and (c) copies on disk under the workspace so the
    # agent can re-read them with fs_read later in the run.
    param($A, [string]$JobId, $Items)

    $text = ''
    $parts = @()
    $files = @()

    $maxText = 60000        # total inline budget, ~20k tokens at 3 chars/token
    $used = 0
    $maxImages = 4
    $imageCount = 0

    $dir = Join-Path (Join-Path $A.Workspace '_attachments') $JobId

    foreach ($item in (To-Array $Items)) {
        if (-not $item) { continue }
        $name = [string]$item.name
        if (-not $name) { continue }

        # The name is chosen by the browser, so treat it as hostile: strip any
        # path and reduce it to safe characters.
        $name = [System.IO.Path]::GetFileName($name)
        $name = ($name -replace '[^\w.\- ]', '_')
        if (-not $name) { $name = 'attachment' }
        if ($name.Length -gt 80) { $name = $name.Substring(0, 80) }

        $kind = [string]$item.kind

        if ($kind -eq 'image') {
            if ($imageCount -ge $maxImages) { continue }
            $url = [string]$item.dataUrl
            if ($url -notmatch '^data:image/[a-zA-Z+]+;base64,') { continue }
            if ($url.Length -gt 8000000) { continue }
            # Keep a copy on disk: the model gets the data URL, but the transcript
            # keeps a path, so the chat can show the picture again without storing
            # megabytes of base64 in the job file.
            $rel = ''
            try {
                if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
                $b64 = $url.Substring($url.IndexOf(',') + 1)
                [System.IO.File]::WriteAllBytes((Join-Path $dir $name), [Convert]::FromBase64String($b64))
                $rel = '_attachments/' + $JobId + '/' + $name
            } catch { }
            $parts += [pscustomobject]@{
                type      = 'image_url'
                image_url = [pscustomobject]@{ url = $url }
            }
            $imageCount++
            $files += [pscustomobject]@{ name = $name; kind = 'image'; chars = 0; path = $rel }
            continue
        }

        $body = [string]$item.text
        if (-not $body) { continue }
        $remaining = $maxText - $used
        if ($remaining -le 500) { continue }

        $saved = $body
        if ($saved.Length -gt $remaining) {
            $saved = $saved.Substring(0, $remaining) + "`n[... attachment truncated at $remaining characters]"
        }
        $used += $saved.Length

        try {
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            [System.IO.File]::WriteAllText((Join-Path $dir $name), $saved,
                (New-Object System.Text.UTF8Encoding($false)))
        } catch { }

        $rel = '_attachments/' + $JobId + '/' + $name
        $text += "`n`n--- attached file: $name ($($saved.Length) chars, also readable at $rel) ---`n" +
                 $saved + "`n--- end $name ---"
        $files += [pscustomobject]@{ name = $name; kind = 'text'; chars = $saved.Length; path = $rel }
    }

    return [pscustomobject]@{ text = $text; parts = $parts; files = $files }
}

function Apply-AgentConfig {
    # Push the schema-governed settings into the live agent state.
    #
    # Every one of these is a setting the user can change in the Settings tab,
    # and every one of them lives on the state object rather than being read per
    # call. So they have to be applied here and re-applied whenever settings are
    # saved - a setting that is stored but never applied is a lie in the UI.
    param($S)

    if (-not $S -or -not $S.Agent) { return $false }
    $A = $S.Agent

    # Workspace: blank means workspace\ inside the app folder.
    $ws = [string](Get-ConfigValue $S 'agent.workspace')
    if (Test-Path -LiteralPath $ws -PathType Leaf) {
        $A.LastError = "workspace '$ws' is a file, not a folder"
    } else {
        $target = $(if ($ws) { $ws } else { Join-Path $A.Root 'workspace' })
        try {
            if (-not (Test-Path -LiteralPath $target)) { New-Item -ItemType Directory -Path $target -Force | Out-Null }
            $A.Workspace = [System.IO.Path]::GetFullPath($target).TrimEnd('\')
        } catch {
            $A.LastError = "workspace '$target' cannot be used: $($_.Exception.Message)"
        }
    }

    $observe = [int](Get-ConfigValue $S 'agent.observeMax')
    if ($observe -ge 500) { $A.ObserveMax = $observe }

    $persona = [string](Get-ConfigValue $S 'agent.personality')
    if ($persona) { $A.PersonaName = $persona }

    $A.ReviewEnabled = [bool](Get-ConfigValue $S 'agent.review')

    # Which tools are advertised. 'mud' is the small set a text-world player needs:
    # 82 tool schemas is tens of thousands of prompt tokens, which is why a 12B
    # model took ten minutes per step and then timed out mid-generation.
    $prof = [string](Get-ConfigValue $S 'agent.profile')
    if ($prof -in @('full', 'mud', 'minimal')) { $A.Profile = $prof }

    # Log rotation limits. 1 MB floor so a mis-typed 0 cannot mean "rotate on
    # every line", which would fill the archive folder with tiny files.
    $maxMb = [int](Get-ConfigValue $S 'logs.maxMb')
    if ($maxMb -lt 1) { $maxMb = 5 }
    $A.LogMaxBytes = [int64]$maxMb * 1MB

    $keep = [int](Get-ConfigValue $S 'logs.keep')
    if ($keep -lt 1) { $keep = 5 }
    $A.LogKeep = $keep

    $hist = [int](Get-ConfigValue $S 'logs.historyLimit')
    if ($hist -ge 10) { $A.HistoryLimit = $hist }

    $voiceEngine = [string](Get-ConfigValue $S 'voice.engine')
    $A.Speak = @{
        Enabled      = ($voiceEngine -and $voiceEngine -ne 'none')
        Engine       = $voiceEngine
        Voice        = [string](Get-ConfigValue $S 'voice.voice')
        MainVoice    = [string](Get-ConfigValue $S 'agent.voice')
        Rate         = [int](Get-ConfigValue $S 'voice.rate')
        Volume       = [int](Get-ConfigValue $S 'voice.volume')
        SpeakAnswers = [bool](Get-ConfigValue $S 'voice.speakAnswers')
    }

    return $true
}

function Move-OldJobFiles {
    # Keep jobs\ bounded. Only *transcripts* move to jobs\archive\: jobs\ also holds
    # every app's state (profile.json, credentials.json, feeds.json, rag-index.json,
    # network-state.json...), and a sweep of "*.json older than the 500 newest" once
    # archived the lot - the profile, the credentials, the settings sidecars. A
    # transcript is job_*.json; nothing else in this folder is a transcript.
    param($A, [int]$Keep = 0)

    if ($Keep -le 0) { $Keep = [int]$A.HistoryLimit }
    if ($Keep -le 0) { $Keep = 500 }
    if (-not (Test-Path -LiteralPath $A.JobsDir)) { return 0 }

    $files = @(Get-ChildItem -LiteralPath $A.JobsDir -Filter 'job_*.json' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending)
    if ($files.Count -le $Keep) { return 0 }

    $archive = Join-Path $A.JobsDir 'archive'
    if (-not (Test-Path -LiteralPath $archive)) { New-Item -ItemType Directory -Path $archive -Force | Out-Null }

    $moved = 0
    foreach ($f in ($files | Select-Object -Skip $Keep)) {
        try {
            Move-Item -LiteralPath $f.FullName -Destination (Join-Path $archive $f.Name) -Force -ErrorAction Stop
            $moved++
        } catch { }
    }
    return $moved
}

function Get-ProjectFolderName {
    # A project name becomes a folder under the workspace: lower case, no
    # separators, short enough for a path. "Web Page 2" -> "web-page-2".
    param([string]$Project)

    $slug = ([string]$Project).ToLowerInvariant() -replace '[^a-z0-9._-]+', '-'
    $slug = $slug.Trim('-', '.')
    if (-not $slug) { return 'project' }
    if ($slug.Length -gt 48) { $slug = $slug.Substring(0, 48).TrimEnd('-', '.') }
    return $slug
}

function New-AgentJob {
    param(
        $A,
        [string]$Objective,
        [string]$Model,
        [string]$Engine = 'ollama',
        [string]$Host_  = 'http://127.0.0.1:11434',
        # Credential for a remote provider (Ollama Cloud, OpenAI, ...). Empty for
        # a local engine, which needs none.
        [string]$ApiKey  = '',
        [string]$System  = '',
        [int]$MaxSteps   = 0,
        [int]$MaxSeconds = 0,
        $Attachments     = $null,
        [bool]$AutoApprove = $false,
        [bool]$Goal      = $false,
        [string]$Project = '',
        [string]$SecondEngine = '',
        [string]$SecondModel = '',
        [string]$SecondMode = 'off',
        [bool]$Offload = $false,
        [string]$Tools = '',
        # 'local' (the default) confines this run to engines on this machine or the
        # operator's LAN; 'any' lets it reach a cloud provider. Private is the
        # default because what reaches a run - mail, WhatsApp, the operator's own
        # repositories - is usually not ours to send anywhere. See docs/PRIVACY.md.
        [string]$Privacy = 'local',
        # An explicit working folder. A crew member gets its own scratch folder this
        # way (workspace\crew\<slug>), so its files never mix with the operator's or
        # with another bot's. Empty means the usual project/workspace rule applies.
        [string]$WorkingFolder = '',
        # The bot this run *is*, for a pinned run (a schedule or the crawler naming
        # its owner). Empty means an ordinary run that may delegate.
        [string]$Crew = ''
    )

    $now = Now-Unix

    # The privacy boundary. Every path that creates a run comes through here - the
    # dashboard, a schedule, the crawler, a child run - so this is the one place it
    # has to hold rather than four callers remembering. A private run may only be
    # answered by an engine on this machine or the operator's LAN; if none can, the
    # run fails with an explanation instead of sending the prompt out. See
    # docs/PRIVACY.md.
    $Privacy = $(if ([string]$Privacy -eq 'any') { 'any' } else { 'local' })
    if ($Privacy -eq 'local' -and $Project) {
        # A project whose content is public - released code, a published app - may
        # reach a cloud provider. This is a settings change, not a code change.
        try {
            $open = @(([string](Get-ConfigValue $A.Settings 'agent.openProjects')) -split ',' |
                ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ })
            if ($open -contains $Project.Trim().ToLowerInvariant()) { $Privacy = 'any' }
        } catch { }
    }
    if ($Privacy -eq 'local') {
        $offDevice = $true
        try { $offDevice = Test-EngineOffDevice -A $A -Engine $Engine } catch { }
        if ($offDevice) {
            $wanted = $Engine
            # Same seats, but only an engine on this machine or the LAN may answer.
            $pick = $null
            try { $pick = Get-TaskModel -A $A -Task 'chat' -FallbackModel $Model -FallbackEngine $Engine -LocalOnly } catch { }
            $localEngine = ''
            if ($pick -and $pick.engine) { $localEngine = [string]$pick.engine }
            if ($localEngine -and -not (Test-EngineOffDevice -A $A -Engine $localEngine)) {
                $Model = [string]$pick.model
                $Engine = $localEngine
                $Host_ = [string]$A.Settings.Engines[$localEngine].host
                $ApiKey = [string]$A.Settings.Engines[$localEngine].apiKey
            } else {
                throw ("this run is private, so it cannot use the '" + $wanted + "' engine: that traffic leaves this machine. " +
                    "Pick a local model, or list the project under Settings > Agent defaults > Projects that may use a cloud model.")
            }
        }
    }

    # A project gets its own folder under the workspace, and every relative path
    # in the run resolves there. If the project value is an absolute path, that
    # folder is used directly - that is how a run is pointed at a real project
    # somewhere else on disk (a repo, a site) without moving anything.
    $workDir = $A.Workspace
    if ($WorkingFolder) {
        # A bot's own folder. It is created on first use and the run is told that it
        # is *its* folder rather than the operator's, so it stops writing scratch
        # files into the shared workspace root.
        $workDir = $WorkingFolder
        try {
            if (-not (Test-Path -LiteralPath $workDir)) { New-Item -ItemType Directory -Path $workDir -Force | Out-Null }
        } catch { $workDir = $A.Workspace }
        $System = $System + "`n`n## Working folder`nRelative paths resolve to $workDir - this is your own folder, not the operator's. Write here unless the task names another path. Keep it tidy: another job will use it tomorrow."
    }
    if ($Project) {
        if ([System.IO.Path]::IsPathRooted($Project)) {
            try {
                $workDir = [System.IO.Path]::GetFullPath($Project).TrimEnd('\')
                if (-not (Test-Path -LiteralPath $workDir)) { New-Item -ItemType Directory -Path $workDir -Force | Out-Null }
            } catch {
                $workDir = $A.Workspace
            }
        } else {
            $workDir = Join-Path $A.Workspace (Get-ProjectFolderName $Project)
            try {
                if (-not (Test-Path -LiteralPath $workDir)) { New-Item -ItemType Directory -Path $workDir -Force | Out-Null }
            } catch { $workDir = $A.Workspace }
        }
        $System = $System + "`n`n## Working folder`nRelative paths resolve to $workDir - you are already inside it, so do not create another folder with the project name. Write the project's files here. Use ..\ or an absolute path only to read the app's own source."
    }

    $job = [hashtable]::Synchronized(@{
        id          = ''
        seq         = 0
        objective   = $Objective
        model       = $Model
        engine      = $Engine
        host        = $Host_.TrimEnd('/')
        apiKey      = $ApiKey
        system      = $System
        workDir     = $workDir
        status      = 'queued'
        created     = $now
        started     = 0.0
        ended       = 0.0
        steps       = [System.Collections.Generic.List[object]]::new()
        messages    = [System.Collections.Generic.List[object]]::new()
        step        = 0
        maxSteps    = $MaxSteps
        maxSeconds  = $MaxSeconds
        tokensIn    = 0
        tokensOut   = 0
        error       = ''
        finishWhy   = ''
        pending     = $null
        decision    = $null
        gate        = $null
        cancelled   = $false
        live        = ''
        liveThink   = ''
        attachments = @()
        autoApprove = $AutoApprove
        autoCount   = 0
        parent      = ''
        depth       = 0
        plan        = $null
        review      = $null
        goal        = $Goal
        nudges      = 0
        goalExtends = 0
        crew        = ''
        crewName    = ''
        ephemeral   = $false
        project     = $Project
        privacy     = $Privacy
        secondEngine = $SecondEngine
        secondModel  = $SecondModel
        secondMode   = $SecondMode
        offload      = $Offload
        tools        = $Tools
        secondOpinion = $null
        repairUsed   = $false
        verify      = @()
        verifyResult = $null
        verifyTries = 0
        queue       = [System.Collections.Generic.List[object]]::new()
        trimmed     = 0
        contextLimit = 0
        contextUsed = 0
    })

    $A.Seq++
    $job.seq = $A.Seq
    # A per-process counter alone would restart at 1 and make the next run
    # overwrite the previous run's transcript in jobs\. Timestamp it.
    $job.id = 'job_' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '_' + $A.Seq

    if ($job.system) {
        $job.messages.Add(@{ role = 'system'; content = $job.system })
    }
    $userText = $Objective
    $att = Save-AgentAttachments $A $job.id $Attachments
    if ($att.text) { $userText += $att.text }
    $job.attachments = $att.files

    if ($att.parts.Count -gt 0) {
        # Multimodal user turn: the text plus one image_url part per image. This
        # is the OpenAI shape both Ollama /v1 and LM Studio /v1 accept.
        $content = @([pscustomobject]@{ type = 'text'; text = $userText })
        foreach ($p in $att.parts) { $content += $p }
        $job.messages.Add([ordered]@{ role = 'user'; content = $content })
    } else {
        $job.messages.Add(@{ role = 'user'; content = $userText })
    }

    $A.Jobs.Add($job)
    # Keep the list in step with Import-AgentHistory: trimming to 40 here dropped
    # restored runs (and their transcripts stayed on disk, so the next restart
    # brought them back). 200 is the same ceiling the import uses.
    while ($A.Jobs.Count -gt 200) { $A.Jobs.RemoveAt(0) }
    return $job
}

function Add-AgentJobTurn {
    # Give a finished run another turn, keeping its transcript - and therefore its
    # context. Scheduled work uses this so a routine is ONE run that grows, not a
    # new run in jobs/ every five minutes.
    #
    # Trimming happens here, not in the loop: keep the system message and the last
    # $KeepTurns user turns, and cut at a user boundary so a tool result is never
    # left without the assistant call that produced it (and vice versa).
    param($A, $Job, [string]$Objective, [int]$KeepTurns = 12)

    if (-not $Job -or -not $Objective.Trim()) { return $false }

    $msgs = $Job.messages
    if (-not $msgs) { return $false }

    $userIdx = @()
    for ($i = 0; $i -lt $msgs.Count; $i++) {
        if ([string]$msgs[$i].role -eq 'user') { $userIdx += $i }
    }
    $turns = 0
    if ($userIdx.Count -gt $KeepTurns) {
        $start = [int]$userIdx[$userIdx.Count - $KeepTurns]

        # Summarise what is about to be dropped: a thread that silently loses its
        # history is worse than one that carries a short checkpoint. One line per
        # turn - what was asked, what was done - capped, oldest first.
        $lines = @()
        for ($i = 0; $i -lt $start; $i++) {
            $m = $msgs[$i]
            $role = [string]$m.role
            if ($role -ne 'user' -and $role -ne 'assistant') { continue }
            $text = [string]$m.content
            if (-not $text) { continue }
            $text = ($text -replace '\s+', ' ').Trim()
            if ($text.Length -gt 140) { $text = $text.Substring(0, 140) + '...' }
            $lines += ('- ' + $(if ($role -eq 'user') { 'asked' } else { 'did' }) + ': ' + $text)
        }

        $turns = $start
        # Never drop the leading system message: it is the run's instructions, not
        # history. Trimming from index 0 removed it and left the model with the
        # objective and no rules.
        $firstBody = 0
        if ($msgs.Count -gt 0 -and [string]$msgs[0].role -eq 'system') { $firstBody = 1 }
        $removeCount = $start - $firstBody
        while ($msgs.Count -gt $firstBody -and $removeCount -gt 0) { $msgs.RemoveAt($firstBody); $removeCount-- }
        $Job.trimmed = [int]$Job.trimmed + 1

        $keep = @($lines | Select-Object -Last 8)
        if ($keep.Count) {
            $note = "Earlier in this thread, summarised (oldest first):`n" + ($keep -join "`n")
            try { $msgs.Insert($firstBody, @{ role = 'system'; content = $note }) } catch { }
        }
    }

    # Steps are the visible transcript; cap them so one long-lived routine cannot
    # grow the file without bound either.
    try {
        while ($Job.steps.Count -gt 300) { $Job.steps.RemoveAt(0) }
    } catch { }

    # A routine reopens with the same objective every tick; keeping every copy
    # grows the transcript for nothing. Drop earlier identical user turns,
    # keeping the fresh one appended below.
    for ($i = $msgs.Count - 1; $i -ge 0; $i--) {
        if ([string]$msgs[$i].role -eq 'user' -and [string]$msgs[$i].content -eq $Objective) {
            $msgs.RemoveAt($i)
        }
    }
    $msgs.Add(@{ role = 'user'; content = $Objective })
    $Job.objective = $Objective
    $Job.status = 'queued'
    $Job.step = 0
    $Job.started = 0.0
    $Job.ended = 0.0
    $Job.finishWhy = ''
    $Job.error = ''
    $Job.cancelled = $false
    $Job.pending = $null
    $Job.live = ''
    $Job.liveThink = ''
    $Job.nudges = 0
    $Job.goalExtends = 0
    $Job.verify = @()
    $Job.verifyResult = $null
    $Job.verifyTries = 0
    $Job.secondOpinion = $null
    $Job.repairUsed = $false
    return $true
}

function Get-AgentJob {
    # In memory first. History is not loaded at startup any more (the index is),
    # so a run the operator opens, continues or deletes is read from its own
    # transcript here - one file, not the whole folder.
    param($A, [string]$Id)

    foreach ($j in (To-Array $A.Jobs)) { if ($j.id -eq $Id) { return $j } }

    $path = Get-AgentJobFile $A $Id
    if (-not $path) { return $null }
    $job = ConvertFrom-AgentJobFile $A $path
    if (-not $job) { return $null }
    $A.Jobs.Add($job)
    while ($A.Jobs.Count -gt 200) { $A.Jobs.RemoveAt(0) }
    return $job
}

function Save-AgentJob {
    param($A, $Job)

    # A run the operator deleted must stay deleted. Its own loop can be a few
    # seconds behind (the review or a rewritten answer lands after the run is
    # marked done), and that late save is what made deleted runs reappear.
    if ($Job -and $Job.deleted) { return }

    # A job with no id cannot be named on disk. Writing it anyway made
    # jobs\.json - a transcript every loader has to skip, and one that can
    # shadow the real index.
    if (-not $Job -or -not $Job.id) { return }

    # A save that fails silently leaves a finished run marked "running" on disk
    # for ever - the Library then shows a job that never ends. Every failure goes
    # to jobs\save-errors.log with the reason.
    try {
        $view = Get-AgentJobView $A $Job
        # The same sanitiser Get-AgentJobFile reads with. Writing the raw id here
        # ("routine-games tick.json") left a file no lookup could find.
        $safeId = ($Job.id -replace '[^A-Za-z0-9._-]', '')
        if (-not $safeId) { return }
        $path = Join-Path $A.JobsDir ($safeId + '.json')

        # The transcript goes to disk but not into the API view: it is what makes
        # a run continuable after the server restarts.
        $disk = [ordered]@{}
        foreach ($prop in $view.PSObject.Properties) { $disk[$prop.Name] = $prop.Value }
        # No @() here: To-Array already returns an array, and wrapping it again
        # writes "messages": [[...]] - which the backend rejects with
        # "cannot unmarshal array into ... messages of type openai.Message".
        $disk['messages'] = (To-Array $Job.messages)
        $disk['system'] = [string]$Job.system
        # The schedule name is what ties a run to the routine that owns it. The
        # API view does not carry it, and without it a routine that restarts the
        # server loses its thread and starts a new run per tick again.
        $disk['schedule'] = [string]$Job.schedule
        $disk['crew'] = [string]$Job.crew
        $disk['crewName'] = [string]$Job.crewName

        ConvertTo-Json -InputObject $disk -Depth 12 |
            Set-Content -LiteralPath $path -Encoding utf8 -ErrorAction Stop

        # Keep the summary index in step with the transcript. It is what the run
        # list, the Library and the project picker read, so it must not need a scan.
        try { Set-JobIndexEntry $A $Job } catch { }
    } catch {
        try {
            $errPath = Join-Path $A.Root 'jobs\save-errors.log'
            [System.IO.File]::AppendAllText($errPath, ((Get-Date).ToString('HH:mm:ss') + " " + [string]$Job.id +
                " save failed: " + $_.Exception.Message + "`r`n"))
        } catch { }
    }

    # Keep the live folder bounded: transcripts past the limit move to
    # jobs\archive\ rather than accumulating forever.
    try { [void](Move-OldJobFiles $A) } catch { }

    # A run a proposal started closing the loop: the row gets its outcome and the
    # proposing bot gets one learned line, which is what stops it proposing the
    # same thing again. Guarded by the terminal status so the many saves a run
    # makes cannot repeat it.
    try {
        if ([string]$Job.status -in @('done', 'failed', 'stopped', 'cancelled')) {
            [void](Update-ProposalOutcome -A $A -Job $Job)
        }
    } catch { }
}

function Get-AgentJobFile {
    # Where a run's transcript lives: the live folder first, then archive\.
    param($A, [string]$Id)

    if (-not $Id) { return '' }
    $safe = ($Id -replace '[^A-Za-z0-9._-]', '')
    foreach ($dir in @($A.JobsDir, (Join-Path $A.JobsDir 'archive'))) {
        $p = Join-Path $dir ($safe + '.json')
        if (Test-Path -LiteralPath $p) { return $p }
        # Save-AgentJob used to write the raw id ("routine-games tick.json") while
        # this reader looked for the sanitised one, so a routine run saved and then
        # answered 404 when opened. Accept either name; no separators, no traversal.
        if ($Id -notmatch '[\\/]' -and $Id -ne $safe) {
            $raw = Join-Path $dir ($Id + '.json')
            if (Test-Path -LiteralPath $raw) { return $raw }
        }
    }
    return ''
}
function Remove-AgentJobs {
    # Delete runs: out of the list, out of the library, and the transcript file
    # either into the trash (recoverable) or gone (-Mode purge).
    # A live run is always refused - deleting a file whose loop still owns it is
    # how you get a ghost on disk.
    param($A, $Ids, [ValidateSet('trash', 'purge')][string]$Mode = 'trash')

    $removed = @()
    $refused = @()
    $trashDir = Join-Path (Join-Path $A.Workspace '.trash') 'runs'
    $index = Get-JobIndex $A

    foreach ($raw in (To-Array $Ids)) {
        $id = ([string]$raw).Trim()
        if (-not $id) { continue }

        # A run that is not in memory is still deletable: the index knows it and
        # its transcript is on disk. Refusing those is what left "phantoms" behind.
        $job = $null
        foreach ($j in @($A.Jobs)) { if ([string]$j.id -eq $id) { $job = $j; break } }
        $entry = $null
        if ($index.Contains($id)) { $entry = $index[$id] }
        if (-not $job -and -not $entry) { $refused += "$id (no such run)"; continue }

        $status = $(if ($job) { [string]$job.status } else { [string]$entry.status })
        # "running" in a transcript is not proof of a loop: a server killed with
        # Ctrl+C leaves the last saved status behind, and then the run can never
        # be deleted ("still running", forever). livePid is written by the
        # process that owns the loop, so a different pid - or none - means the
        # run is dead and must be deletable.
        $live = ($job -and $job.livePid -and ([int]$job.livePid -eq $PID))
        if ($status -in @('queued', 'running', 'waiting_approval') -and $live) {
            $refused += "$id (still running)"
            continue
        }

        try { [void]$A.Jobs.Remove($job) } catch { }

        # Tell the run's own loop, if it is still finishing, that this run is gone:
        # without the flag its next Save-AgentJob writes the transcript back.
        if ($job) { try { $job.deleted = $true } catch { } }

        # Transcript: either the live file or the archived copy.
        $file = Get-AgentJobFile $A $id
        if ($file) {
            try {
                if ($Mode -eq 'purge') {
                    Remove-Item -LiteralPath $file -Force -ErrorAction Stop
                } else {
                    if (-not (Test-Path -LiteralPath $trashDir)) { New-Item -ItemType Directory -Path $trashDir -Force | Out-Null }
                    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
                    Move-Item -LiteralPath $file -Destination (Join-Path $trashDir ($stamp + '-' + $id + '.json')) -Force -ErrorAction Stop
                }
            } catch {
                $refused += "$id (transcript could not be removed: $($_.Exception.Message))"
            }
        }

        # Library sidecar: drop the entry for a run that no longer exists.
        try {
            $map = Get-JobLibrary $A
            if ($map.ContainsKey($id)) {
                $map.Remove($id)
                [void](Save-JobLibrary $A $map)
            }
        } catch { }

        # And the run index, or the Library would still list it.
        try { Remove-JobIndexEntry $A @($id) } catch { }

        $removed += $id
    }

    # A run disappearing from the Library with no explanation is unforgivable, so
    # every delete says what it did, when, and to which ids.
    if ($removed.Count -gt 0) {
        try {
            $logPath = Join-Path $A.Root 'jobs\deleted.log'
            [System.IO.File]::AppendAllText($logPath, ((Get-Date).ToString('s') + " " + $Mode + " " +
                $removed.Count + " run(s): " + (($removed | Select-Object -First 12) -join ' ') +
                $(if ($removed.Count -gt 12) { ' ...' } else { '' }) + "`r`n"))
        } catch { }
    }

    return [pscustomobject]@{ removed = [object[]]$removed; refused = [object[]]$refused; mode = $Mode }
}

function Clear-AgentTrash {
    # Empty the trash: everything under workspace\.trash is deleted for real.
    # This is the one destructive action in the app, so it reports what it did.
    param($A)

    $root = Get-TrashRoot $A
    if (-not (Test-Path -LiteralPath $root)) {
        return [pscustomobject]@{ ok = $true; files = 0; bytes = 0; error = '' }
    }

    $files = @(Get-ChildItem -LiteralPath $root -Recurse -File -ErrorAction SilentlyContinue)
    $bytes = 0
    foreach ($f in $files) { $bytes += $f.Length }

    try {
        foreach ($child in @(Get-ChildItem -LiteralPath $root -Force -ErrorAction SilentlyContinue)) {
            Remove-Item -LiteralPath $child.FullName -Recurse -Force -ErrorAction Stop
        }
        return [pscustomobject]@{ ok = $true; files = $files.Count; bytes = [int64]$bytes; error = '' }
    } catch {
        return [pscustomobject]@{ ok = $false; files = $files.Count; bytes = [int64]$bytes; error = $_.Exception.Message }
    }
}



function Get-AgentJobView {
    param($A, $Job)

    return [pscustomobject]@{
        id          = $Job.id
        objective   = $Job.objective
        model       = $Job.model
        engine      = $Job.engine
        host        = $Job.host
        status      = $Job.status
        created     = $Job.created
        started     = $Job.started
        ended       = $Job.ended
        elapsed     = $(if ($Job.started -gt 0) {
                            [math]::Round((($(if ($Job.ended -gt 0) { $Job.ended } else { Now-Unix })) - $Job.started), 1)
                        } else { 0 })
        step        = $Job.step
        maxSteps    = $Job.maxSteps
        maxSeconds  = $Job.maxSeconds
        tokensIn    = $Job.tokensIn
        tokensOut   = $Job.tokensOut
        error       = $Job.error
        finishWhy   = $Job.finishWhy
        live        = $Job.live
        liveThink   = $Job.liveThink
        attachments = (To-Array $Job.attachments)
        autoApprove = [bool]$Job.autoApprove
        autoCount   = [int]$Job.autoCount
        pending     = $Job.pending
        plan        = $Job.plan
        review      = $Job.review
        secondOpinion = $Job.secondOpinion
        secondMode  = [string]$Job.secondMode
        secondModel = [string]$Job.secondModel
        secondEngine = [string]$Job.secondEngine
        tools       = [string]$Job.tools
        repairUsed  = [bool]$Job.repairUsed
        secondError = [string]$Job.secondError
        goal        = [bool]$Job.goal
        nudges      = [int]$Job.nudges
        project     = [string]$Job.project
        privacy     = [string]$Job.privacy
        persona     = [string]$Job.persona
        workDir     = [string]$Job.workDir
        offload     = [bool]$Job.offload
        verifyResult = $Job.verifyResult
        parent      = [string]$Job.parent
        depth       = [int]$Job.depth
        crew        = [string]$Job.crew
        crewName    = [string]$Job.crewName
        toolScope   = [string]$Job.toolScope
        toolGroups  = [string]$Job.toolGroups
        trimmed     = [int]$Job.trimmed
        contextLimit = [int]$Job.contextLimit
        contextUsed = [int]$Job.contextUsed
        steps       = (To-Array $Job.steps)
    }
}

function New-AgentSummaryRow {
    # One row of the run list, from a store row, a transcript summary or a live job.
    param($Id, $Source, $Live)

    $status  = $(if ($Live) { [string]$Live.status } else { [string]$Source.status })
    $started = $(if ($Live) { [double]$Live.started } else { [double]$Source.started })
    $ended   = $(if ($Live) { [double]$Live.ended } else { [double]$Source.ended })
    $objective = $(if ($Live) { [string]$Live.objective } else { [string]$Source.objective })

    return [pscustomobject]@{
        id        = [string]$Id
        objective = (($objective -replace '\s+', ' ').Trim())
        # The routine or trigger that started this run, '' for a person's own. The run
        # list hides these by default: a games tick every five minutes is 288 rows a day
        # and nobody reads them. The row is still there, just not in the way.
        schedule  = $(if ($Live) { [string]$Live.schedule } else { [string]$Source.schedule })
        status    = $status
        model     = $(if ($Live) { [string]$Live.model } else { [string]$Source.model })
        engine    = $(if ($Live) { [string]$Live.engine } else { [string]$Source.engine })
        step      = $(if ($Live) { [int]$Live.step } else { [int]$Source.step })
        # What the run is doing right now. The run list does not need it, but the
        # status strip does: the tool being called and the text arriving is the
        # difference between "running" and "running and here is what it is doing".
        liveText  = $(if ($Live) {
            $lt = (([string]$Live.live) -replace '\s+', ' ').Trim()
            if ($lt.Length -gt 160) { $lt.Substring(0, 160) } else { $lt }
          } else { '' })
        lastTool  = $(if ($Live -and $Live.steps) {
            $tl = @($Live.steps | Where-Object { $_.kind -eq 'tool' })
            if ($tl.Count) { [string]$tl[$tl.Count - 1].tool } else { '' }
          } else { '' })
        maxSteps  = $(if ($Live) { [int]$Live.maxSteps } else { [int]$Source.maxSteps })
        tokensOut = $(if ($Live) { [int]$Live.tokensOut } else { [int]$Source.tokensOut })
        tokensIn  = $(if ($Live) { [int]$Live.tokensIn } else { [int]$Source.tokensIn })
        elapsed   = $(if ($started -gt 0) {
                        [math]::Round((($(if ($ended -gt 0) { $ended } else { Now-Unix })) - $started), 1)
                    } else { 0 })
        pending   = $(if ($Live) { $Live.pending } else { $null })
        autoApprove = $(if ($Live) { [bool]$Live.autoApprove } else { $false })
        autoCount = $(if ($Live) { [int]$Live.autoCount } else { 0 })
        parent    = $(if ($Live) { [string]$Live.parent } else { '' })
        depth     = $(if ($Live) { [int]$Live.depth } else { 0 })
        crew      = $(if ($Live) { [string]$Live.crew } else { [string]$Source.crew })
        crewName  = $(if ($Live) { [string]$Live.crewName } else { [string]$Source.crewName })
        project   = $(if ($Live) { [string]$Live.project } else { [string]$Source.project })
        workDir   = $(if ($Live) { [string]$Live.workDir } else { [string]$Source.workDir })
        created   = $(if ($Live) { [double]$Live.created } else { [double]$Source.created })
        finishWhy = $(if ($Live) { [string]$Live.finishWhy } else { [string]$Source.finishWhy })
        secondModel = $(if ($Live) { [string]$Live.secondModel } else { [string]$Source.secondModel })
        verdict   = $(if ($Live) { $(if ($Live.secondOpinion) { [string]$Live.secondOpinion.verdict } else { '' }) } else { [string]$Source.verdict })
        review    = $(if ($Live) { $(if ($Live.review) { [string]$Live.review.verdict } else { '' }) } else { [string]$Source.review })
        # No `steps` here on purpose: this object is serialised for every job on
        # every poll and every SSE tick; the transcript is fetched per run.
    }
}

function Get-AgentSummary {
    # The run list. A query, not a folder of transcripts: filters and the limit are
    # applied by SQLite, so asking for "beer, project research-test, last 50" reads
    # 50 rows instead of every file. Live runs are overlaid on top because they can
    # be newer than their last saved row.
    param($A, [string]$Project = '', [string]$Status = '', [string]$Search = '', [int]$Limit = 500)

    if (-not $A) { return $null }

    $live = @{}
    foreach ($j in (To-Array $A.Jobs)) { if ($j.id) { $live[[string]$j.id] = $j } }

    $rows = @()
    if (Get-SqliteExe $A) {
        $where = @()
        if ($Project) { $where += ('project = ' + (ConvertTo-SqlText $Project)) }
        if ($Status)  { $where += ('status = ' + (ConvertTo-SqlText $Status)) }
        if ($Search) {
            $like = ConvertTo-SqlText ('%' + $Search + '%')
            $where += ('(objective LIKE ' + $like + ' OR id LIKE ' + $like + ' OR project LIKE ' + $like + ' OR model LIKE ' + $like + ' OR workDir LIKE ' + $like + ')')
        }
        $sql = 'SELECT id, objective, project, schedule, workDir, status, model, engine, created, started, ended, step, maxSteps, tokensIn, tokensOut, finishWhy, secondModel, verdict, review FROM runs'
        if ($where.Count) { $sql += ' WHERE ' + ($where -join ' AND ') }
        # Newest first for the LIMIT, then reversed so the API keeps its old
        # oldest-first contract (the UI reverses it for display).
        if ($Limit -gt 0) { $sql += (' ORDER BY created DESC LIMIT ' + [int]$Limit) } else { $sql += ' ORDER BY created ASC' }
        $rows = @(Invoke-Sqlite $A $sql -Json)
    } else {
        $index = Get-JobIndexFromTranscripts $A
        foreach ($k in @($index.Keys)) { $rows += $index[$k] }
        $rows = @($rows | Sort-Object -Property created)
    }

    $jobs = @()
    $seen = @{}
    foreach ($r in $rows) {
        $id = [string]$r.id
        if (-not $id) { continue }
        $seen[$id] = $true
        $jobs += New-AgentSummaryRow $id $r $(if ($live.ContainsKey($id)) { $live[$id] } else { $null })
    }

    # A run that started a second ago may have no row yet; and the fallback path
    # filters in PowerShell.
    foreach ($k in @($live.Keys)) {
        if ($seen.ContainsKey($k)) { continue }
        $j = $live[$k]
        if ($Project -and [string]$j.project -ne $Project) { continue }
        if ($Status -and [string]$j.status -ne $Status) { continue }
        if ($Search) {
            $hay = ([string]$j.objective + ' ' + [string]$j.id + ' ' + [string]$j.project + ' ' + [string]$j.model).ToLowerInvariant()
            if (-not $hay.Contains($Search.ToLowerInvariant())) { continue }
        }
        $jobs += New-AgentSummaryRow $k $j $j
    }

    if (-not (Get-SqliteExe $A) -and ($Project -or $Status -or $Search)) {
        $jobs = @($jobs | Where-Object {
            (-not $Project -or $_.project -eq $Project) -and
            (-not $Status -or $_.status -eq $Status) -and
            (-not $Search -or (((([string]$_.objective + ' ' + [string]$_.id).ToLowerInvariant()).Contains($Search.ToLowerInvariant()))))
        })
    }

    $jobs = @($jobs | Sort-Object -Property created)
    if ($Limit -gt 0 -and $jobs.Count -gt $Limit) { $jobs = @($jobs[($jobs.Count - $Limit)..($jobs.Count - 1)]) }

    return [pscustomobject]@{
        workspace = $A.Workspace
        jobs      = $jobs
        count     = $jobs.Count
        lastError = $A.LastError
    }
}