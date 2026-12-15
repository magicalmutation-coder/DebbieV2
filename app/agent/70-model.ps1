# agent\70-model.ps1
#
# One model turn: OpenAI-compatible streaming, caps, usage.
#
# Dot-sourced into agent-core.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

# --------------------------------------------------------------------------
# model call (OpenAI-compatible, streaming)
# --------------------------------------------------------------------------

function Get-CleanMessages {
    # A transcript can be damaged by an older bug, a partial write or a bad
    # import. Dropping malformed entries keeps a run alive instead of failing
    # every turn with a 400 from the backend.
    param($Job)

    $clean = @()
    foreach ($m in (To-Array $Job.messages)) {
        if ($null -eq $m) { continue }
        if ($m -is [System.Array]) {
            foreach ($inner in $m) {
                if ($inner -and $inner.role) { $clean += $inner }
            }
            continue
        }
        if ($m.role) { $clean += $m }
    }
    if ($clean.Count -eq 0) {
        $clean += [ordered]@{ role = 'user'; content = [string]$Job.objective }
    }
    return (,$clean)
}

function Get-ChatCompletionsUrl {
    # One place that builds the chat URL. A base URL ending in /v1 is normal for
    # providers (ollama.com/v1, the Copilot bridge), and blindly appending
    # /v1/chat/completions produced /v1/v1/... - a 404 that reads like "model
    # not found".
    param([string]$Host_)

    $base = ([string]$Host_).TrimEnd('/')
    if (-not $base) { return '' }
    if ($base -match '/v1$') { return $base + '/chat/completions' }
    return $base + '/v1/chat/completions'
}

function Invoke-ContextCompaction {
    # Replace the middle of the transcript with a summary instead of dropping it.
    #
    # Five sections, because they are the things a later turn needs: what the
    # task is, what was decided, which files changed, what failed, what is left.
    # If the summarising call fails the caller falls back to plain trimming -
    # compaction is an improvement, never a dependency.
    param($A, $Job, $Messages, [int]$KeepTail = 6)

    if (-not $Messages -or $Messages.Count -lt 8) {
        try { $Job.lastCompactionError = "not enough messages to compact ($(@($Messages).Count))" } catch { }
        return $null
    }

    $head = @($Messages[0])
    if ($Messages.Count -gt 1 -and $Messages[1].role -eq 'user') { $head += $Messages[1] }
    $tailStart = [Math]::Max($head.Count, $Messages.Count - $KeepTail)
    $middle = @()
    for ($i = $head.Count; $i -lt $tailStart; $i++) {
        $m = $Messages[$i]
        $text = ''
        foreach ($k in @('content', 'text')) {
            if ($m.$k) { $text = [string]$m.$k; break }
        }
        if (-not $text -and $m.tool_calls) { $text = 'called ' + (($m.tool_calls | ForEach-Object { $_.function.name }) -join ', ') }
        if (-not $text) { continue }
        if ($text.Length -gt 700) { $text = $text.Substring(0, 700) + '...' }
        $middle += ('[{0}] {1}' -f $m.role, $text)
    }
    if ($middle.Count -lt 3) {
        try { $Job.lastCompactionError = "only $($middle.Count) middle message(s) - nothing worth summarising" } catch { }
        return $null
    }

    $transcript = ($middle -join "`n")
    if ($transcript.Length -gt 18000) { $transcript = $transcript.Substring(0, 18000) + "`n... [truncated]" }

    $instr = @(
        'Summarise the transcript below so work can continue without it.'
        'Answer with exactly these five headings, each 1-3 lines:'
        'TASK: the objective in one sentence.'
        'DECISIONS: choices already made that must not be revisited.'
        'FILES: what was read or changed, with paths.'
        'ERRORS: what failed and why.'
        'NEXT: what still has to happen.'
        'No preamble, no closing remarks. Facts only, no speculation.'
    ) -join "`n"
    $prompt = $instr + "`n`n--- transcript ---`n" + $transcript

    # Ollama's native endpoint takes think=false, which matters: a thinking
    # model spends hundreds of tokens reasoning about the summary and can hit
    # the cap with an empty answer. Ask it not to think for this one call.
    $base = ([string]$Job.host).TrimEnd('/')
    if ($base -notmatch '/v1$') {
        $compactSw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $native = [ordered]@{
                model    = $Job.model
                messages = @(
                    @{ role = 'system'; content = 'You compress an agent transcript. Be exact and terse.' },
                    @{ role = 'user'; content = $prompt }
                )
                stream   = $false
                think    = $false
                options  = @{ temperature = 0; num_predict = 600 }
            }
            $resp = Invoke-RestMethod -Uri ($base + '/api/chat') -Method Post -Body (ConvertTo-Json -InputObject $native -Depth 8 -Compress) -ContentType 'application/json' -TimeoutSec 120
            $compactSw.Stop()
            $summary = ''
            if ($resp.message) { $summary = [string]$resp.message.content }
            if (-not $summary.Trim() -and $resp.message.thinking) { $summary = [string]$resp.message.thinking }
            $cu = Get-ModelUsageFields $resp
            Write-JobTokenUsage -A $A -Job $Job -Source 'compaction' `
                -PromptTokens $cu.prompt_tokens -CompletionTokens $cu.completion_tokens -CachedTokens $cu.cached_tokens `
                -PromptChars ($prompt.Length + 60) -CompletionChars $summary.Length `
                -DurationMs $compactSw.ElapsedMilliseconds -Ok ([bool]$summary.Trim())
            if ($summary.Trim()) {
                $merged = @()
                foreach ($m in $head) { $merged += $m }
                $merged += [pscustomobject]@{ role = 'user'; content = "[compacted earlier turns - summary of what happened before this point]`n" + $summary.Trim() }
                for ($i = $tailStart; $i -lt $Messages.Count; $i++) { $merged += $Messages[$i] }
                return ,([object[]]$merged)
            }
        } catch {
            Write-JobTokenUsage -A $A -Job $Job -Source 'compaction' -PromptChars ($prompt.Length + 60) `
                -DurationMs $compactSw.ElapsedMilliseconds -Ok $false
            try { $Job.lastCompactionError = 'native summarise failed: ' + $_.Exception.Message } catch { }
        }
    }

    $body = [ordered]@{
        model      = $Job.model
        messages   = @(
            @{ role = 'system'; content = 'You compress an agent transcript. Be exact and terse.' },
            @{ role = 'user'; content = $prompt }
        )
        stream     = $false
        max_tokens = 500
        temperature = 0
    }

    $compactSw2 = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromSeconds(90)
        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, (Get-ChatCompletionsUrl $Job.host))
        $req.Content = [System.Net.Http.StringContent]::new((ConvertTo-Json -InputObject $body -Depth 8 -Compress), [System.Text.Encoding]::UTF8, 'application/json')
        $cKey = [string]$Job.apiKey
        if ($cKey) { try { $req.Headers.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $cKey) } catch { } }
        $resp = $client.SendAsync($req).GetAwaiter().GetResult()
        $json = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $client.Dispose()
        $compactSw2.Stop()
        if (-not $resp.IsSuccessStatusCode) {
            Write-JobTokenUsage -A $A -Job $Job -Source 'compaction' -PromptChars ($prompt.Length + 60) `
                -DurationMs $compactSw2.ElapsedMilliseconds -Ok $false
            try { $Job.lastCompactionError = "HTTP $([int]$resp.StatusCode): " + $json.Substring(0, [Math]::Min(300, $json.Length)) } catch { }
            return $null
        }
        $o = $json | ConvertFrom-Json
        $summary = ''
        if ($o.choices -and $o.choices.Count -gt 0) { $summary = [string]$o.choices[0].message.content }
        $cu = Get-ModelUsageFields $o
        Write-JobTokenUsage -A $A -Job $Job -Source 'compaction' `
            -PromptTokens $cu.prompt_tokens -CompletionTokens $cu.completion_tokens -CachedTokens $cu.cached_tokens `
            -PromptChars ($prompt.Length + 60) -CompletionChars $summary.Length `
            -DurationMs $compactSw2.ElapsedMilliseconds -Ok ([bool]$summary.Trim())
        if (-not $summary.Trim()) {
            try { $Job.lastCompactionError = 'the model returned an empty summary' } catch { }
            return $null
        }

        $merged = @()
        foreach ($m in $head) { $merged += $m }
        $merged += [pscustomobject]@{ role = 'user'; content = "[compacted earlier turns - summary of what happened before this point]`n" + $summary.Trim() }
        for ($i = $tailStart; $i -lt $Messages.Count; $i++) { $merged += $Messages[$i] }
        return ,([object[]]$merged)
    } catch {
        try { $Job.lastCompactionError = $_.Exception.Message } catch { }
        return $null
    }
}

function Invoke-ModelTurn {
    param($A, $Job)

    $messages = Get-CleanMessages $Job
    # A text-only model rejects image parts with HTTP 500 ("image input is not
    # supported"). Drop them, leave a text marker, and let the run continue: the
    # picture is still saved and shown in the chat.
    try {
        $hasImage = $false
        foreach ($m in @($messages)) {
            if ($m -and $m.content -isnot [string]) {
                foreach ($p in (To-Array $m.content)) { if ([string]$p.type -eq 'image_url') { $hasImage = $true } }
            }
        }
        if ($hasImage) {
            $probe = [pscustomobject]@{ engine = [string]$Job.engine; model = [string]$Job.model; host = [string]$Job.host }
            $caps = $null
            try { $caps = Get-ModelCaps $probe } catch { $caps = $null }
            if ($caps -and $null -ne $caps.vision -and -not $caps.vision) {
                foreach ($m in @($messages)) {
                    if ($m -and $m.content -isnot [string]) {
                        $newParts = @()
                        foreach ($p in (To-Array $m.content)) {
                            if ([string]$p.type -eq 'image_url') {
                                $newParts += [pscustomobject]@{ type = 'text'; text = '[an image was attached; this model has no vision, so only its filename was given]' }
                            } else { $newParts += $p }
                        }
                        $m.content = $newParts
                    }
                }
            }
        }
    } catch { }
    $limit = Get-ModelContext $Job
    $estimate = Get-TokenEstimate $messages

    # Keep the run inside the window instead of letting the backend return a 400.
    if ($limit -gt 0 -and $estimate -gt [int]($limit * 0.85) -and $messages.Count -gt 6) {
        # Prefer a summary over amnesia: the middle of a long run is where the
        # decisions are. Fall back to the old head/tail trim if the call fails.
        $compacted = $null
        try { $compacted = Invoke-ContextCompaction $A $Job $messages 6 } catch { $compacted = $null }
        if ($compacted) {
            $messages = $compacted
            $Job.compactions = [int]$Job.compactions + 1
            Add-AgentStep $Job ([pscustomobject]@{
                i    = $Job.step
                kind = 'note'
                text = "compacted older turns into a five-part summary to fit the context (~$estimate of $limit tokens)"
            })
        } else {
            $kept = @()
            $kept += $messages[0]                       # system prompt
            if ($messages.Count -gt 1 -and $messages[1].role -eq 'user') { $kept += $messages[1] }
            foreach ($m in @($messages[($messages.Count - 6)..($messages.Count - 1)])) { $kept += $m }
            $Job.trimmed = [int]$Job.trimmed + 1
            Add-AgentStep $Job ([pscustomobject]@{
                i    = $Job.step
                kind = 'note'
                text = "trimmed older turns to fit the context (~$estimate of $limit tokens)"
            })
            $messages = $kept
        }
        $estimate = Get-TokenEstimate $messages
    }
    $Job.contextUsed = $estimate

    # The compact form is gone on purpose. It kept every tool callable at ~29k
    # tokens, which beat dropping tools but still made a cloud turn pay 29k for
    # a one-line question. `minimal` is now the better answer: ~3k tokens and
    # tools_search/tools_run reach every tool from there, so a full set that does
    # not fit falls straight to discovery instead of a 29k middle ground.

    # A small window cannot take the full tool set. Colibri serves 16k and refused
    # a 55k request before answering a single token; Ollama in the same position
    # silently truncates the prompt, which is worse because the model then calls
    # tools it can only half see. When a server has told us the window and the
    # schemas would not fit, drop the MCP tools first - they are the bulk - and
    # keep every built-in, including the module tools. Only if even those do not
    # fit fall back to the ten core tools. Either way the transcript says so.
    # A run can name its own tool set (schedules.json "profile"), which is how the
    # reply routine stays inside a 16k window. Otherwise the global Tool set applies.
    $runProfile = ''
    try { $runProfile = [string]$Job.tools } catch { }

    # ---- scope, then routing ---------------------------------------------
    # Scope is the chat's declared purpose: a set of families it may see. Routing
    # then picks at most a couple of families inside it, per turn. A scoped chat
    # never pays for the router at all, and an `auto` chat pays for a few hundred
    # tokens of catalogue instead of tens of thousands of schemas.
    # An explicit per-run profile (schedules.json "tools") is the older escape
    # hatch and keeps its exact behaviour: it names tools, not families.
    $scope = $null
    $scopeName = ''
    $groups = @()
    $routeWhy = ''
    if (-not $runProfile) {
        try { $scopeName = [string]$Job.toolScope } catch { }
        # Explicit family grants (a crew member's toolGroups, set in the Tools
        # tree or Settings > Crew) beat the named scope: they are the operator
        # fine-tuning exactly which branches this agent may use. Unknown ids
        # are dropped rather than widening the run; the always tools still
        # survive in Get-AgentToolSchema.
        $grantGroups = @()
        try { $grantGroups = @(ConvertTo-ToolGroupList $Job.toolGroups) } catch { $grantGroups = @() }
        if ($grantGroups.Count) {
            $knownGroups = @(@($script:ToolGroupSpecs | ForEach-Object { $_.id }) + @('mcp', 'other'))
            $groups = @($grantGroups | Where-Object { $knownGroups -contains $_ })
            if ($groups.Count) {
                $scope = [pscustomobject]@{ id = 'grants'; groups = [string[]]@($groups) }
                $routeWhy = ('grants ' + ($groups -join ','))
            }
        }
        if (-not $groups.Count) {
        $scope = Resolve-ToolScope -Name $scopeName -Surface ([string]$Job.schedule) -Objective ([string]$Job.objective)
        if ($scope -and @($scope.groups).Count) {
            $groups = @($scope.groups)
            $routeWhy = ('scope ' + [string]$scope.id)
        } elseif (Test-ToolRoutingEnabled) {
            $catalogTools = @()
            try { $catalogTools = @(Get-AgentTools -A $A -Profile 'full') } catch { }
            $maxGroups = Get-ToolRoutingLimit -Name 'DEBBIE_MAX_TOOL_GROUPS_PER_REQUEST' -Default 4 -Max 10
            $pick = $null
            # Optional second opinion from a small model, when one is configured.
            # It reads the compact catalogue, not the schemas; any failure falls
            # through to the deterministic router.
            try { $pick = Select-ToolGroupsByModel -Text ([string]$Job.objective) -MaxGroups $maxGroups -Tools $catalogTools } catch { $pick = $null }
            if (-not $pick) {
                $pick = Select-ToolGroups -Text ([string]$Job.objective) -MaxGroups $maxGroups -Tools $catalogTools
            }
            $groups = @($pick.groups)
            $routeWhy = [string]$pick.why
        }
        }
    }
    if ($groups.Count) {
        $tools = Get-AgentToolSchemaCached $A -Groups $groups -Privacy ([string]$Job.privacy)
        # A scope with nothing in it would otherwise leave the run blind. Give it
        # the focused minimal set, not the whole registry: the discovery pair is
        # in it, so every tool is still one search away.
        if (-not @($tools).Count) {
            $routeWhy = ($routeWhy + ' (no tools in scope - minimal)')
            $tools = Get-FocusedToolSchema -A $A -Objective ([string]$Job.objective) -Privacy ([string]$Job.privacy)
        }
    } elseif ($runProfile) {
        $tools = Get-AgentToolSchemaCached $A -ToolProfile $runProfile -Privacy ([string]$Job.privacy)
    } else {
        # No group matched. The full registry is never the fallback: on a large
        # window it costs tens of thousands of tokens for a general question, and
        # on a small one it is truncated. Minimal plus the tools that match the
        # objective keeps the discovery pair in front of the model.
        # DEBBIE_TOOL_FULL_ON_NO_MATCH=1 restores the old behaviour for comparison.
        if ([string]$env:DEBBIE_TOOL_FULL_ON_NO_MATCH -match '^(1|true|yes|on)$') {
            $tools = Get-AgentToolSchemaCached $A -Privacy ([string]$Job.privacy)
            $routeWhy = 'no group matched - full set (opt-in)'
        } else {
            $tools = Get-FocusedToolSchema -A $A -Objective ([string]$Job.objective) -Privacy ([string]$Job.privacy)
            $routeWhy = 'no group matched - minimal + discovery'
        }
    }
    try {
        $registered = 0
        try { $registered = @(Get-AgentTools -A $A -Profile 'full').Count } catch { }
        Write-ToolRouteLog ('scope=' + $(if ($scope) { [string]$scope.id } else { 'profile:' + $runProfile }) +
            ' groups=' + ((@($groups) -join ',') -replace '^$', '-') +
            ' exposedTools=' + @($tools).Count +
            '/' + $registered +
            ' promptChars=' + [int]($estimate * 3.2) +
            ' why=' + $routeWhy)
    } catch { }
    # Remembered on the job so the dispatcher can refuse an out-of-scope tool that
    # the model reached through tools_search. Exposure is the offer; this is the
    # boundary.
    try { $Job.toolScopeGroups = @($groups) } catch { }
    $toolTokens = 0
    try {
        $toolTokens = [int][math]::Ceiling((ConvertTo-Json -InputObject ([object[]]$tools) -Depth 12 -Compress).Length / 3.2)
    } catch { }
    $served = $false
    try { $served = [bool]$Job.contextServed } catch { }
    $fullToolTokens = $toolTokens
    $mcpDropped = 0
    $usedMinimal = $false
    $quietBudget = $false
    $budgetWhat = ''
    # An admin-chat run is started by a WhatsApp message, so its objective is always
    # the same generic "call wa_admin_pending and do what it says": matching tools on
    # the objective's words therefore finds nothing, and the request (mail, calendar)
    # only arrives later, inside a tool result. Offer its allowlist instead - the same
    # list the dispatch guard enforces, so the run can use everything it is permitted
    # to and nothing else. Without this a 32k model got ten core tools, no mail tool,
    # and spent its three sends on "on it" messages.
    if ($served -and $limit -gt 0 -and $toolTokens -gt 0 -and (($estimate + $toolTokens) -gt [int]($limit * 0.9)) -and ([string]$Job.schedule -eq 'admin-chat')) {
        $allow = @(Get-RemoteChatToolNames)
        $safe = @()
        foreach ($t in @($tools)) { if ($allow -contains [string]$t.function.name) { $safe += $t } }
        $safeTokens = 0
        if ($safe.Count) {
            try { $safeTokens = [int][math]::Ceiling((ConvertTo-Json -InputObject ([object[]]$safe) -Depth 12 -Compress).Length / 3.2) } catch { $safeTokens = 0 }
        }
        if ($safeTokens -gt 0 -and ($estimate + $safeTokens) -le [int]($limit * 0.95)) {
            $mcpDropped = (@($tools).Count - @($safe).Count)
            $tools = $safe
            $toolTokens = $safeTokens
            $usedMinimal = $true
            $budgetWhat = ('the {0} tools an admin-chat run is allowed to use were offered' -f $safe.Count)
        }
    }
    if (-not $usedMinimal -and $served -and $limit -gt 0 -and $toolTokens -gt 0 -and (($estimate + $toolTokens) -gt [int]($limit * 0.9))) {
        # Straight to discovery: minimal + tools_search/tools_run. The old middle
        # stage kept every built-in schema and dropped only the MCP ones (~27k),
        # which still made every cloud turn pay 27k for a one-line question. The
        # discovery pair reaches every tool from ~3k, so there is no reason to
        # carry 27k of schemas to save a single search call.
        $small = $null
        $smallTokens = 0
        try {
            # The core tools plus the ones this task actually names. One
            # implementation, shared with the no-match path, so "check my email"
            # brings mail_list whether the window is small or the router is unsure.
            $small = @(Get-FocusedToolSchema -A $A -Objective ([string]$Job.objective) -Privacy ([string]$Job.privacy) -Extra 6)
            $smallTokens = [int][math]::Ceiling((ConvertTo-Json -InputObject ([object[]]$small) -Depth 12 -Compress).Length / 3.2)
        } catch { }
            if ($smallTokens -gt 0 -and $smallTokens -lt $toolTokens) {
                $usedMinimal = $true
                $tools = $small
                # The minimal set carries tools_search/tools_run, so nothing is
                # unreachable and the budget note would be noise, not a warning.
                if (@($small | Where-Object { [string]$_.function.name -eq 'tools_search' }).Count) { $quietBudget = $true }
            }
        }
        # One note, once per run: a fact about the model, not something that
        # happened at each step. It says what was left out and what would fix it,
        # so a transcript is not mostly budget chatter.
        if (-not $Job.budgetNoted -and -not $quietBudget -and ($usedMinimal -or $mcpDropped -gt 0)) {
            $Job.budgetNoted = $true
            $what = $(if ($budgetWhat) {
                    [string]$budgetWhat
                } elseif ($usedMinimal) {
                    'only the ten core tools plus any this task names were offered'
                } else {
                    'every built-in tool is offered, without the ' + $mcpDropped + ' MCP tools'
                })
            [void](Add-AgentStep $Job ([pscustomobject]@{
                i    = $Job.step
                kind = 'note'
                text = ("the model's window is " + [int][math]::Floor($limit / 1024) + "k and the full tool set needs about " +
                    [int][math]::Ceiling($fullToolTokens / 1024) + "k tokens, so " + $what +
                    ". Raise the model's served context (or trim the tool list) to offer all of it.")
            }))
        }

    # What this turn offered. Kept for diagnostics - the transcript can show what
    # the model was actually given without re-deriving it.
    try {
        $Job.offeredTools = @($tools | ForEach-Object { [string]$_.function.name } | Where-Object { $_ })
    } catch { }

    $body = [ordered]@{
        model          = $Job.model
        messages       = $messages
        stream         = $true
        temperature    = 0.2
        tools          = $tools
        tool_choice    = 'auto'
        stream_options = @{ include_usage = $true }
    }
    # Cloud engines reason without limit unless told otherwise: glm-5.4 spent 70,980
    # characters of reasoning on one step, listing shop names it might try, and burned
    # the run's whole budget without writing an answer. Measured on this key:
    # reasoning_effort=low takes that call from 101 reasoning characters to 0 on
    # glm-5.4 / glm-5.3-flash / deepseek-v4.1-flash and leaves the tool call intact.
    # Native Ollama ignores this field; it gets think=false on its own path.
    if ([string]$Job.engine -ne 'ollama' -or ([string]$Job.host) -match '/v1$') {
        $body['reasoning_effort'] = 'low'
    }
    $json = ConvertTo-Json -InputObject $body -Depth 12 -Compress

    # Instrument this turn for the LLM tab. A run calls the engine directly, so
    # the proxy never saw it; these helpers live in this module because a job
    # runspace imports only this module. Every call is wrapped, because a monitor
    # fault must never fail a run.
    $mon = $null
    try { $mon = $A.Monitor } catch { }
    $turnExch = $null
    $turnStart = Now-Unix
    if ($mon) {
        try { $turnExch = Start-AgentModelCall $mon ([string]$Job.model) ([string]$Job.objective) } catch { }
    }

    $client = [System.Net.Http.HttpClient]::new()
    $client.Timeout = [TimeSpan]::FromSeconds(600)

    # A stream can stall forever. A thinking model keeps dribbling tokens that
    # never become an answer, so the 120s read timeout below never fires - data
    # is still arriving. The job has a time budget; enforce it here as well,
    # because the loop only checks between steps, which is when it cannot help.
    $deadline = 0.0
    if ($Job.started -and $Job.maxSeconds) { $deadline = [double]$Job.started + [double]$Job.maxSeconds }
    $timedOut = $false

    $resp = $null
    $attempt = 0
    while ($true) {
        $attempt++
        # A request object cannot be resent, so build one per attempt.
        $req = [System.Net.Http.HttpRequestMessage]::new(
            [System.Net.Http.HttpMethod]::Post, (Get-ChatCompletionsUrl $Job.host))
        $req.Content = [System.Net.Http.StringContent]::new($json, [System.Text.Encoding]::UTF8, 'application/json')
        try { $req.Headers.Add('Accept', 'text/event-stream') } catch { }
        # A remote provider needs its own credential on every turn. Local engines
        # have no key, so this is a no-op for them.
        $jobKey = [string]$Job.apiKey
        if ($jobKey) {
            try { $req.Headers.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $jobKey) } catch { }
        }

        $resp = $client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        if ($resp.IsSuccessStatusCode) { break }

        $errBody = ''
        try { $errBody = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult() } catch { }

        # LM Studio aborts the engine on the first touch after an idle unload and
        # answers 400 "Engine protocol startup was aborted". A retry a few
        # seconds later loads the model normally.
        #
        # Cloud providers also answer 5xx under load, intermittently and without
        # touching the request: the same 41-tool body that returned 500 five times
        # in a row answered 200 for every truncation minutes later. A run that dies
        # on the first 500 loses everything it had done, so those are retried too.
        $code = [int]$resp.StatusCode
        $retryable = (($resp.StatusCode -in @('BadRequest', 'ServiceUnavailable')) -and
                      ($errBody -match '(?i)load|startup|aborted')) -or
                     ($code -in @(429, 500, 502, 503, 504))
        try { $resp.Dispose() } catch { }
        if ($retryable -and $attempt -lt 4) {
            Start-Sleep -Seconds ([Math]::Min(15, 3 * $attempt))
            continue
        }

        $client.Dispose()
        if ($mon -and $turnExch) {
            try {
                Complete-AgentModelCall $mon $turnExch $null $null ([math]::Max(0.0, ((Now-Unix) - $turnStart))) $code ('HTTP ' + $code + ' ' + (Clip-Text $errBody 200))
            } catch { }
        }
        # Keep the exact body a provider rejected. "HTTP 500" on its own is
        # unactionable, and in practice it is one bad tool schema among a hundred -
        # with the body in hand it can be replayed and bisected in a minute.
        try {
            [System.IO.File]::WriteAllText('/data/logs/last-request-failed.json', ('# HTTP ' + $code + "`n" + $json))
        } catch { }
        Write-JobTokenUsage -A $A -Job $Job -Source 'turn' -PromptChars $json.Length `
            -DurationMs ([long]([math]::Max(0.0, ((Now-Unix) - $turnStart)) * 1000)) -Ok $false
        throw ("model call failed: HTTP " + $code + " " + (Clip-Text $errBody 600))
    }

    $stream = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
    $decoder = [System.Text.Encoding]::UTF8.GetDecoder()
    $buf = New-Object byte[] 8192
    $lineBuf = ''

    $text = ''
    $think = ''
    $calls = @{}          # index -> @{ id; name; args }
    $promptTokens = $null
    $completionTokens = $null
    $cachedTokens = $null
    $deltaCount = 0

    while ($true) {
        if ($Job.cancelled) { break }

        $readSeconds = 120
        if ($deadline -gt 0) {
            $left = $deadline - (Now-Unix)
            if ($left -le 5) { $timedOut = $true; break }
            if ($left -lt $readSeconds) { $readSeconds = [Math]::Max(5, [int]$left) }
        }

        $cts = [System.Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($readSeconds))
        try { $n = $stream.ReadAsync($buf, 0, $buf.Length, $cts.Token).GetAwaiter().GetResult() }
        catch { break }
        finally { try { $cts.Dispose() } catch { } }
        if ($n -le 0) { break }

        $chars = New-Object char[] $n
        $got = $decoder.GetChars($buf, 0, $n, $chars, 0)
        if ($got -le 0) { continue }
        $lineBuf += (New-Object string($chars, 0, $got))

        while ($lineBuf.Contains("`n")) {
            $idx = $lineBuf.IndexOf("`n")
            $line = $lineBuf.Substring(0, $idx).TrimEnd("`r")
            $lineBuf = $lineBuf.Substring($idx + 1)
            if (-not $line) { continue }
            if ($line.StartsWith('data:')) { $line = $line.Substring(5).Trim() }
            if (-not $line -or $line -eq '[DONE]') { continue }
            if (-not $line.StartsWith('{')) { continue }

            $obj = $null
            try { $obj = $line | ConvertFrom-Json } catch { continue }
            if (-not $obj) { continue }

            if ($obj.usage) {
                if ($null -ne $obj.usage.prompt_tokens) { $promptTokens = $obj.usage.prompt_tokens }
                if ($null -ne $obj.usage.completion_tokens) { $completionTokens = $obj.usage.completion_tokens }
                if ($obj.usage.prompt_tokens_details -and $null -ne $obj.usage.prompt_tokens_details.cached_tokens) {
                    $cachedTokens = $obj.usage.prompt_tokens_details.cached_tokens
                } elseif ($null -ne $obj.usage.cached_tokens) {
                    $cachedTokens = $obj.usage.cached_tokens
                } elseif ($null -ne $obj.usage.cache_read_input_tokens) {
                    $cachedTokens = $obj.usage.cache_read_input_tokens
                }
            }

            $choice = $null
            if ($obj.choices -and $obj.choices.Count -gt 0) { $choice = $obj.choices[0] }
            if (-not $choice) { continue }
            $delta = $choice.delta
            if (-not $delta) { continue }

            $reason = $delta.reasoning
            if (-not $reason) { $reason = $delta.reasoning_content }
            if ($reason) {
                $think += [string]$reason
                # Show it as it arrives: a thinking model can spend minutes here,
                # and an empty panel looks like a hang.
                $Job.liveThink = $think
            }

            if ($delta.content) {
                $piece = [string]$delta.content
                $text += $piece
                $deltaCount++
                $Job.live += $piece
                $Job.liveThink = $think
                # Batch the monitor feed: a per-token lock would fight the /events
                # loop for the same state every few milliseconds.
                if ($mon -and $turnExch -and ($deltaCount % 8 -eq 0)) {
                    try { Add-AgentLiveText $mon $turnExch $piece } catch { }
                }
            }

            if ($delta.tool_calls) {
                foreach ($tc in (To-Array $delta.tool_calls)) {
                    $ix = 0
                    if ($null -ne $tc.index) { $ix = [int]$tc.index }
                    if (-not $calls.ContainsKey($ix)) {
                        $calls[$ix] = @{ id = ''; name = ''; args = '' }
                    }
                    $slot = $calls[$ix]
                    if ($tc.id) { $slot.id = [string]$tc.id }
                    if ($tc.function) {
                        if ($tc.function.name) { $slot.name += [string]$tc.function.name }
                        # arguments arrive as fragments in OpenAI-compatible streams
                        if ($null -ne $tc.function.arguments) { $slot.args += [string]$tc.function.arguments }
                    }
                    $calls[$ix] = $slot
                }
            }
        }
    }

    try { $stream.Dispose() } catch { }
    try { $resp.Dispose() } catch { }
    try { $client.Dispose() } catch { }

    # Close the monitor exchange and count the call. $completionTokens is filled
    # from the usage chunk, or from the delta count when the engine omits it.
    $turnSecs = [math]::Max(0.0, ((Now-Unix) - $turnStart))
    if ($mon -and $turnExch) {
        try {
            Complete-AgentModelCall $mon $turnExch $promptTokens $completionTokens $turnSecs 200
        } catch { }
    }

    $reportedCompletionTokens = $completionTokens
    if ($null -eq $completionTokens) { $completionTokens = $deltaCount }

    $ordered = @()
    foreach ($k in ($calls.Keys | Sort-Object)) {
        $c = $calls[$k]
        if (-not $c.name) { continue }
        $ordered += [pscustomobject]@{
            id        = $(if ($c.id) { $c.id } else { 'call_' + $Job.id + '_' + $Job.step + '_' + $k })
            name      = $c.name
            arguments = $c.args
        }
    }

    $completionChars = $text.Length + $think.Length
    foreach ($c in $ordered) { $completionChars += ([string]$c.name).Length + ([string]$c.arguments).Length }
    Write-JobTokenUsage -A $A -Job $Job -Source 'turn' `
        -PromptTokens $promptTokens -CompletionTokens $reportedCompletionTokens -CachedTokens $cachedTokens `
        -PromptChars $json.Length -CompletionChars $completionChars `
        -DurationMs ([long]($turnSecs * 1000)) -ToolCalls $ordered.Count -Ok $true

    if ($timedOut) {
        $what = $(
            if (-not $text.Trim() -and $think.Length -gt 0) {
                "it reasoned for the whole budget and never wrote an answer - that is the model, not the tool: give it more seconds, or pick a model that does not think out loud"
            } elseif (-not $text.Trim()) {
                "it produced nothing at all - the model is too slow for this prompt, or the engine is busy"
            } else {
                "it was still writing when the budget ran out"
            }
        )
        Add-AgentStep $Job ([pscustomobject]@{
            i    = $Job.step
            kind = 'note'
            text = ("time budget reached ($([int]$Job.maxSeconds)s) while the model was still generating: " + $what)
        })
    }

    return [pscustomobject]@{
        text         = $text
        thinking     = $think
        toolCalls    = $ordered
        promptTokens = $promptTokens
        genTokens    = $completionTokens
        timedOut     = $timedOut
    }
}

