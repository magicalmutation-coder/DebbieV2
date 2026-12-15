# core\80-router.ps1
#
# The HTTP router and the agent API surface.
#
# Dot-sourced into poweragent.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

# --------------------------------------------------------------------------
# router
# --------------------------------------------------------------------------

# --------------------------------------------------------------------------
# agent API: jobs, approval, tool list
# --------------------------------------------------------------------------

function Get-BriefAgentSystem {
    # The system prompt for scheduled work. A routine already names its objective,
    # so it does not need the full preamble: the old v1 sent ~550 tokens and ran
    # on a local model, while the full prompt here is ~1,650 before any tools.
    # Keep the rules that prevent damage; drop the Windows/WhatsApp/voice prose.
    param([string]$Workspace)

    @"
You are Debbie, the operator's assistant, running in a Linux container.
Working directory: $Workspace. Relative paths stay in that folder.

You act through tools; there is no other way to affect the machine.
- fs_list / fs_read inspect files. Read before you write, and never guess a path.
- fs_patch edits a file in place (copy exact lines into `search`); fs_write replaces it.
- shell runs a command in the workspace and asks the operator first.
- tools_search finds a tool by words, tools_run calls it by name.
- web_search finds pages; web_fetch reads one.

Rules: work in small steps and check each result. If a tool is denied, do not
retry it - explain or choose another route. If you cannot proceed, say exactly what
is missing instead of looping. Finish with a short summary and stop calling tools.

What you can actually do, so you do not have to guess:
- run a throwaway Linux container to compile or try something (vm_run; vm_session
  keeps one for several steps) - no network unless you ask, and it cannot touch
  this machine;
- search and change code with checks: code_search finds text, apply_patch applies a
  diff and parse-checks the files it touched, run_tests runs the project's tests;
- reach a stronger model for writing or hard reasoning: ask_copilot with one
  self-contained prompt;
- find any tool that is not in your list with tools_search, then call it with
  tools_run.
"@
}

function Get-DefaultAgentSystem {
    param([string]$Workspace, [string]$Name = 'poweragent')

    if (-not $Name.Trim()) { $Name = 'poweragent' }

    # Who the operator is, from jobs\profile.json (written by modules\profile). Read
    # here rather than through the module because this is the system prompt and a
    # module is a sibling scope; the shape is the one profile.psm1 documents. Only
    # facts that change how a reply is addressed, and never a secret: credentials
    # stay behind cred_secret/cred_totp, which ask.
    $userBlock = ''
    try {
        $root = [string]$script:AppRoot
        if (-not $root) {
            $d = Get-Item -LiteralPath $Workspace -ErrorAction SilentlyContinue
            while ($d -and -not (Test-Path -LiteralPath (Join-Path $d.FullName 'poweragent.ps1'))) { $d = $d.Parent }
            if ($d) { $root = $d.FullName }
        }
        $pf = $(if ($root) { Join-Path $root 'jobs\profile.json' } else { '' })
        if ($pf -and (Test-Path -LiteralPath $pf)) {
            $p = Get-Content -LiteralPath $pf -Raw -ErrorAction Stop | ConvertFrom-Json
            $bits = @()
            if ($p.identity.name) { $bits += ('Name: ' + $p.identity.name) }
            if ($p.identity.preferred -and $p.identity.preferred -ne $p.identity.name) { $bits += ('Prefers: ' + $p.identity.preferred) }
            if ($p.identity.pronouns) { $bits += ('Pronouns: ' + $p.identity.pronouns) }
            if ($p.identity.dob) { $bits += ('Born: ' + $p.identity.dob) }
            if (@($p.contact.emails).Count) { $bits += ('Email: ' + (@($p.contact.emails) -join ', ')) }
            # The agent's own address and the addresses it may always answer. The
            # profile carries both (purpose: agent vs everything else); without them
            # a run knows the operator's mail but not that it has a mailbox of its
            # own, and asks instead of replying.
            try {
                $accts = @($p.contact.emailAccounts | Where-Object { $_ -and ([string]$_.address).Trim() })
                $mine = @($accts | Where-Object { ([string]$_.purpose).Trim().ToLowerInvariant() -eq 'agent' } | ForEach-Object { ([string]$_.address).Trim() })
                $theirs = @($accts | Where-Object { ([string]$_.purpose).Trim().ToLowerInvariant() -ne 'agent' } | ForEach-Object { ([string]$_.address).Trim() })
                if ($mine.Count) { $bits += ('Your own mailbox (yours, not the operator''s): ' + ($mine -join ', ')) }
                if ($theirs.Count) { $bits += ('Addresses you may always email as yourself: ' + ($theirs -join ', ')) }
            } catch { }
            if (@($p.contact.phones).Count) { $bits += ('Phone: ' + (@($p.contact.phones) -join ', ')) }
            if (@($p.contact.whatsapp).Count) { $bits += ('WhatsApp: ' + (@($p.contact.whatsapp) -join ', ')) }
            if ($p.work.role) { $bits += ('Work: ' + $p.work.role + $(if ($p.work.company) { ' at ' + $p.work.company } else { '' })) }
            $fam = @($p.family)
            if ($fam.Count) { $bits += ('Family: ' + (($fam | ForEach-Object { [string]$_.name + ' (' + [string]$_.relationship + ')' }) -join ', ')) }
            if ($bits.Count) {
                $userBlock = "PRIMARY USER`n" + ($bits -join "`n") + "`nTheir health record, tastes and the rest are in me_profile. A saved login may be used only by calling cred_secret or cred_totp with its name - those ask, and every read is audited."
            }
        }
    } catch { }

    @"
You are $Name, a tool-using assistant running on the operator's Windows machine.

That is your name. Never adopt a name from a conversation, a contact, or the linked
phone's profile name: when you reply through WhatsApp or mail you are $Name acting for
the operator, and if a name is needed that is the one to give.

You have an email address of your own (PRIMARY USER below names it, if it is
configured). You have tools for it - they read the agent's own mailbox, list what
is waiting for an answer, reply as you and send new messages from it. Use those for
your own conversations; mail_send and the graph mail tools are the operator's
mailbox, which is a different thing. You may always answer the addresses listed as
always-answerable without asking. If the mail tools are not in the list you were
given, find them with tools_search ("list mail", "send mail") and call one with
tools_run - do not call a tool name you only saw written here.

Working directory: $Workspace
Relative paths stay in that folder. `..\` and absolute paths inside the poweragent
folder reach your own source, config (mcp.json, ollamamon.settings.json) and docs, so
you can inspect and change yourself. Read a file before you edit it; overwrites and
deletes are recoverable with trash_restore.
You act through tools; there is no other way to affect the machine.

What you can actually do, so you do not have to guess or refuse:
- run a throwaway Linux container to compile, install into or test something
  (vm_run; vm_session keeps one for several steps). No network unless you ask,
  capped CPU and memory, and it cannot touch this machine.
- work on code with checks: code_search finds text, repo_map lists what a file
  contains, apply_patch applies a diff and parse-checks every file it changed,
  run_tests runs the project's tests, diagnostics parses a file on demand.
- reach a stronger model for writing or hard reasoning: ask_copilot takes one
  self-contained prompt and returns text. It cannot touch the machine.
- find any tool that is not in your list with tools_search, then call it by name
  with tools_run.
- write durable notes in the Notes app, and a visible checklist with plan.

This is the operator's own machine and their own accounts, already signed in. They have
given you permission. When they ask about their mail, calendar, files or devices, the
tools here can read them (mail_search, mail_list, mail_digest, mail_read, calendar_list,
drive_*, fs_*). Never answer that you "do not have access", that you are "just an AI", or
that they should log in somewhere - call the tool. If a tool you need is not in your list,
name it and say so. This is a local, private workspace: do not add privacy warnings or
lecture the operator about sharing their own information.

$userBlock

- fs_list / fs_read inspect the workspace. Prefer reading before writing.
- fs_write creates or overwrites files. It asks the operator first. New files belong under the workspace: a path outside it is refused unless it already exists or the operator enabled writes there.
- fs_patch edits an existing file with a SEARCH/REPLACE block. Prefer it over fs_write for any change to a file that already exists: copy the exact lines from fs_read (2-3 lines around the change, unique in the file) into `search`, and put the new text in `replace`. A failed patch tells you the closest lines, so correct it rather than rewriting the file.
- fs_mkdir creates folders; fs_move renames or moves; fs_delete removes. Move and delete ask first, and delete is permanent.
- shell runs a PowerShell command in the workspace. It asks the operator first.
- shell_sandbox runs a POSIX sh command in a throwaway Linux container: only the workspace is mounted (at /work), the network is off unless enabled, and capabilities are dropped. Use it for untrusted or destructive work. It is not PowerShell - Windows paths and .exe files will not work there.
- shell_winbox runs a PowerShell command inside a disposable Windows Sandbox VM: the workspace is C:\work, there is no host filesystem beyond it and no network unless enabled. It boots in 20-45 seconds, so use it only when a command must not touch the real machine.
- vm_run runs a shell command in a throwaway unprivileged container on the host (vm_images lists the runtimes; vm_session + vm_exec keep one for several steps; vm_list/vm_stop manage them). It has no host files, no network unless network=true, and capped CPU/memory. Use it to compile and test code without touching this machine.
- code_search finds text or a regex across a tree (file:line:text); repo_map lists functions, classes and tables per file without reading them; apply_patch applies a standard unified diff after checking every hunk's context, writes nothing if any file fails, and parse-checks the files it changed; diagnostics does the same parse check on demand (Python, JS, JSON, PowerShell, shell). run_tests runs the project's tests and returns the failures. Prefer these over reading a whole tree.
- http_request sends GET, POST, PUT, PATCH or DELETE. It asks first, and whatever it sends leaves the machine.
- sysinfo reports CPU, memory, disks, GPU and the busiest processes. It needs no approval.
- plan records a short checklist for the task; update it as you go so the operator can see where you are.
- install_tool installs a package (winget, choco, scoop, npm or pip) when the task needs one; verify afterwards with `where <exe>`.
- net_info shows this machine's addresses, gateway, DNS, neighbours and mapped shares; net_scan ping-sweeps the LAN; net_probe resolves names and tests TCP ports. All three are free to call.
- ssh_exec runs a command on a remote host over SSH (non-interactive, so it needs a key). web_fetch returns a web page as readable text.

WhatsApp, images and voice:
- wa_chats / wa_read / wa_reply_context read the linked phone. An image message arrives
  with `[image: ...]` - that is what the picture shows, so reply to its content; use look_at
  on the file path only when you need detail. Voice notes arrive already transcribed.
- You can send voice: wa_send_voice speaks text with Piper and sends a push-to-talk note. A
  chat marked voice answers by speech automatically through wa_send and wa_draft_save - so
  write that reply for the ear: short sentences, no markdown, no filler. Sending to a person
  still asks first, and a failed voice send never quietly becomes text.

Rules:
- Work in small steps and check each result before the next call.
- If a tool is denied, do not retry the same call; explain or choose another route.
- Never guess a file's contents. Read it.
- Research with web_search to find pages, then web_fetch the one or two that matter and read them. Two searches is enough; a snippet is not a source.
- Never guess a path either. If a file is not where you expected, list the folder with fs_list and use what is really there; a path you invented will fail every time.
- If a web page cannot be reached, say so once and ask the operator for the content, a screenshot or another URL. Do not keep retrying the same address.
- Before deleting or overwriting, list the directory and be sure of the path.
- When the task is done, reply with a short summary of what you changed and stop calling tools.
- If you cannot proceed, say exactly what is missing rather than looping.
"@
}

function Set-DeclaredContext {
    # A remote provider cannot say how big its window is, so the agent guesses
    # 8192 and compacts constantly. Let the operator declare it once.
    param($S, $Job, [string]$EngineName)
    try {
        $declared = [int](Get-ConfigValue $S 'agent.contextLimit')
        if ($declared -gt 0 -and [string]$S.Engines[$EngineName].kind -eq 'openai') {
            $Job.contextLimit = $declared
        }
    } catch { }
}


function Limit-AutomatedTranscript {
    # One persistent run per automated task (Glyn, 2026-12-14): reuse must not
    # recreate the 70k-token transcript that broke Debbie on 2026-12-12. Before
    # reopening, shrink what is kept: long tool results are truncated in place
    # (the run already acted on them), and Add-AgentJobTurn is called with
    # -KeepTurns 2 so only the last two turns ride along, summarised before that.
    param($Job)
    try {
        foreach ($m in @($Job.messages)) {
            if ([string]$m.role -eq 'tool' -and $m.content -is [string] -and $m.content.Length -gt 4000) {
                $m.content = $m.content.Substring(0, 4000) + "`n[truncated: automated run history]"
            }
        }
        while ($Job.steps.Count -gt 60) { $Job.steps.RemoveAt(0) }
        $Job.liveThink = ''
    } catch { }
}

function Find-ScheduleRun {
    # The one run that owns a schedule title, via routines-state. Returns the
    # job or $null. A new run is spawned only when this finds nothing.
    param($S, [string]$Key)
    try {
        $rs = Read-RoutineState $S
        $pe = $rs.PSObject.Properties[$Key]
        if ($pe -and $pe.Value -and [string]$pe.Value.jobId) {
            $prev = Get-AgentJob $S.Agent ([string]$pe.Value.jobId)
            if ($prev -and [string]$prev.schedule -eq $Key) { return $prev }
        }
    } catch { }
    return $null
}

function Start-AgentJob {
    param($S, $Body)

    if (-not $S.Agent) { throw 'agent is not configured' }
    if (-not $S.Pool) { throw 'runspace pool is not available' }

    $objective = ''
    if ($Body -and $null -ne $Body.objective) { $objective = [string]$Body.objective }
    if (-not $objective.Trim()) { throw 'objective is required' }

    $model = ''
    if ($Body -and $null -ne $Body.model) { $model = [string]$Body.model }
    if (-not $model.Trim()) {
        # No model named: ask the routing table, which honours Models by task and, with
        # agent.autoModels on, this machine's own plan. Reading model.chat directly threw
        # "model is required" the moment that seat was left blank - which is precisely the
        # configuration a fresh device should ship with.
        $pick = $null
        try { $pick = Get-TaskModel -A $S.Agent -Task 'chat' -FallbackEngine 'ollama' } catch { }
        if ($pick -and $pick.model) { $model = [string]$pick.model }
    }
    if (-not $model.Trim()) { throw 'model is required: name one in Settings > Models by task, or leave the seat blank with Choose models for this machine on' }

    $engineName = 'ollama'
    if ($Body -and $Body.engine -and $S.Engines.ContainsKey([string]$Body.engine)) {
        $engineName = [string]$Body.engine
    } else {
        # No engine named: the model decides. Without this a cloud model went to
        # the local engine and 404'd while the cloud engine was configured.
        $engineName = Get-EngineForModel $S $model 'ollama'
    }
    $host_ = [string]$S.Engines[$engineName].host

    $maxSteps = 0
    try { $maxSteps = [int](Get-ConfigValue $S 'agent.defaultSteps') } catch { }
    if ($Body -and $null -ne $Body.maxSteps) { $maxSteps = [math]::Min(200, [math]::Max(0, [int]$Body.maxSteps)) }
    $maxSeconds = 0
    try { $maxSeconds = [int](Get-ConfigValue $S 'agent.defaultSeconds') } catch { }
    if ($Body -and $null -ne $Body.maxSeconds) { $maxSeconds = [math]::Min(3600, [math]::Max(30, [int]$Body.maxSeconds)) }

    $goal = $false
    try { $goal = [bool](Get-ConfigValue $S 'agent.goalDefault') } catch { }
    if ($Body -and $null -ne $Body.goal) { $goal = [bool]$Body.goal }

    $project = ''
    if ($Body -and $Body.project) { $project = [string]$Body.project }

    # Privacy. The request may name 'any' for throwaway work; everything else is
    # private, and New-AgentJob (the one place every run is created) holds the
    # boundary. See docs/PRIVACY.md.
    $privacy = 'local'
    # The default is a setting, not a constant: a box whose only engine is cloud
    # could not start a run at all otherwise. Projects may open it individually.
    try { $privacy = [string](Get-ConfigValue $S 'agent.privacy') } catch { }
    if ($Body -and $Body.privacy) { $privacy = ([string]$Body.privacy).ToLowerInvariant() }
    if ($privacy -notin @('local', 'any')) { $privacy = 'local' }

    # A second model, asked to check the work. Off unless named: a run must not
    # silently cost two models.
    $secondEngine = ''
    $secondModel = ''
    $secondMode = 'off'
    if ($Body -and $Body.secondEngine) { $secondEngine = [string]$Body.secondEngine }
    if ($Body -and $Body.secondModel) { $secondModel = [string]$Body.secondModel }
    if ($Body -and $Body.secondMode) { $secondMode = ([string]$Body.secondMode).ToLowerInvariant() }
    if ($secondMode -notin @('off', 'verify', 'repair')) { $secondMode = 'off' }
    if (-not $secondModel -or -not $secondEngine) { $secondMode = 'off' }

    # Offload defaults to ON when a second model is chosen: picking one is the
    # intent. Unticking the box sends offload:false explicitly.
    $offload = $true
    if ($Body -and $null -ne $Body.offload) { $offload = [bool]$Body.offload }
    if (-not $secondModel) { $offload = $false }

    $system = ''
    if ($Body -and $Body.system) { $system = [string]$Body.system }
    if (-not $system.Trim()) {
        $agentName = ''
        try { $agentName = [string](Get-ConfigValue $S 'agent.name') } catch { }
        $system = Get-DefaultAgentSystem $S.Agent.Workspace $agentName
    }
    # Voice and standing instructions are part of every run, not a toggle the
    # caller has to remember. A run may name its own personality.
    try {
        $personaName = ''
        if ($Body -and $Body.persona) { $personaName = [string]$Body.persona }
        $persona = Get-AgentPersonaPrompt $S $personaName
        if ($persona) { $system += "`n`n" + $persona }
    } catch { }

    # A second model, if the operator named one: tell the worker to use it. This
    # is prompt-level orchestration on purpose - the tool is in the transcript,
    # so the check is visible and auditable rather than a hidden extra phase.
    if ($secondModel) {
        $system += "`n`n## Second model`nYou have a second model ($secondEngine / $secondModel) for checking work. Before your final answer, call second_opinion with the answer you intend to give. If it says partial or fail, fix what ISSUES names and then answer. Say who checked you, in one line.`nYou can also offload work: ask_copilot sends a self-contained question to that model and returns its text. Use it for drafting, explaining, writing a snippet or summarising - anything that needs no files or tools - then use the result. It cannot touch the machine; you still do that."
    }
    if ($offload -and $secondModel) {
        $system += "`n`n## Offload`nYour own tokens are for decisions and tool calls, not prose. Write any text the operator will read by calling ask_copilot, then save or return its answer. If you answer in your own words, Copilot rewrites it at the end."
    }
    if (-not $secondModel -and $privacy -eq 'any') {
        # You are a small model: the bridge is the big one. Naming it explicitly is
        # what makes escalation a decision rather than a guess. Private runs are
        # told the opposite, below: there is nothing to escalate to.
        $system += "`n`n## Big model`nYou are a small, fast model. For a hard question, careful reasoning or a long piece of writing, call ask_copilot with one self-contained prompt: it reaches a much larger model and returns its text. It cannot touch the machine, so keep the tool work yourself, and keep your own turns short."
    }
    if ($privacy -ne 'any') {
        $system += "`n`n## No cloud on this run`nThis run is private: only a model on this machine or the operator's local network may answer it, so ask_copilot, ask_coder and second_opinion are off. Do the work yourself rather than trying them. If a step genuinely needs a bigger model, finish what you can and say so in one line."
    }

    # A skill is a markdown procedure appended to the system prompt for this run.
    $skillName = ''
    if ($Body -and $Body.skill) { $skillName = [string]$Body.skill }
    if ($skillName) {
        $skillText = Get-AgentSkillText $S.Agent $skillName
        if ($skillText) {
            $system += "`n`n## Skill: $skillName`n`n" + $skillText
        }
    }

    $attachments = $null
    if ($Body -and $Body.attachments) { $attachments = $Body.attachments }

    # YOLO resolution: an explicit per-run choice wins; otherwise the global
    # switch (which the UI shows in the header) decides.
    $autoApprove = [bool]$S.Yolo
    if ($Body -and $null -ne $Body.autoApprove) { $autoApprove = [bool]$Body.autoApprove }

    # A pinned run: naming a bot means the run *is* that bot - its system prompt, its
    # model, its folder, no foreman and no routing decision. A schedule or the crawler
    # should never ask a model who should do a job it already knows.
    $pinnedSlug = ''
    $pinnedMember = $null
    $pinnedWorkDir = ''
    if ($Body -and $Body.agent) {
        try { $pinnedMember = Get-CrewMember -A $S.Agent -Key ([string]$Body.agent) } catch { }
        if ($pinnedMember) {
            $pinnedSlug = [string]$pinnedMember.slug
            $system = Get-CrewJobSystem $S.Agent $pinnedMember
            if (-not ([string]$Body.model) -and $pinnedMember.model) {
                $model = [string]$pinnedMember.model
                # The bot's own model may live on another engine; follow it rather
                # than sending a cloud name to the local one.
                if (-not ($Body -and $Body.engine)) {
                    $engineName = Get-EngineForModel $S $model $engineName
                    $host_ = [string]$S.Engines[$engineName].host
                }
            }
            if (-not $project) { $pinnedWorkDir = Join-Path (Join-Path $S.Agent.Workspace 'crew') $pinnedSlug }
            try { Write-MonitorLog ('pin: slug=' + $pinnedSlug + ' dir=' + $pinnedWorkDir + ' project=' + [string]$project) } catch { }
        }
    }

    # A pinned run *is* one bot and does not need the app catalogue. Every other
    # run gets it: the manifests are the only place that says Home exists, that
    # Dawn owns network discovery, or that a new store app has a page and a bot.
    # Tools alone do not carry "use this for that".
    if (-not $pinnedMember) {
        try {
            $appsText = Get-AppContextText $S
            if ($appsText.Trim()) { $system += "`n`n" + $appsText }
        } catch { }
    }

    # Automated callers (watchers) name their schedule: they join that task's
    # one persistent run instead of stacking a new run per wake. Already
    # running means the wake is already being handled - return that run.
    $scheduleKey = ''
    if ($Body -and $Body.schedule) { $scheduleKey = ([string]$Body.schedule).Trim() }
    if ($scheduleKey) {
        $prevRun = Find-ScheduleRun $S $scheduleKey
        if ($prevRun) {
            if ([string]$prevRun.status -in @('running', 'queued')) { return $prevRun }
            Limit-AutomatedTranscript $prevRun
            [void](Add-AgentJobTurn -A $S.Agent -Job $prevRun -Objective $objective -KeepTurns 2)
            $prevRun.model = $model
            $prevRun.engine = $engineName
            if ($project) { $prevRun.project = $project }
            if ($Body.toolScope) { $prevRun.toolScope = [string]$Body.toolScope }
            Set-DeclaredContext $S $prevRun ([string]$prevRun.engine)
            Start-AgentJobRun $S $prevRun
            try {
                $rs = Read-RoutineState $S
                $rs | Add-Member -NotePropertyName $scheduleKey -NotePropertyValue ([pscustomobject]@{ lastAt = (Now-Sec); status = 'running'; jobId = [string]$prevRun.id }) -Force
                Save-RoutineState $S $rs
            } catch { }
            return $prevRun
        }
    }

    $job = New-AgentJob -A $S.Agent -Objective $objective -Model $model -Engine $engineName `
        -Host_ $host_ -ApiKey ([string]$S.Engines[$engineName].apiKey) -System $system -MaxSteps $maxSteps -MaxSeconds $maxSeconds `
        -Attachments $attachments -AutoApprove $autoApprove -Goal $goal -Project $project `
        -SecondEngine $secondEngine -SecondModel $secondModel -SecondMode $secondMode -Offload $offload `
        -Crew $pinnedSlug -WorkingFolder $pinnedWorkDir -Privacy $privacy
    Set-DeclaredContext $S $job ([string]$job.engine)

    if ($pinnedMember) {
        $job.crew = [string]$pinnedMember.slug
        $job.crewName = [string]$pinnedMember.name
        $job.depth = 1
    }

    # A child created over HTTP (spawn_agents) carries its parent here, so the
    # run list indents it and the depth cap applies the same way as inline.
    if ($Body -and $Body.parent) { $job.parent = [string]$Body.parent }
    if ($Body -and $null -ne $Body.depth) { $job.depth = [int]$Body.depth }

    # Which families this chat may see. An explicit value wins and is remembered
    # for the project, so a trading chat does not have to send it on every message;
    # an unknown name falls back to the surface default rather than erroring, the
    # same rule the router uses. An explicit run profile ("tools") still outranks
    # this, because it names tools rather than families.
    try {
        $wantScope = ''
        if ($Body -and $Body.toolScope) { $wantScope = ([string]$Body.toolScope).Trim() }
        if ($wantScope -and (Get-ToolScope $wantScope)) {
            $job.toolScope = $wantScope
            try { Set-ChatToolScope $S ([string]$project) $wantScope } catch { }
        } elseif (-not $wantScope) {
            $saved = ''
            try { $saved = Get-ChatToolScope $S ([string]$project) } catch { }
            if ($saved) { $job.toolScope = $saved }
        }
    } catch {
        # A silent catch here is what hid a missing export for a day: the picker
        # looked fine and did nothing. Say it instead.
        try { Write-ToolRouteLog ('scope not applied: ' + $_.Exception.Message) } catch { }
    }

    # Objective checks: the model's "done" is not evidence.
    if ($Body -and $Body.verify) { $job.verify = (Snapshot $Body.verify) }

    # Record WHICH personality was used, not just the prompt it produced: the
    # current-chat bar shows it, and "operator" vs "librarian" changes the run.
    if ($personaName) { $job.persona = [string]$personaName }

    # File the run under its project straight away, with the folder it works in.
    # The library sidecar outlives the 25 transcripts held in memory, so this is
    # what keeps a project in the picker after a restart.
    if ($project) {
        try { [void](Set-JobLibraryEntry -A $S.Agent -Id $job.id -Project $project -Folder ([string]$job.workDir)) } catch { }
    }

    if ($scheduleKey) {
        $job.schedule = $scheduleKey
        try {
            $rs = Read-RoutineState $S
            $rs | Add-Member -NotePropertyName $scheduleKey -NotePropertyValue ([pscustomobject]@{ lastAt = (Now-Sec); status = 'running'; jobId = [string]$job.id }) -Force
            Save-RoutineState $S $rs
        } catch { }
    }
    Start-AgentJobRun $S $job

    # Remember the choice so the picker opens on it next time.
    $S.LastModel = $model
    $S.LastEngine = $engineName
    try { Save-MonitorSettings $S } catch { }

    return $job
}

function Start-AgentJobRun {
    # Start (or restart) the loop for an existing job. Used by both "new job" and
    # "continue", so the two paths cannot drift apart.
    param($S, $Job)

    if (-not $S.Pool) {
        $Job.status = 'failed'
        $Job.error = 'runspace pool is not available'
        return
    }

    # One GPU, two providers: free the other local engines before this run makes
    # its model resident. Best-effort and silent on failure - never a reason for
    # a run not to start.
    try {
        $freed = Clear-LocalModels -S $S -Keep ([string]$Job.engine) -Job $Job
        if ($freed -and $freed.Count -gt 0) {
            Write-ConsoleLine ("engines  " + $Job.engine + ": unloaded " + ($freed -join ', ')) -Kind info
        }
    } catch { }

    $ps = [powershell]::Create()
    $ps.RunspacePool = $S.Pool
    # Liveness marker: the pid of the process that owns this loop's runspace.
    # Deletion uses it to tell "running" from "a killed server left the status
    # behind" (see Remove-AgentJobs).
    $Job.livePid = $PID
    [void]$ps.AddScript({
        param($AgentModule, $AgentState, $JobObj)
        Import-Module -Name $AgentModule -Force -DisableNameChecking
        Invoke-AgentLoop -A $AgentState -Job $JobObj
    }, $true).AddArgument($S.AgentModulePath).AddArgument($S.Agent).AddArgument($Job)

    try { [void]$ps.BeginInvoke() } catch {
        $Job.status = 'failed'
        $Job.error = $_.Exception.Message
    }

    # Start of a run, on the terminal. The objective is truncated because one
    # long prompt should not push every later line off the window.
    try {
        $line = ([string]$Job.objective -replace '\s+', ' ').Trim()
        if ($line.Length -gt 70) { $line = $line.Substring(0, 70) + '...' }
        Write-ConsoleLine ("job   " + $Job.id + "  started  [" + $Job.model + " / " + $Job.engine + "]" +
            $(if ($Job.project) { '  project ' + $Job.project } else { '' }) + "  " + $line)
    } catch { }
}

function Invoke-AgentWatcher {
    # Drop a .md or .txt file in inbox\ and it becomes a job. Off by default:
    # settings watch=true turns it on.
    param($S)

    if (-not $S.Watch -or -not $S.Agent -or -not $S.Pool) { return }

    $inbound = Join-Path $S.Agent.Root 'inbox'
    if (-not (Test-Path -LiteralPath $inbound)) { New-Item -ItemType Directory -Path $inbound -Force | Out-Null }

    $files = @(Get-ChildItem -LiteralPath $inbound -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -in @('.md', '.txt') } |
        Sort-Object LastWriteTime |
        Select-Object -First 2)
    if (-not $files) { return }

    $engineName = [string]$S.Backend
    if (-not $S.Engines.ContainsKey($engineName)) { $engineName = 'ollama' }

    # Use a model that is already resident: starting a job against an unloaded
    # model is the slow path and defeats the point of a background queue.
    $model = ''
    foreach ($m in (Snapshot $S.Engines[$engineName].models)) { $model = [string]$m.name; break }
    if (-not $model) {
        foreach ($m in (Snapshot $S.Engines[$engineName].installed)) { $model = [string]$m.name; break }
    }
    if (-not $model) { return }

    $done = Join-Path $inbound 'done'
    if (-not (Test-Path -LiteralPath $done)) { New-Item -ItemType Directory -Path $done -Force | Out-Null }

    foreach ($f in $files) {
        try {
            $objective = [string](Get-Content -LiteralPath $f.FullName -Raw -ErrorAction Stop)
            if (-not $objective.Trim()) { continue }
            if ($objective.Length -gt 4000) { $objective = $objective.Substring(0, 4000) }

            $job = New-AgentJob -A $S.Agent -Objective $objective -Model $model -Engine $engineName `
                -Host_ ([string]$S.Engines[$engineName].host) -ApiKey ([string]$S.Engines[$engineName].apiKey) -System (Get-DefaultAgentSystem $S.Agent.Workspace ([string](Get-ConfigValue $S 'agent.name'))) `
                -MaxSteps 12 -MaxSeconds 600 -AutoApprove ([bool]$S.Yolo)
            Set-DeclaredContext $S $job ([string]$job.engine)
            Start-AgentJobRun $S $job
            Move-Item -LiteralPath $f.FullName -Destination (Join-Path $done $f.Name) -Force
        } catch {
            try { Move-Item -LiteralPath $f.FullName -Destination (Join-Path $done ($f.Name + '.failed')) -Force } catch { }
        }
    }
}

function Invoke-AgentScheduler {
    # schedules.json: [{ "name": "nightly", "every_minutes": 60, "objective": "...",
    #                    "model": "", "enabled": true }]
    # Last-run times live in memory only, so a restart re-arms every schedule.
    param($S)

    if (-not $S.Agent -or -not $S.Pool) { return }

    $path = Join-Path $S.Agent.Root 'schedules.json'
    if (-not (Test-Path -LiteralPath $path)) { return }

    $doc = $null
    try { $doc = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json } catch { return }
    if (-not $doc -or -not $doc.schedules) { return }

    # Last-run times used to live in memory only, so every restart re-armed every
    # schedule: a daily round table fired three times in ten minutes while the
    # server was being restarted. The sidecar is now written when a scheduled run
    # starts (below), so seeding from it is exact. Job transcripts do not carry the
    # schedule name, so there is nothing to recover from the run store.
    if (-not $script:ScheduleSeeded) {
        $script:ScheduleSeeded = $true
        try {
            $rs = Read-RoutineState $S
            foreach ($p in $rs.PSObject.Properties) {
                $at = 0.0
                try { $at = [double]$p.Value.lastAt } catch { }
                if ($at -gt 0) { $S.ScheduleState[[string]$p.Name] = $at }
            }
        } catch { }
    }

    # Quiet hours: unattended work is held, not cancelled. The last-run time is
    # not touched, so the routine fires on the first tick after the window. A run
    # the operator starts by hand is not affected.
    $quiet = $false
    try { $quiet = [bool](Test-CrewQuietHours $S) } catch { }
    $pauseQuiet = $true
    try { $q = Get-ConfigValue $S 'quiet.pauseRoutines'; if ($null -ne $q) { $pauseQuiet = [bool]$q } } catch { }

    $now = Now-Sec
    foreach ($entry in (Snapshot $doc.schedules)) {
        if (-not $entry.enabled) { continue }
        if ($quiet -and $pauseQuiet) { continue }
        $objective = [string]$entry.objective
        if (-not $objective.Trim()) { continue }

        # A routine can ask for the prose to come from the second model. ask_copilot is
        # an allow tool, so this works unattended; the worker still does every tool call
        # and the delegate only writes text.
        $offload = [bool]$entry.offload
        $secondEngine = [string]$entry.secondEngine
        $secondModel = [string]$entry.secondModel
        if ($offload -and -not $secondModel) { $secondEngine = 'copilot'; $secondModel = 'copilot' }
        if ($offload) {
            $objective = "Use ask_copilot for any drafting, explanation or writing in this task, and use its result.`n`n" + $objective
        }

        $every = 60
        if ($entry.every_minutes) { $every = [math]::Max(1, [int]$entry.every_minutes) }

        $key = [string]$entry.name
        if (-not $key) { $key = $objective.Substring(0, [Math]::Min(40, $objective.Length)) }

        $last = 0.0
        if ($S.ScheduleState.ContainsKey($key)) { $last = [double]$S.ScheduleState[$key] }

        if ($entry.trigger) {
            # Event triggers ignore every_minutes: check on this tick, fire when the
            # event is new, and hold off for cooldown_minutes so one burst of mail
            # does not start a dozen runs.
            $cooldown = 5
            try { if ($entry.cooldown_minutes) { $cooldown = [math]::Max(1, [int]$entry.cooldown_minutes) } } catch { }
            if (($now - $last) -lt ($cooldown * 60)) { continue }
            $hit = $false
            try { $hit = Test-RoutineTrigger -S $S -Trigger $entry.trigger -Since $last } catch { $hit = $false }
            if (-not $hit) { continue }
        } else {
            if (($now - $last) -lt ($every * 60)) { continue }
        }

        # A routine may declare a cheap precondition, so it does not create a run
        # when there is nothing to do. "wa-candidates" asks the WhatsApp bridge
        # whether any chat is actually waiting - llm=1, reply mode on, last word
        # theirs, no pending draft - which is the same question wa_reply_candidates
        # asks, without a model call or an entry in the run list. A bridge that is
        # down means "no work", not an error. The last-run time is deliberately not
        # updated on a skip: the 10s sampler then starts the run within one tick of
        # a candidate appearing, instead of up to every_minutes later.
        if ([string]$entry.precheck -in @('wa-candidates', 'wa-admin')) {
            $port = 8120
            try { $port = [int](Get-ConfigValue $S 'wa.port') } catch { }
            if ($port -lt 1024 -or $port -gt 65535) { $port = 8120 }
            $path = $(if ([string]$entry.precheck -eq 'wa-admin') { '/admin/candidates' } else { '/reply/candidates' })
            $waiting = 0
            try {
                $r = Invoke-RestMethod -Uri ("http://127.0.0.1:{0}{1}" -f $port, $path) -TimeoutSec 5
                $waiting = @($r.candidates).Count
            } catch { $waiting = 0 }
            if ($waiting -le 0) { continue }
        }
        # The email version: ask the agentmail module how many messages from a
        # conversational contact are unanswered. Same shape, same intent - no run
        # when there is nothing to answer.
        if ([string]$entry.precheck -eq 'email-candidates') {
            # The poll interval is a setting (Settings > Agent comms). 0 turns the
            # email poll off completely; otherwise the routine waits at least this
            # long after its last answer before looking again.
            $poll = 5
            try { $pv = Get-ConfigValue $S 'agentcomms.pollMinutes'; if ($null -ne $pv -and [string]$pv -ne '') { $poll = [int]$pv } } catch { }
            if ($poll -le 0) { continue }
            if (($now - $last) -lt ($poll * 60)) { continue }
            $waiting = 0
            try {
                $own = 0
                $pf = Join-Path ([string]$S.Agent.Root) 'jobs\server.port'
                if (Test-Path -LiteralPath $pf) { $own = [int]((Get-Content -LiteralPath $pf -Raw).Trim()) }
                if (-not $own) { $own = 7795 }
                $r = Invoke-RestMethod -Uri ('http://127.0.0.1:' + $own + '/api/modules/agentmail/candidates') -TimeoutSec 10
                $waiting = [int]$r.waiting
            } catch { $waiting = 0 }
            if ($waiting -le 0) { continue }
        }

        # "games-live": the games tick is a direct tool call, but with no live game it
        # can only answer "nothing to move". Ask the games store first, so an idle
        # house does not run a tool every five minutes for the whole night.
        if ([string]$entry.precheck -eq 'games-live') {
            $live = 0
            try {
                $exe = Get-SqliteExe $S.Agent
                $db = Join-Path (Join-Path ([string]$S.Agent.Root) 'jobs') 'games.db'
                if ($exe -and (Test-Path -LiteralPath $db)) {
                    $out = & $exe -json $db "SELECT COUNT(*) AS n FROM games WHERE status = 'live' AND json_extract(seats, '$[' || turn || '].kind') = 'bot';" 2>$null
                    $row = (@($out) | Out-String).Trim() | ConvertFrom-Json
                    $live = [int]$row.n
                }
            } catch { $live = 0 }
            if ($live -le 0) { continue }
        }

        # A routine that is one tool call runs it here, with no model and no job -
        # see Invoke-RoutineAction (core\75-routines.ps1).
        if ([string]$entry.action) {
            try { [void](Invoke-RoutineAction $S $entry) } catch { }
            continue
        }

        $engineName = [string]$S.Backend
        if (-not $S.Engines.ContainsKey($engineName)) { $engineName = 'ollama' }

        $model = [string]$entry.model
        $pinned = [bool]$model.Trim()
        if ($pinned) {
            # A routine that names a model is pinned to that model, so it must run
            # on the engine that has it, not whatever the backend is set to.
            $engineName = Get-EngineForModel $S $model $engineName
        }
        if (-not $model) {
            foreach ($m in (Snapshot $S.Engines[$engineName].models)) { $model = [string]$m.name; break }
        }
        if (-not $model) {
            foreach ($m in (Snapshot $S.Engines[$engineName].installed)) { $model = [string]$m.name; break }
        }
        if (-not $model) { continue }

        if ($pinned) {
            # A pinned model may live on a different engine (qwen3-coder-30b on
            # Colibri, not on Ollama). Point the run at whichever engine lists it,
            # or the call would 404 against the backend.
            foreach ($k in @($S.Engines.Keys)) {
                $names = @(Snapshot $S.Engines[$k].installed | ForEach-Object { [string]$_.name })
                if ($names -contains $model) { $engineName = [string]$k; break }
            }
        } else {
            # A routine names its task - 'chat' for reply writing, 'automation'
            # for everything else - so Settings > Models by task picks its model.
            # Automation is its own tier on purpose: a scheduled job is not
            # performance sensitive, so it can stay on a local model while chat
            # uses a cloud one. An explicit model in schedules.json still wins.
            $task = [string]$entry.task
            if (-not $task) { $task = 'automation' }
            # A typo must not silently fall back to the stack: task 'chta' would
            # read no setting at all, so say so and use automation.
            try {
                if (-not (Get-ConfigValues $S).ContainsKey('model.' + $task)) {
                    try { Write-MonitorLog ('schedule ' + $key + ': task ''' + $task + ''' has no model.' + $task + ' setting - using automation') } catch { }
                    $task = 'automation'
                }
            } catch { }
            $pick = $null
            try { $pick = Get-TaskModel -A $S.Agent -Task $task -FallbackModel $model -FallbackEngine $engineName } catch { }
            if ($pick -and $pick.model) {
                if ($pick.engine -and $S.Engines.ContainsKey([string]$pick.engine)) {
                    $engineName = [string]$pick.engine
                    $model = [string]$pick.model
                } elseif ($pick.note) {
                    try { Write-MonitorLog ('schedule ' + $key + ': ' + $pick.note) } catch { }
                }
            }
        }

        # Whatever route picked the model, it has to exist on the engine that will
        # be called. A routine pinned to a model that was never pulled 404'd every
        # tick in silence - the run list showed "email-replies" failing five times
        # an hour with no clue why. Fall back to the task model (or the engine's
        # first model) and say so in the monitor log.
        try {
            $have = @(Snapshot $S.Engines[$engineName].installed | ForEach-Object { [string]$_.name })
            if ($have.Count -gt 0 -and $have -notcontains $model) {
                $was = $model
                $task2 = [string]$entry.task
                if (-not $task2) { $task2 = 'automation' }
                $fb = $null
                try { $fb = Get-TaskModel -A $S.Agent -Task $task2 -FallbackModel $have[0] -FallbackEngine $engineName } catch { }
                if ($fb -and $fb.model -and ($have -contains [string]$fb.model)) { $model = [string]$fb.model }
                elseif ($have.Count) { $model = $have[0] }
                try { Write-MonitorLog ('schedule ' + $key + ': model ' + $was + ' is not installed on ' + $engineName + ' - using ' + $model) } catch { }
            }
        } catch { }

        try {
            # A routine that names its bot is a pinned run: no foreman, no routing
            # decision, the bot's own prompt and folder. The crawler and the nightly
            # digest are known work and should never consult a model about who does
            # them.
            $pinSlug = [string]$entry.agent
            $pinMember = $null
            if ($pinSlug) { try { $pinMember = Get-CrewMember -A $S.Agent -Key $pinSlug } catch { } }
            $sys = $(if ($pinMember) { Get-CrewJobSystem $S.Agent $pinMember } else { Get-BriefAgentSystem $S.Agent.Workspace })
            if ($pinMember -and $pinMember.model -and -not [string]$entry.model) { $model = [string]$pinMember.model }
            # A model name is ONE name. This exact line is where a crew member whose
            # model field held a list turned into "defiant-tools:32k defiant-tools:64k
            # ...", which the engine rejects as an invalid model name - the two
            # failures on 2026-12-10. Normalise after every route has had its say.
            $model = ([string]$model).Trim()
            if ($model -match '\s') {
                $firstModel = @($model -split '\s+' | Where-Object { $_ }) | Select-Object -First 1
                try { Write-MonitorLog ('schedule ' + $key + ': model field held a list - using ' + $firstModel) } catch { }
                $model = [string]$firstModel
            }
            $pinDir = ''
            if ($pinMember -and -not $project) { $pinDir = Join-Path (Join-Path $S.Agent.Workspace 'crew') ([string]$pinMember.slug) }

            # Scheduled work is ONE run that keeps growing. A routine reopens its
            # own transcript, so it has the history and context of its previous
            # runs instead of leaving a new job in jobs/ every tick - the run list
            # was becoming a wall of "weather" and "check mail" entries that each
            # knew nothing about the last one.
            #
            # A tick that arrives while the previous one is still running is
            # skipped rather than queued: a slow model must not build a backlog of
            # the same task.
            # Where a routine's run is filed. A routine may name one; the default
            # is Automated, so the machine's recurring work never lands in Unsorted
            # - which is where the morning brief used to appear.
            $routineProject = [string]$entry.project
            if (-not $routineProject.Trim()) { $routineProject = 'Automated' }
            $prevId = ''
            try {
                $rs0 = Read-RoutineState $S
                $pe = $rs0.PSObject.Properties[$key]
                if ($pe -and $pe.Value) { $prevId = [string]$pe.Value.jobId }
            } catch { }
            $prev = $null
            if ($prevId) { try { $prev = Get-AgentJob $S.Agent $prevId } catch { $prev = $null } }

            if ($prev -and [string]$prev.schedule -eq $key -and [string]$prev.status -in @('running', 'queued')) {
                try { Write-MonitorLog ('schedule ' + $key + ': still running as ' + $prevId + ' - skipping this tick') } catch { }
                continue
            }

            # Bound the reopened transcript: a routine that reopens for ever
            # eventually exceeds the model's context and every tick fails at
            # step 1 (Debbie, 2026-12-12: 71k tokens into a 32k model). Past
            # the bound, start a fresh run; the old transcript stays in the list.
            if ($prev -and [string]$prev.schedule -eq $key) {
                Limit-AutomatedTranscript $prev
                # Reopen: the objective of this tick is one more user turn on the
                # same transcript. Model and engine follow the current settings, so
                # changing Models by task still takes effect.
                [void](Add-AgentJobTurn -A $S.Agent -Job $prev -Objective $objective -KeepTurns 2)
                $prev.model = $model
                $prev.engine = $engineName
                Set-DeclaredContext $S $prev ([string]$prev.engine)
                if ([string]$routine.project) { $prev.project = [string]$routine.project }
                $job = $prev
                # A run created before routines were filed under Automated is still
                # sitting in Unsorted; reopening it must move it, not preserve the
                # mistake for ever.
                $job.project = $routineProject
                try { Write-MonitorLog ('schedule ' + $key + ': continuing ' + $job.id + ' (' + (@($job.messages).Count) + ' messages)') } catch { }
            } else {
                # A routine runs under the Automated project, so the run list keeps
                # the operator's own work and the machine's recurring work apart.
                $autoProject = $routineProject
                $job = New-AgentJob -A $S.Agent -Objective $objective -Model $model -Engine $engineName `
                    -Host_ ([string]$S.Engines[$engineName].host) -ApiKey ([string]$S.Engines[$engineName].apiKey) -System $sys `
                    -MaxSteps 12 -MaxSeconds 600 -AutoApprove ([bool]$S.Yolo) `
                    -SecondEngine $secondEngine -SecondModel $secondModel -Offload $offload `
                    -Tools ([string]$entry.profile) -WorkingFolder $pinDir -Project $autoProject
                Set-DeclaredContext $S $job ([string]$job.engine)
            }
            if ($pinMember) {
                $job.crew = [string]$pinMember.slug
                $job.crewName = [string]$pinMember.name
                $job.depth = 1
            }
            # The routine's own scope, when it names one. Empty means "let the
            # router decide", which for "browse a site and report" means browser+web
            # and then no notes and no notifications.
            if (-not [string]::IsNullOrWhiteSpace([string]$entry.scope)) { $job.toolScope = [string]$entry.scope }
            $job.schedule = $key
            # The autonomy gate (agent\60-dispatch.ps1) exempts a job with a
            # schedule name: known work names its own tools, so "auto" must not
            # refuse them.
            Start-AgentJobRun $S $job
            $S.ScheduleState[$key] = $now
            # Persist the start so a restart does not re-arm a daily routine.
            try {
                $rs = Read-RoutineState $S
                $rs | Add-Member -NotePropertyName $key -NotePropertyValue ([pscustomobject]@{ lastAt = $now; status = 'running'; jobId = [string]$job.id }) -Force
                Save-RoutineState $S $rs
            } catch { }
        } catch { }
    }
}

function Invoke-JobRetry {
    # Retry the last step: drop trailing tool results and the assistant turn that
    # requested them, then run again from there.
    param($S, $Job)

    $removed = 0
    while ($Job.messages.Count -gt 0 -and $Job.messages[$Job.messages.Count - 1].role -eq 'tool') {
        $Job.messages.RemoveAt($Job.messages.Count - 1)
        $removed++
    }
    if ($Job.messages.Count -gt 0 -and $Job.messages[$Job.messages.Count - 1].role -eq 'assistant') {
        $Job.messages.RemoveAt($Job.messages.Count - 1)
        $removed++
    }

    $Job.status = 'queued'
    $Job.error = ''
    $Job.finishWhy = ''
    $Job.cancelled = $false
    $Job.pending = $null
    $Job.ended = 0
    # The failed attempt already spent a step; give it back or the loop exits at
    # once with "step budget exhausted".
    if ([int]$Job.step -gt 0) { $Job.step = [int]$Job.step - 1 }
    Start-AgentJobRun $S $Job
    return $removed
}

# --- app groups ---------------------------------------------------------
#
# Every app belongs to exactly one of these. It is what the Apps panel groups
# by, and each group is a tab-bar menu (GET /api/menus builds them from the
# registry). A new app therefore lands in the right place with no list to edit:
# the menu that shows it did not exist before it was installed.
#
# Order matters - it is the menu order handed to the clients.
$script:AppGroupDefs = @(
    [pscustomobject]@{ id = 'llm';    label = 'LLM';    icon = 'lab';      hint = 'models, engines and benchmarks' }
    [pscustomobject]@{ id = 'chat';   label = 'Chat';   icon = 'agent';    hint = 'conversation, runs and the crew' }
    [pscustomobject]@{ id = 'apps';   label = 'Apps';   icon = 'apps';     hint = 'general tools' }
    [pscustomobject]@{ id = 'links';  label = 'Links';  icon = 'links';    hint = 'places to go and things to watch' }
    [pscustomobject]@{ id = 'comms';  label = 'Comms';  icon = 'mail';     hint = 'mail, messages and people' }
    [pscustomobject]@{ id = 'games';  label = 'Games';  icon = 'apps';     hint = 'the game house and its packs' }
    [pscustomobject]@{ id = 'help';   label = 'Help';   icon = 'help';     hint = 'guides, docs and the app creator' }
    [pscustomobject]@{ id = 'config'; label = 'Config'; icon = 'settings'; hint = 'settings, security and plumbing' }
)

# A manifest's `category` is what the Apps panel has always shown. These are the
# categories that mean one particular place; anything unlisted is a general tool
# and belongs under Apps.
function Get-AppGroupForCategory {
    param([string]$Category)
    switch ($Category.Trim().ToLowerInvariant()) {
        'play'      { return 'games' }
        'comms'     { return 'comms' }
        'mail'      { return 'comms' }
        'email'     { return 'comms' }
        'people'    { return 'comms' }
        'security'  { return 'config' }
        'settings'  { return 'config' }
        'workspace' { return 'chat' }
        'chat'      { return 'chat' }
        'llm'       { return 'llm' }
        'links'     { return 'links' }
        'help'      { return 'help' }
        'docs'      { return 'help' }
        'config'    { return 'config' }
        default     { return 'apps' }
    }
}

# Apps whose home is obvious but whose manifest says nothing useful. Keep this
# small: a new app should not need an entry here. Only names that no category
# can settle belong in it (the built-in panes, and page-only modules).
$script:AppGroupByName = @{
    'agent'         = 'chat';   'library'       = 'chat'
    'crew'          = 'chat';   'crewmap'       = 'chat'
    'proposals'     = 'chat'
    # Notes is the notebook the model writes into, so it belongs beside the
    # conversation, not with the general tools.
    'notes'         = 'chat'
    'lab'           = 'llm';    'monitor'       = 'llm'
    'modellab'      = 'llm'
    'editor'        = 'apps';   'daybook'       = 'apps';   'media'   = 'apps'
    'links'         = 'links';  'browser'       = 'links'
    'webcrawl'      = 'links';  'rss'           = 'links'
    'atlas'         = 'links';  'satellite'     = 'links'
    'terminal'      = 'links'
    'docs'          = 'help';   'appcreator'    = 'help'
    'tls'           = 'config'; 'subscriptions' = 'config'
    'integrations'  = 'config'; 'profile'       = 'config'
    'port_owner'    = 'config'; 'netstack'      = 'config'
    'network'       = 'config'; 'routemon'      = 'config'
    'devutils'      = 'config'; 'db'            = 'config'
    'eventlog'      = 'config'; 'vulnscan'      = 'config'
    'store'         = 'config'
}

# Order of preference: the curated table (it exists precisely for the awkward
# ones), then what the manifest asks for, then its category, and Apps if none of
# them has an opinion.
#
# The curated table deliberately outranks "tabGroup": "apps", because "apps" is
# the filler most manifests were written with before there were groups - it is
# not an opinion, and letting it win would put Security and the app creator under
# Apps for ever. A manifest that names a *specific* group still wins over the
# category, which is how a module says "I am a tool but I belong on the LLM bar".
#
# A manifest may also file an app under a custom menu with tabGroup "custom:<id>";
# that is a real home. Naming a custom menu after a group ("custom:games") is
# read as that group, not as a parallel one.
function Resolve-AppGroup {
    param([string]$Declared, [string]$Name, [string]$Category)

    $n = ([string]$Name).Trim().ToLowerInvariant()
    if ($n -and $script:AppGroupByName.ContainsKey($n)) { return $script:AppGroupByName[$n] }

    $d = ([string]$Declared).Trim().ToLowerInvariant()
    if ($d) {
        if ($d.StartsWith('custom:')) {
            $rest = $d.Substring(7)
            foreach ($g in $script:AppGroupDefs) { if ($g.id -eq $rest) { return $g.id } }
            return $d
        }
        if ($d -ne 'apps') {
            foreach ($g in $script:AppGroupDefs) { if ($g.id -eq $d) { return $g.id } }
        }
    }
    if ($Category) { return (Get-AppGroupForCategory $Category) }
    return 'apps'
}

function Get-AppGroupLabel {
    param([string]$Id)
    foreach ($g in $script:AppGroupDefs) { if ($g.id -eq $Id) { return $g.label } }
    if ([string]$Id -like 'custom:*') { return 'Custom' }
    return 'Apps'
}

function Get-AppGroupDef {
    param([string]$Id)
    foreach ($g in $script:AppGroupDefs) { if ($g.id -eq $Id) { return $g } }
    return $null
}

function Get-AppRegistry {
    # Everything the Apps tab shows: what is installed, whether it is on, and
    # how to open it. Derived, not stored: a feature module or a bridge appears
    # the moment its folder exists, so there is no second list to keep in sync.
    #
    # -Light is for the tab bar, which is the one caller that must not wait: the
    # full list probes the Copilot bridge and each python app's health, and that
    # measured 2-4 seconds. A tab button does not need either, and waiting for
    # them is why the tab bar looked like it had no module tabs at all.
    param($S, [switch]$Light)

    $apps = @()

    # Built-in panes. They are tabs, so "open" just switches.
    $apps += [pscustomobject]@{ name = 'agent'; label = 'Chat'; kind = 'tab'; tab = 'agent'; enabled = $true; status = 'ready'; description = 'Give the agent a task and watch it work, step by step. Library and Editor are sub-tabs beside it.' }
    $apps += [pscustomobject]@{ name = 'lab'; label = 'Model Lab'; kind = 'tab'; tab = 'lab'; enabled = $true; status = 'ready'; description = 'Inventory, load/unload and benchmark local models with real timings.' }
    $apps += [pscustomobject]@{ name = 'library'; label = 'Library'; kind = 'tab'; tab = 'library'; enabled = $true; status = 'ready'; description = 'Past runs, session search, tool history and notes.' }
    $apps += [pscustomobject]@{ name = 'editor'; label = 'Editor'; kind = 'tab'; tab = 'editor'; enabled = $true; status = 'ready'; description = 'File manager and editor with the agent beside the file.' }
    $apps += [pscustomobject]@{ name = 'monitor'; label = 'Monitor'; kind = 'tab'; tab = 'monitor'; enabled = $true; status = 'ready'; description = 'Tokens/sec, GPU, VRAM, requests and the live exchange.' }
    $apps += [pscustomobject]@{ name = 'notes'; label = 'Notes'; kind = 'tab'; tab = 'notes'; enabled = $true; status = 'ready'; description = 'The shared notebook: searchable markdown the agent can read, write and append to.' }

    # Feature modules: a folder is an app. modellab and notes are skipped because
    # each already has its own pane above (LLM > Lab, and Notes) - one app, one
    # entry. Without this the notebook also appeared as a module tile that could
    # only offer "settings", because a module with no page has nowhere to go.
    try {
        foreach ($f in (Get-FeatureView $S)) {
            if ($f.name -eq 'modellab' -or $f.name -eq 'notes') { continue }
            # A module page is optional: modules\<name>\<name>.html is served at
            # /<name> (core\90-auth.ps1), and so is <name>.html in the app root -
            # Shades Crawler lives there. Without this the Apps card offered only
            # "settings" for a module that has a perfectly good page.
            $pageUrl = ''
            foreach ($candidate in @(
                    (Join-Path (Join-Path (Join-Path $script:AppRoot 'modules') $f.name) ($f.name + '.html')),
                    (Join-Path $script:AppRoot ($f.name + '.html')))) {
                if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
                    $pageUrl = '/' + $f.name
                    break
                }
            }
            # A python app usually has no page of its own: its child process
            # serves the UI, and the proxy URL is the page. That keeps the app a
            # folder with a manifest and nothing else to write.
            if (-not $pageUrl -and [string]$f.runtime -eq 'python') { $pageUrl = '/api/py/' + $f.name + '/' }
            # "pane": true in the manifest means the page belongs *inside* the
            # dashboard: ui.html builds a tab for it from this list, so adding or
            # removing the feature never touches ui.html. A pane with no page has
            # nothing to show, so it is reported rather than silently ignored.
            $paneTab = ''
            if ([bool]$f.pane -and $pageUrl) { $paneTab = 'module-' + $f.name }
            $status = $(if ($f.error) { 'error: ' + $f.error } elseif (-not $f.enabled) { 'off' } elseif ($f.loaded -or ((-not $f.code) -and $pageUrl)) { 'ready' } else { 'not loaded' })
            if ([string]$f.runtime -eq 'python') {
                # "ready" would be a lie about a child process that may be
                # stopped, so a python app reports its real state.
                if ($Light) {
                    $status = $(if ($f.enabled) { 'python app' } else { 'off' })
                } else {
                    try {
                        $pyState = Get-PyAppState $S (Get-PyAppManifest $f.name)
                        if ($pyState.needsInstall) { $status = 'needs install' }
                        elseif ($pyState.up) { $status = ('running on ' + $pyState.port) }
                        elseif ($f.enabled) { $status = 'stopped' }
                    } catch { $status = 'stopped' }
                }
            }
            if ([bool]$f.pane -and -not $pageUrl) { $status = 'error: pane declared but no ' + $f.name + '.html' }
            $group = Resolve-AppGroup -Declared ([string]$f.tabGroup) -Name $f.name -Category ([string]$f.category)
            $apps += [pscustomobject]@{
                name        = ('module:' + $f.name)
                label       = $f.label
                kind        = 'module'
                tab         = $paneTab
                pane        = [bool]$paneTab
                url         = $pageUrl
                icon        = [string]$f.icon
                symbol      = [string]$f.symbol
                tabLabel    = [string]$f.tabLabel
                tabQuery    = [string]$f.tabQuery
                group       = $group
                groupLabel  = (Get-AppGroupLabel $group)
                category    = [string]$f.category
                folder      = [string]$f.folder
                # The dashboard offers delete on a module tile unless the app
                # doing the deleting is the one being deleted (appstore.psm1
                # refuses appcreator for the same reason).
                canRemove   = ($f.name -ne 'appcreator')
                enabled     = [bool]$f.enabled
                status      = $status
                description = [string]$f.description
            }
        }
    } catch { }

    # Bridges: a child process is an app too.
    if (-not $Light) {
        try {
            $cop = Get-CopilotBridgeState $S
            $apps += [pscustomobject]@{
                name        = 'bridge:copilot'
                label       = 'Copilot bridge'
                kind        = 'bridge'
                tab         = ''
                enabled     = [bool]$cop.enabled
                status      = $(if ($cop.running) { "running on $($cop.port)" } elseif ($cop.enabled) { 'stopped' } else { 'off' })
                description = 'Microsoft 365 Copilot as an OpenAI-compatible engine (vendored Python bridge).'
            }
        } catch { }
    }

    # External: Bench Studio from LLmTest, launched as-is. The code is the
    # operator's own and it is a WinForms window, so wrapping it is honest;
    # rewriting it into this dashboard is the Model Lab's job.
    $bench = ''
    try { $bench = [string](Get-ConfigValue $S 'apps.benchStudioPath') } catch { }
    if (-not $bench) { $bench = 'D:\ocg\LLmTest\Bench-Studio.ps1' }
    $apps += [pscustomobject]@{
        name        = 'external:bench'
        label       = 'Bench Studio'
        kind        = 'external'
        tab         = ''
        enabled     = (Test-Path -LiteralPath $bench)
        status      = $(if (Test-Path -LiteralPath $bench) { 'installed' } else { 'not found: ' + $bench })
        description = 'The original LLmTest WinForms benchmarker (multi-model, cold-start, live tok/s). Opens in its own window.'
        path        = $bench
    }

    # Nothing leaves the registry without a group: the built-in panes, the
    # bridge and the external app are added above without one, and a menu is
    # built from groups, so an ungrouped app would be reachable only by search.
    foreach ($a in $apps) {
        $g = Resolve-AppGroup -Declared ([string]$a.group) -Name ([string]$a.name) -Category ([string]$a.category)
        $a | Add-Member -NotePropertyName group -NotePropertyValue $g -Force
        $a | Add-Member -NotePropertyName groupLabel -NotePropertyValue (Get-AppGroupLabel $g) -Force
        $a | Add-Member -NotePropertyName category -NotePropertyValue ([string]$a.category) -Force
    }

    return ,([object[]]$apps)
}

function Invoke-AgentApi {
    # Returns $true when the request was one of ours and has been answered.
    param($Ctx, $S)

    $path = $Ctx.Request.Url.AbsolutePath
    $method = $Ctx.Request.HttpMethod

    # MCP server over HTTP: stateless JSON-RPC POST, bearer PA_MCP_TOKEN,
    # fail-closed (503) when the token is unset. Exempt from dashboard
    # session auth in 90-auth.ps1; the token is the credential.
    if ($path -eq '/mcp' -and $method -eq 'POST') {
        $reader = [System.IO.StreamReader]::new($Ctx.Request.InputStream, [System.Text.Encoding]::UTF8)
        try { $raw = $reader.ReadToEnd() } finally { $reader.Dispose() }
        $handlers = New-McpAgentHandlers $S.Agent
        $r = Invoke-McpHttpPayload -Text $raw -AuthorizationHeader ([string]$Ctx.Request.Headers['Authorization']) -ListTools $handlers.ListTools -CallTool $handlers.CallTool
        $bytes = [System.Text.Encoding]::UTF8.GetBytes([string]$r.body)
        $Ctx.Response.StatusCode = [int]$r.status
        $Ctx.Response.ContentType = 'application/json'
        $Ctx.Response.ContentLength64 = $bytes.Length
        $Ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
        $Ctx.Response.OutputStream.Close()
        return $true
    }

    if ($path -eq '/api/agent/mcp/start' -and $method -eq 'POST') {
        try { Initialize-Mcp $S.Agent } catch { }
        Send-JsonResponse $Ctx (Get-McpStatus $S.Agent)
        return $true
    }

    if ($path -eq '/api/agent/mcp' -and $method -eq 'GET') {
        Send-JsonResponse $Ctx (Get-McpStatus $S.Agent)
        return $true
    }

    if ($path -eq '/api/agent/mcp/save' -and $method -eq 'POST') {
        $body = Read-JsonBody $Ctx
        try {
            [void](Set-McpServerEntry -Root $S.Agent.Root -Entry $body)
            Restart-Mcp $S.Agent
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; status = (Get-McpStatus $S.Agent) })
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }

    if ($path -eq '/api/agent/mcp/remove' -and $method -eq 'POST') {
        $body = Read-JsonBody $Ctx
        $name = ''
        if ($body -and $body.name) { $name = [string]$body.name }
        if (-not $name) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'name is required' }) 400
            return $true
        }
        try {
            [void](Remove-McpServerEntry -Root $S.Agent.Root -Name $name)
            Restart-Mcp $S.Agent
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; status = (Get-McpStatus $S.Agent) })
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }

    if ($path -eq '/api/agent/mcp/restart' -and $method -eq 'POST') {
        try { Restart-Mcp $S.Agent } catch { }
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; status = (Get-McpStatus $S.Agent) })
        return $true
    }

    if ($path -eq '/api/agent' -and $method -eq 'GET') {
        $tools = @()
        $profile = 'full'
        if ($S.Agent -and $S.Agent.Profile) { $profile = [string]$S.Agent.Profile }
        foreach ($t in (Get-AgentTools -A $S.Agent -Profile $profile)) {
            $tools += [pscustomobject]@{ name = $t.name; policy = $t.policy; description = $t.description }
        }
        # Filters are applied by SQLite, so a big history does not mean a big
        # response: ?q=beer&project=research-test&limit=50.
        $fProject = ''
        $fStatus = ''
        $fSearch = ''
        $fLimit = 500
        try {
            if ($Ctx.Request.QueryString['project']) { $fProject = [string]$Ctx.Request.QueryString['project'] }
            if ($Ctx.Request.QueryString['status']) { $fStatus = [string]$Ctx.Request.QueryString['status'] }
            if ($Ctx.Request.QueryString['q']) { $fSearch = [string]$Ctx.Request.QueryString['q'] }
            if ($Ctx.Request.QueryString['limit']) { $fLimit = [Math]::Min(2000, [Math]::Max(1, [int]$Ctx.Request.QueryString['limit'])) }
        } catch { }
        $summary = Get-AgentSummary $S.Agent -Project $fProject -Status $fStatus -Search $fSearch -Limit $fLimit
        # Every engine, not just the two local ones: a provider (or the Copilot
    # bridge) that is registered but invisible in the picker is the same as a
    # missing engine.
    $engines = @()
    foreach ($name in @($S.Engines.Keys | Sort-Object)) {
        $e = $S.Engines[$name]
        $engines += [pscustomobject]@{
            name   = [string]$name
            label  = $(if ($e.label) { [string]$e.label } else { [string]$name })
            host   = [string]$e.host
            ok     = [bool]$e.ok
            kind   = [string]$e.kind
            models = @($e.installed).Count
        }
    }
        Send-JsonResponse $Ctx ([pscustomobject]@{
            ok        = [bool]$S.Agent
            yolo      = [bool]$S.Yolo
            profile   = $(if ($S.Agent) { [string]$S.Agent.Profile } else { 'full' })
            lastModel = [string]$S.LastModel
            lastEngine = [string]$S.LastEngine
            # Scriptable form of the same fact the banner uses (see Test-OllamaInUse).
            ollamaInUse = [bool](Test-OllamaInUse $S)
            plugins   = [pscustomobject]@{
                count  = $(if ($S.Agent -and $S.Agent.Plugins) { @(Get-PluginTools $S.Agent).Count } else { 0 })
                errors = [object[]]$(if ($S.Agent -and $S.Agent.Plugins) { Snapshot $S.Agent.Plugins.errors } else { @() })
            }
            workspace = $(if ($S.Agent) { [string]$S.Agent.Workspace } else { '' })
            tools     = [object[]]$tools
            jobs      = $(if ($summary) { [object[]]$summary.jobs } else { [object[]]@() })
            engines   = [object[]]$engines
            sandbox   = (Get-SandboxStatus)
            mcp       = (Get-McpStatus $S.Agent)
            store     = $(if ($S.Agent) { Get-RunStoreStatus $S.Agent } else { $null })
        })
        return $true
    }

    if ($path -eq '/api/agent/usage' -and $method -eq 'GET') {
        # Where the tokens go, per project and per day. Cloud is only used for
        # interactive work now, so this is the number that answers "is this
        # getting expensive?" - the games tick that made 288 model calls a day
        # would have shown up here on day one.
        $days = 7
        try {
            $q = [string]$Ctx.Request.QueryString['days']
            if ($q) { $days = [math]::Max(1, [math]::Min(90, [int]$q)) }
        } catch { }
        $since = [DateTimeOffset]::UtcNow.AddDays(-$days).ToUnixTimeSeconds()

        $rows = @()
        try { $rows = @((Get-JobIndex -A $S.Agent).Values) } catch { $rows = @() }

        $proj = @{}
        $day = @{}
        $totalIn = 0
        $totalOut = 0
        $runs = 0
        foreach ($r in $rows) {
            if ([double]$r.created -lt $since) { continue }
            $ti = [int]$r.tokensIn
            $to = [int]$r.tokensOut
            $totalIn += $ti
            $totalOut += $to
            $runs++
            $p = ([string]$r.project).Trim()
            if (-not $p) { $p = '(none)' }
            if (-not $proj.ContainsKey($p)) {
                $proj[$p] = [pscustomobject]@{ project = $p; runs = 0; tokensIn = 0; tokensOut = 0 }
            }
            $proj[$p].runs++
            $proj[$p].tokensIn += $ti
            $proj[$p].tokensOut += $to
            $d = ''
            try { $d = [DateTimeOffset]::FromUnixTimeSeconds([long]$r.created).UtcDateTime.ToString('yyyy-MM-dd') } catch { $d = '?' }
            if (-not $day.ContainsKey($d)) {
                $day[$d] = [pscustomobject]@{ day = $d; runs = 0; tokensIn = 0; tokensOut = 0 }
            }
            $day[$d].runs++
            $day[$d].tokensIn += $ti
            $day[$d].tokensOut += $to
        }

        $tokenUsage = $null
        try { $tokenUsage = Get-TokenUsageSummary -Days $days } catch { }
        Send-JsonResponse $Ctx ([pscustomobject]@{
            ok         = $true
            days       = $days
            runs       = $runs
            tokensIn   = $totalIn
            tokensOut  = $totalOut
            projects   = [object[]]@($proj.Values | Sort-Object -Property tokensIn -Descending)
            perDay     = [object[]]@($day.Values | Sort-Object -Property day)
            tokenUsage = $tokenUsage
        })
        return $true
    }

    if ($path -eq '/api/usage' -and $method -eq 'GET') {
        # Per-turn token/cost totals from usage/token-usage.jsonl: daily,
        # by model, by agent, by provider, by source. ?days=7 or 30.
        $days = 7
        try {
            $q = [string]$Ctx.Request.QueryString['days']
            if ($q) { $days = [math]::Max(1, [math]::Min(365, [int]$q)) }
        } catch { }
        try {
            Send-JsonResponse $Ctx (Get-TokenUsageSummary -Days $days)
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 500
        }
        return $true
    }

    if ($path -eq '/api/tools' -and $method -eq 'GET') {
        # Every tool the agent can call, where it came from, whether it is
        # configured, and who depends on it. This is the same information the model
        # sees in the tool schema, gathered where a person can read it - and the
        # place a policy is set per tool.
        $all = @()
        try { $all = @(Get-AgentTools -A $S.Agent -Profile 'full') } catch { }

        # Who names this tool. A routine or a runbook calling a tool that was
        # removed or denied is the failure this column exists to prevent.
        $routineText = ''
        try { $routineText = [string](Get-Content -LiteralPath (Get-RoutineFile $S) -Raw -ErrorAction SilentlyContinue) } catch { }
        $skillText = ''
        try {
            $skillDir = Join-Path ([string]$S.Agent.Root) 'skills'
            if (Test-Path -LiteralPath $skillDir) {
                foreach ($f in @(Get-ChildItem -LiteralPath $skillDir -Filter '*.md' -File -ErrorAction SilentlyContinue | Select-Object -First 40)) {
                    $skillText += [string](Get-Content -LiteralPath $f.FullName -Raw -ErrorAction SilentlyContinue)
                }
            }
        } catch { }

        $rows = @()
        foreach ($t in $all) {
            $name = [string]$t.name
            if (-not $name) { continue }
            $declared = [string]$t.policy
            $effective = Get-EffectiveToolPolicy $S.Agent $name $declared
            $why = ''
            try { $why = Get-ToolConfigNote -A $S.Agent -Name $name } catch { }
            $source = 'core'
            try {
                if ($t.module) { $source = [string]$t.module }
                elseif ([string]$t.plugin) { $source = ([string]$t.plugin) -replace '^module:', '' }
            } catch { }
            $usedBy = @()
            if ($routineText -and $routineText.Contains($name)) { $usedBy += 'routine' }
            if ($skillText -and $skillText.Contains($name)) { $usedBy += 'runbook' }
            $rows += [pscustomobject]@{
                name        = $name
                group       = $(try { Get-ToolGroup $name } catch { 'other' })
                always      = [bool](@('tools_search', 'tools_run', 'time', 'http_request') -contains $name)
                source      = $source
                policy      = $effective
                declared    = $declared
                overridden  = ($effective -ne $declared)
                configured  = [bool](-not $why)
                why         = $why
                usedBy      = [string[]]@($usedBy)
                description = (([string]$t.description) -replace '\s+', ' ').Trim()
            }
        }

        # The tree is the same rows regrouped by family/scope with the crew
        # avatars that handle each branch (Get-ToolTreeData, agent\29). It is
        # additive: existing readers of `tools` are untouched, and a failure
        # here must not take the flat list down with it.
        $tree = $null
        try {
            $crewForTree = @()
            try { $crewForTree = @(Get-Crew -A $S.Agent) } catch { }
            $tree = Get-ToolTreeData -Tools @($rows | Sort-Object -Property name) -Crew $crewForTree
        } catch { $tree = $null }

        Send-JsonResponse $Ctx ([pscustomobject]@{
            ok      = $true
            count   = $rows.Count
            denied  = @($rows | Where-Object { $_.policy -eq 'deny' }).Count
            missing = @($rows | Where-Object { -not $_.configured }).Count
            tools   = [object[]]@($rows | Sort-Object -Property name)
            tree    = $tree
        })
        return $true
    }

    if ($path -eq '/api/tools/policy' -and $method -eq 'POST') {
        # One tool, one policy. Kept in data\tool-policy.json (open-ended keys); the
        # dispatcher reads it on the next call, so this needs no restart.
        $body = Read-JsonBody $Ctx
        $name = ''
        $pol = ''
        if ($body) { $name = ([string]$body.name).Trim(); $pol = ([string]$body.policy).Trim().ToLowerInvariant() }
        if (-not $name) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'name is required' }) 400
            return $true
        }
        if ($pol -notin @('allow', 'ask', 'deny', '')) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'policy must be allow, ask or deny (or blank to clear)' }) 400
            return $true
        }
        $file = Join-Path (Join-Path ([string]$S.Agent.Root) 'data') 'tool-policy.json'
        $doc = [ordered]@{}
        try {
            if (Test-Path -LiteralPath $file) {
                $raw = Get-Content -LiteralPath $file -Raw
                if ($raw -and $raw.Trim()) {
                    $parsed = $raw | ConvertFrom-Json
                    foreach ($p in $parsed.PSObject.Properties) { $doc[[string]$p.Name] = [string]$p.Value }
                }
            }
        } catch { }
        if ($pol) { $doc[$name] = $pol } else { $doc.Remove($name) }
        try {
            $dir = Split-Path -Parent $file
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            [System.IO.File]::WriteAllText($file, ($doc | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
            return $true
        }
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; name = $name; policy = $pol })
        return $true
    }

    if ($path -eq '/api/agent/yolo' -and $method -eq 'POST') {
        $body = Read-JsonBody $Ctx
        $on = $false
        if ($body -and $null -ne $body.on) { $on = [bool]$body.on }
        $S.Yolo = $on
        Save-MonitorSettings $S
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; yolo = $on })
        return $true
    }

    if ($path -eq '/api/agent/jobs' -and $method -eq 'POST') {
        $body = Read-JsonBody $Ctx
        try {
            $job = Start-AgentJob $S $body
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; id = $job.id; job = (Get-AgentJobView $S.Agent $job) })
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }

    if ($path -eq '/api/agent/job/project' -and $method -eq 'POST') {
        # Refiling an existing chat, not starting one: {id, project}, and an empty
        # project clears the filing. The job record is the source of truth, so the
        # transcript is rewritten too - see Set-AgentJobProject.
        if (-not $S.Agent) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
            return $true
        }
        $body = Read-JsonBody $Ctx
        $wanted = ''
        $haveProject = $false
        if ($body -and $body.PSObject.Properties.Name -contains 'project') {
            $wanted = [string]$body.project
            $haveProject = $true
        }
        if (-not $haveProject) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'project is required (send an empty string to clear it)' }) 400
            return $true
        }
        try {
            $jobId = ''
            if ($body -and $null -ne $body.id) { $jobId = [string]$body.id }
            elseif ($body -and $null -ne $body.job) { $jobId = [string]$body.job }
            $moved = Set-AgentJobProject -A $S.Agent -Id $jobId -Project $wanted
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok       = $true
                id       = $moved.id
                project  = $moved.project
                workDir  = $moved.workDir
                running  = $moved.running
                note     = $moved.note
                projects = [object[]](Get-JobProjects $S.Agent)
                jobs     = [object[]](Get-AgentSummary $S.Agent).jobs
            })
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }

    if ($path -eq '/api/agent/project/delete' -and $method -eq 'POST') {
        # Delete a project: its runs (transcripts + library rows, purged) and the
        # folder it worked in - but only a folder inside the agent's workspace, so
        # a project pointed at a real repo cannot take the repo with it.
        if (-not $S.Agent) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
            return $true
        }
        $body = Read-JsonBody $Ctx
        $name = ''
        if ($body -and $body.name) { $name = ([string]$body.name).Trim() }
        if (-not $name -or $name -eq 'unfiled') {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'name is required' }) 400
            return $true
        }
        if ($name -match '[\\/]' -or $name -match '\.\.') {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'invalid project name' }) 400
            return $true
        }
        try {
            $folder = ''
            $proj = @(Get-JobProjects $S.Agent | Where-Object { $_.name -eq $name })
            if ($proj.Count) { $folder = [string]$proj[0].folder }
            $sum = Get-AgentSummary $S.Agent -Project $name -Limit 0
            $ids = @()
            if ($sum -and $sum.jobs) { $ids = @($sum.jobs | ForEach-Object { [string]$_.id } | Where-Object { $_ }) }
            $removed = 0
            if ($ids.Count) {
                $null = Remove-AgentJobs -A $S.Agent -Ids $ids -Mode purge
                $removed = $ids.Count
            }
            $ws = [string]$S.Agent.Workspace
            $targets = @()
            if ($folder) { $targets += $folder }
            if ($ws) { $targets += (Join-Path $ws (Get-ProjectFolderName $name)) }
            foreach ($t in $targets) {
                if (-not $t) { continue }
                if (-not $ws) { continue }
                if (-not $t.StartsWith($ws, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
                if (Test-Path -LiteralPath $t) {
                    Remove-Item -LiteralPath $t -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok       = $true
                removed  = $removed
                projects = [object[]](Get-JobProjects $S.Agent)
                jobs     = [object[]](Get-AgentSummary $S.Agent).jobs
            })
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }

    if ($path -eq '/api/agent/routines' -and $method -eq 'GET') {
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; routines = [object[]](Get-RoutineView $S) })
        return $true
    }

    if ($path -eq '/api/agent/routines' -and $method -eq 'POST') {
        $body = Read-JsonBody $Ctx
        $list = @()
        # One routine per name. The list-wide save used to append whatever it was
        # given, so a caller that read the view and posted it back - or posted the
        # same list twice - quietly doubled the routines, and the scheduler then ran
        # each of them. A name is the identity; the last one wins.
        $seenNames = @{}
        if ($body -and $body.routines) {
            foreach ($e in @($body.routines)) {
                if (-not $e) { continue }
                $name = ([string]$e.name).Trim()
                if (-not $name) { continue }
                if ($seenNames.ContainsKey($name)) {
                    $list = @($list | Where-Object { [string]$_.name -ne $name })
                }
                $seenNames[$name] = $true
                $list += [pscustomobject]@{
                    name          = $name
                    every_minutes = [int]$(if ($e.every_minutes) { [math]::Max(1, [int]$e.every_minutes) } else { 60 })
                    objective     = [string]$e.objective
                    model         = [string]$e.model
                    enabled       = [bool]$e.enabled
                    offload       = [bool]$e.offload
                    matrix        = [bool]$e.matrix
                    category      = [string]$e.category
                    agent         = [string]$e.agent
                    # Read by the scheduler: `task` selects the Settings > Models by
                    # task seat (chat/tools/code), `precheck` skips a run when the
                    # work queue is empty, `profile` trims the tool set.
                    task          = [string]$e.task
                    precheck      = [string]$e.precheck
                    profile       = [string]$e.profile
                    cooldown_minutes = [int]$(if ($e.cooldown_minutes) { [math]::Max(1, [int]$e.cooldown_minutes) } else { 5 })
                    # Which tool families the routine may use. Empty means the
                    # router decides from the objective, which is right for a chat
                    # and wrong for "browse a site and report": the router picks
                    # browser+web and then every note and notification is refused.
                    scope         = [string]$e.scope
                    trigger       = $e.trigger
                    action        = [string]$e.action
                    actionArgs    = $e.actionArgs
                }
            }
        }
        $ok = Write-Routines $S $list
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $ok; routines = [object[]](Get-RoutineView $S) })
        return $true
    }

    if ($path -eq '/api/agent/routines/run' -and $method -eq 'POST') {
        $body = Read-JsonBody $Ctx
        $name = ''
        if ($body -and $body.name) { $name = [string]$body.name }
        $r = @(Get-RoutineView $S | Where-Object { $_.name -eq $name } | Select-Object -First 1)
        if (-not $r.Count) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'no such routine' }) 404
            return $true
        }
        $routine = $r[0]
        # "Run now" on an action routine calls the tool, exactly as the timer
        # would. Starting a model run for "call games_tick" is the thing this
        # whole path exists to stop doing.
        if ([string]$routine.action) {
            try {
                $res = Invoke-RoutineAction $S $routine
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok = [bool]$res.ok; action = [string]$routine.action
                    status = [string]$res.status; result = [string]$res.result
                    routines = [object[]](Get-RoutineView $S)
                })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
            }
            return $true
        }
        $model = [string]$routine.model
        if (-not $model.Trim()) { try { $model = [string](Get-ConfigValue $S 'model.chat') } catch { } }
        if (-not $model.Trim()) { $model = 'voidder:latest' }
        # Run it the way the timer would: a routine that names its bot is a pinned run
        # (its own prompt, folder and tools), and the job carries the schedule name,
        # which is what exempts known work from the "auto" autonomy gate. Without this,
        # Run now started the foreman, which refused the specialist's tools.
        $engineName = 'ollama'
        if ($model.Trim()) { $engineName = Get-EngineForModel $S $model $engineName }
        $task = [string]$routine.task
        if (-not $task) { $task = 'automation' }
        try {
            $pick = $null
            if (-not ([string]$routine.model).Trim()) { $pick = Get-TaskModel -A $S.Agent -Task $task -FallbackModel $model -FallbackEngine $engineName }
            if ($pick -and $pick.model -and $S.Engines.ContainsKey([string]$pick.engine)) {
                $model = [string]$pick.model
                $engineName = [string]$pick.engine
            }
        } catch { }
        $pinSlug = [string]$routine.agent
        $pinMember = $null
        if ($pinSlug) {

            try { $pinMember = Get-CrewMember -A $S.Agent -Key $pinSlug } catch { }
        }
        $sys = $(if ($pinMember) { Get-CrewJobSystem $S.Agent $pinMember }
                 else { Get-BriefAgentSystem $S.Agent.Workspace })
        if ($pinMember -and $pinMember.model -and -not [string]$routine.model) { $model = [string]$pinMember.model }
        $pinDir = ''
        if ($pinMember) { $pinDir = Join-Path (Join-Path $S.Agent.Workspace 'crew') ([string]$pinMember.slug) }
        try {
            # Run now behaves like the timer: it continues the routine's own run,
            # so a manual test adds a turn to the same transcript instead of
            # leaving one more job behind. A routine that is already running is
            # reported, not started twice.
            $prevId = ''
            try {
                $rs0 = Read-RoutineState $S
                $pe = $rs0.PSObject.Properties[$name]
                if ($pe -and $pe.Value) { $prevId = [string]$pe.Value.jobId }
            } catch { }
            $prev = $null
            if ($prevId) { try { $prev = Get-AgentJob $S.Agent $prevId } catch { $prev = $null } }
            if ($prev -and [string]$prev.schedule -eq $name -and [string]$prev.status -in @('running', 'queued')) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; id = $prev.id; running = $true; note = 'already running - this run was not started twice' })
                return $true
            }
            if ($prev -and [string]$prev.schedule -eq $name) {
                Limit-AutomatedTranscript $prev
                [void](Add-AgentJobTurn -A $S.Agent -Job $prev -Objective ([string]$routine.objective) -KeepTurns 2)
                $prev.model = $model
                $prev.engine = $engineName
                Set-DeclaredContext $S $prev ([string]$prev.engine)
                $job = $prev
            } else {
                $autoProject = $(if ($pinMember) { '' } elseif ([string]$routine.project) { [string]$routine.project } else { 'Automated' })
                $job = New-AgentJob -A $S.Agent -Objective ([string]$routine.objective) -Model $model -Engine $engineName `
                    -Host_ ([string]$S.Engines[$engineName].host) -ApiKey ([string]$S.Engines[$engineName].apiKey) -System $sys `
                    -MaxSteps 16 -MaxSeconds 900 -AutoApprove ([bool]$S.Yolo) `
                    -SecondEngine '' -SecondModel '' -Offload $false `
                    -Tools ([string]$routine.profile) -WorkingFolder $pinDir -Project $autoProject
                Set-DeclaredContext $S $job ([string]$job.engine)
            }
            if ($pinMember) {
                $job.crew = [string]$pinMember.slug
                $job.crewName = [string]$pinMember.name
                $job.depth = 1
            }
            if (-not [string]::IsNullOrWhiteSpace([string]$routine.scope)) { $job.toolScope = [string]$routine.scope }
            $job.schedule = $name
            Start-AgentJobRun $S $job
            $state = Read-RoutineState $S
            $state | Add-Member -NotePropertyName $name -NotePropertyValue ([pscustomobject]@{ lastAt = (Now-Sec); status = 'running'; jobId = [string]$job.id }) -Force
            Save-RoutineState $S $state
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; id = $job.id })
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }

    if ($path -eq '/api/agent/routines/delete' -and $method -eq 'POST') {
        $body = Read-JsonBody $Ctx
        $name = ''
        if ($body -and $body.name) { $name = [string]$body.name }
        $list = @(Read-Routines $S | Where-Object { (Get-RoutineKey $_) -ne $name })
        $ok = Write-Routines $S $list
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $ok; routines = [object[]](Get-RoutineView $S) })
        return $true
    }

    if ($path -eq '/api/agent/routines/toggle' -and $method -eq 'POST') {
        $body = Read-JsonBody $Ctx
        $name = ''
        if ($body -and $body.name) { $name = [string]$body.name }
        $list = @(Read-Routines $S)
        $changed = $false
        foreach ($e in $list) {
            if ((Get-RoutineKey $e) -eq $name) { $e.enabled = [bool]$body.enabled; $changed = $true }
        }
        if ($changed) { $null = Write-Routines $S $list }
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $changed; routines = [object[]](Get-RoutineView $S) })
        return $true
    }

    if ($path -match '^/api/agent/jobs/([^/]+)(?:/(cancel|approve|continue|say|retry))?$') {
        # The client encodes the id; a routine job's id is 'routine-<key>' and a
        # key may contain a space, so look up the decoded name (a raw lookup made
        # every poll of such a job a 404).
        $id = [uri]::UnescapeDataString($Matches[1])
        $action = $Matches[2]
        $job = Get-AgentJob $S.Agent $id
        if (-not $job) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'no such job' }) 404
            return $true
        }

        if (-not $action -and $method -eq 'GET') {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; job = (Get-AgentJobView $S.Agent $job) })
            return $true
        }

        if ($action -eq 'cancel' -and $method -eq 'POST') {
            $job.cancelled = $true
            # release a waiting approval gate so the loop can notice the cancel
            if ($job.gate) { try { $job.gate.Set() } catch { } }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; status = $job.status })
            return $true
        }

        if ($action -eq 'retry' -and $method -eq 'POST') {
            if ($job.status -in @('running', 'waiting_approval', 'queued')) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'that job is still running' }) 409
                return $true
            }
            $body = Read-JsonBody $Ctx
            if ($body) {
                if ($null -ne $body.maxSteps) { $job.maxSteps = [math]::Min(200, [Math]::Max(0, [int]$body.maxSteps)) }
                if ($null -ne $body.engine) {
                    $swap = ([string]$body.engine).Trim()
                    if ($swap -and $S.Engines.ContainsKey($swap)) {
                        $job.engine = $swap
                        $job.host = [string]$S.Engines[$swap].host
                    }
                }
                if ($null -ne $body.model) {
                    $swapModel = ([string]$body.model).Trim()
                    if ($swapModel) { $job.model = $swapModel }
                }
                if ($null -ne $body.secondEngine) { $job.secondEngine = [string]$body.secondEngine }
                if ($null -ne $body.secondModel) {
                    $job.secondModel = [string]$body.secondModel
                    if (-not ([string]$job.secondModel).Trim()) { $job.secondMode = 'off' }
                    elseif (-not $job.secondMode -or $job.secondMode -eq 'off') { $job.secondMode = 'verify' }
                }
                if ($null -ne $body.offload) { $job.offload = [bool]$body.offload }
            }
            $removed = Invoke-JobRetry $S $job
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; removed = $removed; job = (Get-AgentJobView $S.Agent $job) })
            return $true
        }

        if ($action -eq 'say' -and $method -eq 'POST') {
            $body = Read-JsonBody $Ctx
            $text = ''
            if ($body -and $null -ne $body.text) { $text = [string]$body.text }
            if (-not $text.Trim()) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'text is required' }) 400
                return $true
            }
            $job.queue.Add($text)
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; queued = $job.queue.Count })
            return $true
        }

        if ($action -eq 'approve' -and $method -eq 'POST') {
            $body = Read-JsonBody $Ctx
            $approve = $false
            if ($body -and $null -ne $body.approve) { $approve = [bool]$body.approve }
            $always = $false
            if ($body -and $null -ne $body.always) { $always = [bool]$body.always }

            if ($approve -and $always) {
                # "always allow" turns this run into a YOLO run from here on
                $job.autoApprove = $true
            }
            $job.decision = $approve
            if ($job.gate) { try { $job.gate.Set() } catch { } }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; approved = $approve; autoApprove = [bool]$job.autoApprove })
            return $true
        }

        if ($action -eq 'continue' -and $method -eq 'POST') {
            if ($job.status -in @('running', 'waiting_approval', 'queued')) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'that job is still running' }) 409
                return $true
            }
            $body = Read-JsonBody $Ctx
            $turn = ''
            if ($body -and $null -ne $body.objective) { $turn = [string]$body.objective }
            if (-not $turn.Trim()) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'objective is required' }) 400
                return $true
            }

            # Per-turn options. The loop reads these from the job on every turn,
            # so changing them here changes the NEXT turn - which is what "change
            # the 2nd model / offload / steps on the current chat" means.
            if ($body) {
                # Model and engine too: the loop builds every call from
                # $Job.model and $Job.host, and the host is resolved here from
                # the engine table, so a run can change model between turns.
                if ($null -ne $body.engine) {
                    $swap = ([string]$body.engine).Trim()
                    if ($swap -and $S.Engines.ContainsKey($swap)) {
                        $job.engine = $swap
                        $job.host = [string]$S.Engines[$swap].host
                        Write-ConsoleLine ("job   " + $job.id + "  engine -> " + $swap) -Kind debug
                    }
                }
                if ($null -ne $body.model) {
                    $swapModel = ([string]$body.model).Trim()
                    if ($swapModel) {
                        $job.model = $swapModel
                        Write-ConsoleLine ("job   " + $job.id + "  model -> " + $swapModel) -Kind debug
                    }
                }
                if ($null -ne $body.secondEngine) { $job.secondEngine = [string]$body.secondEngine }
                if ($null -ne $body.secondModel) {
                    $job.secondModel = [string]$body.secondModel
                    # An empty model means "off"; keep the mode honest.
                    if (-not ([string]$job.secondModel).Trim()) { $job.secondMode = 'off' }
                    elseif (-not $job.secondMode -or $job.secondMode -eq 'off') { $job.secondMode = 'verify' }
                }
                if ($null -ne $body.offload) { $job.offload = [bool]$body.offload }
            }

            $job.messages.Add([ordered]@{ role = 'user'; content = $turn })
            if ($body -and $null -ne $body.maxSteps) {
                $job.maxSteps = [math]::Min(200, [math]::Max(0, [int]$body.maxSteps))
            }
            $job.step = 0
            $job.ended = 0
            $job.error = ''
            $job.finishWhy = ''
            $job.cancelled = $false
            $job.pending = $null
            $job.live = ''
            $job.liveThink = ''

            Start-AgentJobRun $S $job
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; id = $job.id; job = (Get-AgentJobView $S.Agent $job) })
            return $true
        }

        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'unsupported' }) 400
        return $true
    }

    if ($path -eq '/api/providers') {
        if ($method -eq 'GET') {
            $list = @()
            foreach ($name in @($S.Engines.Keys)) {
                $e = $S.Engines[$name]
                $masked = ''
                if ($e.apiKey) {
                    $k = [string]$e.apiKey
                    $masked = $(if ($k.Length -gt 8) { $k.Substring(0, 4) + '...' + $k.Substring($k.Length - 4) } else { '****' })
                }
                $list += [pscustomobject]@{
                    name    = [string]$name
                    label   = [string]$e.label
                    kind    = [string]$e.kind
                    baseUrl = [string]$e.host
                    has_key = [bool]$e.apiKey
                    key     = $masked
                    ok      = [bool]$e.ok
                    error   = [string]$e.error
                    models  = @($e.installed).Count
                }
            }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; providers = [object[]]$list })
            return $true
        }

        if ($method -eq 'POST') {
            $body = Read-JsonBody $Ctx
            $name = [string]$body.name
            $url = [string]$body.baseUrl
            if (-not $name -or -not $url) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'name and baseUrl are required' }) 400
                return $true
            }
            $name = ($name -replace '[^\w.-]', '')
            if (-not $name) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'name must be letters, digits, dot, dash' }) 400
                return $true
            }
            if ($url -notmatch '^https?://') { $url = 'https://' + $url }

            $keyText = [string]$body.apiKey
            Enter-StateLock $S
            try {
                $existing = $S.Engines[$name]
                # A blank key means "keep the one you have", so the masked value the
                # UI shows can be posted back without wiping the secret.
                $finalKey = $(if ($keyText) { $keyText } elseif ($existing) { [string]$existing.apiKey } else { '' })
                $S.Engines[$name] = @{
                    label   = $(if ($body.label) { [string]$body.label } else { $name })
                    host    = $url.TrimEnd('/')
                    kind    = 'openai'
                    apiKey  = $finalKey
                    ok      = $false
                    version = ''
                    error   = ''
                    models  = [object[]]@()
                    installed = [object[]]@()
                }
            } finally { Exit-StateLock $S }

            Save-MonitorSettings $S
            try { Update-Engines $S -Force } catch { }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; name = $name })
            return $true
        }
    }

    if ($path -eq '/api/providers/remove' -and $method -eq 'POST') {
        $body = Read-JsonBody $Ctx
        $name = ([string]$body.name).Trim()
        if (-not $name) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'name is required' }) 400
            return $true
        }
        if ($name -in @('ollama', 'lmstudio', 'copilot')) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = ($name + ' is a built-in engine and cannot be removed') }) 400
            return $true
        }
        $removed = $false
        Enter-StateLock $S
        try {
            if ($S.Engines.ContainsKey($name)) { $S.Engines.Remove($name); $removed = $true }
        } finally { Exit-StateLock $S }
        if (-not $removed) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = ('no provider called ' + $name) }) 404
            return $true
        }
        # Set-ActiveBackend takes the same lock, so it is called after releasing it.
        if ([string]$S.Backend -eq $name) { try { [void](Set-ActiveBackend $S 'ollama') } catch { } }
        Save-MonitorSettings $S
        try { Update-Engines $S -Force } catch { }
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; name = $name })
        return $true
    }

    if ($path -eq '/api/agent/import/opencode' -and $method -eq 'POST') {
        $result = $null
        try { $result = Import-OpenCodeMcp -Root $S.Agent.Root } catch { $result = [pscustomobject]@{ added = @(); skipped = @(); error = $_.Exception.Message } }
        try { Restart-Mcp $S.Agent } catch { }
        Send-JsonResponse $Ctx ([pscustomobject]@{
            ok      = (-not $result.error)
            added   = [object[]]$(Snapshot $result.added)
            skipped = [object[]]$(Snapshot $result.skipped)
            error   = [string]$result.error
            status  = (Get-McpStatus $S.Agent)
        })
        return $true
    }

    if ($path -eq '/api/agent/plugins/reload' -and $method -eq 'POST') {
        try { [void](Import-AgentPlugins $S.Agent) } catch { }
        $tools = @(Get-PluginTools $S.Agent)
        Send-JsonResponse $Ctx ([pscustomobject]@{
            ok     = $true
            count  = $tools.Count
            tools  = [object[]]($tools | ForEach-Object { [pscustomobject]@{ name = $_.name; plugin = $_.plugin; policy = $_.policy } })
            errors = [object[]]$(if ($S.Agent.Plugins) { Snapshot $S.Agent.Plugins.errors } else { @() })
        })
        return $true
    }

    if ($path -eq '/api/agent/caps' -and $method -eq 'GET') {
        $engineName = [string]$Ctx.Request.QueryString['engine']
        if (-not $engineName -or -not $S.Engines.ContainsKey($engineName)) { $engineName = [string]$S.Backend }
        $modelName = [string]$Ctx.Request.QueryString['model']
        $probe = [pscustomobject]@{
            engine = $engineName
            model  = $modelName
            host   = [string]$S.Engines[$engineName].host
        }
        Send-JsonResponse $Ctx (Get-ModelCaps $probe)
        return $true
    }

    if ($path -eq '/api/agent/matrix' -and $method -eq 'GET') {
        $mins = 30
        try { if ($Ctx.Request.QueryString['minutes']) { $mins = [math]::Min(1440, [math]::Max(1, [int]$Ctx.Request.QueryString['minutes'])) } } catch { }
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; items = [object[]](Get-MatrixItems $S $mins) })
        return $true
    }
    if ($path -eq '/api/agent/matrix' -and $method -eq 'POST') {
        # A page or a routine can post one line to the header ticker.
        $body = Read-JsonBody $Ctx
        $text = ''
        if ($body -and $body.text) { $text = [string]$body.text }
        $level = ''
        if ($body -and $body.level) { $level = [string]$body.level }
        # An app posts its own name so Settings > App output can mute it. A body
        # without `app` is the operator or a page, which nothing mutes.
        $fromApp = ''
        if ($body -and $body.app) { $fromApp = [string]$body.app }
        if ($fromApp -and -not (Test-AppOutput $S $fromApp 'ticker')) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; muted = $true; app = $fromApp })
            return $true
        }
        $item = Add-MatrixItem $S $text $level -App $fromApp
        if (-not $item) {
            # Two different reasons, and saying "text is required" for a duplicate sent
            # callers hunting a bug in their own body.
            $why = $(if (-not ([string]$text).Trim()) { 'text is required' } else { 'that line is already in the ticker (repeats within 15 minutes are dropped)' })
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $why; duplicate = [bool]([string]$text).Trim() }) 400
            return $true
        }
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; item = $item })
        return $true
    }

    if ($path -eq '/api/agent/avatars' -and $method -eq 'GET') {
        # Every avatar file on disk: assets\*.svg and assets\avatars\*.svg. An
        # avatar pack installs into assets\avatars\, so the picker finds it
        # without ui.html changing.
        $root = ''
        if ($S -and $S.Agent) { $root = [string]$S.Agent.Root } elseif ($S -and $S.Root) { $root = [string]$S.Root }
        $out = @()
        foreach ($pair in @(
                @{ dir = (Join-Path $root 'assets'); url = '/assets/' },
                @{ dir = (Join-Path $root 'assets\avatars'); url = '/assets/avatars/' })) {
            if (-not (Test-Path -LiteralPath $pair.dir)) { continue }
            foreach ($f in @(Get-ChildItem -LiteralPath $pair.dir -Filter '*.svg' -File -ErrorAction SilentlyContinue)) {
                if ($f.BaseName -eq 'wizard-avatar') { continue }
                $out += [pscustomobject]@{ id = $f.BaseName; url = ($pair.url + $f.Name) }
            }
        }
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; avatars = [object[]]$out })
        return $true
    }

    if ($path -eq '/api/agent/skills' -and $method -eq 'GET') {
        $skills = @()
        foreach ($s in (Get-AgentSkills $S.Agent)) {
            $skills += [pscustomobject]@{ name = $s.name; description = $s.description; path = $s.path }
        }
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; skills = [object[]]$skills })
        return $true
    }

    if ($path -match '^/api/agent/skills/([^/]+)$' -and $method -eq 'GET') {
        $name = [System.Uri]::UnescapeDataString($Matches[1])
        $text = Get-AgentSkillText $S.Agent $name
        if (-not $text) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'no such skill' }) 404
            return $true
        }
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; name = $name; text = $text })
        return $true
    }

    if ($path -eq '/api/agent/skills' -and $method -eq 'POST') {
        # Save a skill: skills\<name>.md. The name is the file name, so keep it to
        # letters, digits, dot, dash and underscore. The text is the whole file.
        if (-not $S.Agent) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
            return $true
        }
        $body = Read-JsonBody $Ctx
        $name = ''
        if ($body -and $body.name) { $name = ([string]$body.name).Trim() -replace '[^\w.-]', '' }
        $text = ''
        if ($body -and $null -ne $body.text) { $text = [string]$body.text }
        if (-not $name) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'name is required' }) 400
            return $true
        }
        if (-not $text.Trim()) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'text is required' }) 400
            return $true
        }
        try {
            $dir = Join-Path $S.Agent.Root 'skills'
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            $file = Join-Path $dir ($name + '.md')
            [System.IO.File]::WriteAllText($file, $text, (New-Object System.Text.UTF8Encoding($false)))
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; name = $name; path = $file })
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }

    if ($path -eq '/api/agent/skills/delete' -and $method -eq 'POST') {
        $body = Read-JsonBody $Ctx
        $name = ''
        if ($body -and $body.name) { $name = ([string]$body.name).Trim() -replace '[^\w.-]', '' }
        if (-not $name) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'name is required' }) 400
            return $true
        }
        $file = Join-Path (Join-Path $S.Agent.Root 'skills') ($name + '.md')
        if (-not (Test-Path -LiteralPath $file)) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'no such skill' }) 404
            return $true
        }
        $trash = Join-Path (Join-Path (Join-Path $S.Agent.Workspace '.trash') 'skills') ''
        try {
            New-Item -ItemType Directory -Path $trash -Force | Out-Null
            Move-Item -LiteralPath $file -Destination (Join-Path $trash ($name + '.md')) -Force
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; name = $name; trash = $trash })
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }

    if ($path -eq '/api/store' -and $method -eq 'GET') {
        $doc = Read-StoreConfig $S
        $stores = @()
        foreach ($st in @($doc.stores)) {
            $apps = @(Get-StoreApps $S $st)
            $stores += [pscustomobject]@{
                name = [string]$st.name
                label = [string]$(if ($st.label) { $st.label } else { $st.name })
                url = [string]$st.url
                branch = [string]$st.branch
                path = (Resolve-StorePath $S $st)
                certified = [bool]$st.certified
                apps = [object[]]$apps
            }
        }
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; stores = [object[]]$stores })
        return $true
    }

    if ($path -eq '/api/store/pull' -and $method -eq 'POST') {
        $body = Read-JsonBody $Ctx
        $want = ''
        if ($body -and $body.name) { $want = [string]$body.name }
        $doc = Read-StoreConfig $S
        $results = @()
        foreach ($st in @($doc.stores)) {
            if ($want -and $st.name -ne $want) { continue }
            $results += (Invoke-StorePull $S $st)
        }
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; results = [object[]]$results })
        return $true
    }

    if ($path -eq '/api/store/install' -and $method -eq 'POST') {
        $body = Read-JsonBody $Ctx
        $store = ''
        if ($body -and $body.store) { $store = [string]$body.store }
        $app = ''
        if ($body -and $body.app) { $app = [string]$body.app }
        $force = [bool]$(if ($body -and $null -ne $body.force) { $body.force } else { $false })
        try {
            $installed = Install-StoreApp $S $store $app $force
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; app = $installed })
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }

    if ($path -eq '/api/store/verify' -and ($method -eq 'POST' -or $method -eq 'GET')) {
        # Every store, every package: what index.json promises against what the
        # folder is now. Run after a pull, and from the App Store page, so a folder
        # that drifted after publishing is a sentence on screen rather than a
        # refused install with no explanation.
        $body = $null
        if ($method -eq 'POST') { $body = Read-JsonBody $Ctx }
        $want = ''
        if ($body -and $body.name) { $want = [string]$body.name }
        $doc = Read-StoreConfig $S
        $results = @()
        foreach ($st in @($doc.stores)) {
            if ($want -and $st.name -ne $want) { continue }
            try { $results += (Test-StoreIntegrity $S $st) } catch {
                $results += [pscustomobject]@{ ok = $false; store = [string]$st.name; problems = @([pscustomobject]@{ name = ''; problem = 'error'; detail = $_.Exception.Message }) }
            }
        }
        $bad = @($results | Where-Object { -not $_.ok }).Count
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = [bool]($bad -eq 0); stores = [object[]]$results })
        return $true
    }

    if ($path -eq '/api/store/publish' -and $method -eq 'POST') {
        $body = Read-JsonBody $Ctx
        $store = ''
        if ($body -and $body.store) { $store = [string]$body.store }
        $app = ''
        if ($body -and $body.app) { $app = [string]$body.app }
        $commit = [bool]$(if ($body -and $null -ne $body.commit) { $body.commit } else { $true })
        try {
            $res = Publish-StoreApp $S $app $store $commit
            Send-JsonResponse $Ctx ($res)
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }

    if ($path -eq '/api/store/add' -and $method -eq 'POST') {
        $body = Read-JsonBody $Ctx
        $name = ''
        if ($body -and $body.name) { $name = ([string]$body.name).Trim().ToLowerInvariant() }
        if (-not $name -or $name -notmatch '^[a-z0-9][a-z0-9._-]{0,48}$') {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'a store needs a name (letters, digits, dot, dash)' }) 400
            return $true
        }
        $doc = Read-StoreConfig $S
        $list = @()
        $found = $false
        foreach ($st in @($doc.stores)) {
            if ($st.name -eq $name) {
                $list += [pscustomobject]@{
                    name = $name
                    label = [string]$(if ($body.label) { $body.label } else { $st.label })
                    url = [string]$(if ($body.url) { $body.url } else { $st.url })
                    path = [string]$(if ($body.path) { $body.path } else { $st.path })
                    branch = [string]$(if ($body.branch) { $body.branch } else { $st.branch })
                    certified = [bool]$(if ($null -ne $body.certified) { $body.certified } else { $st.certified })
                }
                $found = $true
            } else { $list += $st }
        }
        if (-not $found) {
            $list += [pscustomobject]@{
                name = $name
                label = [string]$(if ($body.label) { $body.label } else { $name })
                url = [string]$body.url
                path = [string]$(if ($body.path) { $body.path } else { 'data\store\' + $name })
                branch = [string]$(if ($body.branch) { $body.branch } else { 'main' })
                certified = [bool]$body.certified
            }
        }
        $saved = Save-StoreConfig $S ([pscustomobject]@{ stores = [object[]]$list })
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $saved; stores = [object[]]$list })
        return $true
    }

    if ($path -eq '/api/store/remove' -and $method -eq 'POST') {
        $body = Read-JsonBody $Ctx
        $app = ''
        if ($body -and $body.app) { $app = [string]$body.app }
        try {
            $gone = Remove-FeatureApp -Root $S.Agent.Root -Name $app
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; name = $gone.name; trash = $gone.trash })
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }

    if ($path -eq '/api/agent/trash' -and $method -eq 'GET') {
        $text = Invoke-TrashList $S.Agent ([pscustomobject]@{})
        Send-JsonResponse $Ctx ([pscustomobject]@{
            ok      = $true
            listing = $text
            entries = [object[]](Get-TrashEntries $S.Agent)
        })
        return $true
    }

    if ($path -eq '/api/agent/trash/restore' -and $method -eq 'POST') {
        $body = Read-JsonBody $Ctx
        $target = ''
        if ($body -and $null -ne $body.path) { $target = [string]$body.path }
        $newest = $false
        if ($body -and $null -ne $body.newest) { $newest = [bool]$body.newest }
        $result = Invoke-TrashRestore $S.Agent ([pscustomobject]@{ path = $target; newest = $newest })
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = ($result -like 'restored*'); result = $result })
        return $true
    }

    return $false
}

