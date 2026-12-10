# agent\60-dispatch.ps1
#
# Tool dispatch and the approval gate.
#
# Dot-sourced into agent-core.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

function Get-RemoteChatToolNames {
    # What an admin-chat run - one started by a WhatsApp message from the operator -
    # is allowed to touch. One list, two consumers: the dispatch guard refuses
    # anything else, and the tool budget offers exactly these, because a 32k model
    # cannot take all 216 schemas and the run's objective ("call wa_admin_pending,
    # then do what it says") names none of the tools the request actually needs.
    # That is how "list my email and my brief" ran out of steps with no mail tool
    # offered at all, sent three "on it" messages, and never answered.
    return @(
        'wa_admin_pending', 'wa_admin_send', 'wa_chats', 'wa_read', 'wa_reply_context',
        'wa_draft_save', 'wa_drafts', 'wa_status',
        'mail_list', 'mail_digest', 'mail_search', 'mail_read',
        'calendar_list', 'contact_search',
        'web_search', 'web_fetch', 'time', 'weather_now', 'weather_forecast',
        'home_garage', 'memory_search', 'memory_list', 'memory_save',
        'notify', 'calc', 'doc_read', 'rag_search', 'project_recall', 'json_query',
        'second_opinion'
    )
}

function Invoke-AgentTool {
    param($A, $Job, [string]$Name, $ArgsObj)
    # A ceiling on tool calls inside one run, as a last-resort guard against a loop
    # that is making progress on paper and none in practice. Deliberately far
    # higher than a chat turn would ever need: the run's own step budget (Agent
    # defaults > Steps per run) is the real limit, and this only catches the case
    # where a model keeps calling a tool inside a single step, or a run with no
    # step cap set. Refusing with a sentence rather than throwing keeps the
    # transcript honest, and the model is told what to do next.
    $cap = 120
    try { $cap = Get-ToolRoutingLimit -Name 'DEBBIE_MAX_TOOL_CALLS_PER_REQUEST' -Default 120 -Max 1000 } catch { }
    $used = 0
    try { $used = [int]$Job.toolCallsUsed } catch { }
    if ($cap -gt 0 -and $used -ge $cap) {
        try { Write-ToolRouteLog ('tool call limit reached: ' + $used + ' of ' + $cap) } catch { }
        return ('Tool call limit reached for this request (' + $cap + '). Do not call another tool: ' +
            'tell the operator what is done, what is left, and that continuing needs a new request.')
    }
    try { $Job.toolCallsUsed = $used + 1 } catch { }
    $tool = Get-ToolByName $Name
    if (-not $tool -and $Name -like 'mcp__*') {
        foreach ($d in (Get-McpToolDefinitions $A)) {
            if ($d.name -eq $Name) { $tool = $d; break }
        }
    }
    if (-not $tool) {
        foreach ($pt in (Get-PluginTools $A)) {
            if ($pt.name -eq $Name) { $tool = $pt; break }
        }
    }
    # Feature module tools are carried on the agent state, not the plugin scan:
    # they were built by features.psm1 at startup and on every toggle.
    if (-not $tool -and $A.FeatureTools) {
        foreach ($ft in (To-Array $A.FeatureTools)) {
            if ($ft.name -eq $Name) { $tool = $ft; break }
        }
    }
    if (-not $tool) { return "unknown tool: $Name" }

    # A scope is enforced here, not only in what the model is offered. tools_search
    # can find a tool outside the scope and tools_run calls back into this function,
    # so exposure alone would be a suggestion rather than a boundary. This is the
    # gate that makes it one.
    try {
        # Blank entries are not a family. An empty string in the scope list used to
        # mean "matches nothing", which refused every tool in a scheduled run - the
        # games tick died every five minutes with "outside this chat's tool scope ()".
        # A scope with no *named* group is `auto`: no restriction.
        $scopeGroups = @($Job.toolScopeGroups | Where-Object { $_ -and ([string]$_).Trim() })
        if ($scopeGroups.Count -and -not (Test-ToolInScope $Name $scopeGroups)) {
            try { Write-ToolRouteLog ('refused out-of-scope tool ' + $Name + ' (scope ' + ($scopeGroups -join ',') + ')') } catch { }
            return ($Name + ' is outside this chat''s tool scope (' + ($scopeGroups -join ', ') + '), so it was not run. ' +
                'Say what you need it for - the operator can widen the scope, or run it in a chat that includes it.')
        }
    } catch { }

    # A person may override any tool's policy in the Tools page (allow/ask/deny).
    # deny refuses before anything runs; ask forces the approval bar even for a
    # tool that normally runs silently. The override lives in data\tool-policy.json
    # so it takes effect without a restart.
    $declaredPolicy = [string]$tool.policy
    $effective = Get-EffectiveToolPolicy $A $Name $declaredPolicy
    if ($effective -eq 'deny') {
        $why = ''
        try { $why = ConvertTo-Json -InputObject (ConvertTo-RedactedArgs $ArgsObj) -Depth 4 -Compress } catch { }
        Write-Audit $A $Job $Name $why 'policy' 'denied by the Tools page'
        return ('refused: ' + $Name + ' is denied in Settings > Tools. Do not retry it; finish the task ' +
            'without it, or tell the operator that the tool is switched off.')
    }
    if ($effective -ne $declaredPolicy) {
        try {
            $copy = $tool.PSObject.Copy()
            $copy.policy = $effective
            $tool = $copy
        } catch { }
    }

    $argsJson = ''
    try { $argsJson = ConvertTo-Json -InputObject $ArgsObj -Depth 4 -Compress } catch { $argsJson = '' }
    # The audit line and the approval bar are written down; the handler is not.
    # Secrets are replaced here so a password cannot live in jobs\audit.log or the
    # transcript just because a tool took one.
    $safeArgsJson = $argsJson
    try { $safeArgsJson = ConvertTo-Json -InputObject (ConvertTo-RedactedArgs $ArgsObj) -Depth 8 -Compress } catch { }

    # ---- policy gate ------------------------------------------------------
    $decision = 'allow'
    if ($tool.policy -eq 'ask') {
        if ($Job.autoApprove) {
            # YOLO: the operator opted out of reviewing this run. The audit line
            # says "auto-approved" so the log never implies a human saw it.
            $decision = 'auto-approved'
            $Job.autoCount = [int]$Job.autoCount + 1
        } else {
            $decision = Request-Approval $A $Job $Name $ArgsObj
            if ($decision -ne 'approved') {
                Write-Audit $A $Job $Name $safeArgsJson $decision 'not executed'
                if ($decision -eq 'unattended') {
                    return ('refused: ' + $Name + ' needs the operator''s approval and this is a scheduled run, so there ' +
                        'is nobody to ask. Do the rest without it, and say in your answer what was skipped and why.')
                }
                return "denied by the operator - do not retry this exact call, choose another approach or explain why you need it"
            }
            $decision = 'approved'
        }
    }

    # ---- autonomy gate ----------------------------------------------------
    # In auto, a main run hands specialist work over instead of doing it. The
    # prompt says so and the model can ignore it; this is the part that cannot.
    #
    # Reads are exempt. "Coordinate rather than specialise" is about doing the
    # work - sending, changing, commanding - not about answering a question from
    # the operator's own mailbox. Refusing a read-only tool made "find an email"
    # impossible: the model was handed a delegation instruction, repeated it as
    # its answer, and the operator saw "could not find mail". A write or a send
    # still has to go through its bot.
    #
    # A routine is exempt: its objective was written by hand and names the tools
    # that do the job (draft-replies calls wa_*), so refusing them would break
    # automation nobody asked to change. Interactive runs are what "auto" is for.
    if (-not $Job.crew -and -not $Job.schedule -and $tool.policy -ne 'allow') {
        $auto = ''
        try { $auto = Get-CrewAutonomy $A.Settings } catch { }
        if ($auto -eq 'auto') {
            $owner = ''
            try { $owner = Get-CrewToolOwner $A $Name } catch { }
            if ($owner) {
                $who = $owner
                try {
                    $m = Get-CrewMemberBySlug $A $owner
                    if ($m -and $m.name) { $who = $m.name + ' (' + $owner + ')' }
                } catch { }
                Write-Audit $A $Job $Name $safeArgsJson 'delegation-required' 'not executed'
                return ('refused: ' + $Name + ' belongs to ' + $who + '. Autonomy is "auto", so you coordinate rather ' +
                    'than specialise: call ask_agent {agent: "' + $owner + '", task: "<the job, self-contained>"} and ' +
                    'use its answer. Do not retry this call; if the task is only coordination - reading a value it ' +
                    'returned, comparing two answers - do that from the answer instead.')
            }
        }
    }

    # ---- remote chat guard ------------------------------------------------
    # admin-chat is the routine a WhatsApp message starts: the operator texts the
    # linked number, the run does the task and answers. It is pinned to a bot, and a
    # pinned job bypasses the autonomy gate above - which would otherwise let a chat
    # message reach shell, fs_write or install_tool. This allow-list is the boundary.
    # Reading mail and messaging a person are in scope; changing this machine is not.
    if ([string]$Job.schedule -eq 'admin-chat') {
        $remoteOk = @(Get-RemoteChatToolNames)
        if ($remoteOk -notcontains $Name) {
            Write-Audit $A $Job $Name $safeArgsJson 'remote-chat' 'not executed'
            return ('refused: an admin-chat run may not use ' + $Name + '. Do the part you can with the tools you ' +
                'have, and tell the operator in the answer that this one needs the machine.')
        }
    }
    # ---- unattended guard -------------------------------------------------
    # A scheduled run has nobody to approve an ask tool, and auto-approve is
    # normally on, so an irreversible tool would act at 3am with no witness. The
    # list is short on purpose: only tools whose effect cannot be undone by the
    # operator reading the answer. Everything else stays available, because a
    # routine that cannot do its job is also a failure.
    if ([string]$Job.schedule) {
        $irreversible = @('fs_delete', 'shell', 'install_tool', 'cred_secret', 'cred_totp', 'ssh_exec', 'http_request')
        # An explicit Tools-page override to `allow` is the operator saying "this
        # one may run unattended" - a deliberate act, not the default. Without it,
        # refuse: auto-approve is normally on, and an irreversible tool would act
        # at 3am with no witness.
        $explicitlyAllowed = ($effective -eq 'allow' -and $declaredPolicy -ne 'allow')
        if (($irreversible -contains $Name) -and -not $explicitlyAllowed) {
            Write-Audit $A $Job $Name $safeArgsJson 'unattended' 'not executed'
            return ('refused: ' + $Name + ' cannot be undone and a scheduled run has nobody to approve it. ' +
                'Do the rest of the task with the tools you have, and say in your answer what was skipped and why.')
        }
    }
    # ---- checkpoint -------------------------------------------------------
    # Before a mutating call, remember what the files look like. Cheap (a copy    # of one file) and it is what makes step-level rewind possible.
    $mutating = @('fs_write', 'fs_patch', 'fs_move', 'fs_delete', 'fs_mkdir')
    if ($mutating -contains $Name) {
        try { Save-Checkpoint $A $Job $Name $ArgsObj } catch { }
    }

    # ---- execute ---------------------------------------------------------
    $result = ''
    $exit = 0
    try {
        switch ($Name) {
            'fs_list'      { $result = Invoke-FsList      $A $ArgsObj $Job }
            'fs_read'      { $result = Invoke-FsRead      $A $ArgsObj $Job }
            'fs_write'     { $result = Invoke-FsWrite     $A $Job $ArgsObj }
            'fs_patch'     { $result = Invoke-FsPatch     $A $Job $ArgsObj }
            'fs_mkdir'     { $result = Invoke-FsMkdir     $A $ArgsObj $Job }
            'repo_map'     { $result = Invoke-RepoMap     $A $ArgsObj $Job }
            'tools_search' { $result = Invoke-ToolsSearch $A $ArgsObj }
            'tools_run'    { $result = Invoke-ToolsRun    $A $Job $ArgsObj }
            'verify'       { $result = Invoke-VerifyTool  $A $ArgsObj }
            'second_opinion' { $result = Invoke-SecondOpinion $A $Job $ArgsObj }
            'ask_copilot'  { $result = Invoke-DelegateText  $A $Job $ArgsObj }
            'ask_coder'    { $result = Invoke-CodeDelegate  $A $Job $ArgsObj }
            'team_say'     { $result = Invoke-TeamSay      $A $Job $ArgsObj }
            'team_read'    { $result = Invoke-TeamRead     $A $Job $ArgsObj }
            'propose'      { $result = Invoke-ProposeTool  $A $Job $ArgsObj }
            'web_search'   { $result = Invoke-WebSearch   $A $ArgsObj }
            'screenshot'   { $result = Invoke-Screenshot  $A $Job $ArgsObj }
            'look_at'      { $result = Invoke-LookAt      $A $Job $ArgsObj }
            'rewind'       { $result = Invoke-Rewind      $A $ArgsObj }
            'fs_move'      { $result = Invoke-FsMove      $A $ArgsObj $Job }
            'fs_delete'    { $result = Invoke-FsDelete    $A $Job $ArgsObj }
            'trash_list'   { $result = Invoke-TrashList   $A $ArgsObj }
            'trash_restore' { $result = Invoke-TrashRestore $A $ArgsObj }
            'spawn_agent'  { $result = Invoke-SubAgent    $A $Job $ArgsObj }
            'spawn_agents' { $result = Invoke-ParallelSubAgents $A $Job $ArgsObj }
            'crew_list'    { $result = Invoke-CrewListTool $A $ArgsObj $Job }
            'ask_agent'    { $result = Invoke-AskAgentTool $A $ArgsObj $Job }
            'crew_meeting' { $result = Invoke-CrewMeetingTool $A $ArgsObj $Job }
            'route_findings' { $result = Invoke-RouteFindingsTool $A $ArgsObj $Job }
            'ask_helper'   { $result = Invoke-CrewHelperTool  $A $ArgsObj $Job }
        'memory_save'   { $result = Invoke-MemorySave   $A $Job $ArgsObj }
        'memory_search' { $result = Invoke-MemorySearch $A $Job $ArgsObj }
        'memory_list'   { $result = Invoke-MemoryList   $A $Job $ArgsObj }
        'memory_forget' { $result = Invoke-MemoryForget $A $Job $ArgsObj }
        'memory_merge'  { $result = Invoke-MemoryMerge  $A $Job $ArgsObj }
        'project_recall' { $result = Invoke-ProjectRecall $A $Job $ArgsObj }
        'routine_save'  { $result = Invoke-RoutineSaveTool $A $ArgsObj }
        'skill_save'    { $result = Invoke-SkillSaveTool   $A $ArgsObj }
        'mud_recall'    { $result = Invoke-MudRecall   $A $Job $ArgsObj }
        'mud_map'       { $result = Invoke-MudMap      $A $Job $ArgsObj }
        'mud_note'      { $result = Invoke-MudNote     $A $Job $ArgsObj }
        'scp_send'      { $result = Invoke-ScpTool  $A $ArgsObj 'send' }
        'scp_fetch'     { $result = Invoke-ScpTool  $A $ArgsObj 'fetch' }
        'ftp_send'      { $result = Invoke-FtpTool  $A $ArgsObj 'send' }
        'ftp_fetch'     { $result = Invoke-FtpTool  $A $ArgsObj 'fetch' }
        'mud_open'      { $result = Invoke-MudTool  $A $ArgsObj 'open' }
        'mud_send'      { $result = Invoke-MudTool  $A $ArgsObj 'send' }
        'mud_read'      { $result = Invoke-MudTool  $A $ArgsObj 'read' }
        'mud_close'     { $result = Invoke-MudTool  $A $ArgsObj 'close' }
            'shell'        { $result = Invoke-ShellTool   $A $ArgsObj $Job }
            'shell_sandbox' { $result = Invoke-SandboxShellTool $A $ArgsObj }
            'shell_winbox' { $result = Invoke-WinboxShellTool $A $ArgsObj }
            'http_request' { $result = Invoke-HttpTool    $A $ArgsObj }
            'sysinfo'      { $result = Invoke-SysInfo     $A }
            'plan'         { $result = Invoke-PlanTool    $A $Job $ArgsObj }
            'install_tool' { $result = Invoke-InstallTool $A $ArgsObj }
            'net_info'     { $result = Invoke-NetInfo     $A $ArgsObj }
            'net_scan'     { $result = Invoke-NetScan     $A $ArgsObj }
            'net_probe'    { $result = Invoke-NetProbe    $A $ArgsObj }
            'ssh_exec'     { $result = Invoke-SshExec     $A $ArgsObj }
            'web_fetch'    { $result = Invoke-WebFetch    $A $ArgsObj }
            'time'         { $result = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz') }
            'session_list' { $result = Invoke-SessionList $A $ArgsObj }
            'session_read' { $result = Invoke-SessionRead $A $Job $ArgsObj }
            'session_tag'  { $result = Invoke-SessionTag  $A $ArgsObj }
            'speak'        { $result = Invoke-SpeakTool $A $ArgsObj }
            'notify'       { $result = Invoke-UiNotify $A $Job $ArgsObj }
            'app_list'     { $result = Invoke-AppListTool    $A }
            'app_create'   { $result = Invoke-AppCreateTool  $A $Job $ArgsObj }
            'app_remove'   { $result = Invoke-AppRemoveTool  $A $Job $ArgsObj }
'app_import'   { $result = Invoke-AppImportTool  $A $ArgsObj }
'app_export'   { $result = Invoke-AppExportTool  $A $ArgsObj }
'app_scaffold' { $result = Invoke-AppScaffoldTool $A $ArgsObj }
            'mcp_list'     { $result = Invoke-McpListTool    $A }
            'mcp_save'     { $result = Invoke-McpSaveTool    $A $ArgsObj }
            'mcp_remove'   { $result = Invoke-McpRemoveTool  $A $ArgsObj }
            'run_skill'    {                $text = Get-AgentSkillText $A ([string]$ArgsObj.name)
                if ($text) {
                    $result = "Skill '$($ArgsObj.name)':`n`n" + (Clip-Text $text)
                } else {
                    $names = @(Get-AgentSkills $A | ForEach-Object { $_.name })
                    $result = "no skill named '$($ArgsObj.name)'. Available: " + (($names -join ', ') -replace '^$', 'none')
                }
            }
            default    {
                if ($Name -like 'mcp__*' -and $tool.mcpServer) {
                    $result = Invoke-McpTool $A $tool.mcpServer $tool.mcpTool $ArgsObj
                } elseif ($tool.pythonApp) {
                    # A papy app: POST /tool. Checked before plugin, because a python
                    # tool carries plugin='module:<app>' as well, to appear in the
                    # features view, and it has no PowerShell handler to resolve.
                    $result = Invoke-PyAppTool $A ([string]$tool.pythonApp) $Name $ArgsObj
                } elseif ($tool.plugin) {
                    $result = Invoke-PluginTool $A $Job $tool $ArgsObj
                } else {
                    $result = "unimplemented tool: $Name"
                }
            }
        }
    } catch {
        $result = 'tool error: ' + $_.Exception.Message
        $exit = 1
    }

    # ---- argument sanity --------------------------------------------------
    # Small models invent argument names: "since" where the schema says "start",
    # "path" where it says "folder". The handler ignores what it does not know,
    # so the model gets a plausible-looking result from a call it did not actually
    # make - "calendar_list" with a made-up date range looks like it worked. Name
    # the mismatch at the top of the result so the next step can correct it.
    if ($ArgsObj -and $tool.parameters) {
        $props = $tool.parameters.properties
        $known = @()
        if ($props) {
            if ($props -is [System.Collections.IDictionary]) { $known = @($props.Keys) }
            elseif ($props.PSObject) { $known = @($props.PSObject.Properties.Name) }
        }
        if ($known.Count -gt 0) {
            $given = @()
            if ($ArgsObj -is [System.Collections.IDictionary]) { $given = @($ArgsObj.Keys) }
            elseif ($ArgsObj.PSObject) { $given = @($ArgsObj.PSObject.Properties.Name) }
            $unknown = @($given | Where-Object { $_ -and ($known -notcontains $_) })
            if ($unknown.Count -gt 0) {
                $result = ("note: ignored unknown argument(s) " + ($unknown -join ', ') +
                           " - $Name takes " + ($known -join ', ') + "." + "`n`n") + $result
            }
        }
    }

    # ---- repetition guard -------------------------------------------------
    # A small model that guesses a path and gets "not found" will sometimes make
    # the same call again and again. After three identical calls, say so at the
    # top of the result instead of feeding the loop silently.
    if ($Job) {
        $key = $Name + '|' + $argsJson
        if ([string]$Job.lastToolKey -eq $key) { $Job.lastToolCount = [int]$Job.lastToolCount + 1 }
        else { $Job.lastToolKey = $key; $Job.lastToolCount = 1 }
        if ([int]$Job.lastToolCount -ge 3) {
            $result = ("STOP: you have called $Name with identical arguments $($Job.lastToolCount) times. " +
                       "The result will not change. Do something different - list the folder with fs_list, " +
                       "use another path, or explain why you cannot proceed.`n`n") + $result
        }
    }

    Write-Audit $A $Job $Name $safeArgsJson $decision $result $exit
    return $result
}

function Request-Approval {
    param($A, $Job, [string]$Name, $ArgsObj)

    # Nobody is there to press the button in a scheduled run (or a child job it
    # started). Waiting out the five-minute timeout would stall a runspace - and
    # with Yolo off, one ask-policy tool could eat a routine's whole budget. Say
    # no immediately, and say why, so the model adapts instead of retrying.
    $unattended = [bool]($Job.schedule -or $Job.parent -or ([int]$Job.depth -gt 0))
    if ($unattended) {
        try {
            Write-Audit $A $Job $Name (ConvertTo-Json -InputObject (ConvertTo-RedactedArgs $ArgsObj) -Depth 6 -Compress) 'unattended' 'no operator to approve it'
        } catch { }
        return 'unattended'
    }

    $gate = [System.Threading.ManualResetEventSlim]::new($false)
    $Job.gate = $gate
    $Job.decision = $null
    $Job.status = 'waiting_approval'
    $Job.pending = [pscustomobject]@{
        tool = $Name
        args = (ConvertTo-RedactedArgs $ArgsObj)
        at   = (Now-Unix)
    }
    Save-AgentJob $A $Job

    # Waiting forever would wedge a runspace, so an unanswered request denies.
    $answered = $gate.Wait([TimeSpan]::FromSeconds(300))
    $ok = ($answered -and $Job.decision -eq $true)

    $Job.gate = $null
    $Job.pending = $null
    $Job.decision = $null
    $Job.status = 'running'
    if (-not $answered) { return 'timeout' }
    if ($ok) { return 'approved' }
    return 'denied'
}

