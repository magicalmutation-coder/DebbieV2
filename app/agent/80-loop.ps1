# agent\80-loop.ps1
#
# The decide -> act -> observe loop, reviewer, verification.
#
# Dot-sourced into agent-core.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

# --------------------------------------------------------------------------
# the loop
# --------------------------------------------------------------------------

function Add-AgentStep {
    param($Job, $Step)

    $Job.steps.Add($Step)
    while ($Job.steps.Count -gt 200) { $Job.steps.RemoveAt(0) }
}

function Get-TokenEstimate {
    # Rough, deliberate: ~3.2 chars per token for prose, less for code. Only used
    # to decide when to trim and what to display, never for billing.
    param($Messages)

    $chars = 0
    foreach ($m in (To-Array $Messages)) {
        if ($null -eq $m) { continue }
        if ($m.content -is [string]) { $chars += $m.content.Length }
        elseif ($m.content) {
            try { $chars += (ConvertTo-Json -InputObject $m.content -Compress -Depth 6).Length } catch { }
        }
        if ($m.tool_calls) {
            try { $chars += (ConvertTo-Json -InputObject $m.tool_calls -Compress -Depth 6).Length } catch { }
        }
    }
    return [int][math]::Ceiling($chars / 3.2)
}

function Get-ModelContext {
    # The context window for this job's model, asked once per job and cached on it.
    #
    # The trained maximum (262k for gemma4) is not what the server allocates: for a
    # resident model /api/ps reports the real value, and it is usually 4-32k. Using
    # the trained max made the 85% trim never fire, so long runs silently overflowed.
    param($Job)

    if ($Job.contextLimit -gt 0) { return [int]$Job.contextLimit }

    $limit = 0
    $client = $null
    $fromResident = $false
    # Did a server tell us the window it actually serves? A guess (the trained
    # maximum, or 8192 as a last resort) must not change what tools are offered.
    $served = $false

    # A provider's base URL carries the OpenAI route (Ollama Cloud is
    # 'https://ollama.com/v1'), but the native probes below live at the server
    # root. '/v1/api/ps' is a 404, and the catch turned that into a silent 8192
    # for every cloud model. Keep the OpenAI base for '/models' and strip the
    # route for the native calls.
    $apiRoot = ([string]$Job.host).TrimEnd('/') -replace '/v1$', ''

    # What the server actually gave this model, if it is resident.
    try {
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromSeconds(4)
        $json = $client.GetStringAsync($apiRoot + '/api/ps').GetAwaiter().GetResult()
        $o = $json | ConvertFrom-Json
        foreach ($m in (To-Array $o.models)) {
            if ($m.name -eq $Job.model -and $m.context_length) {
                $limit = [int]$m.context_length
                $fromResident = $true
                $served = $true
                break
            }
        }
    } catch { }

    # An OpenAI-compatible server (Colibri, Copilot, a cloud provider) reports
    # the window it really serves on /models. Ask before guessing: a 16k server
    # and a 256k one must not look the same to the trimmer or the tool budget.
    if ($limit -le 0 -and $Job.engine -notin @('ollama', 'lmstudio')) {
        try {
            if (-not $client) {
                $client = [System.Net.Http.HttpClient]::new()
                $client.Timeout = [TimeSpan]::FromSeconds(5)
            }
            $json = $client.GetStringAsync($Job.host.TrimEnd('/') + '/models').GetAwaiter().GetResult()
            $o = $json | ConvertFrom-Json
            foreach ($m in (To-Array $o.data)) {
                if ($m.id -ne $Job.model) { continue }
                if ($m.context_length) { $limit = [int]$m.context_length }
                elseif ($m.max_model_len) { $limit = [int]$m.max_model_len }
                if ($limit -gt 0) { $served = $true; break }
            }
        } catch { }
    }

    # Otherwise the model's own metadata.
    if ($limit -le 0 -and $Job.engine -eq 'ollama') {
        # Not resident yet. Ask Ollama to load it now with a native warm-up, then
        # re-read /api/ps: without this the first turn of a fresh model was
        # measured against the trained maximum (or 8192) and the app sent a
        # 55k-token request into a 16k window, which Ollama truncates silently.
        # The warm-up costs the load the run would pay anyway.
        try {
            $body = ConvertTo-Json -Compress -InputObject ([ordered]@{
                    model = $Job.model; prompt = ''; stream = $false; keep_alive = '5m'
                    options = @{ num_predict = 1 }
                })
            $content = [System.Net.Http.StringContent]::new($body, [System.Text.Encoding]::UTF8, 'application/json')
            $warm = [System.Net.Http.HttpClient]::new()
            $warm.Timeout = [TimeSpan]::FromSeconds(180)
            try { [void]$warm.PostAsync($apiRoot + '/api/generate', $content).GetAwaiter().GetResult() } finally { $warm.Dispose() }
            if (-not $client) {
                $client = [System.Net.Http.HttpClient]::new()
                $client.Timeout = [TimeSpan]::FromSeconds(5)
            }
            $json = $client.GetStringAsync($apiRoot + '/api/ps').GetAwaiter().GetResult()
            $o = $json | ConvertFrom-Json
            foreach ($m in (To-Array $o.models)) {
                if ($m.name -eq $Job.model -and $m.context_length) {
                    $limit = [int]$m.context_length
                    $fromResident = $true
                    $served = $true
                    break
                }
            }
        } catch { }
    }

    # Otherwise the model's own metadata.
    if ($limit -le 0) {
        try {
            if (-not $client) {
                $client = [System.Net.Http.HttpClient]::new()
                $client.Timeout = [TimeSpan]::FromSeconds(5)
            }
            if ($Job.engine -eq 'lmstudio') {
                $json = $client.GetStringAsync($Job.host + '/api/v0/models').GetAwaiter().GetResult()
                $o = $json | ConvertFrom-Json
                foreach ($m in (To-Array $o.data)) {
                    if ($m.id -eq $Job.model -and $m.max_context_length) {
                        $limit = [int]$m.max_context_length
                        $served = $true
                        break
                    }
                }
            } else {
                $body = ConvertTo-Json -InputObject ([ordered]@{ model = $Job.model }) -Compress
                $content = [System.Net.Http.StringContent]::new($body, [System.Text.Encoding]::UTF8, 'application/json')
                $resp = $client.PostAsync($apiRoot + '/api/show', $content).GetAwaiter().GetResult()
                $json = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                $o = $json | ConvertFrom-Json
                if ($o.model_info) {
                    foreach ($p in $o.model_info.PSObject.Properties) {
                        if ($p.Name -like '*context_length') { $limit = [int]$p.Value; break }
                    }
                }
            }
        } catch { $limit = 0 }
    }

    if ($client) { try { $client.Dispose() } catch { } }
    if ($limit -le 0) { $limit = 8192 }

    # A trained maximum is a guess until the server has loaded the model, so cap
    # it. A value from /api/ps is what was actually allocated: honour it, and do
    # not cache the guess, so the next turn picks up the real number.
    if (-not $fromResident -and $limit -gt 32768) { $limit = 32768 }

    if ($fromResident) { $Job.contextLimit = $limit }
    # Remember whether this number was served or guessed: Invoke-ModelTurn only
    # shrinks the tool set when a server actually said the window is small.
    try { $Job | Add-Member -NotePropertyName contextServed -NotePropertyValue $served -Force } catch { }
    return $limit
}

function Get-ModelCaps {
    # tools / vision / context for one model, for the picker's benefit.
    param($Job)

    $caps = [pscustomobject]@{ tools = $null; vision = $null; context = 0 }
    $client = $null
    # Same route stripping as Get-ModelLimit: the base URL is the OpenAI route,
    # so '/api/show' has to be asked at the server root.
    $apiRoot = ([string]$Job.host).TrimEnd('/') -replace '/v1$', ''
    try {
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromSeconds(5)

        if ($Job.engine -eq 'lmstudio') {
            $json = $client.GetStringAsync($Job.host + '/api/v0/models').GetAwaiter().GetResult()
            $o = $json | ConvertFrom-Json
            foreach ($m in (To-Array $o.data)) {
                if ($m.id -ne $Job.model) { continue }
                $caps.context = [int]$m.max_context_length
                $caps.vision = ([string]$m.type -eq 'vlm')
                if ($m.capabilities) { $caps.tools = (@($m.capabilities) -contains 'tool_use') }
                break
            }
        } else {
            $body = ConvertTo-Json -InputObject ([ordered]@{ model = $Job.model }) -Compress
            $content = [System.Net.Http.StringContent]::new($body, [System.Text.Encoding]::UTF8, 'application/json')
            $resp = $client.PostAsync($apiRoot + '/api/show', $content).GetAwaiter().GetResult()
            $o = ($resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()) | ConvertFrom-Json
            if ($o.capabilities) {
                $caps.tools = (@($o.capabilities) -contains 'tools')
                $caps.vision = (@($o.capabilities) -contains 'vision')
            }
            if ($o.model_info) {
                foreach ($p in $o.model_info.PSObject.Properties) {
                    if ($p.Name -like '*context_length') { $caps.context = [int]$p.Value; break }
                }
            }
        }
    } catch { } finally {
        if ($client) { try { $client.Dispose() } catch { } }
    }
    return $caps
}

function Initialize-ModelLoad {
    # LM Studio JIT-loads on demand using the model's MAXIMUM context, which
    # trips its memory guardrail on big-context models and answers 400 "Engine
    # protocol startup was aborted". Loading explicitly with a sane context
    # first avoids that entirely.
    param($Job)

    if ($Job.engine -ne 'lmstudio') { return }

    $body = ConvertTo-Json -InputObject ([ordered]@{
        model          = $Job.model
        context_length = 8192
    }) -Compress

    $client = [System.Net.Http.HttpClient]::new()
    $client.Timeout = [TimeSpan]::FromSeconds(240)
    try {
        $content = [System.Net.Http.StringContent]::new($body, [System.Text.Encoding]::UTF8, 'application/json')
        $resp = $client.PostAsync($Job.host + '/api/v1/models/load', $content).GetAwaiter().GetResult()
        try { $resp.Dispose() } catch { }
    } catch {
        # not fatal: the model call itself will report the real error
    } finally {
        try { $client.Dispose() } catch { }
    }
}

function Test-AgentVerify {
    # Objective checks a job can declare. If any fail, "done" is refused and the
    # real errors go back to the model — outside evidence, not self-assessment.
    param($A, $Job)

    $spec = To-Array $Job.verify
    if ($spec.Count -eq 0) { return [pscustomobject]@{ ok = $true; results = @() } }

    $results = @()
    foreach ($check in $spec) {
        $type = [string]$check.type
        $ok = $false
        $detail = ''
        try {
            switch ($type) {
                'file_exists' {
                    $p = Resolve-AgentPath $A ([string]$check.path) -FallbackToRoot
                    $ok = Test-Path -LiteralPath $p
                    $detail = $(if ($ok) { "exists: $($check.path)" } else { "missing: $($check.path)" })
                }
                'file_contains' {
                    $p = Resolve-AgentPath $A ([string]$check.path) -FallbackToRoot
                    if (Test-Path -LiteralPath $p) {
                        $text = [System.IO.File]::ReadAllText($p)
                        $needle = [string]$check.text
                        $ok = $text.Contains($needle)
                        $detail = $(if ($ok) { "found '$needle' in $($check.path)" } else { "'$needle' not found in $($check.path)" })
                    } else { $detail = "missing: $($check.path)" }
                }
                'exit_zero' {
                    $cmd = [string]$check.command
                    $r = Start-SandboxedProcess -Command $cmd -WorkingDirectory $A.Workspace -TimeoutSec 120
                    $ok = (-not $r.timedOut) -and ($r.exit -eq 0)
                    $tail = (([string]$r.stdout) + "`n" + ([string]$r.stderr)).Trim()
                    if ($tail.Length -gt 300) { $tail = $tail.Substring($tail.Length - 300) }
                    $detail = $(if ($ok) { "exit 0: $cmd" } else { "exit $($r.exit): $cmd`n$tail" })
                }
                'text_matches' {
                    $final = ''
                    foreach ($s in (To-Array $Job.steps)) { if ($s.kind -eq 'assistant' -and $s.text) { $final = [string]$s.text } }
                    $ok = ($final -match [string]$check.pattern)
                    $detail = $(if ($ok) { "answer matches /$($check.pattern)/" } else { "answer does not match /$($check.pattern)/" })
                }
                'file_absent' {
                    $p = Resolve-AgentPath $A ([string]$check.path) -FallbackToRoot
                    $ok = -not (Test-Path -LiteralPath $p)
                    $detail = $(if ($ok) { "absent: $($check.path)" } else { "should not exist: $($check.path)" })
                }
                default { $detail = "unknown check type: '$type' (was it sent correctly?)" }
            }
        } catch {
            $detail = "check error: $($_.Exception.Message)"
        }
        if (-not $type) {
            $type = 'malformed'
            $ok = $false
            if (-not $detail) { $detail = 'the check arrived without a type - check the evals.json entry' }
        }
        $results += [pscustomobject]@{ type = $type; ok = [bool]$ok; detail = $detail }
    }

    $failed = @($results | Where-Object { -not $_.ok })
    return [pscustomobject]@{ ok = ($failed.Count -eq 0); results = $results }
}

function Invoke-SecondOpinion {
    # Ask a *different* model to check the run: same objective, the tool calls it
    # made, and its final answer. This is the two-model mode - a reasoning worker
    # and a stronger reviewer - and it is deliberately one call, not a debate.
    #
    # Modes:
    #   verify - store the verdict and, if the reviewer rewrote the answer, add it
    #   repair - same, and if there are issues the worker gets one more round
    #            (bounded: +4 steps, once, guarded by $Job.repairUsed)
    param($A, $Job, $ArgsObj = $null)

    if (-not $Job -or -not $Job.secondModel) { return 'no second model is configured for this run' }
    $host_ = ''
    $kind = 'openai'
    try {
        if ($A.Settings -and $A.Settings.Engines -and $A.Settings.Engines.ContainsKey($Job.secondEngine)) {
            $host_ = [string]$A.Settings.Engines[$Job.secondEngine].host
            $kind = [string]$A.Settings.Engines[$Job.secondEngine].kind
        }
    } catch { }
    if (-not $host_) {
        try { $Job.secondError = "no host for engine '$($Job.secondEngine)'" } catch { }
        return $null
    }

    # The reviewer is another model, so the same boundary applies: a private run
    # may only be checked by something on this machine or the operator's LAN.
    if ([string]$Job.privacy -ne 'any') {
        $off = $true
        try { $off = Test-EngineOffDevice -A $A -Engine ([string]$Job.secondEngine) } catch { }
        if ($off) {
            try { $Job.secondError = "this run is private and '$($Job.secondEngine)' is off-device" } catch { }
            return 'second_opinion is off for this run: it is private, so only a model on this machine or your LAN may review it'
        }
    }

    # What the run actually delivered, as evidence a reviewer can judge:
    #   - the answer it is about to give (or one passed in)
    #   - every file the run wrote, patched, moved or created, with whether it
    #     still exists and a short excerpt of its content
    #   - the objective checks, when the run had any
    # A tool log was useless here: it says what was done, not whether the result
    # is right, and it tempted the reviewer to grade the process.
    $workerAnswer = ''
    if ($ArgsObj -and $ArgsObj.answer) { $workerAnswer = [string]$ArgsObj.answer }

    $baseDir = ''
    if ($Job.workDir) { $baseDir = [string]$Job.workDir }

    $delivered = @()
    $seen = @{}
    foreach ($s in (To-Array $Job.steps)) {
        if ([string]$s.kind -ne 'tool') { continue }
        if ([string]$s.tool -in @('second_opinion', 'ask_copilot')) { continue }
        if ([string]$s.tool -notin @('fs_write', 'fs_patch', 'fs_move', 'fs_mkdir', 'fs_delete')) { continue }

        $raw = ''
        try { $raw = [string]($s.args | ConvertFrom-Json).path } catch { }
        if (-not $raw) { continue }

        $full = $raw
        try { $full = Resolve-AgentPath $A $raw -FallbackToRoot -Base $baseDir } catch { }
        if ($seen.ContainsKey($full)) { continue }
        $seen[$full] = $true

        $exists = Test-Path -LiteralPath $full
        $isDir = $false
        if ($exists) { try { $isDir = [bool](Get-Item -LiteralPath $full -Force).PSIsContainer } catch { } }

        $excerpt = ''
        if ($exists -and -not $isDir) {
            try {
                $info = Get-Item -LiteralPath $full -Force
                if ($info.Length -le 200000) {
                    $text = [System.IO.File]::ReadAllText($full)
                    if ($text.Length -gt 500) { $text = $text.Substring(0, 500) + '...' }
                    $excerpt = $text
                }
            } catch { }
        }
        $delivered += [pscustomobject]@{ rel = $full; tool = [string]$s.tool; exists = $exists; dir = $isDir; excerpt = $excerpt }
    }

    $answerText = $workerAnswer
    foreach ($s in (To-Array $Job.steps)) {
        if ([string]$s.kind -eq 'assistant' -and $s.text) { $answerText = [string]$s.text }
    }
    if (-not $answerText.Trim()) { $answerText = '(the worker produced no final text)' }

    $filesText = ''
    foreach ($d in $delivered) {
        $state = $(if ($d.dir) { 'folder' } elseif ($d.exists) { 'exists' } else { 'DELETED' })
        $filesText += ("- {0} ({1}, {2})`n" -f $d.rel, $d.tool, $state)
        if ($d.excerpt) { $filesText += "  content:`n  " + ($d.excerpt -replace "`r?`n", "`n  ") + "`n" }
    }
    if (-not $filesText) { $filesText = '(the run did not write any files)' }
    if ($filesText.Length -gt 3500) { $filesText = $filesText.Substring(0, 3500) + "`n... (truncated)" }

    $verifyText = ''
    if ($Job.verifyResult) {
        $verifyText = "`nOBJECTIVE CHECKS:`n" + ($Job.verifyResult | ConvertTo-Json -Depth 5 -Compress)
    }

    # The objective often tells the worker to call this tool ("then call
    # second_opinion"). Sending that sentence makes the reviewer judge whether the
    # tool was called - which is circular, since it is running right now.
    $objectiveForReview = [string]$Job.objective
    try {
        $keep = @($objectiveForReview -split '(?<=[.!?])\s+' | Where-Object { $_ -notmatch 'second[ _]?opinion' })
        if ($keep.Count -and ($keep -join ' ').Trim()) { $objectiveForReview = ($keep -join ' ').Trim() }
    } catch { }

    $prompt = @(
        'You are the reviewer on a two-model run. Another model did the work; you decide whether the result is right.'
        ''
        'Judge ONLY whether the DELIVERED WORK below satisfies the OBJECTIVE.'
        '- The objective may mention tools or steps. Ignore that part: it is the worker private instruction, not something you can see or score.'
        '- A file whose content is what was asked counts as success, even if the final answer text is short.'
        '- A short answer that says the right thing is a pass. Missing work, wrong content or a failed job is a fail.'
        '- Ignore capitalisation, punctuation, spacing and wording. "OK." answers "reply with the word ok". A different but equally correct sentence is a pass.'
        '- Only fail when something the objective asked for is missing, wrong, or contradicted by the evidence.'
        '- Never mention tools, steps, or this review in your verdict.'
        ''
        'OBJECTIVE:'
        $objectiveForReview
        ''
        'DELIVERED ANSWER:'
        $answerText
        ''
        'FILES THE RUN TOUCHED:'
        $filesText
        $verifyText
        ''
        'Answer with exactly these three headings and nothing else:'
        'VERDICT: pass | partial | fail'
        'ISSUES: one short bullet per real problem, or "none"'
        'FINAL: what the operator should read. If the work is right, keep the answer above; if it is wrong, write the corrected answer.'
    ) -join "`n"

    $body = [ordered]@{
        model    = $Job.secondModel
        messages = @(
            @{ role = 'system'; content = 'You are a terse reviewer. Facts and verdicts only.' },
            @{ role = 'user'; content = $prompt }
        )
        stream   = $false
    }
    $base = $host_.TrimEnd('/')
    $url = $(if ($kind -eq 'ollama' -and $base -notmatch '/v1$') { $base + '/api/chat' } else { Get-ChatCompletionsUrl $host_ })
    if ($kind -eq 'ollama' -and $base -notmatch '/v1$') {
        # Native Ollama: thinking models otherwise spend the call reasoning.
        $body['think'] = $false
        $body['options'] = @{ temperature = 0; num_predict = 700 }
    } else {
        $body['max_tokens'] = 700
        $body['temperature'] = 0
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromSeconds(120)
        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, $url)
        $req.Content = [System.Net.Http.StringContent]::new((ConvertTo-Json -InputObject $body -Depth 8 -Compress), [System.Text.Encoding]::UTF8, 'application/json')
        $dKey = [string]$Job.apiKey
        if ($dKey) { try { $req.Headers.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $dKey) } catch { } }
        $resp = $client.SendAsync($req).GetAwaiter().GetResult()
        $raw = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $client.Dispose()
        if (-not $resp.IsSuccessStatusCode) {
            Write-JobTokenUsage -A $A -Job $Job -Model ([string]$Job.secondModel) -Provider ([string]$Job.secondEngine) `
                -Source 'second-opinion' -PromptChars $prompt.Length `
                -DurationMs $sw.ElapsedMilliseconds -Ok $false
            try { $Job.secondError = "HTTP $([int]$resp.StatusCode): " + $raw.Substring(0, [Math]::Min(200, $raw.Length)) } catch { }
            return $null
        }

        $text = ''
        $o = $null
        try { $o = $raw | ConvertFrom-Json } catch { }
        if ($o) {
            if ($o.message -and $o.message.content) { $text = [string]$o.message.content }
            elseif ($o.choices -and $o.choices.Count -gt 0) { $text = [string]$o.choices[0].message.content }
            if (-not $text -and $o.message -and $o.message.thinking) { $text = [string]$o.message.thinking }
        }
        $su = Get-ModelUsageFields $o
        Write-JobTokenUsage -A $A -Job $Job -Model ([string]$Job.secondModel) -Provider ([string]$Job.secondEngine) `
            -Source 'second-opinion' -PromptTokens $su.prompt_tokens -CompletionTokens $su.completion_tokens `
            -CachedTokens $su.cached_tokens -PromptChars $prompt.Length -CompletionChars $text.Length `
            -DurationMs $sw.ElapsedMilliseconds -Ok ([bool]$text.Trim())
        if (-not $text.Trim()) {
            try { $Job.secondError = 'the reviewer returned no text' } catch { }
            return $null
        }

        $verdict = 'unknown'
        $m = [regex]::Match($text, '(?im)^\s*VERDICT\s*:\s*([a-z]+)')
        if ($m.Success) {
            # Accept the plain English a model actually writes, not just the
            # three words we asked for.
            $word = $m.Groups[1].Value.ToLowerInvariant()
            switch ($word) {
                'pass'    { $verdict = 'pass' }
                'ok'      { $verdict = 'pass' }
                'yes'     { $verdict = 'pass' }
                'passed'  { $verdict = 'pass' }
                'partial' { $verdict = 'partial' }
                'mostly'  { $verdict = 'partial' }
                'fail'    { $verdict = 'fail' }
                'failed'  { $verdict = 'fail' }
                'no'      { $verdict = 'fail' }
                default   { $verdict = 'unknown' }
            }
        }

        $issues = ''
        $mi = [regex]::Match($text, '(?is)ISSUES\s*:\s*(.*?)(?:\r?\n\s*FINAL\s*:|$)')
        if ($mi.Success) { $issues = $mi.Groups[1].Value.Trim() }
        if ($issues -match '^(?i:none)\.?$') { $issues = '' }
        if ($verdict -ne 'pass' -and -not $issues) {
            # No reason given: that is an unfinished verdict, not a failure.
            # Showing "fail" with nothing behind it invents a problem.
            $verdict = 'unknown'
        }

        $final = ''
        $mf = [regex]::Match($text, '(?is)FINAL\s*:\s*(.*)$')
        if ($mf.Success) { $final = $mf.Groups[1].Value.Trim() }

        $opinion = [pscustomobject]@{
            engine  = [string]$Job.secondEngine
            model   = [string]$Job.secondModel
            verdict = $verdict
            issues  = $issues
            final   = $final
            text    = $text
            at      = (Now-Unix)
        }
        $Job.secondOpinion = $opinion
        Add-BridgeActivity -Kind 'opinion' -Model $opinion.model -Ok $true -Ms ([int]$sw.ElapsedMilliseconds) -Verdict $verdict -Job ([string]$Job.id) `
            -TokensIn ([int][Math]::Ceiling(([string]$prompt).Length / 4)) -TokensOut ([int][Math]::Ceiling($text.Length / 4))

        # Accounting, so "is it actually calling the second model?" has an
        # answer with a number in it. jobs\second-opinion-calls.json.
        try {
            $callsPath = Join-Path (Join-Path $script:AppRoot 'jobs') 'second-opinion-calls.json'
            $count = 0
            if (Test-Path -LiteralPath $callsPath) {
                try { $count = [int](Get-Content -LiteralPath $callsPath -Raw | ConvertFrom-Json).calls } catch { }
            }
            [pscustomobject]@{
                calls   = $count + 1
                lastAt  = (Now-Unix)
                engine  = [string]$Job.secondEngine
                model   = [string]$Job.secondModel
                verdict = $verdict
            } | ConvertTo-Json -Compress | Set-Content -LiteralPath $callsPath -Encoding utf8 -ErrorAction Stop
        } catch { }

        Add-AgentStep $Job ([pscustomobject]@{
            i    = $Job.step
            kind = 'note'
            text = ("second opinion ($($opinion.model)): " + $verdict +
                    $(if ($issues) { ' - ' + ($issues -replace "\r?\n", '; ') } else { '' }))
        })
        # A readable result for the model, not the object: this string is what
        # lands in the transcript and in the tool result.
        $summary = "verdict: $verdict`n"
        $summary += $(if ($issues) { "issues:`n$issues`n" } else { "issues: none`n" })
        if ($final) { $summary += "final:`n$final" }
        return $summary
    } catch {
        Write-JobTokenUsage -A $A -Job $Job -Model ([string]$Job.secondModel) -Provider ([string]$Job.secondEngine) `
            -Source 'second-opinion' -PromptChars $prompt.Length -DurationMs $sw.ElapsedMilliseconds -Ok $false
        try { $Job.secondError = $_.Exception.Message } catch { }
        Add-BridgeActivity -Kind 'opinion' -Model ([string]$Job.secondModel) -Ok $false -Detail $_.Exception.Message -Job ([string]$Job.id)
        return $null
    }
}

function Invoke-DelegateText {
    # Offload a self-contained piece of work to the second model, and return its
    # answer as text. This is the difference between "check my work" and "you
    # write this bit": a small local worker can hand a paragraph, an
    # explanation or a code snippet to a stronger model and paste back the
    # result, without spending local tokens or local VRAM on it.
    #
    # Deliberately text-only: the delegate has no tools and no filesystem. The
    # worker stays the only thing that can touch the machine.
    #
    # The engine/model can be passed in: ask_coder resolves Settings > Models by
    # task > Coding and calls this same path, so there is one HTTP shape, one set
    # of error messages and one activity row for both delegates.
    param($A, $Job, $ArgsObj, [string]$Engine = '', [string]$Model = '', [string]$Via = 'ask_copilot',
        [string]$DefaultSystem = '', [int]$DefaultMaxTokens = 700)

    $prompt = [string]$ArgsObj.prompt
    if (-not $prompt.Trim()) { return 'prompt is required: a self-contained question for the other model' }

    $engine = $Engine
    $model = $Model
    if (-not $engine -or -not $model) {
        $engine = [string]$Job.secondEngine
        $model = [string]$Job.secondModel
    }
    # The Copilot bridge is the always-available big model: no per-run second
    # model is needed for escalation. A run that picked one still wins.
    if ((-not $engine -or -not $model) -and $A.Settings -and $A.Settings.Engines -and
        $A.Settings.Engines.ContainsKey('copilot')) {
        $engine = 'copilot'
        $model = 'copilot'
    }
    if (-not $engine -or -not $model) {
        return 'no second model is configured for this run: pick one in the 2nd model list on the Agent bar'
    }

    # A private run may only talk to this machine or the operator's LAN. Refusing
    # here covers ask_copilot and ask_coder together, because both come through
    # this function. Silence would be worse than a refusal: the worker would think
    # it had a second opinion when nothing answered.
    if ([string]$Job.privacy -ne 'any') {
        $off = $true
        try { $off = Test-EngineOffDevice -A $A -Engine $engine } catch { }
        if ($off) {
            return ("this run is private, so '$Via' is off: only a model on this machine or your LAN may answer " +
                "(it wanted the '$engine' engine). Do the work yourself, or set the run to 'any' if the content is public.")
        }
    }

    $host_ = ''
    $kind = 'openai'
    try {
        if ($A.Settings -and $A.Settings.Engines -and $A.Settings.Engines.ContainsKey($engine)) {
            $host_ = [string]$A.Settings.Engines[$engine].host
            $kind = [string]$A.Settings.Engines[$engine].kind
        }
    } catch { }
    if (-not $host_) { return "no host for engine '$engine'" }

    $system = 'You are a second model doing one self-contained piece of work. Answer with the work itself: no preamble, no apology, no offer to help further.'
    if ($DefaultSystem) { $system = $DefaultSystem }
    if ($ArgsObj -and $ArgsObj.system) { $system = [string]$ArgsObj.system }

    $maxTokens = $DefaultMaxTokens
    if ($maxTokens -lt 64) { $maxTokens = 700 }
    if ($ArgsObj.maxTokens) { $maxTokens = [Math]::Min(4000, [Math]::Max(64, [int]$ArgsObj.maxTokens)) }

    $body = [ordered]@{
        model    = $model
        messages = @(
            @{ role = 'system'; content = $system },
            @{ role = 'user'; content = $prompt }
        )
        stream   = $false
    }
    $base = $host_.TrimEnd('/')
    if ($kind -eq 'ollama' -and $base -notmatch '/v1$') {
        $url = $base + '/api/chat'
        $body['think'] = $false
        $body['options'] = @{ temperature = 0.4; num_predict = $maxTokens }
    } else {
        $url = $(if ($base -match '/v1$') { $base + '/chat/completions' } else { $base + '/v1/chat/completions' })
        $body['max_tokens'] = $maxTokens
        $body['temperature'] = 0.4
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromSeconds(180)
        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, $url)
        $req.Content = [System.Net.Http.StringContent]::new((ConvertTo-Json -InputObject $body -Depth 8 -Compress), [System.Text.Encoding]::UTF8, 'application/json')
        $dKey = [string]$Job.apiKey
        if ($dKey) { try { $req.Headers.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $dKey) } catch { } }
        $resp = $client.SendAsync($req).GetAwaiter().GetResult()
        $raw = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $client.Dispose()
        $sw.Stop()

        if (-not $resp.IsSuccessStatusCode) {
            Write-JobTokenUsage -A $A -Job $Job -Model $model -Provider $engine -Source $Via `
                -PromptChars ($system.Length + $prompt.Length) -DurationMs $sw.ElapsedMilliseconds -Ok $false
            Add-BridgeActivity -Kind 'delegate' -Model $model -Ok $false -Ms ([int]$sw.ElapsedMilliseconds) -Detail ("HTTP " + [int]$resp.StatusCode) -Job ([string]$Job.id)
            return "the other model answered HTTP $([int]$resp.StatusCode): " + $raw.Substring(0, [Math]::Min(300, $raw.Length))
        }

        $o = $null
        try { $o = $raw | ConvertFrom-Json } catch { }
        $text = ''
        if ($o) {
            if ($o.message -and $o.message.content) { $text = [string]$o.message.content }
            elseif ($o.choices -and $o.choices.Count -gt 0) { $text = [string]$o.choices[0].message.content }
            if (-not $text -and $o.message -and $o.message.thinking) { $text = [string]$o.message.thinking }
        }
        $du = Get-ModelUsageFields $o
        Write-JobTokenUsage -A $A -Job $Job -Model $model -Provider $engine -Source $Via `
            -PromptTokens $du.prompt_tokens -CompletionTokens $du.completion_tokens -CachedTokens $du.cached_tokens `
            -PromptChars ($system.Length + $prompt.Length) -CompletionChars $text.Length `
            -DurationMs $sw.ElapsedMilliseconds -Ok ([bool]$text.Trim())
        if (-not $text.Trim()) {
            Add-BridgeActivity -Kind 'delegate' -Model $model -Ok $false -Ms ([int]$sw.ElapsedMilliseconds) -Detail 'no text' -Job ([string]$Job.id)
            return 'the other model returned no text'
        }

        Add-BridgeActivity -Kind 'delegate' -Model $model -Ok $true -Ms ([int]$sw.ElapsedMilliseconds) -Detail ($text.Substring(0, [Math]::Min(120, $text.Length))) -Job ([string]$Job.id) `
            -TokensIn ([int][Math]::Ceiling(([string]$prompt).Length / 4)) -TokensOut ([int][Math]::Ceiling($text.Length / 4))
        # Say who did the work and how long it took; the worker needs to know
        # this is not its own output.
        return (Clip-Text ("[written by $model via $Via, $($sw.ElapsedMilliseconds) ms]`n" + $text.Trim()) 12000)
    } catch {
        $sw.Stop()
        Write-JobTokenUsage -A $A -Job $Job -Model $model -Provider $engine -Source $Via `
            -PromptChars ($system.Length + $prompt.Length) -DurationMs $sw.ElapsedMilliseconds -Ok $false
        Add-BridgeActivity -Kind 'delegate' -Model $model -Ok $false -Ms ([int]$sw.ElapsedMilliseconds) -Detail $_.Exception.Message -Job ([string]$Job.id)
        return 'asking the other model failed: ' + $_.Exception.Message
    }
}

function Invoke-CodeDelegate {
    # ask_coder: the ask_copilot path, but the model is the coding one from
    # Settings > Models by task, resolved on every call so switching it takes
    # effect without a new run. A page is not a paragraph, so the answer budget
    # starts at 1800 tokens rather than 700.
    param($A, $Job, $ArgsObj)

    $pick = $null
    # A private run may not use the cloud coding model, but it should still be
    # able to write code: ask for a local one rather than letting the call fail
    # further down with nothing to show for it.
    $localOnly = [string]$Job.privacy -ne 'any'
    try { $pick = Get-TaskModel -A $A -Task 'code' -FallbackModel ([string]$Job.model) -FallbackEngine ([string]$Job.engine) -LocalOnly:$localOnly } catch { }
    if (-not $pick -or -not $pick.model) {
        return 'no coding model is available: name one in Settings > Models by task > Coding and app generation'
    }

    $system = 'You are a coding model. Return the complete code or file content that was asked for, ready to save. No preamble, no apology, no markdown fence unless asked for one, no offer to help further.'
    $r = Invoke-DelegateText -A $A -Job $Job -ArgsObj $ArgsObj -Engine ([string]$pick.engine) `
        -Model ([string]$pick.model) -Via 'ask_coder' -DefaultSystem $system -DefaultMaxTokens 1800

    if ($pick.note) {
        try {
            Add-AgentStep $Job ([pscustomobject]@{ i = $Job.step; kind = 'note'; text = ('ask_coder: ' + $pick.note) })
        } catch { }
    }
    return $r
}

function Invoke-AgentReview {
    # A second, cheap opinion on whether the run actually did the job. Uses the
    # same model, non-streaming, one short call. Failure here is not fatal.
    param($A, $Job)

    if (-not $A) { return }
    if ([int]$Job.step -le 0) { return }

    # The reviewer is a tool (second_opinion) so the operator can see the prompt
    # and the call in the transcript. This function is the fallback for a worker
    # that forgot: it runs only when the operator actually chose a verifying
    # second model, and never when the worker already asked.
    $logReview = {
        param([string]$msg)
        try {
            $p = Join-Path $A.Root 'jobs\second.log'
            [System.IO.File]::AppendAllText($p, ((Get-Date).ToString('HH:mm:ss') + " review: $msg`r`n"))
        } catch { }
    }
    & $logReview ("entered secondModel=[" + [string]$Job.secondModel + "] mode=[" + [string]$Job.secondMode + "] step=" + [string]$Job.step)

    $asked = @($Job.steps | Where-Object { [string]$_.tool -eq 'second_opinion' }).Count -gt 0
    if ($asked) { & $logReview 'worker already asked second_opinion; nothing to do'; return }

    if ($Job.secondModel -and $Job.secondMode -in @('verify', 'repair')) {
        try {
            $r = Invoke-SecondOpinion $A $Job
            $v = ''
            try { $v = [string]$Job.secondOpinion.verdict } catch { }
            & $logReview ("fallback verdict=[$v] err=[" + [string]$Job.secondError + "] result=[" + ((([string]$r) -replace "\r?\n", ' | ').Substring(0, [Math]::Min(90, ([string]$r).Length))) + "]")
        } catch {
            & $logReview ('fallback threw: ' + $_.Exception.Message)
        }
        return
    }

    if (-not $A.ReviewEnabled) { return }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('OBJECTIVE:')
    [void]$sb.AppendLine([string]$Job.objective)
    [void]$sb.AppendLine()
    [void]$sb.AppendLine('TOOL CALLS:')

    $n = 0
    foreach ($s in (To-Array $Job.steps)) {
        if ($s.kind -ne 'tool') { continue }
        $n++
        $res = ([string]$s.result) -replace "`r?`n", ' / '
        if ($res.Length -gt 280) { $res = $res.Substring(0, 280) + '...' }
        $argsText = [string]$s.args
        if ($argsText.Length -gt 160) { $argsText = $argsText.Substring(0, 160) + '...' }
        [void]$sb.AppendLine(("{0}. {1} {2} -> {3}" -f $n, $s.tool, $argsText, $res))
    }

    $final = ''
    foreach ($s in (To-Array $Job.steps)) { if ($s.kind -eq 'assistant' -and $s.text) { $final = [string]$s.text } }
    [void]$sb.AppendLine()
    [void]$sb.AppendLine('FINAL ANSWER:')
    [void]$sb.AppendLine($final)

    # Objective check results, if the job declared any. These outrank the reviewer.
    $checkLines = @()
    if ($Job.verifyResult -and (To-Array $Job.verifyResult.results).Count -gt 0) {
        foreach ($r in (To-Array $Job.verifyResult.results)) {
            $checkLines += ("- {0} {1}: {2}" -f $(if ($r.ok) { 'PASS' } else { 'FAIL' }), $r.type, $r.detail)
        }
    }
    if ($checkLines.Count -gt 0) {
        [void]$sb.AppendLine()
        [void]$sb.AppendLine('OBJECTIVE CHECKS (a program ran these; they outrank your opinion):')
        [void]$sb.AppendLine(($checkLines -join "`n"))
    }

    $prompt = @"
You are reviewing another agent's work. Be brief and sceptical.

$($sb.ToString())

Judge only from the evidence above. Reply in exactly this shape:
VERDICT: pass | partial | fail
then up to three short bullets, each starting with "- ".

Rules:
- Judge the OUTCOME, not the method. A goal reached by an unexpected route is still reached.
- If the objective was impossible (a file that does not exist, a command that cannot run) then
  correctly reporting that impossibility IS success.
- If OBJECTIVE CHECKS are listed and all PASS, the answer is pass unless the evidence clearly
  contradicts them; say so if it does.
- pass = the objective is demonstrably met. partial = some of it is done, or claimed but
  unverified. fail = not done, or the evidence contradicts the claim.
"@

    $body = ConvertTo-Json -InputObject ([ordered]@{
        model       = $Job.model
        messages    = @(@{ role = 'user'; content = $prompt })
        stream      = $false
        temperature = 0
        max_tokens  = 300
    }) -Compress

    $client = $null
    $reviewSw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromSeconds(90)
        $lKey = [string]$Job.apiKey
        if ($lKey) {
            try { $client.DefaultRequestHeaders.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $lKey) } catch { }
        }
        $content = [System.Net.Http.StringContent]::new($body, [System.Text.Encoding]::UTF8, 'application/json')
        $resp = $client.PostAsync((Get-ChatCompletionsUrl $Job.host), $content).GetAwaiter().GetResult()
        $json = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $reviewSw.Stop()
        $o = $json | ConvertFrom-Json
        $text = ''
        if ($o.choices -and $o.choices.Count -gt 0) { $text = [string]$o.choices[0].message.content }
        $rvu = Get-ModelUsageFields $o
        Write-JobTokenUsage -A $A -Job $Job -Source 'review' `
            -PromptTokens $rvu.prompt_tokens -CompletionTokens $rvu.completion_tokens -CachedTokens $rvu.cached_tokens `
            -PromptChars $prompt.Length -CompletionChars $text.Length `
            -DurationMs $reviewSw.ElapsedMilliseconds -Ok ([bool]$text.Trim())
        if (-not $text.Trim()) { return }

        $verdict = 'partial'
        if ($text -match '(?im)^\s*VERDICT:\s*(pass|partial|fail)') { $verdict = $Matches[1].ToLowerInvariant() }

        $Job.review = [pscustomobject]@{
            verdict = $verdict
            text    = (Clip-Text $text 2000)
            at      = (Now-Unix)
        }
    } catch {
        # no review rather than a failed run
    } finally {
        if ($client) { try { $client.Dispose() } catch { } }
    }
}

function Initialize-FeatureModules {
    # Feature modules are imported into the server's scope by features.psm1,
    # but a job runs in its own runspace with its own module table. Re-import
    # them here so a module-qualified handler resolves inside the job.
    param($A)

    foreach ($p in (To-Array $A.FeatureModulePaths)) {
        if (-not $p) { continue }
        if (-not (Test-Path -LiteralPath $p)) { continue }
        try { Import-Module $p -Force -DisableNameChecking -WarningAction SilentlyContinue } catch { }
    }
}

function Invoke-AgentLoop {
    param($A, $Job)

    $Job.status = 'running'
    $Job.started = Now-Unix
    Save-AgentJob $A $Job

    Initialize-ModelLoad $Job
    Initialize-FeatureModules $A

    # Starting MCP servers is slow and can fail per server; do it once, here,
    # so the tool schema for this job includes whatever actually came up.
    try { Initialize-Mcp $A } catch { }

    # What earlier runs learned, in front of the first turn. One LIKE query.
    try { [void](Add-MemoryContext $A $Job) } catch { }
    # The project's own history, when the run is filed under one.
    try { [void](Add-ProjectContext $A $Job) } catch { }
    # What the rest of a spawn_agents family has said (team_say lines).
    try { [void](Add-TeamContext $A $Job) } catch { }
    # A procedure that worked on a similar task before (skills\runbook-*.md).
    try { [void](Add-RunbookContext $A $Job) } catch { }
    # Who this run is, or who it can delegate to: the crew roster. Last, because it
    # frames everything above it - a specialist should read its persona before the
    # memories, and the foreman should read the roster knowing what it may hand out.
    try { [void](Add-CrewContext $A $Job) } catch { }
    # Saved shortcuts, so "open notepad" is a name rather than a path.
    try { [void](Add-LinksContext $A $Job) } catch { }

    $stopReason = 'step budget exhausted'

    try {
        while ($true) {
            if ($Job.cancelled) { $stopReason = 'cancelled'; break }
            # Goal mode trades a hard step cap for a hard ceiling: as long as the
            # checklist still has open items, buy it more room, twice.
            #
            # maxSteps 0 means "no step cap". The time budget below still stops
            # the run, and every model call is bounded by it, so 0 cannot hang.
            if ($Job.maxSteps -gt 0 -and $Job.step -ge $Job.maxSteps) {
                $pp = Get-PlanProgress $Job
                if ($Job.goal -and $pp.total -gt 0 -and -not $pp.complete -and [int]$Job.goalExtends -lt 2 -and $Job.step -lt 40) {
                    $Job.goalExtends = [int]$Job.goalExtends + 1
                    $Job.maxSteps = [Math]::Min(200, [Math]::Max($Job.maxSteps + 6, $Job.step + 6))
                    Add-AgentStep $Job ([pscustomobject]@{
                        i    = $Job.step
                        kind = 'note'
                        text = "goal mode: $($pp.total - $pp.done) item(s) still open, step budget extended to $($Job.maxSteps)"
                    })
                } else {
                    $stopReason = 'step budget exhausted'
                    break
                }
            }
            # maxSeconds 0 is "no time limit": the run ends when the model says it
            # is done, or when Cancel is pressed. Without the -gt 0 guard this test
            # was true on the first pass (elapsed 0.something > 0) and every
            # unlimited run stopped at once with "time budget exhausted".
            if ($Job.maxSeconds -gt 0 -and (((Now-Unix) - $Job.started) -gt $Job.maxSeconds)) {
                $pp = Get-PlanProgress $Job
                if ($Job.goal -and $pp.total -gt 0 -and -not $pp.complete -and [int]$Job.goalExtends -lt 2 -and $Job.maxSeconds -lt 1800) {
                    $Job.goalExtends = [int]$Job.goalExtends + 1
                    $Job.maxSeconds = [Math]::Min(1800, $Job.maxSeconds * 2)
                    Add-AgentStep $Job ([pscustomobject]@{
                        i    = $Job.step
                        kind = 'note'
                        text = "goal mode: time budget extended to $($Job.maxSeconds)s"
                    })
                } else {
                    $stopReason = 'time budget exhausted'
                    break
                }
            }

            $Job.step++
            $Job.live = ''
            $Job.liveThink = ''

            # Steering: anything the operator queued while this turn was running
            # goes in as a user message before the next model call.
            if ($Job.queue -and $Job.queue.Count -gt 0) {
                foreach ($said in (To-Array $Job.queue)) {
                    $Job.messages.Add([ordered]@{ role = 'user'; content = [string]$said })
                    Add-AgentStep $Job ([pscustomobject]@{
                        i    = $Job.step
                        kind = 'note'
                        text = [string]$said
                    })
                }
                $Job.queue.Clear()
            }

            # Research nudge: a small model will happily search eight times and
            # never open a page. After three searches with no fetch, say so once
            # (in the transcript, so it is visible) and make it act.
            if (-not $Job.searchNudged) {
                $searches = @($Job.steps | Where-Object { [string]$_.tool -eq 'web_search' }).Count
                $fetched = @($Job.steps | Where-Object { [string]$_.tool -eq 'web_fetch' }).Count
                if ($searches -ge 3 -and $fetched -eq 0) {
                    $Job.searchNudged = $true
                    $Job.messages.Add([ordered]@{
                        role    = 'user'
                        content = "You have searched $searches times without opening a page. Stop searching: call web_fetch with the URL of the best result, read it, and answer from what the page says."
                    })
                    Add-AgentStep $Job ([pscustomobject]@{
                        i    = $Job.step
                        kind = 'note'
                        text = 'nudge: searched three times without opening a page'
                    })
                }
            }

            # If searching is not working, say so once rather than spending the
            # whole step budget on it. Two empty result sets in a row means the
            # engines have nothing for this wording - a 4B model will otherwise
            # reword and search until the steps run out.
            if (-not $Job.searchDeadEndNudged) {
                $searchSteps = @($Job.steps | Where-Object { [string]$_.tool -eq 'web_search' })
                if ($searchSteps.Count -ge 2) {
                    $lastTwo = @($searchSteps | Select-Object -Last 2)
                    $empty = @($lastTwo | Where-Object { ([string]$_.result) -match '^(no results|search failed)' }).Count
                    if ($empty -ge 2) {
                        $Job.searchDeadEndNudged = $true
                        $Job.messages.Add([ordered]@{
                            role    = 'user'
                            content = 'The last two searches found nothing usable. Stop searching: answer with what you already know, say plainly that you could not find a source, or ask the operator for a URL to open.'
                        })
                        Add-AgentStep $Job ([pscustomobject]@{
                            i    = $Job.step
                            kind = 'note'
                            text = 'nudge: two searches found nothing; no more searching'
                        })
                    }
                }
            }

            $turn = $null
            # Where this turn's steps begin, so "did it use a tool" can mean "this
            # turn" rather than "ever in this run".
            $turnBase = [int]$Job.step
            try {
                $turn = Invoke-ModelTurn $A $Job
            } catch {
                $Job.error = $_.Exception.Message
                $Job.status = 'failed'
                $Job.finishWhy = 'model call failed'
                # This is a terminal state, so it must look terminal on disk: the
                # liveness marker and the end time are what tell a later request
                # that the run is over. Leaving livePid set made the run
                # undeletable ("still running"), unfilable, and its elapsed time
                # grow for ever.
                $Job.livePid = 0
                $Job.ended = Now-Unix
                Save-AgentJob $A $Job
                return
            }

            if ($turn.timedOut) {
                # Keep whatever it produced - including the reasoning. A thinking
                # model that never reached the answer should still show its work,
                # or the run looks like it did nothing for five minutes.
                if ($turn.text.Trim() -or $turn.thinking.Trim()) {
                    Add-AgentStep $Job ([pscustomobject]@{
                        i      = $Job.step
                        kind   = 'assistant'
                        text   = $turn.text
                        think  = $turn.thinking
                        tokens = $turn.genTokens
                    })
                }
                $stopReason = 'time budget exhausted (model still generating)'
                break
            }

            if ($null -ne $turn.promptTokens) { $Job.tokensIn += [int]$turn.promptTokens }
            if ($null -ne $turn.genTokens) { $Job.tokensOut += [int]$turn.genTokens }

            Add-AgentStep $Job ([pscustomobject]@{
                i      = $Job.step
                kind   = 'assistant'
                text   = $turn.text
                think  = $turn.thinking
                tokens = $turn.genTokens
            })

            # the assistant turn goes back into the transcript, tool calls included
            $assistantMsg = [ordered]@{ role = 'assistant'; content = $turn.text }
            if ($turn.toolCalls.Count -gt 0) {
                $assistantMsg.tool_calls = @(
                    foreach ($tc in $turn.toolCalls) {
                        [pscustomobject]@{
                            id       = $tc.id
                            type     = 'function'
                            function = [pscustomobject]@{ name = $tc.name; arguments = $tc.arguments }
                        }
                    }
                )
            }
            $Job.messages.Add($assistantMsg)

            if ($turn.toolCalls.Count -eq 0) {
                # Goal mode: an unfinished plan outranks the model's opinion that
                # it has finished. Nudge it back to work, but only a few times -
                # a model that cannot finish must not spin forever.
                if ($Job.goal) {
                    $pp = Get-PlanProgress $Job
                    if ($pp.total -gt 0 -and -not $pp.complete) {
                        if ([int]$Job.nudges -lt 4) {
                            $Job.nudges = [int]$Job.nudges + 1
                            $open = @()
                            for ($k = 0; $k -lt $pp.total; $k++) {
                                if ($k -ge $pp.done) {
                                    $bare = ([string]$pp.items[$k]) -replace '^\s*\[(x|X|\u2713|\s?)\]\s*', ''
                                    $open += ('- ' + $bare)
                                }
                            }
                            Add-AgentStep $Job ([pscustomobject]@{
                                i    = $Job.step
                                kind = 'note'
                                text = "goal mode: not finishing, $($pp.total - $pp.done) item(s) still open (nudge $($Job.nudges)/4)"
                            })
                            $Job.messages.Add([ordered]@{
                                role    = 'user'
                                content = ("You are in goal mode and the plan is not finished. Still open:`n" +
                                           ($open -join "`n") +
                                           "`nDo the next open item now, then save the plan with that item marked [x]. " +
                                           "Do not finish the run until every item is [x].")
                            })
                            continue
                        }
                        $stopReason = 'plan incomplete'
                        break
                    }
                }

                # The model says it is finished. If the job declared checks, they
                # decide, not the model.
                if ((To-Array $Job.verify).Count -gt 0) {
                    $verdict = Test-AgentVerify $A $Job
                    $Job.verifyResult = $verdict

                    if (-not $verdict.ok -and [int]$Job.verifyTries -lt 2) {
                        $Job.verifyTries = [int]$Job.verifyTries + 1
                        $failText = (@($verdict.results | Where-Object { -not $_.ok } |
                            ForEach-Object { "- " + $_.detail }) -join "`n")
                        Add-AgentStep $Job ([pscustomobject]@{
                            i    = $Job.step
                            kind = 'note'
                            text = "checks failed, asking it to fix them:`n$failText"
                        })
                        $Job.messages.Add([ordered]@{
                            role    = 'user'
                            content = "Those checks did not pass:`n$failText`nFix them, then finish."
                        })
                        continue
                    }
                    if (-not $verdict.ok) { $stopReason = 'checks failed'; break }
                }
                # A model sometimes answers an ordinary request with "I cannot
                # access your email / I am just an AI" instead of calling the tool
                # it was given. The operator owns the machine and the accounts, so
                # that refusal is wrong: nudge, in the plainest terms.
                #
                # The test is per TURN, not per run. It used to be "this run has not
                # used a single tool yet", which made the nudge unreachable in
                # exactly the case that needed it: a long mail job that answered
                # twice and then, on its fourth turn, announced it had no access to
                # email - so the run ended on a refusal and the crew bar displayed
                # it as the agent's current work. Two nudges at most, because a
                # model that refuses twice will not be talked round.
                if ([int]$Job.capabilityNudges -lt 2) {
                    $usedThisTurn = @((To-Array $Job.steps) | Where-Object {
                        [string]$_.kind -eq 'tool' -and [int]$_.i -ge $turnBase }).Count
                    if ($usedThisTurn -eq 0) {
                        $said = ''
                        foreach ($s in (To-Array $Job.steps)) { if ($s.kind -eq 'assistant' -and $s.text) { $said = [string]$s.text } }
                        if ($said -match '(?i)(do not have access|don''t have access|cannot access|can''t access|as an ai|i am an ai|i''m an ai|i cannot browse|i can''t browse)') {
                            $Job.capabilityNudged = $true
                            $Job.capabilityNudges = [int]$Job.capabilityNudges + 1
                            [void](Add-AgentStep $Job ([pscustomobject]@{
                                i    = $Job.step
                                kind = 'note'
                                text = 'nudge: it refused its own tools - asking it to use them'
                            }))
                            $Job.messages.Add([ordered]@{
                                role    = 'user'
                                content = ('You are the operator''s own agent on their machine, with their accounts already ' +
                                    'signed in, and you do have access. Use the tools (mail_search, mail_list, mail_digest, ' +
                                    'mail_read, calendar_list, drive_*, fs_*). Do not answer that you are an AI or that they ' +
                                    'should log in. If a tool is missing from your list, name it; otherwise do the task now.')
                            })
                            continue
                        }
                    }
                }
                $stopReason = 'completed'
                break
            }

            foreach ($tc in $turn.toolCalls) {
                if ($Job.cancelled) { $stopReason = 'cancelled'; break }
                $argsObj = $null
                try { $argsObj = $tc.arguments | ConvertFrom-Json } catch {
                    $argsObj = [pscustomobject]@{}
                }
                if ($null -eq $argsObj) { $argsObj = [pscustomobject]@{} }

                $started = Now-Unix
                $result = Invoke-AgentTool $A $Job $tc.name $argsObj
                $ms = [math]::Round(((Now-Unix) - $started) * 1000, 0)

                # One line per tool call, at debug. The transcript has the detail;
                # this is for the terminal, where you can watch a run work.
                $preview = (([string]$result) -replace '\s+', ' ').Trim()
                if ($preview.Length -gt 80) { $preview = $preview.Substring(0, 80) + '...' }
                Write-ConsoleLine ("tool  " + $tc.name + "  " + [int]$ms + "ms  " + $preview) -Kind debug

                Add-AgentStep $Job ([pscustomobject]@{
                    i      = $Job.step
                    kind   = 'tool'
                    tool   = $tc.name
                    args   = (Get-RedactedJsonText ([string]$tc.arguments))
                    result = (Clip-Observation $A $result)
                    ms     = $ms
                    before = $(if ($Job.lastBefore) { [string]$Job.lastBefore } else { '' })
                })
                $Job.lastBefore = ''

                $Job.messages.Add([ordered]@{
                    role         = 'tool'
                    tool_call_id = $tc.id
                    name         = $tc.name
                    content      = (Clip-Observation $A $result)
                })
                $Job.live = ''
            }

            Save-AgentJob $A $Job
        }
    } catch {
        $Job.error = $_.Exception.Message
        $Job.status = 'failed'
        $Job.finishWhy = 'agent error'
        $Job.livePid = 0
        $Job.ended = Now-Unix
        Save-AgentJob $A $Job
        return
    }

    if ($Job.cancelled) { $stopReason = 'cancelled' }
    $Job.ended = Now-Unix
    $Job.finishWhy = $stopReason
    $Job.livePid = 0
    if ($Job.status -ne 'failed') {
        if ($stopReason -eq 'completed') { $Job.status = 'done' }
        elseif ($stopReason -eq 'cancelled') { $Job.status = 'cancelled' }
        else { $Job.status = 'stopped' }
    }
    $Job.pending = $null

    # A successful run with real tool work leaves a runbook for the next similar
    # task. Deterministic: the steps are the procedure, no extra model call.
    try { [void](Save-RunbookFromJob $A $Job) } catch { }

    # The end of a run, on the terminal: status, how long, how many steps. The
    # answer itself is in the page and the transcript.
    try {
        $secs = [math]::Round([double]$Job.ended - [double]$Job.started, 1)
        Write-ConsoleLine ("job   " + $Job.id + "  " + $Job.status + "  " + @($Job.steps).Count + " step(s)  " + $secs + "s" +
            $(if ($Job.finishWhy) { '  (' + $Job.finishWhy + ')' } else { '' }))
    } catch { }

    # Write the finished state before anything slow (a review, a voice render, a
    # rewritten answer). Otherwise a run that is done in memory sits on disk as
    # "running" for as long as the review takes - and for ever if the server dies
    # mid-review, which is how the Library showed jobs that never ended.
    Save-AgentJob $A $Job

    try {
        $logPath = Join-Path $A.Root 'jobs\second.log'
        [System.IO.File]::AppendAllText($logPath, ((Get-Date).ToString('HH:mm:ss') + " end status=[$($Job.status)] model=[$($Job.secondModel)] mode=[$($Job.secondMode)]`r`n"))
    } catch { }

    # Offload guarantee: the operator asked for prose to come from the second
    # model. If the worker never called ask_copilot, do the rewrite here rather
    # than quietly ignoring the setting.
    if ($Job.offload -and $Job.secondModel -and $Job.status -in @('done', 'stopped')) {
        $usedAsk = @($Job.steps | Where-Object { [string]$_.tool -eq 'ask_copilot' }).Count -gt 0
        if (-not $usedAsk) {
            $answer = ''
            foreach ($s in (To-Array $Job.steps)) { if ($s.kind -eq 'assistant' -and $s.text) { $answer = [string]$s.text } }
            if ($answer.Trim()) {
                $rewritten = Invoke-DelegateText $A $Job ([pscustomobject]@{
                    prompt = "Rewrite this as the final answer to the operator. Keep every fact, fix the wording, add nothing that is not already there:`n`n" + $answer
                    system = 'You rewrite another model final answer. Return only the rewritten answer.'
                })
                if ($rewritten -and $rewritten -notmatch '^(asking the other model failed|no second model|no host|this run is private)') {
                    Add-AgentStep $Job ([pscustomobject]@{
                        i    = $Job.step
                        kind = 'note'
                        text = "offload: the worker did not call ask_copilot, so Copilot rewrote the final answer"
                    })
                    Add-AgentStep $Job ([pscustomobject]@{ i = $Job.step; kind = 'assistant'; text = $rewritten })
                }
            }
        }
    }

    # Review, after the run is marked finished so the UI is not held up.
    # The two-model check lives in the `second_opinion` tool: the worker calls
    # it with its proposed answer, reads the verdict and fixes what it says.
    # Doing it as a tool keeps it in the transcript, where it can be audited.
    if ($Job.status -in @('done', 'stopped')) {
        try { Invoke-AgentReview $A $Job } catch { }
    }

    # Optional voice. Off by default because a 3am run reading its answer aloud
    # is exactly the kind of surprise a setting exists to prevent. Settings > Voice >
    # Mute the crew (the Team page's "mute bots") silences every crew member while the
    # main agent keeps speaking.
    #
    # Unattended work never speaks at all: a routine (schedule), a game's bot turn
    # (crew, or a child of the tick) or any sub-job finishes on a timer with nobody
    # in the room. Reading each one aloud is the noise the setting exists to stop,
    # and "speak finished runs" stays for the runs the operator started.
    $muteCrew = $false
    try { if ($A.Settings) { $muteCrew = [bool](Get-ConfigValue $A.Settings 'voice.muteCrew') } } catch { }
    $unattended = [bool]($Job.schedule -or $Job.parent -or ([int]$Job.depth -gt 0) -or $Job.crew)
    if (-not $unattended -and $A.Speak -and $A.Speak.SpeakAnswers -and -not ($muteCrew -and $Job.crew)) {
        $final = ''
        foreach ($s in (To-Array $Job.steps)) { if ($s.kind -eq 'assistant' -and $s.text) { $final = [string]$s.text } }
        if ($final) { [void](Invoke-SpeakTool $A ([pscustomobject]@{ text = $final })) }
    }

    # Saved again so the file carries the review, the rewritten answer and the
    # verdict, not just the bare outcome.
    # Proactive memory: one short call that extracts what is durable. Bounded and
    # skipped for trivial runs, so it cannot become a tax on every reply.
    try { [void](Save-RunMemories $A $Job) } catch { }
    # An unattended run records how it went on the routine that owns it, so the
    # Routines page can say "failed 4 times today" instead of showing a quiet row.
    try { Set-RoutineOutcome $A $Job } catch { }
    Save-AgentJob $A $Job
}

