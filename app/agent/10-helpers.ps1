# agent\10-helpers.ps1
#
# Small stateless helpers shared by everything below.
#
# Dot-sourced into agent-core.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

# --------------------------------------------------------------------------
# small helpers
# --------------------------------------------------------------------------

function Get-AgentDisplayName {
    # The operator can name the main agent (Settings > Identity > Agent name).
    # Everywhere a prompt used to say "the foreman" it should say that name, so
    # the bots talk about "Tamara" the way the operator does.
    param($A)
    $n = ''
    try { $n = [string](Get-ConfigValue $A.Settings 'agent.name') } catch { }
    if (-not $n.Trim()) { $n = 'poweragent' }
    return $n.Trim()
}

function Test-EngineOffDevice {
    # Does traffic to this engine leave the machine and the operator's own
    # network? Privacy is decided by this, not by the address: the Copilot
    # bridge listens on 127.0.0.1 and still reaches Microsoft, so loopback
    # proves nothing. Conservative by default - an OpenAI-compatible provider
    # nobody has vouched for is treated as off-device.
    param($A, [string]$Engine)

    if (-not $Engine) { return $true }
    $kind = ''
    $host_ = ''
    try {
        if ($A -and $A.Settings -and $A.Settings.Engines -and $A.Settings.Engines.ContainsKey($Engine)) {
            $kind = [string]$A.Settings.Engines[$Engine].kind
            $host_ = [string]$A.Settings.Engines[$Engine].host
        }
    } catch { }
    # Ollama and LM Studio are the operator's own servers, here or on their LAN.
    if ($kind -in @('ollama', 'lmstudio')) { return $false }
    # The Copilot bridge is Microsoft however local its socket looks.
    if ($Engine -eq 'copilot') { return $true }
    # A local llama.cpp (Colibri) or any loopback OpenAI server is on this machine.
    if ($host_ -match '^(https?://)?(127\.0\.0\.1|localhost|\[::1\])(:|/|$)') { return $false }
    return $true
}

function Get-LocalCapacity {
    # Video memory, system memory and cores, in the units the model plan asks in.
    # Cached for ten minutes: this runs on every model-selection turn, and an
    # nvidia-smi exec per turn spends the machine the model is about to need.
    param([switch]$Refresh)

    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if (-not $Refresh -and $script:LocalCapacityAt -and ($now - $script:LocalCapacityAt) -lt 600) {
        return $script:LocalCapacity
    }

    $vram = 0
    try {
        $out = & nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>$null
        foreach ($line in @($out)) {
            $n = 0
            if ([int]::TryParse(([string]$line).Trim(), [ref]$n) -and $n -gt $vram) { $vram = $n }
        }
    } catch { }

    $ramGb = 0
    try {
        if (Test-Path '/proc/meminfo') {
            $kb = 0
            foreach ($ln in (Get-Content '/proc/meminfo' -TotalCount 3)) {
                if ($ln -match '^MemTotal:\s+(\d+)') { $kb = [int]$matches[1]; break }
            }
            if ($kb -gt 0) { $ramGb = [math]::Round($kb / 1MB) }
        } else {
            $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
            $ramGb = [math]::Round([double]$os.TotalVisibleMemorySize / 1MB)
        }
    } catch { }

    $cap = [pscustomobject]@{ vramMb = $vram; ramGb = $ramGb; cores = [Environment]::ProcessorCount }
    $script:LocalCapacity = $cap
    $script:LocalCapacityAt = $now
    return $cap
}

function Get-LocalModelPlan {
    # Which local models this machine can actually run well, best first. This is what
    # lets one settings file be right on a 3 GB laptop and on a 12 GB card: the seats
    # stay blank and this fills them from what is here, instead of shipping a fallback
    # order that names one machine's models.
    #
    # The names are candidates, not promises. Get-TaskModel keeps only what an engine
    # lists, so a device without gemma4 falls through to the next line rather than
    # failing, and an explicit seat still wins over all of it.
    param([string]$Task = 'chat')

    $cap = Get-LocalCapacity
    $vram = [int]$cap.vramMb
    $ram = [int]$cap.ramGb

    $plan = @()
    if ($vram -ge 20000) { $plan = @('qwen3:32b', 'gemma4:31b', 'qwen3:14b', 'gemma4:12b') }
    elseif ($vram -ge 10000) { $plan = @('gemma4:12b', 'qwen3:14b', 'qwen3:8b', 'gemma4:4b') }
    elseif ($vram -ge 6000) { $plan = @('qwen3:8b', 'gemma4:4b', 'qwen3:4b', 'gemma4:e2b-it-qat') }
    elseif ($vram -ge 2400) { $plan = @('gemma4:e2b-it-qat', 'qwen3:4b', 'qwen3:1.7b') }
    elseif ($ram -ge 24) { $plan = @('qwen3:8b', 'gemma4:e2b-it-qat', 'qwen3:1.7b') }
    else { $plan = @('qwen3:1.7b', 'gemma4:e2b-it-qat') }

    if ($Task -eq 'vision') {
        # A blind model answers confidently instead of refusing, so the plan leads with
        # the models that see images. Get-TaskModel still asks the engine and skips any
        # that cannot.
        $plan = @('qwen2.5vl:7b', 'lfm3-vl:2b', 'gemma4:12b', 'gemma4:e2b-it-qat') + $plan
    }
    return @($plan | Select-Object -Unique)
}

function Get-TaskModel {
    # Which model should do this kind of work? Settings > Models by task maps a task
    # ('chat', 'tools', 'vision', 'image') to a model name; blank means "whatever the
    # run already chose", so an unset section changes nothing.
    #
    # Returns { model, engine, host, kind, source, note }. `source` says why the model
    # was chosen ('setting' or 'fallback'), which is what the caller tells the user -
    # a routed model that is not installed must not look like the setting was ignored.
    param(
        $A,
        [string]$Task,
        [string]$FallbackModel = '',
        [string]$FallbackEngine = '',
        [string]$FallbackHost = '',
        # Pick only from engines on this machine or the operator's LAN. A private
        # run uses this: the same seats, but nothing off-device may answer.
        [switch]$LocalOnly
    )

    $out = [pscustomobject]@{
        model = $FallbackModel; engine = $FallbackEngine; host = $FallbackHost; kind = ''
        source = 'fallback'; note = ''
    }
    if (-not $Task) { return $out }

    $want = ''
    try {
        if ($A -and $A.Settings -and $A.Settings.Config) {
            $cfg = $A.Settings.Config
            if ($cfg.Contains('model.' + $Task)) { $want = [string]$cfg['model.' + $Task] }
        }
    } catch { }
    $want = $want.Trim()

    $localOnly = [bool]$LocalOnly
    try {
        if (-not $localOnly -and $A.Settings.Config.Contains('model.localOnly')) { $localOnly = [bool]$A.Settings.Config['model.localOnly'] }
    } catch { }

    # The stack: an ordered fallback list, used when this task has no model of its
    # own AND when the one it names is not installed (a setting that points at a
    # model which has since been removed must not cost the run its routing).
    $stack = @()
    try {
        $raw = [string]$A.Settings.Config['model.stack']
        $stack = @($raw -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
    } catch { }

    # Where does a name live? Ask each engine's own list rather than assuming the
    # current one: a vision model is often only installed on Ollama while the run is
    # pointed at LM Studio.
    #
    # The engine record is a hashtable keyed by engine name and carries no `name`
    # field, so the key has to be copied into the view. Without that, $e.name was
    # always '', every caller's ContainsKey('') check failed, and a Models-by-task
    # choice was silently ignored in favour of the run's own model.
    $engines = @()
    try {
        $engines = @($A.Settings.Engines.GetEnumerator() | ForEach-Object {
            [pscustomobject]@{
                name      = [string]$_.Key
                host      = [string]$_.Value.host
                kind      = [string]$_.Value.kind
                models    = @($_.Value.models)
                installed = @($_.Value.installed)
            }
        })
    } catch { }
    function Find-Installed {
        param([string]$Name)
        foreach ($e in $engines) {
            if ($LocalOnly -and (Test-EngineOffDevice -A $A -Engine $e.name)) { continue }
            $names = @()
            try { $names += @($e.models | ForEach-Object { [string]$_.name }) } catch { }
            try { $names += @($e.installed | ForEach-Object { [string]$_.name }) } catch { }
            if ($names -and ($names -contains $Name)) { return $e }
        }
        return $null
    }

    # Does a model actually see images? Ask the engine - Ollama's /api/show reports
    # capabilities (gemma4:12b is `completion,vision,audio,tools,thinking`), so a name
    # like 'gemma4' that says nothing about vision is still correctly accepted. The
    # name heuristic is only the fallback for an engine that will not answer.
    $seesImages = {
        param($e, $name)
        try {
            $probe = [pscustomobject]@{ engine = [string]$e.name; model = $name; host = [string]$e.host }
            $caps = Get-ModelCaps $probe
            if ($caps -and $null -ne $caps.vision) { return [bool]$caps.vision }
        } catch { }
        return ([string]$name -match '(?i)(vl|llava|vision|minicpm-v|bakllava|moondream)')
    }

    $candidates = @()
    if ($want) {
        $candidates = @($want)
    } else {
        # A blank seat means "whatever this machine does best", not "whatever the
        # fallback order says". The order is written once for every device, so on a
        # small card it names models that do not fit. With agent.autoModels on, this
        # machine's plan goes first and the written order is the tail.
        $plan = @()
        try {
            $auto = [bool](Get-ConfigValue $A.Settings 'agent.autoModels')
            if ($auto) { $plan = @(Get-LocalModelPlan -Task $Task) }
        } catch { }
        $candidates = @($plan + $stack)
    }

    foreach ($name in $candidates) {
        $e = Find-Installed -Name $name
        if (-not $e) { continue }
        if ($Task -eq 'vision' -and -not (& $seesImages $e $name)) { continue }
        $out.model = $name
        $out.engine = [string]$e.name
        $out.host = [string]$e.host
        $out.kind = [string]$e.kind
        $out.source = $(if ($want) { 'setting' } else { 'stack' })
        return $out
    }

    # Nothing matched. Say exactly what was wanted and what happened, because "the
    # setting was ignored" is the one thing a routing table must never do silently.
    if ($want) {
        $where = Find-Installed -Name $want
        $usable = ($where -and -not ($Task -eq 'vision' -and -not (& $seesImages $where $want)))
        if (-not $usable -and $localOnly -and $stack.Count) {
            foreach ($name in $stack) {
                $e = Find-Installed -Name $name
                if (-not $e) { continue }
                if ($Task -eq 'vision' -and -not (& $seesImages $e $name)) { continue }
                $out.model = $name
                $out.engine = [string]$e.name
                $out.host = [string]$e.host
                $out.kind = [string]$e.kind
                $out.source = 'stack'
                $why = $(if ($Task -eq 'vision' -and $where -and -not (& $seesImages $where $want)) { 'cannot see images' } else { 'is not installed' })
                $out.note = ("'" + $want + "' is set for " + $Task + " but " + $why + " - using '" +
                    $name + "' from the stack. Settings > Models by task.")
                return $out
            }
        }
        if ($Task -eq 'vision' -and $where -and -not (& $seesImages $where $want)) {
            $out.note = ("'" + $want + "' is set for vision but the engine says it cannot see images - using " +
                $(if ($FallbackModel) { $FallbackModel } else { 'the run''s model' }) + " instead.")
        } elseif ($localOnly) {
            $out.note = ("'" + $want + "' is set for " + $Task + " but is not installed on any engine - using " +
                $(if ($FallbackModel) { $FallbackModel } else { 'the run''s model' }) + " instead. Settings > Models by task.")
        } else {
            $out.model = $want
            $out.source = 'setting'
            $out.note = ("using '" + $want + "' for " + $Task + " - it is not in this engine's list, so the call decides")
        }
        return $out
    }

    if ($stack.Count) {
        $out.note = ('nothing in the fallback order is installed on this machine (' + ($stack -join ', ') + ')')
    }
    return $out
}

function To-Array {
    param($Value)
    if ($null -eq $Value) { return ,([object[]]@()) }
    # A value that is already an array must not go through @(): this build's @()
    # wraps a JSON array into a single item, which silently turns five messages
    # into one. Same family as the @($list) failure.
    if ($Value -is [System.Array]) { return ,([object[]]$Value) }
    if ($Value -is [System.Management.Automation.PSObject] -and
        $Value.BaseObject -is [System.Array]) {
        return ,([object[]]$Value.BaseObject)
    }
    if ($Value -is [System.Collections.Generic.List[object]] -or
        $Value -is [System.Collections.ArrayList]) {
        return ,([object[]]$Value.ToArray())
    }
    return ,([object[]]@($Value))
}

function Now-Unix { [double]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) / 1000.0 }

function Write-Audit {
    # NB: the parameter must not be called $Args - that is an automatic variable
    # and binding it silently yields an empty string, which is exactly the field
    # an audit trail exists to keep.
    param($A, $Job, [string]$Tool, [string]$ArgText, [string]$Decision, [string]$Result, [int]$ExitCode = 0)

    $line = [pscustomobject]@{
        t        = (Get-Date).ToString('s')
        job      = $Job.id
        tool     = $Tool
        args     = ([string]$ArgText)
        decision = $Decision
        exit     = $ExitCode
        result   = ([string]$Result)
    }
    $json = 'null'
    try { $json = ConvertTo-Json -InputObject $line -Depth 4 -Compress } catch { }
    if ($json.Length -gt 2000) { $json = $json.Substring(0, 2000) + '"}' }
    # Rotating, not plain append: an unguarded agent can write thousands of
    # audit lines a day, and an unbounded log file is a slow disk-full bug.
    $maxBytes = 5MB
    $keep = 5
    if ($A -and $A.LogMaxBytes) { $maxBytes = [int]$A.LogMaxBytes }
    if ($A -and $null -ne $A.LogKeep) { $keep = [int]$A.LogKeep }
    Write-RotatingLog -Path $A.AuditPath -Text $json -MaxBytes $maxBytes -Keep $keep
}

function Clip-Text {
    param([string]$Text, [int]$Cap = $script:ToolOutputCap)
    if (-not $Text) { return '' }
    if ($Text.Length -le $Cap) { return $Text }
    $head = $script:ToolHeadTail
    $tail = $script:ToolHeadTail
    return ($Text.Substring(0, $head) +
            "`n... [" + ($Text.Length - $head - $tail) + " chars omitted] ...`n" +
            $Text.Substring($Text.Length - $tail))
}

function Clip-Observation {
    # Tool output is the main way a run blows its context window. Keep the head
    # and the tail (errors live at the end) and say plainly how much went.
    param($A, [string]$Text)

    $cap = 6000
    if ($A -and $A.ObserveMax) { $cap = [int]$A.ObserveMax }
    if (-not $Text) { return '' }
    if ($Text.Length -le $cap) { return $Text }
    $head = [int]($cap * 0.6)
    $tail = $cap - $head
    $elided = $Text.Length - $head - $tail
    return ($Text.Substring(0, $head) +
            "`n... [$elided chars elided; read a slice, or grep for what you need] ...`n" +
            $Text.Substring($Text.Length - $tail))
}

function ConvertTo-RedactedArgs {
    # A copy of a tool's arguments with secret-looking values replaced, for the
    # audit log, the transcript and the approval bar. The handler always gets the
    # real object - this is only ever used for what is written down.
    param($Value, [int]$Depth = 0)

    if ($null -eq $Value -or $Depth -gt 8) { return $Value }
    if ($Value -is [string] -or $Value -is [ValueType]) { return $Value }

    $secretName = '^(?i)(password|passwd|pass|secret|token|api[-_]?key|authorization|private[-_]?key)$'

    if ($Value -is [System.Collections.IDictionary]) {
        $out = [ordered]@{}
        foreach ($k in $Value.Keys) {
            if ([string]$k -match $secretName) { $out[$k] = '***' }
            else { $out[$k] = ConvertTo-RedactedArgs $Value[$k] ($Depth + 1) }
        }
        return $out
    }
    if ($Value -is [System.Collections.IEnumerable] -and -not ($Value -is [string])) {
        # The comma keeps a one-element list a list; without it the recorded JSON
        # turns [x] into x, which is a different shape from what was called.
        return , @($Value | ForEach-Object { ConvertTo-RedactedArgs $_ ($Depth + 1) })
    }
    if ($Value -is [psobject]) {
        $out = [ordered]@{}
        foreach ($p in $Value.PSObject.Properties) {
            if ([string]$p.Name -match $secretName) { $out[$p.Name] = '***' }
            else { $out[$p.Name] = ConvertTo-RedactedArgs $p.Value ($Depth + 1) }
        }
        return [pscustomobject]$out
    }
    return $Value
}

function Get-RedactedJsonText {
    # The model hands us arguments as JSON; the transcript stores that text, so it
    # gets the same treatment as the audit line.
    param([string]$Json)

    if (-not $Json) { return $Json }
    try {
        $obj = $Json | ConvertFrom-Json
        return (ConvertTo-Json -InputObject (ConvertTo-RedactedArgs $obj) -Depth 8 -Compress)
    } catch {
        return $Json
    }
}

