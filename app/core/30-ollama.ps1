# core\30-ollama.ps1
#
# Ollama API refreshers, live exchange capture, state snapshots.
#
# Dot-sourced into poweragent.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

# --------------------------------------------------------------------------
# ollama API refreshers
# --------------------------------------------------------------------------

function Update-OllamaVersion {
    param($S)
    try {
        $data = Invoke-JsonGet ($S.OllamaHost + '/api/version') 2000
        $version = ''
        if ($data -and $data.version) { $version = [string]$data.version }
        Enter-StateLock $S
        try {
            $S.Version = $version
            $S.VersionAt = Now-Sec
            $wasOk = $S.OllamaOk
            $S.OllamaOk = $true
            $S.OllamaErr = ''
        } finally { Exit-StateLock $S }
        if (-not $wasOk) { Add-MonitorEvent $S 'info' "connected to ollama $version" }
    } catch {
        Enter-StateLock $S
        try {
            $announce = (-not $S.OllamaOk) -or (-not $S.OllamaErr)
            $S.OllamaOk = $false
            $msg = "$($_.Exception.Message)"
            if ($msg.Length -gt 200) { $msg = $msg.Substring(0, 200) }
            $S.OllamaErr = $msg
        } finally { Exit-StateLock $S }
        if ($announce) { Add-MonitorEvent $S 'error' "ollama unreachable: $($_.Exception.GetType().Name)" }
    }
}

function Update-OllamaPs {
    param($S)
    try {
        $data = Invoke-JsonGet ($S.OllamaHost + '/api/ps') 2000
        $models = @()
        if ($data -and $data.models) {
            foreach ($m in $data.models) {
                $det = $m.details
                $name = $m.name
                if (-not $name) { $name = $m.model }
                $models += [pscustomobject]@{
                    name           = $name
                    family         = $(if ($det) { [string]$det.family } else { '' })
                    params         = $(if ($det) { [string]$det.parameter_size } else { '' })
                    quant          = $(if ($det) { [string]$det.quantization_level } else { '' })
                    size_vram      = [double]$m.size_vram
                    size           = [double]$m.size
                    context_length = [double]$m.context_length
                    expires_at     = [string]$m.expires_at
                    runner         = [string]$m.runner
                }
            }
        }
        Enter-StateLock $S
        try {
            $S.Models = @($models)
            $S.PsAt = Now-Sec
        } finally { Exit-StateLock $S }
    } catch {
        Enter-StateLock $S
        try {
            if ((Now-Sec) - $S.PsAt -gt 15) { $S.Models = @() }
        } finally { Exit-StateLock $S }
    }
}

function Update-OllamaTags {
    param($S)
    try {
        $data = Invoke-JsonGet ($S.OllamaHost + '/api/tags') 3000
        $idx = @{}
        if ($data -and $data.models) {
            foreach ($m in $data.models) {
                $det = $m.details
                $idx[[string]$m.name] = [pscustomobject]@{
                    params    = $(if ($det) { [string]$det.parameter_size } else { '' })
                    quant     = $(if ($det) { [string]$det.quantization_level } else { '' })
                    family    = $(if ($det) { [string]$det.family } else { '' })
                    ctx_train = $(if ($det) { [double]$det.context_length } else { 0 })
                    size      = [double]$m.size
                }
            }
        }
        Enter-StateLock $S
        try { $S.ModelIndex = $idx } finally { Exit-StateLock $S }
    } catch { }
}

function Get-GeneratedModels {
    param($S)
    Enter-StateLock $S
    try {
        $out = @()
        foreach ($name in ($S.ModelIndex.Keys | Sort-Object)) {
            $v = $S.ModelIndex[$name]
            $out += [pscustomobject]@{
                name      = $name
                params    = $v.params
                quant     = $v.quant
                family    = $v.family
                ctx_train = $v.ctx_train
                size      = $v.size
            }
        }
        return $out
    } finally { Exit-StateLock $S }
}

# --------------------------------------------------------------------------
# live exchange capture (through the built-in proxy)
# --------------------------------------------------------------------------

function ConvertFrom-MessageContent($Content) {
    if ($null -eq $Content) { return '' }
    if ($Content -is [string]) { return $Content }
    if ($Content -is [System.Collections.IEnumerable]) {
        $parts = @()
        foreach ($part in $Content) {
            if ($part -is [string]) { $parts += $part; continue }
            if ($null -eq $part) { continue }
            if ($part.image_url -or $part.type -eq 'image_url') { $parts += '[image]' }
            elseif ($null -ne $part.text) { $parts += [string]$part.text }
        }
        return ($parts -join "`n")
    }
    return [string]$Content
}

function ConvertTo-RequestText {
    param($Body)
    if (-not $Body) { return '' }
    $parts = @()
    $converter = ConvertFrom-MessageContent
    if ($Body.system) {
        if ($Body.system -is [array]) {
            $parts += '[system]' + "`n" + ($Body.system -join "`n")
        } else {
            $parts += '[system]' + "`n" + (ConvertFrom-MessageContent $Body.system)
        }
    }
    if ($Body.messages -is [System.Collections.IEnumerable] -and $Body.messages -isnot [string]) {
        foreach ($msg in $Body.messages) {
            if ($null -eq $msg) { continue }
            $role = $msg.role
            if (-not $role) { $role = '?' }
            $parts += ('[{0}]' -f $role) + "`n" + (ConvertFrom-MessageContent $msg.content)
        }
    } elseif ($null -ne $Body.prompt) {
        $parts += '[prompt]' + "`n" + (ConvertFrom-MessageContent $Body.prompt)
    } elseif ($null -ne $Body.input) {
        $parts += '[input]' + "`n" + (ConvertFrom-MessageContent $Body.input)
    } else {
        $json = ''
        try { $json = $Body | ConvertTo-Json -Depth 5 -Compress } catch { $json = [string]$Body }
        if ($json.Length -gt 4000) { $json = $json.Substring(0, 4000) }
        $parts += '[request]' + "`n" + $json
    }
    $text = $parts -join "`n`n"
    if ($text.Length -gt $script:TEXT_CAP) {
        $text = $text.Substring($text.Length - $script:TEXT_CAP)
    }
    return $text
}

function Start-Exchange {
    param($S, [string]$Endpoint, $Body)

    $model = ''
    if ($Body -and $Body.model) { $model = [string]$Body.model }
    $stream = $true
    if ($Body -and $null -ne $Body.stream) { $stream = [bool]$Body.stream }

    $now = Now-Sec
    Enter-StateLock $S
    try {
        $S.ExSeq++
        $S.Proxied++
        $exch = @{
            id            = $S.ExSeq
            endpoint      = $Endpoint
            model         = $model
            started       = $now
            updated       = $now
            done          = $false
            error         = $null
            input         = (ConvertTo-RequestText $Body)
            output        = ''
            thinking      = ''
            prompt_tokens = $null
            gen_tokens    = $null
            cached_tokens = $null
            tool_calls    = $null
            provider      = ''
            prompt_chars  = $(try { (ConvertTo-Json -InputObject $Body -Depth 12 -Compress).Length } catch { 0 })
            output_chars  = 0
            rate          = $null
            stream        = $stream
        }
        $S.Active[$exch.id] = $exch
        $S.Live = $exch
        return $exch
    } finally { Exit-StateLock $S }
}

function Add-LiveText {
    param($S, $Exch, [string]$Text, [bool]$Thinking = $false)
    if (-not $Exch -or -not $Text) { return }
    Enter-StateLock $S
    try {
        $key = 'output'
        if ($Thinking) { $key = 'thinking' }
        try { $Exch['output_chars'] = [long]$Exch['output_chars'] + $Text.Length } catch { }
        $combined = [string]$Exch[$key] + $Text
        if ($combined.Length -gt $script:TEXT_CAP) {
            $combined = $combined.Substring($combined.Length - $script:TEXT_CAP)
        }
        $Exch[$key] = $combined
        $Exch['updated'] = Now-Sec
    } finally { Exit-StateLock $S }
}

function Set-LiveTokens {
    param($S, $Exch, $Prompt = $null, $Gen = $null)
    if (-not $Exch) { return }
    Enter-StateLock $S
    try {
        if ($null -ne $Prompt) { $Exch['prompt_tokens'] = $Prompt }
        if ($null -ne $Gen) { $Exch['gen_tokens'] = $Gen }
        $Exch['updated'] = Now-Sec
    } finally { Exit-StateLock $S }
}

function Complete-Exchange {
    param($S, $Exch, [string]$ErrorText = $null)
    if (-not $Exch) { return }
    $usageArgs = $null
    Enter-StateLock $S
    try {
        if ($Exch['done']) { return }
        $Exch['done'] = $true
        $Exch['ended'] = Now-Sec
        if ($ErrorText) {
            if ($ErrorText.Length -gt 300) { $ErrorText = $ErrorText.Substring(0, 300) }
            $Exch['error'] = $ErrorText
        }
        $dur = [math]::Max(0.001, $Exch['ended'] - $Exch['started'])
        if ($Exch['gen_tokens']) {
            $Exch['rate'] = [math]::Round([double]$Exch['gen_tokens'] / $dur, 1)
        }
        # With a live engine log the tail loop is the counter. Without one - this
        # host's Ollama writes to a console, so there is no file at all - nothing
        # else would ever count a prompt-bar call. Add the row here instead, but
        # only when the tailer is not running, so the two can never double-count.
        if (-not $S.LogPresent) {
            $gen = $Exch['gen_tokens']
            $prompt = $Exch['prompt_tokens']
            $S.SeqRequest = [int]$S.SeqRequest + 1
            $S.Totals.requests = [int]$S.Totals.requests + 1
            if ($ErrorText) { $S.Totals.errors = [int]$S.Totals.errors + 1 }
            if ($null -ne $gen -and [int]$gen -gt 0) {
                $S.Totals.tokens = [int]$S.Totals.tokens + [int]$gen
                $S.Totals.gen_tok_sum = [double]$S.Totals.gen_tok_sum + [double]$gen
                $S.Totals.gen_ms_sum = [double]$S.Totals.gen_ms_sum + [math]::Max(1.0, $dur * 1000.0)
            }
            if ($null -ne $prompt -and [int]$prompt -gt 0) {
                $S.Totals.prompt_tokens = [int]$S.Totals.prompt_tokens + [int]$prompt
                $S.Totals.pp_tok_sum = [double]$S.Totals.pp_tok_sum + [double]$prompt
                $S.Totals.pp_ms_sum = [double]$S.Totals.pp_ms_sum + [math]::Max(1.0, $dur * 1000.0)
            }
            $S.Totals.busy_s = [double]$S.Totals.busy_s + $dur
            try {
                $S.Requests.Add([pscustomobject]@{
                    i      = [int]$S.SeqRequest
                    t      = $Exch['started']
                    method = 'POST'
                    path   = [string]$Exch['endpoint']
                    status = $(if ($ErrorText) { 500 } else { 200 })
                    dur    = [math]::Round($dur, 3)
                    ip     = 'proxy'
                    model  = [string]$Exch['model']
                })
                while ($S.Requests.Count -gt 200) { $S.Requests.RemoveAt(0) }
            } catch { }
        }
        if ($S.Active.ContainsKey($Exch['id'])) { $S.Active.Remove($Exch['id']) }
        # One usage row per proxied call (dashboard chat and anything else
        # that talks to an engine through here). Captured under the lock,
        # written after it: file IO must not stall the state stream.
        $agentName = ''
        try { $agentName = [string](Get-ConfigValue $S 'agent.name') } catch { }
        $usageArgs = @{
            Model            = [string]$Exch['model']
            Provider         = [string]$Exch['provider']
            Agent            = $agentName
            Source           = 'dashboard-proxy'
            PromptTokens     = $Exch['prompt_tokens']
            CompletionTokens = $Exch['gen_tokens']
            CachedTokens     = $Exch['cached_tokens']
            PromptChars      = [long]$Exch['prompt_chars']
            CompletionChars  = [long]$Exch['output_chars']
            DurationMs       = [long]($dur * 1000)
            ToolCalls        = $Exch['tool_calls']
            Ok               = (-not [bool]$ErrorText)
        }
        if ($S.Live -eq $Exch -and $S.Active.Count -gt 0) {
            $newest = $null
            foreach ($k in $S.Active.Keys) {
                $cand = $S.Active[$k]
                if (-not $newest -or $cand['started'] -gt $newest['started']) { $newest = $cand }
            }
            $S.Live = $newest
        }
    } finally { Exit-StateLock $S }
    if ($usageArgs -and (Get-Command Write-TokenUsage -ErrorAction SilentlyContinue)) {
        try { [void](Write-TokenUsage @usageArgs) } catch { }
    }
}

function Get-LiveSnapshot {
    param($S)
    Enter-StateLock $S
    try {
        $e = $S.Live
        if (-not $e) { return $null }

        $now = Now-Sec
        $clip = {
            param($text)
            if (-not $text) { return '' }
            if ($text.Length -le $script:WIRE_TEXT_CAP) { return $text }
            return ('… ' + $text.Substring($text.Length - $script:WIRE_TEXT_CAP))
        }

        $gen = $e['gen_tokens']
        $rate = $e['rate']
        $prompt = $e['prompt_tokens']

        # OpenAI-compatible streams may omit usage; fall back to the runner's
        # own timing summary when it clearly belongs to this request.
        $lr = $S.LastResult
        if ($lr -and $lr.at -ge ($e['started'] - 0.5)) {
            if ($e['done'] -or ($now - $lr.at) -lt 6) {
                if ($null -eq $gen) { $gen = $lr.gen }
                if ($null -eq $rate) { $rate = $lr.rate }
            }
        }
        $pp = $S.LastPP
        if ($null -eq $prompt -and $pp -and $pp.at -ge ($e['started'] - 0.5)) {
            $prompt = $pp.tokens
        }

        $ended = $e['ended']
        if (-not $ended) { $ended = $now }

        return [pscustomobject]@{
            id            = $e['id']
            endpoint      = $e['endpoint']
            model         = $e['model']
            started       = $e['started']
            done          = [bool]$e['done']
            error         = $e['error']
            input         = (& $clip $e['input'])
            output        = (& $clip $e['output'])
            thinking      = (& $clip $e['thinking'])
            prompt_tokens = $prompt
            gen_tokens    = $gen
            rate          = $rate
            elapsed       = [math]::Round($ended - $e['started'], 1)
            stream        = [bool]$e['stream']
        }
    } finally { Exit-StateLock $S }
}

# --------------------------------------------------------------------------
# state snapshot / deltas
# --------------------------------------------------------------------------

function Test-OllamaInUse {
    # Is this machine's Ollama one of the engines the settings actually name? A
    # machine set up for a cloud provider has no reason to run Ollama, and an
    # unreachable engine it never asked for is a choice, not an error - so the
    # "cannot reach ollama" banner is shown only when a seat (or the fallback stack)
    # names a model this engine lists.
    param($S)

    $seatKeys = @('model.tools', 'model.chat', 'model.code', 'model.vision', 'model.image',
        'agentcomms.replyModel', 'games.model', 'model.stack')
    $wanted = @()
    foreach ($k in $seatKeys) {
        $v = ''
        try { $v = [string]$S.Config[$k] } catch { }
        if (-not $v) { continue }
        if ($k -eq 'model.stack') {
            foreach ($n in ($v -split ',')) { if ($n.Trim()) { $wanted += $n.Trim() } }
        } else {
            $wanted += $v.Trim()
        }
    }
    if (-not $wanted.Count) { return $false }

    $local = @()
    try {
        foreach ($m in (Snapshot $S.Engines['ollama'].installed)) {
            $mn = [string]$m.name
            if ($mn) { $local += $mn }
        }
    } catch { }
    foreach ($n in $wanted) { if ($local -contains $n) { return $true } }
    return $false
}

function Get-UiStamp {
    # The mtime of ui.html, so an open tab can tell that a deploy replaced the page
    # it is running. Re-stat at most every three seconds: the /events loop calls
    # this several times a second and a file stat each time is pointless.
    param($S)

    $now = Now-Sec
    if ([double]$S.UiStampAt -gt 0 -and ($now - [double]$S.UiStampAt) -lt 3) { return [string]$S.UiStamp }
    try {
        $p = Join-Path $script:AppRoot 'ui.html'
        $S.UiStamp = [string](Get-Item -LiteralPath $p).LastWriteTimeUtc.Ticks
    } catch { }
    $S.UiStampAt = $now
    return [string]$S.UiStamp
}

function Get-MonitorState {
    param($S)

    $now = Now-Sec
    Enter-StateLock $S
    try {
        $slots = @()
        foreach ($key in @($S.Slots.Keys)) {
            $st = $S.Slots[$key]
            $age = $now - $st.seen
            $slots += [pscustomobject]@{
                id     = [int]$key
                task   = $st.task
                n_gen  = $st.n_gen
                tg     = [math]::Round($st.tg, 2)
                tg3    = [math]::Round($st.tg3, 2)
                ctx    = $st.ctx
                active = ($age -lt 3.0)
                age    = [math]::Round($age, 2)
            }
        }
        $slots = @($slots | Sort-Object id)
        $activeSlots = @($slots | Where-Object { $_.active })
        $ts = 0.0
        foreach ($slotItem in $activeSlots) { $ts += $slotItem.tg3 }

        $busy = ($activeSlots.Count -gt 0) -or ($S.Inflight.Count -gt 0) -or (($now - $S.LastFinish) -lt 2.0)
        if ($busy) { $S.IdleSince = $now }
        if ($S.Loading -and $now -gt $S.LoadingUntil) { $S.Loading = $false }

        $reqs = Snapshot $S.Requests
        $cutoff = $now - 60
        $recent = 0
        foreach ($r in $reqs) { if ($r.t -ge $cutoff) { $recent++ } }
        $S.ReqsLastMin = $recent

        $totals = $S.Totals.Clone()
        $measured = 0.0
        if ($totals.gen_ms_sum -gt 0) {
            $measured = $totals.gen_tok_sum / ($totals.gen_ms_sum / 1000.0)
        }
        $avg = 0.0
        if ($measured -gt 0) { $avg = $measured }
        elseif ($totals.busy_s -gt 0.5) { $avg = $totals.tokens / $totals.busy_s }
        $totals.avg_ts = [math]::Round($avg, 2)

        $ppAvg = 0.0
        if ($totals.pp_ms_sum -gt 0) {
            $ppAvg = $totals.pp_tok_sum / ($totals.pp_ms_sum / 1000.0)
        }
        $totals.pp_avg = [math]::Round($ppAvg, 1)

        $totals.ttft_avg = $null
        if ($totals.ttft_n -gt 0) {
            $totals.ttft_avg = [math]::Round($totals.ttft_sum / $totals.ttft_n, 3)
        }

        $elapsed = [math]::Max(1.0, $now - $S.Started)
        $totals.busy_pct = [math]::Round($totals.busy_s / $elapsed * 100.0, 1)

        $gpu = $null
        if ($S.Gpus -and $S.Gpus.Count -gt 0) { $gpu = $S.Gpus[0] }

        $live = Get-LiveSnapshot $S

        # Activity the log tailer cannot see. On a machine whose Ollama is remote
        # (or whose log is unreadable) there are no slots and no tokens/second, so
        # the heartbeat would sit still while a run works. The agent's own runs are
        # in memory: how many are running, and how much streamed text they hold.
        $agentRunning = 0
        $agentLive = 0
        try {
            foreach ($j in (Snapshot $S.Agent.Jobs)) {
                if ($null -eq $j) { continue }
                if ([string]$j.status -eq 'running') { $agentRunning++ }
                if ($j.live) { $agentLive += ([string]$j.live).Length }
            }
        } catch { }

        $engineHealth = Get-EngineHealth $S 'ollama'

        # Is this machine's Ollama actually one of the models the settings name?
        # See Test-OllamaInUse: the UI hides a "cannot reach" banner when it is not.
        $ollamaInUse = [bool](Test-OllamaInUse $S)

        return [pscustomobject]@{
            now            = $now
            started        = $S.Started
            uptime         = [math]::Round($now - $S.Started, 1)
            idle_for       = [math]::Round($now - $S.IdleSince, 1)
            busy           = [bool]$busy
            loading        = [bool]$S.Loading
            ts             = [math]::Round($ts, 2)
            pulse          = [pscustomobject]@{ running = $agentRunning; live = $agentLive }
            slots          = $slots
            gpu            = $gpu
            gpu_count      = $S.Gpus.Count
            gpu_ok         = ($S.Gpus.Count -gt 0)
            sys            = $S.Sys
            proc           = $S.Proc
            models         = (Snapshot $S.Models)
            memory         = $S.Memory
            load           = [pscustomobject]$S.Load
            totals         = [pscustomobject]$totals
            burst          = $S.LastBurst
            live           = $live
            proxied        = $S.Proxied
            backend        = [string]$S.Backend
                updateHead     = [string]$S.UpdateHead
            yolo           = [bool]$S.Yolo
            engines        = [pscustomobject]$S.Engines
            agent          = (Get-AgentSummary $S.Agent)
            reqs_last_min  = $S.ReqsLastMin
            ui             = (Get-UiStamp $S)
            ollama         = [pscustomobject]@{
                ok       = [bool]$S.OllamaOk
                version  = $S.Version
                error    = $S.OllamaErr
                host     = $S.OllamaHost
                # Whether this machine can do anything about a stopped engine,
                # and whether it is already set to try. The banner uses both.
                canStart  = [bool]$engineHealth.canStart
                autostart = [bool]$engineHealth.autostart
                # Named by a seat in Models by task, or only present on the disk?
                inUse     = [bool]$ollamaInUse
            }
            log            = [pscustomobject]@{
                path    = $S.LogPath
                present = [bool]$S.LogPresent
                stale   = [bool]$S.LogStale
                ageMin  = $S.LogAgeMin
            }
        }
    } finally { Exit-StateLock $S }
}

function Get-StateDelta {
    param($S, [int]$LastSample, [int]$LastEvent, [int]$LastRequest)

    Enter-StateLock $S
    try {
        $samples = @()
        foreach ($smp in $S.History) { if ($smp.i -gt $LastSample) { $samples += $smp } }
        $events = @()
        foreach ($e in $S.Events) { if ($e.i -gt $LastEvent) { $events += $e } }
        $requests = @()
        foreach ($r in $S.Requests) { if ($r.i -gt $LastRequest) { $requests += $r } }
        return [pscustomobject]@{ samples = $samples; events = $events; requests = $requests }
    } finally { Exit-StateLock $S }
}

function Get-InitPayload {
    param($S)

    Enter-StateLock $S
    try {
        $history = Snapshot $S.History
        $events = Snapshot $S.Events
        if ($events.Count -gt 150) { $events = $events[($events.Count - 150)..($events.Count - 1)] }
        $requests = Snapshot $S.Requests
    } finally { Exit-StateLock $S }

    return [pscustomobject]@{
        kind             = 'init'
        state            = (Get-MonitorState $S)
        history          = $history
        events           = $events
        requests         = $requests
        models_installed = (Get-ActiveInstalled $S)
    }
}

