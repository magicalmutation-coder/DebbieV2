# core\60-engines.ps1
#
# Engines and providers: LM Studio, OpenAI-compatible, settings persistence.
#
# Dot-sourced into poweragent.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

# --------------------------------------------------------------------------
# backends: one dashboard, more than one engine
# --------------------------------------------------------------------------

function New-TotalsTable {
    @{
        tokens = 0; prompts = 0; prompt_tokens = 0
        peak_ts = 0.0; busy_s = 0.0
        ttft_last = $null; ttft_sum = 0.0; ttft_n = 0
        pp_last = 0.0; pp_ms_sum = 0.0; pp_tok_sum = 0.0
        gen_last = 0.0; gen_ms_sum = 0.0; gen_tok_sum = 0.0
        requests = 0; errors = 0; meta_calls = 0
    }
}

function Get-SettingsPath {
    Join-Path $script:AppRoot 'ollamamon.settings.json'
}

function Get-ActiveEngine {
    param($S)
    $name = [string]$S.Backend
    if (-not $S.Engines.ContainsKey($name)) { $name = 'ollama' }
    return $S.Engines[$name]
}

function Get-ActiveHost {
    param($S)
    return [string](Get-ActiveEngine $S).host
}

function Test-LocalEngineAddress {
    # Only a loopback host can be started from here; a remote Ollama is somebody
    # else's process and the only honest answer is "it is not answering".
    param([string]$Host_)

    try {
        $u = [uri]$Host_
        if (-not $u) { return $false }
        return ($u.Host.ToLowerInvariant() -in @('127.0.0.1', 'localhost', '::1', '0.0.0.0'))
    } catch { return $false }
}

function Get-OllamaExe {
    # PATH first (the installer puts it there), then the two usual install spots.
    # V2 (Linux): the binary is just `ollama` on PATH and the Windows env vars are
    # null - joining them threw and took the whole state stream down with it.
    foreach ($name in @('ollama', 'ollama.exe')) {
        $c = Get-Command $name -ErrorAction SilentlyContinue
        if ($c -and $c.Source) { return [string]$c.Source }
    }
    if (-not $IsWindows) { return '' }
    foreach ($p in @(
            (Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe'),
            (Join-Path $env:ProgramFiles 'Ollama\ollama.exe')
        )) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return ''
}

function Start-LocalOllama {
    # Launch `ollama serve` and return at once. Update-Engines samples every four
    # seconds, so the banner clears by itself; waiting here would block the
    # dashboard for twenty seconds on a machine where the engine is slow to boot.
    # Throttled, because the caller runs on a timer.
    param($S)

    if (-not $S -or -not $S.Engines) { return $false }
    $host_ = ''
    try { $host_ = [string]$S.Engines['ollama'].host } catch { }
    if (-not (Test-LocalEngineAddress $host_)) { return $false }
    $exe = Get-OllamaExe
    if (-not $exe) { return $false }

    $now = Now-Sec
    if ($S.EngineStartAt -and ($now - [double]$S.EngineStartAt) -lt 25) { return $false }
    $S.EngineStartAt = $now
    try {
        Start-Process -FilePath $exe -ArgumentList 'serve' -WindowStyle Hidden -ErrorAction Stop
        return $true
    } catch {
        return $false
    }
}

function Get-EngineHealth {
    # What the banner needs: is the active engine answering, and can this machine
    # do anything about it? A model list is not health - see invariant 86.
    param($S, [string]$Name = '')

    if (-not $Name) { $Name = [string]$S.Backend }
    if (-not $S.Engines.ContainsKey($Name)) { $Name = 'ollama' }
    $eng = $S.Engines[$Name]
    $host_ = [string]$eng.host
    $exe = ''
    if ($Name -eq 'ollama') { $exe = Get-OllamaExe }
    $auto = $false
    try { $auto = [bool](Get-ConfigValue $S 'engine.autostart') } catch { }

    return [pscustomobject]@{
        name     = $Name
        ok       = [bool]$eng.ok
        host     = $host_
        error    = [string]$eng.error
        canStart = [bool]($Name -eq 'ollama' -and $exe -and (Test-LocalEngineAddress $host_))
        autostart = $auto
    }
}

function Set-EngineHost {
    param($S, [string]$Name, [string]$Host_)
    $host_ = $Host_.Trim()
    if (-not $host_) { return $false }
    if ($host_ -notmatch '^https?://') { $host_ = 'http://' + $host_ }
    $host_ = $host_.TrimEnd('/')

    # A bare host:port is the common case in the address box; only reject what
    # cannot be a URL at all.
    try { $null = [Uri]$host_ } catch { return $false }

    Enter-StateLock $S
    try {
        if (-not $S.Engines.ContainsKey($Name)) { return $false }
        $S.Engines[$Name].host = $host_
        if ($Name -eq 'ollama') { $S.OllamaHost = $host_ }
        $S.EnginesAt = 0.0            # force a refresh on the next sample
        $S.Engines[$Name].ok = $false
        $S.Engines[$Name].error = ''
        # Mirror into the config bag. There are two stores (hosts at the top of
        # settings.json and the schema-governed config) and a stale copy in the
        # second one silently reverts the address on the next restart.
        if ($S.Config) { $S.Config['engine.' + $Name + 'Host'] = $host_ }
    } finally { Exit-StateLock $S }
    return $true
}

function Set-ActiveBackend {
    param($S, [string]$Name)
    if (-not $S.Engines.ContainsKey($Name)) { return $false }
    Enter-StateLock $S
    try {
        $S.Backend = $Name
        $S.EnginesAt = 0.0
        # Each engine keeps its own request text; a stale live exchange from the
        # other engine would be confusing, so drop it.
        $S.Live = $null
        $S.Active = @{}
        # Keep the two stores in step, same reason as the host above.
        if ($S.Config) { $S.Config['engine.backend'] = [string]$Name }
    } finally { Exit-StateLock $S }
    return $true
}

function Apply-CopilotConfig {
    # The Copilot section of Settings, applied. Enabling it registers the
    # engine; autoStart starts the bridge. Everything here is best effort: a
    # bridge that will not start leaves an engine with an error on it, not a
    # dashboard that refuses to run.
    param($S)

    if (-not $S) { return $false }
    if (-not $S.Copilot) {
        $S.Copilot = @{ Enabled = $false; AutoStart = $false; Port = 8099; Python = ''; ProcessId = 0; Running = $false; LastError = '' }
    }

    $enabled = [bool](Get-ConfigValue $S 'copilot.enabled')
    $auto = [bool](Get-ConfigValue $S 'copilot.autoStart')
    $port = [int](Get-ConfigValue $S 'copilot.port')
    if ($port -lt 1024) { $port = 8099 }
    $python = [string](Get-ConfigValue $S 'copilot.python')

    $wasEnabled = [bool]$S.Copilot.Enabled
    $wasPort = 0
    if ($S.Copilot.Port) { $wasPort = [int]$S.Copilot.Port }
    $S.Copilot.Enabled = $enabled
    $S.Copilot.AutoStart = $auto
    $S.Copilot.Port = $port
    $S.Copilot.Python = $python

    # A port change has to move the bridge, not just point at a new number: the
    # old process would keep listening on the old port with its own session, and
    # mcp.json's copilot server would still be aimed at it.
    if ($wasPort -and $wasPort -ne $port) {
        if ($S.Copilot.ProcessId) {
            try { [void](Stop-CopilotBridge $S) } catch { }
        }
        # The tracked pid may be 0 (an adopted bridge) and the old process can have
        # been started by start-copilot.bat, so the port itself is the evidence.
        try { [void](Stop-BridgeOnPort $wasPort) } catch { }
        try { Set-CopilotMcpUrl $S ("http://127.0.0.1:{0}/v1" -f $port) } catch { }
    }

    if (-not $enabled) {
        # Turning it off should stop what it started and drop the engine, so
        # the picker does not advertise something that is not there.
        if ($wasEnabled) {
            try { [void](Stop-CopilotBridge $S) } catch { }
            Enter-StateLock $S
            try { if ($S.Engines.ContainsKey('copilot')) { $S.Engines.Remove('copilot') } } finally { Exit-StateLock $S }
        }
        return $true
    }

    try { [void](Register-CopilotEngine $S) } catch { $S.Copilot.LastError = 'register engine failed: ' + $_.Exception.Message }
    if ($auto) {
        try {
            $state = Get-CopilotBridgeState $S
            if (-not $state.running) { [void](Start-CopilotBridge $S) }
            else { try { [void](Update-CopilotEngineModels $S 2) } catch { } }
        } catch { }
    }
    return $true
}

function Set-CopilotMcpUrl {
    # mcp.json's copilot server carries the bridge address in COPILOT_BRIDGE. If
    # the bridge moves, an MCP client's ask_copilot would go to a dead port, so
    # keep the two in step - but write only when the value differs, or every
    # settings save would rewrite the file.
    param($S, [string]$Url)

    $root = ''
    try { if ($S.Agent -and $S.Agent.Root) { $root = [string]$S.Agent.Root } } catch { }
    if (-not $root) { return }
    $path = Join-Path $root 'mcp.json'
    if (-not (Test-Path -LiteralPath $path)) { return }

    $servers = @(Get-McpServers $root)
    $hit = @($servers | Where-Object { $_.name -eq 'copilot' }) | Select-Object -First 1
    if (-not $hit) { return }

    $env = @{}
    if ($hit.env) { foreach ($k in $hit.env.Keys) { $env[[string]$k] = [string]$hit.env[$k] } }
    if ([string]$env['COPILOT_BRIDGE'] -eq $Url) { return }
    $env['COPILOT_BRIDGE'] = $Url
    [void](Set-McpServerEntry -Root $root -Entry ([pscustomobject]@{
        name    = 'copilot'
        command = $hit.command
        args    = $hit.args
        env     = $env
        enabled = $hit.enabled
    }))
    try { Restart-Mcp $S.Agent } catch { }
}

function Apply-EngineConfig {
    # Push the Engines settings into the live state. Called at startup and after
    # every settings save, so "save and it takes effect" is true here too.
    #
    # Only keys that are actually stored are applied. Reading the schema default
    # instead would silently overwrite a host that an older settings file holds
    # only in its top-level "hosts" block - the schema default is not the truth.
    param($S)

    if (-not $S -or -not $S.Engines) { return $false }
    if (-not $S.Config) { return $false }

    if ($S.Config.ContainsKey('engine.ollamaHost')) {
        $ollama = [string]$S.Config['engine.ollamaHost']
        if ($ollama) { [void](Set-EngineHost $S 'ollama' $ollama) }
    }
    if ($S.Config.ContainsKey('engine.lmstudioHost')) {
        $lm = [string]$S.Config['engine.lmstudioHost']
        if ($lm) { [void](Set-EngineHost $S 'lmstudio' $lm) }
    }
    if ($S.Config.ContainsKey('engine.backend')) {
        $backend = [string]$S.Config['engine.backend']
        if ($backend -and $S.Engines.ContainsKey($backend)) { [void](Set-ActiveBackend $S $backend) }
    }

    # Where the Ollama server log lives. Token metrics and the heartbeat rate are
    # read from this file, and a machine that uses a remote Ollama has no local
    # one - so this is a setting, not just a command-line flag. Blank means the
    # path the app started with.
    if ($S.Config.ContainsKey('engine.ollamaLog')) {
        $want = [string]$S.Config['engine.ollamaLog']
        if (-not $want.Trim()) { $want = [string]$S.BaseLogPath }
        if ($want -and $want -ne [string]$S.LogPath) {
            $S.LogPath = $want
            $S.LogPresent = (Test-Path -LiteralPath $want)
            # The tail loop re-reads $S.LogPath, so this takes effect without a restart.
        }
    }
    return $true
}

function Update-LmStudio {
    param($S)

    $host_ = ''
    Enter-StateLock $S
    try { $host_ = [string]$S.Engines['lmstudio'].host } finally { Exit-StateLock $S }

    $ok = $false
    $err = ''
    $installed = New-Object System.Collections.ArrayList
    $models = New-Object System.Collections.ArrayList

    # /api/v0/models is LM Studio's own REST surface: it reports load state and
    # context length, which /v1/models does not.
    try {
        $native = Invoke-RestMethod -Uri ($host_ + '/api/v0/models') -TimeoutSec 4 -ErrorAction Stop
        $ok = $true
        foreach ($m in (Snapshot $native.data)) {
            $rec = [pscustomobject]@{
                name           = [string]$m.id
                params         = ''
                quant          = [string]$m.quantization
                family         = [string]$m.arch
                size_vram      = $null
                context_length = $m.max_context_length
                runner         = [string]$m.type
                state          = [string]$m.state
            }
            [void]$installed.Add($rec)
            if ($rec.state -eq 'loaded') { [void]$models.Add($rec) }
        }
    } catch {
        $err = $_.Exception.Message
        try {
            $v1 = Invoke-RestMethod -Uri ($host_ + '/v1/models') -TimeoutSec 4 -ErrorAction Stop
            $ok = $true
            $err = ''
            foreach ($m in (Snapshot $v1.data)) {
                $rec = [pscustomobject]@{
                    name = [string]$m.id; params = ''; quant = ''; family = ''
                    size_vram = $null; context_length = $null; runner = ''; state = 'unknown'
                }
                [void]$installed.Add($rec)
                [void]$models.Add($rec)
            }
        } catch { }
    }

    Enter-StateLock $S
    try {
        $eng = $S.Engines['lmstudio']
        $eng.ok = $ok
        $eng.error = $err
        $eng.version = 'LM Studio'
        $eng.installed = [object[]]$installed.ToArray()
        $eng.models = [object[]]$models.ToArray()
    } finally { Exit-StateLock $S }
}

function Get-EngineForModel {
    # Which engine actually serves this model? A run that names a model used to be
    # sent to the local ollama regardless, so a cloud-only name failed with
    # "model not found" instead of running on the engine that lists it. Match the
    # per-engine installed lists first, then fall back to what the caller wanted.
    param($S, [string]$Model, [string]$Fallback = 'ollama')

    if (-not $Model) { return $Fallback }
    try {
        # The active backend wins ties: 'gemma4' exists on both the laptop
        # Ollama and Ollama Cloud, and hashtable order sent cloud-pinned
        # routines to the laptop (fan, and down when it sleeps).
        $keys = @($S.Engines.Keys)
        $backend = [string]$S.Backend
        if ($backend -and $keys -contains $backend) {
            $keys = @($backend) + @($keys | Where-Object { $_ -ne $backend })
        }
        foreach ($k in $keys) {
            foreach ($m in (Snapshot $S.Engines[$k].installed)) {
                # Tag-insensitive: Ollama Cloud lists 'gemma4:31b' but its API
                # only accepts 'gemma4' (the tagged name 404s since 2026-12-14),
                # while a local Ollama lists plain 'gemma4'. Without this the
                # local engine always wins the match and cloud pins run local.
                if ([string]$m.name -eq $Model -or ([string]$m.name -split ':')[0] -eq $Model) { return [string]$k }
            }
        }
    } catch { }
    return $Fallback
}

function Get-ActiveInstalled {
    # What the model pickers should offer: the active engine's installed list.
    param($S)

    $name = [string]$S.Backend
    if (-not $S.Engines.ContainsKey($name)) { $name = 'ollama' }
    $installed = Snapshot $S.Engines[$name].installed
    if ($installed.Count -eq 0 -and $name -eq 'ollama' -and $S.EnginesAt -eq 0) {
        # Before the first sample only, fall back to the log-derived index. This
        # used to apply whenever the engine was unreachable, which made the
        # picker list thirteen models with no server behind them (invariant 86).
        return [object[]]@(Get-GeneratedModels $S)
    }
    return [object[]]$installed
}

function Update-OpenAiEngine {
    # Any OpenAI-compatible endpoint: OpenAI, OpenRouter, Ollama Cloud, OpenCode's
    # server, vLLM, anything that answers GET <base>/models.
    param($S, [string]$Name)

    $eng = $S.Engines[$Name]
    if (-not $eng) { return }

    $host_ = [string]$eng.host
    $key = [string]$eng.apiKey
    $ok = $false
    $err = ''
    $installed = New-Object System.Collections.ArrayList
    $client = $null

    try {
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromSeconds(10)
        if ($key) {
            try {
                $client.DefaultRequestHeaders.Authorization =
                    [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $key)
            } catch { }
        }
        $json = $client.GetStringAsync($host_.TrimEnd('/') + '/models').GetAwaiter().GetResult()
        $o = $json | ConvertFrom-Json
        # Pipeline enumeration, not @(): this build collapses a JSON array into one
        # item when wrapped, which produced a single model whose id was every id.
        foreach ($m in $o.data) {
            if ($null -eq $m) { continue }
            $id = $m.id
            if ($id -is [System.Array]) { continue }
            $id = [string]$id
            if (-not $id) { continue }
            [void]$installed.Add([pscustomobject]@{
                name           = $id
                params         = ''
                quant          = ''
                family         = ''
                size_vram      = $null
                context_length = $(if ($m.context_length) { [int]$m.context_length } else { 0 })
                runner         = 'remote'
                state          = 'available'
            })
        }
        $ok = $true
    } catch {
        $err = $_.Exception.Message
    } finally {
        if ($client) { try { $client.Dispose() } catch { } }
    }

    Enter-StateLock $S
    try {
        $rec = $S.Engines[$Name]
        $rec.ok = $ok
        $rec.error = $err
        $rec.installed = [object[]]$installed.ToArray()
        # A remote provider has no "loaded" state; everything it lists is usable.
        $rec.models = [object[]]$installed.ToArray()
        if ($ok -and -not $rec.version) { $rec.version = 'remote' }
    } finally { Exit-StateLock $S }
}

function Update-Engines {
    param($S, [switch]$Force)

    $now = Now-Sec
    if (-not $Force -and ($now - $S.EnginesAt) -lt 4.0) { return }
    Enter-StateLock $S
    try { $S.EnginesAt = $now } finally { Exit-StateLock $S }

    try { Update-OllamaVersion $S } catch { }
    try { Update-OllamaPs $S } catch { }
    try { Update-OllamaTags $S } catch { }

    Enter-StateLock $S
    try {
        $o = $S.Engines['ollama']
        $o.ok = [bool]$S.OllamaOk
        $o.version = [string]$S.Version
        $o.error = [string]$S.OllamaErr
        $o.models = (Snapshot $S.Models)
        $o.installed = [object[]]@(Get-GeneratedModels $S)
    } finally { Exit-StateLock $S }

    # Optional self-heal: if the local Ollama is down and the operator left
    # autostart on, try to launch it. Non-blocking and throttled inside
    # Start-LocalOllama, so a stopped engine costs one process attempt a minute,
    # not one per sample.
    if (-not [bool]$S.OllamaOk) {
        $auto = $false
        try { $auto = [bool](Get-ConfigValue $S 'engine.autostart') } catch { }
        if ($auto) { try { [void](Start-LocalOllama $S) } catch { } }
    }

    Update-LmStudio $S

    # Any OpenAI-compatible providers added later.
    foreach ($name in @($S.Engines.Keys)) {
        $kind = [string]$S.Engines[$name].kind
        if ($kind -eq 'openai') {
            try { Update-OpenAiEngine $S $name } catch { }
        }
    }
}

function Update-LmTotals {
    # LM Studio has no server log, so totals come from the requests we proxied.
    param($S, $Exch)

    if (-not $Exch) { return }
    $started = [double]$Exch['started']
    $ended = [double]$Exch['ended']
    if ($ended -le 0) { $ended = Now-Sec }
    $dur = [math]::Max(0.001, $ended - $started)
    $gen = $Exch['gen_tokens']
    $prompt = $Exch['prompt_tokens']

    Enter-StateLock $S
    try {
        $t = $S.LmTotals
        $t.requests++
        if ($Exch['error']) { $t.errors++ }
        if ($null -ne $gen) {
            $t.tokens += [int]$gen
            $t.gen_tok_sum += [double]$gen
            $t.gen_ms_sum += ($dur * 1000.0)
            $t.gen_last = [math]::Round([double]$gen / $dur, 2)
            if ($t.gen_last -gt $t.peak_ts) { $t.peak_ts = $t.gen_last }
        }
        if ($null -ne $prompt) { $t.prompts++; $t.prompt_tokens += [int]$prompt }
    } finally { Exit-StateLock $S }
}

function Get-TotalsView {
    param($Totals, [double]$Elapsed)

    $t = $Totals.Clone()
    $measured = 0.0
    if ($t.gen_ms_sum -gt 0) { $measured = $t.gen_tok_sum / ($t.gen_ms_sum / 1000.0) }
    $avg = 0.0
    if ($measured -gt 0) { $avg = $measured } elseif ($t.busy_s -gt 0.5) { $avg = $t.tokens / $t.busy_s }
    $t.avg_ts = [math]::Round($avg, 2)

    $ppAvg = 0.0
    if ($t.pp_ms_sum -gt 0) { $ppAvg = $t.pp_tok_sum / ($t.pp_ms_sum / 1000.0) }
    $t.pp_avg = [math]::Round($ppAvg, 1)

    $t.ttft_avg = $null
    if ($t.ttft_n -gt 0) { $t.ttft_avg = [math]::Round($t.ttft_sum / $t.ttft_n, 3) }

    $t.busy_pct = [math]::Round($t.busy_s / [math]::Max(1.0, $Elapsed) * 100.0, 1)
    return [pscustomobject]$t
}

function Import-MonitorSettings {
    param($S)

    $path = Get-SettingsPath
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    try {
        $cfg = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json
    } catch { return $false }
    if (-not $cfg) { return $false }

    if ($cfg.hosts) {
        foreach ($name in @('ollama', 'lmstudio')) {
            $h = $null
            if ($cfg.hosts.PSObject.Properties.Name -contains $name) { $h = [string]$cfg.hosts.$name }
            if ($h) { [void](Set-EngineHost $S $name $h) }
        }
    }
    if ($cfg.backend) { [void](Set-ActiveBackend $S ([string]$cfg.backend)) }
    if ($cfg.updateHead) { $S.UpdateHead = [string]$cfg.updateHead }
    if ($null -ne $cfg.yolo) { $S.Yolo = [bool]$cfg.yolo }
    if ($null -ne $cfg.watch) { $S.Watch = [bool]$cfg.watch }
    if ($cfg.profile -and $S.Agent) {
        $p = [string]$cfg.profile
        if ($p -in @('full', 'minimal')) { $S.Agent.Profile = $p }
    }
    if ($cfg.auth -and $cfg.auth.token) { $S.Token = [string]$cfg.auth.token }
    if ($null -ne $cfg.review -and $S.Agent) { $S.Agent.ReviewEnabled = [bool]$cfg.review }
    if ($cfg.lastModel) { $S.LastModel = [string]$cfg.lastModel }
    if ($cfg.lastEngine) { $S.LastEngine = [string]$cfg.lastEngine }

    # Schema-governed settings. Unknown keys are ignored by Set-ConfigValues,
    # so a settings file from a newer build cannot break an older one.
    if ($cfg.config) {
        $bag = @{}
        foreach ($p in $cfg.config.PSObject.Properties) { $bag[$p.Name] = $p.Value }
        try { [void](Set-ConfigValues $S $bag) } catch { }
    }

    # Settings only matter once they reach the state the loop reads. Without
    # this, workspace / observeMax / voice / log limits were stored and ignored.
    try { [void](Apply-AgentConfig $S) } catch { }
    # Engine addresses and the monitored backend come from the same schema now,
    # so a host typed into the Settings tab survives a restart.
    try { [void](Apply-EngineConfig $S) } catch { }

    # The Copilot bridge, if enabled. Last, because it needs the engine table.
    try { [void](Apply-CopilotConfig $S) } catch { }

    # Feature module toggles, applied after config so a feature can depend on
    # a setting being present.
    if ($cfg.modules) {
        if (-not $S.Modules) { $S.Modules = @{} }
        foreach ($p in $cfg.modules.PSObject.Properties) {
            $S.Modules[([string]$p.Name).ToLowerInvariant()] = [bool]$p.Value
        }
    }

    # Extra OpenAI-compatible providers: openai, openrouter, ollama cloud, opencode…
    if ($cfg.providers) {
        foreach ($p in (Snapshot $cfg.providers)) {
            if (-not $p.name -or -not $p.baseUrl) { continue }
            $name = [string]$p.name
            if (-not $S.Engines.ContainsKey($name)) {
                Enter-StateLock $S
                try {
                    $S.Engines[$name] = @{
                        label = $(if ($p.label) { [string]$p.label } else { $name })
                        host = ([string]$p.baseUrl).TrimEnd('/')
                        kind = 'openai'
                        apiKey = [string]$p.apiKey
                        ok = $false; version = ''; error = ''
                        models = [object[]]@(); installed = [object[]]@()
                    }
                } finally { Exit-StateLock $S }
            }
        }
    }

    # The chosen engine lives in the legacy top-level "backend" - that is what the
    # Engines page and POST /api/backend write. engine.backend is a different
    # thing (a schema enum of ollama/lmstudio, for the monitored engine), so it
    # cannot carry a provider name.
    #
    # The top-level value was applied above, but Set-ActiveBackend refuses an
    # engine it has not seen, and the extra providers below did not exist yet - so
    # a saved cloud choice was dropped and the box came up on the local engine.
    # Apply it again now that every provider is in the table.
    if ($cfg.backend) {
        $chosen = [string]$cfg.backend
        if ($chosen -and $S.Engines.ContainsKey($chosen) -and [string]$S.Backend -ne $chosen) {
            try { [void](Set-ActiveBackend $S $chosen) } catch { }
        }
    }

    # Personality packs are data: data\personality-packs, or a store app's
    # modules\<app>\personality-packs. A pack added since this settings file was
    # written is merged once, here, and saved so the operator sees it on the next
    # Settings load without importing anything by hand. Deleting a character
    # afterwards is respected, because the pack marker is written alongside the
    # merge. This runs last so the save includes the providers just added above.
    try { if (Update-PersonalityPacks $S) { Save-MonitorSettings $S } } catch { }

    return $true
}

function Save-MonitorSettings {
    param($S)

    $providers = @()
    foreach ($name in @($S.Engines.Keys)) {
        $e = $S.Engines[$name]
        if ([string]$e.kind -ne 'openai') { continue }
        $providers += [pscustomobject]@{
            name    = [string]$name
            label   = $(if ($e.label) { [string]$e.label } else { [string]$name })
            baseUrl = [string]$e.host
            apiKey  = [string]$e.apiKey
        }
    }

    $configBag = [ordered]@{}
    if ($S.Config) {
        foreach ($k in $S.Config.Keys) { $configBag[$k] = $S.Config[$k] }
    }

    $cfg = [pscustomobject]@{
        backend = [string]$S.Backend
        yolo    = [bool]$S.Yolo
        watch   = [bool]$S.Watch
        profile = $(if ($S.Agent) { [string]$S.Agent.Profile } else { 'full' })
        review  = $(if ($S.Agent) { [bool]$S.Agent.ReviewEnabled } else { $true })
        lastModel  = [string]$S.LastModel
        lastEngine = [string]$S.LastEngine
        auth    = [pscustomobject]@{ token = [string]$S.Token }
        config  = $configBag
        modules = $(if ($S.Modules) { $S.Modules } else { @{} })
        providers = [object[]]$providers
        hosts   = [pscustomobject]@{
            ollama   = [string]$S.Engines['ollama'].host
            lmstudio = [string]$S.Engines['lmstudio'].host
        }
    }
    try {
        # Depth 8: config holds an array of personality objects, and depth 5
        # silently printed them as "System.Object[]".
        ConvertTo-Json -InputObject $cfg -Depth 8 |
            Set-Content -LiteralPath (Get-SettingsPath) -Encoding utf8 -ErrorAction Stop
    } catch { }
}

function Clear-LocalModels {
    # Free the GPU before a local run starts. Two local providers will each hold
    # a model happily - Ollama keeps an idle one resident for five minutes by
    # default - and on one card the second load then falls back to system RAM or
    # refuses. So the other local engines are unloaded first.
    #
    # Only what this app can actually unload is touched: Ollama through
    # POST /api/generate with keep_alive 0, LM Studio through its `lms` CLI.
    # Colibri's server has no unload route (checked in openai_server.py), and
    # stopping `coli` would take the whole process down, so it is left alone.
    #
    # Returns the descriptions of what was freed, for one console line.
    param($S, [string]$Keep = '', $Job = $null)

    if (-not $S -or -not $S.Engines) { return ,([object[]]@()) }

    $enabled = $true
    try { if ($S.Config -and $S.Config.ContainsKey('agent.freeVram')) { $enabled = [bool]$S.Config['agent.freeVram'] } } catch { }
    if (-not $enabled) { return ,([object[]]@()) }

    $local = @('ollama', 'lmstudio', 'colibri')
    $keepName = ([string]$Keep).ToLowerInvariant()
    if ($keepName -and $local -notcontains $keepName) { return ,([object[]]@()) }

    # Another run already working on a different local engine: unloading would
    # make it reload in the middle of a step, so leave the machine alone.
    try {
        foreach ($j in (Snapshot $S.Agent.Jobs)) {
            if ($Job -and [string]$j.id -eq [string]$Job.id) { continue }
            if (@('running', 'waiting_approval', 'queued') -notcontains [string]$j.status) { continue }
            $e = ([string]$j.engine).ToLowerInvariant()
            if ($local -contains $e -and $e -ne $keepName) { return ,([object[]]@()) }
        }
    } catch { }

    $out = @()

    if ($keepName -ne 'ollama' -and $S.Engines.ContainsKey('ollama')) {
        $host_ = ([string]$S.Engines['ollama'].host).TrimEnd('/')
        if ($host_) {
            $ps = $null
            try { $ps = Invoke-RestMethod -Uri ($host_ + '/api/ps') -TimeoutSec 4 } catch { }
            if ($ps) {
                foreach ($m in (Snapshot $ps.models)) {
                    $name = [string]$m.name
                    if (-not $name) { continue }
                    try {
                        $body = ConvertTo-Json -InputObject @{ model = $name; keep_alive = 0 } -Compress
                        Invoke-RestMethod -Uri ($host_ + '/api/generate') -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 15 | Out-Null
                        $out += ('ollama ' + $name)
                    } catch { }
                }
            }
        }
    }

    if ($keepName -ne 'lmstudio' -and $S.Engines.ContainsKey('lmstudio')) {
        $lms = Get-Command lms -ErrorAction SilentlyContinue
        if ($lms) {
            $lmHost = ([string]$S.Engines['lmstudio'].host).TrimEnd('/')
            $up = $false
            try {
                $r = Invoke-WebRequest -Uri ($lmHost + '/api/v0/models') -UseBasicParsing -TimeoutSec 3
                $up = ([int]$r.StatusCode -eq 200)
            } catch { }
            if ($up) {
                try {
                    $p = Start-Process -FilePath ([string]$lms.Source) -ArgumentList @('unload', '--all') -NoNewWindow -PassThru -ErrorAction Stop
                    $null = Wait-Process -Id $p.Id -Timeout 20 -ErrorAction SilentlyContinue
                    if (-not $p.HasExited) { try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch { } }
                    else { $out += 'lmstudio (lms unload --all)' }
                } catch { }
            }
        }
    }

    return ,([object[]]$out)
}

