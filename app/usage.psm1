# usage.psm1
#
# Per-turn token and cost tracking for every model call this app makes.
#
# One append-only JSONL row per call (never the prompt, never the answer,
# never a key) under the mutable state dir:
#
#   container : /data/usage/token-usage.jsonl
#   local dev : <app>\jobs\usage\token-usage.jsonl   (jobs\ is /data/jobs in
#               the container, so this is still on the volume there)
#   override  : $env:PA_USAGE_DIR
#
# Prices live beside the log in prices.json, seeded from the defaults below
# on first use and never overwritten afterwards: edit that file to match
# what a provider actually charges you. Rates are per 1M tokens.
#
# This is a shared module like logs.psm1 / http.psm1: core, agent-core and
# feature modules each import it into their own scope, because a module
# cannot see another module's functions. Write-TokenUsage never throws -
# accounting must not fail a run.

$script:UsageLogsModule = Join-Path $PSScriptRoot 'logs.psm1'
if (Test-Path -LiteralPath $script:UsageLogsModule) {
    Import-Module $script:UsageLogsModule -Force -DisableNameChecking -WarningAction SilentlyContinue
}

$script:UsagePriceCache = $null
$script:UsagePriceCacheStamp = ''
$script:UsageEnabledCache = $null
$script:UsageEnabledCacheAt = [DateTime]::MinValue

function Get-TokenUsageDir {
    if ($env:PA_USAGE_DIR) { return [string]$env:PA_USAGE_DIR }
    # The container's volume. On Windows /data would mean C:\data, which is
    # nobody's state dir, so only take it off-Windows.
    if (-not $IsWindows -and (Test-Path -LiteralPath '/data')) { return '/data/usage' }
    return (Join-Path (Join-Path $PSScriptRoot 'jobs') 'usage')
}

function Get-TokenUsageLogPath {
    return (Join-Path (Get-TokenUsageDir) 'token-usage.jsonl')
}

function Get-TokenUsagePricePath {
    return (Join-Path (Get-TokenUsageDir) 'prices.json')
}

function Get-DefaultTokenPrices {
    # Sensible starting points, not a promise: provider prices change and
    # some of these models are also served locally for free. An exact model
    # entry (or a wildcard) in prices.json always wins over the provider
    # default, so pricing a local model is just adding it under "models".
    # Local engines and the Copilot bridge (a subscription, not per-token)
    # default to zero. An unknown cloud model also costs 0 but is flagged
    # price_known=false in the log so the gap is visible, not silent.
    return [ordered]@{
        currency = 'USD'
        note     = 'Rates are per 1M tokens. Edit freely - this file is seeded once and never overwritten. Keys under "models" may use * as a wildcard (claude-sonnet-*). cached_input_per_1m is optional; without it cached tokens are charged at the input rate.'
        models   = [ordered]@{
            'gpt-4o'            = @{ input_per_1m = 2.50; output_per_1m = 10.00; cached_input_per_1m = 1.25 }
            'gpt-4o-mini'       = @{ input_per_1m = 0.15; output_per_1m = 0.60; cached_input_per_1m = 0.075 }
            'gpt-4.1'           = @{ input_per_1m = 2.00; output_per_1m = 8.00; cached_input_per_1m = 0.50 }
            'gpt-4.1-mini'      = @{ input_per_1m = 0.40; output_per_1m = 1.60; cached_input_per_1m = 0.10 }
            'gpt-4.1-nano'      = @{ input_per_1m = 0.10; output_per_1m = 0.40; cached_input_per_1m = 0.025 }
            'o4-mini'           = @{ input_per_1m = 1.10; output_per_1m = 4.40; cached_input_per_1m = 0.275 }
            'claude-opus-*'     = @{ input_per_1m = 15.00; output_per_1m = 75.00 }
            'claude-sonnet-*'   = @{ input_per_1m = 3.00; output_per_1m = 15.00 }
            'claude-haiku-*'    = @{ input_per_1m = 0.80; output_per_1m = 4.00 }
            'gemini-2.5-pro*'   = @{ input_per_1m = 1.25; output_per_1m = 10.00 }
            'gemini-2.5-flash*' = @{ input_per_1m = 0.30; output_per_1m = 2.50 }
            'deepseek-*'        = @{ input_per_1m = 0.27; output_per_1m = 1.10 }
        }
        providers = [ordered]@{
            'ollama'   = @{ input_per_1m = 0; output_per_1m = 0 }
            'lmstudio' = @{ input_per_1m = 0; output_per_1m = 0 }
            'colibri'  = @{ input_per_1m = 0; output_per_1m = 0 }
            'copilot'  = @{ input_per_1m = 0; output_per_1m = 0 }
        }
        default  = @{ input_per_1m = 0; output_per_1m = 0 }
    }
}

function ConvertTo-PriceEntry {
    # One price row from the table, tolerant about key spellings.
    param($Row)
    if (-not $Row) { return $null }
    $get = {
        param([string[]]$Names)
        foreach ($n in $Names) {
            $v = $null
            if ($Row -is [System.Collections.IDictionary]) {
                if ($Row.Contains($n)) { $v = $Row[$n] }
            } else {
                $p = $Row.PSObject.Properties[$n]
                if ($p) { $v = $p.Value }
            }
            if ($null -ne $v -and [string]$v -ne '') { return [double]$v }
        }
        return $null
    }
    $in = & $get @('input_per_1m', 'input', 'prompt_per_1m', 'prompt')
    $out = & $get @('output_per_1m', 'output', 'completion_per_1m', 'completion')
    if ($null -eq $in -and $null -eq $out) { return $null }
    return [pscustomobject]@{
        input_per_1m        = $(if ($null -eq $in) { 0.0 } else { $in })
        output_per_1m       = $(if ($null -eq $out) { 0.0 } else { $out })
        cached_input_per_1m = (& $get @('cached_input_per_1m', 'cached_input', 'cached_per_1m', 'cached'))
    }
}

function Get-TokenPriceTable {
    # The operator's prices.json, seeded from the defaults on first use.
    # Cached on the file stamp so editing it takes effect without a restart
    # and a turn does not re-read it every time.
    param([switch]$NoSeed)

    $path = Get-TokenUsagePricePath
    try {
        if (-not (Test-Path -LiteralPath $path)) {
            if ($NoSeed) {
                $defaults = Get-DefaultTokenPrices
                return [pscustomobject]@{ currency = $defaults.currency; models = $defaults.models; providers = $defaults.providers; default = $defaults.default; path = $path }
            }
            $dir = Get-TokenUsageDir
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            $json = (Get-DefaultTokenPrices) | ConvertTo-Json -Depth 6
            # CreateNew: two runspaces racing the seed must not clobber an
            # edit that landed between the test and the write.
            try {
                $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
                try {
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json + "`n")
                    $fs.Write($bytes, 0, $bytes.Length)
                } finally { $fs.Dispose() }
            } catch { }
        }
        $stamp = ''
        try {
            $item = Get-Item -LiteralPath $path -ErrorAction Stop
            $stamp = $item.FullName + '|' + $item.Length + '|' + $item.LastWriteTimeUtc.Ticks
        } catch { }
        if ($stamp -and $stamp -eq $script:UsagePriceCacheStamp -and $script:UsagePriceCache) {
            return $script:UsagePriceCache
        }
        $doc = [System.IO.File]::ReadAllText($path) | ConvertFrom-Json
        $table = [pscustomobject]@{
            currency  = $(if ($doc.currency) { [string]$doc.currency } else { 'USD' })
            models    = $doc.models
            providers = $doc.providers
            default   = $doc.default
            path      = $path
        }
        $script:UsagePriceCache = $table
        $script:UsagePriceCacheStamp = $stamp
        return $table
    } catch {
        # A broken prices.json must not break accounting: fall back to the
        # built-in defaults and leave the operator's file alone to fix.
        $defaults = Get-DefaultTokenPrices
        return [pscustomobject]@{ currency = $defaults.currency; models = $defaults.models; providers = $defaults.providers; default = $defaults.default; path = $path }
    }
}

function Get-PriceTableSection {
    # models/providers as name -> row pairs, whether the table came from
    # JSON (PSCustomObject) or the built-in defaults (ordered dictionary).
    param($Section)
    $pairs = @()
    if (-not $Section) { return $pairs }
    if ($Section -is [System.Collections.IDictionary]) {
        foreach ($k in $Section.Keys) { $pairs += [pscustomobject]@{ name = [string]$k; row = $Section[$k] } }
    } else {
        foreach ($p in $Section.PSObject.Properties) { $pairs += [pscustomobject]@{ name = [string]$p.Name; row = $p.Value } }
    }
    return $pairs
}

function Get-TokenCost {
    # Cost of one call. Lookup order: exact model, longest matching
    # wildcard model, provider default, table default. Cached tokens are
    # part of prompt_tokens in every provider shape we see, so they are
    # charged at the cached rate instead of the input rate, not as well.
    param(
        [string]$Model = '',
        [string]$Provider = '',
        [long]$PromptTokens = 0,
        [long]$CompletionTokens = 0,
        $CachedTokens = $null,
        $PriceTable = $null
    )

    if (-not $PriceTable) { $PriceTable = Get-TokenPriceTable }
    $model = ([string]$Model).Trim()
    $provider = ([string]$Provider).Trim().ToLowerInvariant()
    # A provider-qualified name (openai/gpt-4o) prices as the bare model too.
    $bare = $model
    if ($bare.Contains('/')) { $bare = $bare.Substring($bare.LastIndexOf('/') + 1) }

    $entry = $null
    $matched = ''
    $models = @(Get-PriceTableSection $PriceTable.models)
    foreach ($cand in @($model, $bare)) {
        if (-not $cand -or $entry) { continue }
        foreach ($pair in $models) {
            if ($pair.name -ieq $cand) { $entry = ConvertTo-PriceEntry $pair.row; $matched = $pair.name; break }
        }
    }
    if (-not $entry) {
        $wild = @($models | Where-Object { $_.name.Contains('*') } | Sort-Object { $_.name.Length } -Descending)
        foreach ($pair in $wild) {
            if ($model -like $pair.name -or $bare -like $pair.name) {
                $entry = ConvertTo-PriceEntry $pair.row; $matched = $pair.name; break
            }
        }
    }
    $known = [bool]$entry
    if (-not $entry -and $provider) {
        foreach ($pair in @(Get-PriceTableSection $PriceTable.providers)) {
            if ($pair.name -ieq $provider) { $entry = ConvertTo-PriceEntry $pair.row; $matched = 'provider:' + $pair.name; $known = $true; break }
        }
    }
    if (-not $entry) {
        $entry = ConvertTo-PriceEntry $PriceTable.default
        $matched = 'default'
    }
    if (-not $entry) {
        $entry = [pscustomobject]@{ input_per_1m = 0.0; output_per_1m = 0.0; cached_input_per_1m = $null }
    }

    $prompt = [Math]::Max(0L, $PromptTokens)
    $completion = [Math]::Max(0L, $CompletionTokens)
    $cached = 0L
    if ($null -ne $CachedTokens) { $cached = [Math]::Min($prompt, [Math]::Max(0L, [long]$CachedTokens)) }
    $cachedRate = $entry.cached_input_per_1m
    if ($null -eq $cachedRate) { $cachedRate = $entry.input_per_1m }

    $cost = ((($prompt - $cached) * $entry.input_per_1m) +
             ($cached * [double]$cachedRate) +
             ($completion * $entry.output_per_1m)) / 1000000.0

    return [pscustomobject]@{
        cost                = [Math]::Round($cost, 8)
        currency            = [string]$PriceTable.currency
        price_known         = $known
        matched             = $matched
        input_per_1m        = [double]$entry.input_per_1m
        output_per_1m       = [double]$entry.output_per_1m
        cached_input_per_1m = $(if ($null -eq $entry.cached_input_per_1m) { $null } else { [double]$entry.cached_input_per_1m })
    }
}

function Test-TokenUsageEnabled {
    # Settings > Storage & logs > Track token usage and cost, with an env
    # override for a box that must not write at all. Read from the settings
    # file directly: this module is imported into scopes that have no
    # config module, and the file is the same one Settings writes.
    if ([string]$env:PA_USAGE_TRACKING -match '^(0|false|no|off)$') { return $false }
    if ([string]$env:PA_USAGE_TRACKING -match '^(1|true|yes|on)$') { return $true }
    if ($null -ne $script:UsageEnabledCache -and
        ((Get-Date) - $script:UsageEnabledCacheAt).TotalSeconds -lt 15) {
        return [bool]$script:UsageEnabledCache
    }
    $enabled = $true
    try {
        $settingsPath = Join-Path $PSScriptRoot 'ollamamon.settings.json'
        if (Test-Path -LiteralPath $settingsPath) {
            $doc = [System.IO.File]::ReadAllText($settingsPath) | ConvertFrom-Json
            if ($doc.config -and ($doc.config.PSObject.Properties.Name -contains 'usage.tracking')) {
                $enabled = [bool]$doc.config.'usage.tracking'
            }
        }
    } catch { }
    $script:UsageEnabledCache = $enabled
    $script:UsageEnabledCacheAt = Get-Date
    return $enabled
}

function Get-ModelUsageFields {
    # Pull token counts out of a provider response object, whichever shape
    # it arrived in: OpenAI usage (incl. cached-token details), Ollama
    # native counts, or nothing. Returns $nulls for what was not reported
    # so the caller can estimate from character counts instead. A usage
    # block of zeros (the Copilot bridge) counts as not reported.
    param($Response)

    $fields = [pscustomobject]@{ prompt_tokens = $null; completion_tokens = $null; cached_tokens = $null; tool_calls = $null }
    if (-not $Response) { return $fields }
    try {
        $usage = $Response.usage
        if ($usage) {
            if ($null -ne $usage.prompt_tokens -and [long]$usage.prompt_tokens -gt 0) { $fields.prompt_tokens = [long]$usage.prompt_tokens }
            if ($null -ne $usage.completion_tokens -and [long]$usage.completion_tokens -gt 0) { $fields.completion_tokens = [long]$usage.completion_tokens }
            $cached = $null
            if ($usage.prompt_tokens_details -and $null -ne $usage.prompt_tokens_details.cached_tokens) {
                $cached = $usage.prompt_tokens_details.cached_tokens
            } elseif ($null -ne $usage.cached_tokens) {
                $cached = $usage.cached_tokens
            } elseif ($null -ne $usage.cache_read_input_tokens) {
                $cached = $usage.cache_read_input_tokens
            }
            if ($null -ne $cached) { $fields.cached_tokens = [long]$cached }
        }
        if ($null -eq $fields.prompt_tokens -and $null -ne $Response.prompt_eval_count -and [long]$Response.prompt_eval_count -gt 0) {
            $fields.prompt_tokens = [long]$Response.prompt_eval_count
        }
        if ($null -eq $fields.completion_tokens -and $null -ne $Response.eval_count -and [long]$Response.eval_count -gt 0) {
            $fields.completion_tokens = [long]$Response.eval_count
        }
        $message = $null
        if ($Response.choices -and @($Response.choices).Count -gt 0) { $message = $Response.choices[0].message }
        if (-not $message -and $Response.message) { $message = $Response.message }
        if ($message -and $message.tool_calls) { $fields.tool_calls = @($message.tool_calls).Count }
    } catch { }
    return $fields
}

function Write-TokenUsage {
    # Append one row for one model call. Counts the provider reported are
    # used as-is; a missing (or zero-with-content) count is estimated at
    # chars/4 and the row says so. Only lengths are passed in - this
    # function has no way to log prompt or answer text, by design.
    param(
        [string]$Model = '',
        [string]$Provider = '',
        [string]$Agent = '',
        [string]$SessionId = '',
        [string]$Routine = '',
        [string]$Source = '',
        [string]$Project = '',
        $PromptTokens = $null,
        $CompletionTokens = $null,
        $CachedTokens = $null,
        [long]$PromptChars = 0,
        [long]$CompletionChars = 0,
        [long]$DurationMs = 0,
        $ToolCalls = $null,
        [bool]$Ok = $true
    )

    try {
        if (-not (Test-TokenUsageEnabled)) { return $null }

        $promptEstimated = $false
        $completionEstimated = $false
        $prompt = 0L
        $completion = 0L
        if ($null -ne $PromptTokens -and [long]$PromptTokens -gt 0) {
            $prompt = [long]$PromptTokens
        } elseif ($PromptChars -gt 0) {
            $prompt = [long][Math]::Ceiling($PromptChars / 4.0)
            $promptEstimated = $true
        } elseif ($null -ne $PromptTokens) {
            $prompt = [Math]::Max(0L, [long]$PromptTokens)
        }
        if ($null -ne $CompletionTokens -and [long]$CompletionTokens -gt 0) {
            $completion = [long]$CompletionTokens
        } elseif ($CompletionChars -gt 0) {
            $completion = [long][Math]::Ceiling($CompletionChars / 4.0)
            $completionEstimated = $true
        } elseif ($null -ne $CompletionTokens) {
            $completion = [Math]::Max(0L, [long]$CompletionTokens)
        }
        $cached = $null
        if ($null -ne $CachedTokens) { $cached = [Math]::Min($prompt, [Math]::Max(0L, [long]$CachedTokens)) }

        $price = Get-TokenCost -Model $Model -Provider $Provider `
            -PromptTokens $prompt -CompletionTokens $completion -CachedTokens $cached

        $record = [ordered]@{
            ts                   = [DateTimeOffset]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
            agent                = [string]$Agent
            session_id           = [string]$SessionId
            routine              = [string]$Routine
            source               = [string]$Source
            project              = [string]$Project
            provider             = [string]$Provider
            model                = [string]$Model
            prompt_tokens        = $prompt
            completion_tokens    = $completion
            cached_tokens        = $cached
            total_tokens         = ($prompt + $completion)
            estimated            = [bool]($promptEstimated -or $completionEstimated)
            prompt_estimated     = [bool]$promptEstimated
            completion_estimated = [bool]$completionEstimated
            duration_ms          = [Math]::Max(0L, $DurationMs)
            tool_calls           = $(if ($null -eq $ToolCalls) { $null } else { [int]$ToolCalls })
            ok                   = [bool]$Ok
            cost                 = [double]$price.cost
            currency             = [string]$price.currency
            price_known          = [bool]$price.price_known
        }
        $line = $record | ConvertTo-Json -Compress

        $dir = Get-TokenUsageDir
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $path = Get-TokenUsageLogPath
        $maxMb = 20
        if ($env:PA_USAGE_MAX_MB) { try { $maxMb = [Math]::Max(1, [int]$env:PA_USAGE_MAX_MB) } catch { } }

        # Several runspaces (and the bench child) append to the same file.
        # Hold an exclusive lock file for the append so rows cannot
        # interleave; give up quietly rather than stall a run.
        $lockStream = $null
        try {
            $lockPath = Join-Path $dir '.token-usage.lock'
            for ($i = 0; $i -lt 100 -and -not $lockStream; $i++) {
                try {
                    $lockStream = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate,
                        [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                } catch { Start-Sleep -Milliseconds 20 }
            }
            if (Get-Command Write-RotatingLog -ErrorAction SilentlyContinue) {
                Write-RotatingLog -Path $path -Text $line -MaxBytes ($maxMb * 1MB) -Keep 24
            } else {
                [System.IO.File]::AppendAllText($path, $line + "`n")
            }
        } finally {
            if ($lockStream) { try { $lockStream.Dispose() } catch { } }
        }
        return [pscustomobject]$record
    } catch {
        return $null
    }
}

function Read-TokenUsageRows {
    # Rows at or after a cutoff, from the live log and its rotated
    # archives. Unparseable lines are skipped, never fatal.
    param([DateTimeOffset]$Since)

    $rows = @()
    $dir = Get-TokenUsageDir
    $files = @()
    $live = Get-TokenUsageLogPath
    if (Test-Path -LiteralPath $live) { $files += [pscustomobject]@{ path = $live; gz = $false } }
    $archiveDir = Join-Path $dir 'archive'
    if (Test-Path -LiteralPath $archiveDir) {
        foreach ($f in @(Get-ChildItem -LiteralPath $archiveDir -Filter 'token-usage-*.jsonl.gz' -File -ErrorAction SilentlyContinue)) {
            $files += [pscustomobject]@{ path = $f.FullName; gz = $true }
        }
    }
    foreach ($file in $files) {
        $reader = $null
        try {
            if ($file.gz) {
                $fs = [System.IO.File]::OpenRead($file.path)
                $gzip = [System.IO.Compression.GZipStream]::new($fs, [System.IO.Compression.CompressionMode]::Decompress)
                $reader = [System.IO.StreamReader]::new($gzip)
            } else {
                $reader = [System.IO.StreamReader]::new($file.path)
            }
            while (-not $reader.EndOfStream) {
                $line = $reader.ReadLine()
                if (-not $line -or -not $line.Trim()) { continue }
                $row = $null
                try { $row = $line | ConvertFrom-Json } catch { continue }
                if (-not $row -or -not $row.ts) { continue }
                $at = [DateTimeOffset]::MinValue
                if (-not [DateTimeOffset]::TryParse([string]$row.ts, [ref]$at)) { continue }
                if ($at -lt $Since) { continue }
                $row | Add-Member -NotePropertyName _at -NotePropertyValue $at -Force
                $rows += $row
            }
        } catch {
        } finally {
            if ($reader) { try { $reader.Dispose() } catch { } }
        }
    }
    return $rows
}

function Get-TokenUsageSummary {
    # Daily totals by model and agent over the last N days, for
    # /api/usage and anyone scripting against it. Costs are summed per
    # currency; in practice the table has one.
    param([int]$Days = 7)

    if ($Days -lt 1) { $Days = 1 }
    if ($Days -gt 365) { $Days = 365 }
    $since = [DateTimeOffset]::UtcNow.AddDays(-$Days)
    $rows = @(Read-TokenUsageRows $since)

    $newBucket = {
        [pscustomobject]@{
            calls = 0; prompt_tokens = 0L; completion_tokens = 0L; cached_tokens = 0L
            total_tokens = 0L; estimated_calls = 0; tool_calls = 0; duration_ms = 0L
            cost = 0.0; currency = ''
        }
    }
    $add = {
        param($Bucket, $Row)
        $Bucket.calls++
        $Bucket.prompt_tokens += [long]$Row.prompt_tokens
        $Bucket.completion_tokens += [long]$Row.completion_tokens
        if ($null -ne $Row.cached_tokens) { $Bucket.cached_tokens += [long]$Row.cached_tokens }
        $Bucket.total_tokens += [long]$Row.total_tokens
        if ($Row.estimated) { $Bucket.estimated_calls++ }
        if ($null -ne $Row.tool_calls) { $Bucket.tool_calls += [int]$Row.tool_calls }
        $Bucket.duration_ms += [long]$Row.duration_ms
        $Bucket.cost = [Math]::Round($Bucket.cost + [double]$Row.cost, 8)
        if ($Row.currency) { $Bucket.currency = [string]$Row.currency }
    }

    $totals = & $newBucket
    $byDay = @{}
    $byModel = @{}
    $byAgent = @{}
    $byProvider = @{}
    $bySource = @{}
    foreach ($row in $rows) {
        & $add $totals $row
        $day = $row._at.UtcDateTime.ToString('yyyy-MM-dd')
        if (-not $byDay.ContainsKey($day)) {
            $b = & $newBucket; $b | Add-Member -NotePropertyName day -NotePropertyValue $day
            $byDay[$day] = $b
        }
        & $add $byDay[$day] $row

        $modelKey = ([string]$row.provider) + '/' + ([string]$row.model)
        if (-not $byModel.ContainsKey($modelKey)) {
            $b = & $newBucket
            $b | Add-Member -NotePropertyName provider -NotePropertyValue ([string]$row.provider)
            $b | Add-Member -NotePropertyName model -NotePropertyValue ([string]$row.model)
            $byModel[$modelKey] = $b
        }
        & $add $byModel[$modelKey] $row

        $agentKey = [string]$row.agent
        if (-not $agentKey) { $agentKey = '(none)' }
        if (-not $byAgent.ContainsKey($agentKey)) {
            $b = & $newBucket; $b | Add-Member -NotePropertyName agent -NotePropertyValue $agentKey
            $byAgent[$agentKey] = $b
        }
        & $add $byAgent[$agentKey] $row

        $providerKey = [string]$row.provider
        if (-not $providerKey) { $providerKey = '(none)' }
        if (-not $byProvider.ContainsKey($providerKey)) {
            $b = & $newBucket; $b | Add-Member -NotePropertyName provider -NotePropertyValue $providerKey
            $byProvider[$providerKey] = $b
        }
        & $add $byProvider[$providerKey] $row

        $sourceKey = [string]$row.source
        if (-not $sourceKey) { $sourceKey = '(none)' }
        if (-not $bySource.ContainsKey($sourceKey)) {
            $b = & $newBucket; $b | Add-Member -NotePropertyName source -NotePropertyValue $sourceKey
            $bySource[$sourceKey] = $b
        }
        & $add $bySource[$sourceKey] $row
    }

    return [pscustomobject]@{
        ok         = $true
        days       = $Days
        since      = $since.ToString('yyyy-MM-ddTHH:mm:ssZ')
        log        = (Get-TokenUsageLogPath)
        prices     = (Get-TokenUsagePricePath)
        totals     = $totals
        per_day    = [object[]]@($byDay.Values | Sort-Object -Property day)
        by_model   = [object[]]@($byModel.Values | Sort-Object -Property total_tokens -Descending)
        by_agent   = [object[]]@($byAgent.Values | Sort-Object -Property total_tokens -Descending)
        by_provider = [object[]]@($byProvider.Values | Sort-Object -Property total_tokens -Descending)
        by_source  = [object[]]@($bySource.Values | Sort-Object -Property total_tokens -Descending)
    }
}

Export-ModuleMember -Function @(
    'Get-TokenUsageDir', 'Get-TokenUsageLogPath', 'Get-TokenUsagePricePath',
    'Get-DefaultTokenPrices', 'Get-TokenPriceTable', 'Get-TokenCost',
    'Test-TokenUsageEnabled', 'Get-ModelUsageFields', 'Write-TokenUsage',
    'Get-TokenUsageSummary'
)
