# core\20-state.ps1
#
# Monitor state: creation, events, tokens, log line stepping.
#
# Dot-sourced into poweragent.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

# --------------------------------------------------------------------------
# monitor state
# --------------------------------------------------------------------------

function New-MonitorState {
    param(
        [string]$LogPath,
        [string]$OllamaHost,
        [string]$LmHost = 'http://127.0.0.1:1234',
        [string]$Backend = 'ollama'
    )

    $now = Now-Sec
    $S = [hashtable]::Synchronized(@{
        Lock          = New-Object System.Object
        # Terminal sessions belong to the SERVER, not to a pool runspace: the routes
        # and the page have to see the same socket. A synchronized hashtable in the
        # shared state is the one thing every runspace already shares.
        Terminals     = [hashtable]::Synchronized(@{})
        LogPath       = $LogPath
        # The path the app started with (-Log or the default). Kept so clearing
        # engine.ollamaLog in Settings can fall back to it instead of guessing.
        BaseLogPath   = $LogPath
        OllamaHost    = $OllamaHost.TrimEnd('/')
        # Two engines, one dashboard. Each record is replaced wholesale on
        # refresh so a reader never sees a half-updated list.
        Engines       = @{
            ollama   = @{
                label = 'Ollama'; host = $OllamaHost.TrimEnd('/'); kind = 'ollama'
                ok = $false; version = ''; error = ''
                models = [object[]]@(); installed = [object[]]@()
            }
            lmstudio = @{
                label = 'LM Studio'; host = $LmHost.TrimEnd('/'); kind = 'lmstudio'
                ok = $false; version = ''; error = ''
                models = [object[]]@(); installed = [object[]]@()
            }
        }
        Backend       = $Backend
        EnginesAt     = 0.0
        # Unguarded by default: tool calls run without asking. The switch is in
        # the UI, persisted in settings, and every call is still audited.
        Yolo          = $true
        Watch         = $false
        Token         = ''
        AuthRequired  = $false
        LastModel     = ''
        LastEngine    = ''
        # Every non-engine setting lives here, flat-keyed by the config schema.
        Config        = @{}
        # Feature module enable state: name -> bool. Defaults come from each
        # module.json, so this only holds what the operator changed.
        Modules       = @{}
        # The Copilot bridge, if the operator enabled it: port, python, pid.
        Copilot       = @{ Enabled = $false; AutoStart = $false; Port = 8099; Python = ''; ProcessId = 0; Running = $false; LastError = '' }
        FeatureLoaded = @{}
        ScheduleState = @{}
        Agent         = $null
        Pool          = $null
        ModulePath    = ''
        AgentModulePath = ''
        LmTotals      = (New-TotalsTable)
        LmLastGen     = 0.0
        LmLastAt      = $now
        Started       = $now
        Slots         = @{}                      # slot id -> counters
        TaskGen       = @{}                      # "slot|task" -> tokens counted
        TaskPrompt    = @{}
        Totals        = @{
            tokens = 0; prompts = 0; prompt_tokens = 0
            peak_ts = 0.0; busy_s = 0.0
            ttft_last = $null; ttft_sum = 0.0; ttft_n = 0
            pp_last = 0.0; pp_ms_sum = 0.0; pp_tok_sum = 0.0
            gen_last = 0.0; gen_ms_sum = 0.0; gen_tok_sum = 0.0
            requests = 0; errors = 0; meta_calls = 0
        }
        History       = New-Object 'System.Collections.Generic.List[object]'
        Events        = New-Object 'System.Collections.Generic.List[object]'
        Requests      = New-Object 'System.Collections.Generic.List[object]'
        SeqSample     = 0
        SeqEvent      = 0
        SeqRequest    = 0
        Gpus          = @()
        Sys           = $null
        Proc          = $null
        Models        = @()
        ModelIndex    = @{}
        Memory        = $null
        Load          = @{}
        Loading       = $false
        LoadingUntil  = 0.0
        Inflight      = @{}
        LastFinish    = 0.0
        LastBurst     = $null
        BurstSeq      = 0
        ExSeq         = 0
        Active        = @{}
        Live          = $null
        Proxied       = 0
        LastResult    = $null
        LastPP        = $null
        IdleSince     = $now
        OllamaOk      = $false
        # When Start-LocalOllama last tried to launch the server. Autostart runs
        # from the sample loop, so without this it would spawn one process every
        # four seconds while the engine was cold.
        EngineStartAt = 0.0
        OllamaErr     = ''
        Version       = ''
        VersionAt     = 0.0
        PsAt          = 0.0
        LogPresent    = (Test-Path -LiteralPath $LogPath)
        LogStale      = $false
        LogAgeMin     = 0.0
        UiStamp       = ''
        UiStampAt     = 0.0
        ReqsLastMin   = 0
        SysStatic     = @{ TotalRamKb = $null }
        ProcLastAt    = 0.0
        ProcLastCpu   = 0.0
    })

    return $S
}

function Add-MonitorEvent {
    param($S, [string]$Level, [string]$Text)

    Enter-StateLock $S
    try {
        $S.SeqEvent++
        if ($null -eq $Text) { $Text = '' }
        if ($Text.Length -gt 400) { $Text = $Text.Substring($Text.Length - 400) }
        $S.Events.Add([pscustomobject]@{
            i     = $S.SeqEvent
            t     = (Now-Sec)
            level = $Level
            text  = $Text
        })
        while ($S.Events.Count -gt 400) { $S.Events.RemoveAt(0) }
    } finally {
        Exit-StateLock $S
    }
}

function Update-TokenBump {
    # Per-task high-water mark so periodic timing lines and end-of-request
    # summaries never count the same tokens twice.
    param($S, [hashtable]$Table, [int]$Slot, [int]$Task, [double]$Value,
          [bool]$Seed, [string]$Kind)

    Enter-StateLock $S
    try {
        $key = '{0}|{1}' -f $Slot, $Task
        $prev = $null
        if ($Table.ContainsKey($key)) { $prev = $Table[$key] }
        if ($null -eq $prev) {
            $Table[$key] = $Value
            if ($Seed) { return }
            $added = $Value
        } else {
            if ($Value -le $prev) { return }
            $Table[$key] = $Value
            if ($Seed) { return }
            $added = $Value - $prev
        }
        if ($Kind -eq 'gen') {
            $S.Totals.tokens += $added
        } else {
            $S.Totals.prompt_tokens += $added
        }
    } finally {
        Exit-StateLock $S
    }
}

function Step-LogLine {
    param($S, [string]$Raw, [bool]$Seed = $false)

    if (-not $Raw) { return }
    $line = $Raw.TrimEnd("`r", "`n")
    if (-not $line.Trim()) { return }
    $now = Now-Sec

    Enter-StateLock $S
    try {
        $S.LogPresent = $true
    } finally {
        Exit-StateLock $S
    }

    $m = $script:RE_TIMING.Match($line)
    if ($m.Success) {
        $slot = [int]$m.Groups[1].Value
        $task = [int]$m.Groups[2].Value
        $nGen = [int]$m.Groups[3].Value
        $tg = [double]::Parse($m.Groups[4].Value, [cultureinfo]::InvariantCulture)
        $tg3 = [double]::Parse($m.Groups[5].Value, [cultureinfo]::InvariantCulture)
        Enter-StateLock $S
        try {
            if (-not $S.Slots.ContainsKey($slot)) {
                $S.Slots[$slot] = @{ task = $task; n_gen = 0; tg = 0.0; tg3 = 0.0
                                     seen = $now; ctx = $null; rate = 0.0 }
            }
            $st = $S.Slots[$slot]
            $st.task = $task
            $st.n_gen = $nGen
            $st.tg = $tg
            $st.tg3 = $tg3
            $st.rate = $tg3
            $st.seen = $(if ($Seed) { $now - 86400 } else { $now })
        } finally {
            Exit-StateLock $S
        }
        Update-TokenBump $S $S.TaskGen $slot $task $nGen $Seed 'gen'
        return
    }

    $m = $script:RE_PP.Match($line)
    if ($m.Success) {
        $slot = [int]$m.Groups[1].Value
        $task = [int]$m.Groups[2].Value
        $ms = [double]::Parse($m.Groups[3].Value, [cultureinfo]::InvariantCulture)
        $toks = [int]$m.Groups[4].Value
        $rate = 0.0
        if ($m.Groups[5].Success -and $m.Groups[5].Value) {
            $rate = [double]::Parse($m.Groups[5].Value, [cultureinfo]::InvariantCulture)
        } elseif ($ms -gt 0) {
            $rate = $toks / ($ms / 1000.0)
        }
        Update-TokenBump $S $S.TaskPrompt $slot $task $toks $Seed 'prompt'
        if (-not $Seed) {
            Enter-StateLock $S
            try {
                $S.Totals.pp_last = [math]::Round($rate, 1)
                $S.Totals.pp_ms_sum += $ms
                $S.Totals.pp_tok_sum += $toks
                $S.LastPP = @{ tokens = $toks; at = $now }
                $ttft = $ms / 1000.0
                $S.Totals.ttft_last = [math]::Round($ttft, 3)
                $S.Totals.ttft_sum += $ttft
                $S.Totals.ttft_n += 1
            } finally {
                Exit-StateLock $S
            }
            Add-MonitorEvent $S 'prompt' ('prompt eval · {0:N0} tok in {1:N0} ms ({2:N0} t/s)' -f $toks, $ms, $rate)
        }
        return
    }

    $m = $script:RE_EVAL.Match($line)
    if ($m.Success) {
        $slot = [int]$m.Groups[1].Value
        $task = [int]$m.Groups[2].Value
        $ms = [double]::Parse($m.Groups[3].Value, [cultureinfo]::InvariantCulture)
        $toks = [int]$m.Groups[4].Value
        $rate = 0.0
        if ($m.Groups[5].Success -and $m.Groups[5].Value) {
            $rate = [double]::Parse($m.Groups[5].Value, [cultureinfo]::InvariantCulture)
        } elseif ($ms -gt 0) {
            $rate = $toks / ($ms / 1000.0)
        }
        Update-TokenBump $S $S.TaskGen $slot $task $toks $Seed 'gen'
        if (-not $Seed) {
            Enter-StateLock $S
            try {
                if ($S.Inflight.ContainsKey($task)) { $S.Inflight.Remove($task) }
                $S.LastFinish = $now
                $S.LastResult = @{ gen = $toks; rate = [math]::Round($rate, 1); at = $now }
                $S.Totals.gen_last = [math]::Round($rate, 1)
                $S.BurstSeq++
                $S.LastBurst = [pscustomobject]@{
                    id     = $S.BurstSeq
                    rate   = [math]::Round($rate, 2)
                    dur    = [math]::Round($ms / 1000.0, 2)
                    end    = [math]::Round($now, 2)
                    tokens = $toks
                }
                if ($rate -gt $S.Totals.peak_ts) { $S.Totals.peak_ts = [math]::Round($rate, 2) }
                $S.Totals.gen_ms_sum += $ms
                $S.Totals.gen_tok_sum += $toks
            } finally {
                Exit-StateLock $S
            }
            Add-MonitorEvent $S 'info' ('request done · {0:N0} tok in {1:N2} s @ {2:N1} t/s (task {3})' -f $toks, ($ms / 1000.0), $rate, $task)
        }
        return
    }

    $m = $script:RE_NEW_PROMPT.Match($line)
    if ($m.Success) {
        $slot = [int]$m.Groups[1].Value
        $task = [int]$m.Groups[2].Value
        $ctx = [int]$m.Groups[3].Value
        $toks = [int]$m.Groups[4].Value
        Enter-StateLock $S
        try {
            if (-not $S.Slots.ContainsKey($slot)) {
                $S.Slots[$slot] = @{ task = $task; n_gen = 0; tg = 0.0; tg3 = 0.0
                                     seen = $now; ctx = $ctx; rate = 0.0 }
            }
            $S.Slots[$slot].ctx = $ctx
            if (-not $Seed) {
                $S.Totals.prompts += 1
                $S.Inflight[$task] = $now
            }
        } finally {
            Exit-StateLock $S
        }
        if (-not $Seed) {
            Add-MonitorEvent $S 'prompt' ('slot {0} · new prompt · {1:N0} tokens · task {2}' -f $slot, $toks, $task)
        }
        return
    }

    if ($script:RE_MODEL_LOADED.IsMatch($line)) {
        $name = 'model'
        Enter-StateLock $S
        try {
            $S.Loading = $false
            if ($S.Models.Count -gt 0) { $name = $S.Models[0].name }
        } finally {
            Exit-StateLock $S
        }
        if (-not $Seed) { Add-MonitorEvent $S 'load' "model loaded: $name" }
        return
    }

    $m = $script:RE_LOAD_INIT.Match($line)
    if ($m.Success) {
        Enter-StateLock $S
        try {
            $S.Loading = $true
            $S.LoadingUntil = $now + 300
        } finally {
            Exit-StateLock $S
        }
        if (-not $Seed) {
            Add-MonitorEvent $S 'load' ('initialising runner · {0} slot(s) · ctx {1:N0}' -f $m.Groups[1].Value, [int]$m.Groups[2].Value)
        }
        return
    }

    $m = $script:RE_OFFLOAD.Match($line)
    if ($m.Success) {
        $got = [int]$m.Groups[1].Value
        $all = [int]$m.Groups[2].Value
        Enter-StateLock $S
        try {
            $S.Load['layers'] = '{0}/{1}' -f $got, $all
            $S.Load['layers_pct'] = [math]::Round(100.0 * $got / [math]::Max(1, $all), 1)
        } finally {
            Exit-StateLock $S
        }
        if (-not $Seed) {
            Add-MonitorEvent $S 'load' ('offloaded {0}/{1} layers to GPU' -f $got, $all)
        }
        return
    }

    $m = $script:RE_BUFFER.Match($line)
    if ($m.Success) {
        Enter-StateLock $S
        try {
            if (-not $S.Load.ContainsKey('buffers')) { $S.Load['buffers'] = @{} }
            $S.Load['buffers'][$m.Groups[1].Value] = [double]::Parse($m.Groups[2].Value, [cultureinfo]::InvariantCulture)
        } finally {
            Exit-StateLock $S
        }
        return
    }

    $m = $script:RE_MEMBREAK.Match($line)
    if ($m.Success) {
        Enter-StateLock $S
        try {
            $hostPart = $null
            if ($S.Memory) { $hostPart = $S.Memory.host }
            $S.Memory = [pscustomobject]@{
                at          = $now
                gpu         = [int]$m.Groups[1].Value
                name        = $m.Groups[2].Value
                total       = [int]$m.Groups[3].Value
                free        = [int]$m.Groups[4].Value
                self        = [int]$m.Groups[5].Value
                model       = [int]$m.Groups[6].Value
                context     = [int]$m.Groups[7].Value
                compute     = [int]$m.Groups[8].Value
                unaccounted = [int]$m.Groups[9].Value
                host        = $hostPart
            }
        } finally {
            Exit-StateLock $S
        }
        return
    }

    $m = $script:RE_HOSTBREAK.Match($line)
    if ($m.Success) {
        Enter-StateLock $S
        try {
            if (-not $S.Memory) {
                $S.Memory = [pscustomobject]@{ at = $now; gpu = 0; name = ''; total = 0; free = 0
                                   self = 0; model = 0; context = 0; compute = 0
                                   unaccounted = 0; host = $null }
            }
            $S.Memory.host = [pscustomobject]@{
                total   = [int]$m.Groups[1].Value
                model   = [int]$m.Groups[2].Value
                context = [int]$m.Groups[3].Value
                compute = [int]$m.Groups[4].Value
            }
        } finally {
            Exit-StateLock $S
        }
        return
    }

    $m = $script:RE_GIN.Match($line)
    if ($m.Success) {
        $path = $m.Groups[7].Value
        $status = [int]$m.Groups[3].Value
        $lagMs = ConvertFrom-Duration $m.Groups[4].Value
        $ip = $m.Groups[5].Value
        $method = $m.Groups[6].Value

        $when = $now
        try {
            $stamp = [datetime]::ParseExact(
                ('{0} {1}' -f $m.Groups[1].Value, $m.Groups[2].Value),
                'yyyy/MM/dd HH:mm:ss', [cultureinfo]::InvariantCulture)
            $when = [double]([DateTimeOffset]$stamp).ToUnixTimeSeconds()
        } catch { }

        if ($script:META_PATHS -contains $path) {
            if (-not $Seed) {
                Enter-StateLock $S
                try { $S.Totals.meta_calls += 1 } finally { Exit-StateLock $S }
            }
            return
        }
        if ($path -eq '/') { return }

        Enter-StateLock $S
        try {
            $S.SeqRequest++
            if (-not $Seed) {
                $S.Totals.requests += 1
                if ($status -ge 400) { $S.Totals.errors += 1 }
            }
            $S.Requests.Add([pscustomobject]@{
                i      = $S.SeqRequest
                t      = $when
                method = $method
                path   = $path
                status = $status
                dur    = [math]::Round($lagMs, 3)
                ip     = $ip
            })
            while ($S.Requests.Count -gt 200) { $S.Requests.RemoveAt(0) }
        } finally {
            Exit-StateLock $S
        }

        if (-not $Seed -and ($status -ge 400 -or $lagMs -ge 20.0)) {
            $lvl = 'warn'
            if ($status -ge 400) { $lvl = 'error' }
            Add-MonitorEvent $S $lvl ('{0} {1} {2} · {3:N1}s' -f $status, $method, $path, $lagMs)
        }
        return
    }

    if ($script:RE_ERR.IsMatch($line)) {
        if (-not $Seed) {
            $tail = $line
            if ($tail.Length -gt 260) { $tail = $tail.Substring($tail.Length - 260) }
            Add-MonitorEvent $S 'error' $tail
        }
        return
    }
    if ($script:RE_WARN.IsMatch($line) -or $line -like '*model has unused*') {
        if (-not $Seed) {
            $tail = $line
            if ($tail.Length -gt 260) { $tail = $tail.Substring($tail.Length - 260) }
            Add-MonitorEvent $S 'warn' $tail
        }
        return
    }
}

