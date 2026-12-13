# core\50-stream.ps1
#
# Proxy stream parser (NDJSON and SSE).
#
# Dot-sourced into poweragent.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

# --------------------------------------------------------------------------
# proxy streaming parser (NDJSON for /api/*, SSE for /v1/*)
# --------------------------------------------------------------------------

function New-StreamParser {
    param($S, $Exch, [string]$ContentType)
    $isSse = $false
    if ($ContentType -and $ContentType.Contains('text/event-stream')) { $isSse = $true }
    return @{
        state   = $S
        exch    = $Exch
        buffer  = ''
        sse     = $isSse
        decoder = [System.Text.Encoding]::UTF8.GetDecoder()
    }
}

function Add-StreamBytes {
    param($P, [byte[]]$Bytes, [int]$Count)

    if (-not $P -or $Count -le 0) { return }
    $chars = New-Object char[] $Count
    $n = $P.decoder.GetChars($Bytes, 0, $Count, $chars, 0)
    if ($n -le 0) { return }
    $P.buffer += (New-Object string($chars, 0, $n))

    while ($P.buffer.Contains("`n")) {
        $idx = $P.buffer.IndexOf("`n")
        $line = $P.buffer.Substring(0, $idx)
        $P.buffer = $P.buffer.Substring($idx + 1)
        Step-StreamLine $P $line
    }
}

function Flush-StreamParser {
    param($P)
    if (-not $P -or -not $P.buffer) { return }
    $line = $P.buffer.Trim()
    $P.buffer = ''
    if ($line) { Step-StreamLine $P $line }
}

function Step-StreamLine {
    param($P, [string]$Line)

    $line = $Line.TrimEnd("`r")
    if (-not $line.Trim()) { return }

    if ($line.StartsWith('data:')) {
        $line = $line.Substring(5).Trim()
        if ($line -eq '[DONE]') { return }
    } elseif ($line.StartsWith('event:') -or $line.StartsWith(':')) {
        return
    }
    if (-not ($line.StartsWith('{') -or $line.StartsWith('['))) { return }

    try { $obj = $line | ConvertFrom-Json } catch { return }
    if ($null -eq $obj) { return }

    $S = $P.state
    $exch = $P.exch
    if (-not $exch) { return }

    if ($obj.message) {
        if ($obj.message.thinking) { Add-LiveText $S $exch ([string]$obj.message.thinking) $true }
        if ($obj.message.content) { Add-LiveText $S $exch ([string]$obj.message.content) $false }
    }
    if ($obj.response -is [string]) { Add-LiveText $S $exch $obj.response $false }
    if ($obj.thinking -is [string]) { Add-LiveText $S $exch $obj.thinking $true }

    if ($obj.choices -and $obj.choices.Count -gt 0) {
        $first = $obj.choices[0]
        $delta = $null
        if ($first.delta) { $delta = $first.delta } elseif ($first.message) { $delta = $first.message }
        if ($delta) {
            $reasoning = $delta.reasoning_content
            if (-not $reasoning) { $reasoning = $delta.reasoning }
            if ($reasoning) { Add-LiveText $S $exch ([string]$reasoning) $true }
            if ($delta.content) { Add-LiveText $S $exch ([string]$delta.content) $false }
            if ($delta.tool_calls) {
                # Count distinct calls, not fragments: keyed by id when the
                # engine sends one, else by stream index.
                try {
                    if (-not $exch['tool_call_ids']) { $exch['tool_call_ids'] = @{} }
                    foreach ($tc in @($delta.tool_calls)) {
                        $key = [string]$tc.id
                        if (-not $key) { $key = 'ix:' + [string]$tc.index }
                        $exch['tool_call_ids'][$key] = $true
                    }
                    $exch['tool_calls'] = $exch['tool_call_ids'].Count
                } catch { }
            }
        }
    }

    if ($obj.usage) {
        $prompt = $obj.usage.prompt_tokens
        $gen = $obj.usage.completion_tokens
        if ($null -ne $prompt -or $null -ne $gen) {
            Set-LiveTokens $S $exch $prompt $gen
        }
        try {
            $cached = $null
            if ($obj.usage.prompt_tokens_details -and $null -ne $obj.usage.prompt_tokens_details.cached_tokens) {
                $cached = $obj.usage.prompt_tokens_details.cached_tokens
            } elseif ($null -ne $obj.usage.cached_tokens) {
                $cached = $obj.usage.cached_tokens
            } elseif ($null -ne $obj.usage.cache_read_input_tokens) {
                $cached = $obj.usage.cache_read_input_tokens
            }
            if ($null -ne $cached) { $exch['cached_tokens'] = [long]$cached }
        } catch { }
    }
    if ($null -ne $obj.prompt_eval_count -or $null -ne $obj.eval_count) {
        Set-LiveTokens $S $exch $obj.prompt_eval_count $obj.eval_count
    }
    if ($obj.error) {
        Complete-Exchange $S $exch ([string]$obj.error)
    }
}

# --------------------------------------------------------------------------
# request text helpers for the UI
# --------------------------------------------------------------------------

