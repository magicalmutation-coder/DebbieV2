# tools\test-token-usage.ps1
#
# Checks token/cost accounting (usage.psm1) in a throwaway PA_USAGE_DIR:
# price lookup (exact, wildcard, provider, unknown), cached-token maths,
# the chars/4 estimate flag, JSONL append shape, and the summary rollup.
#
#   docker exec debbiev2 pwsh -NoProfile -File /app/tools/test-token-usage.ps1
#
# It fails loudly and exits 1, so it can be used as a gate.

$ErrorActionPreference = 'Stop'
$here = Split-Path $PSScriptRoot -Parent

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('pa-usage-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
$env:PA_USAGE_DIR = $tmp
$env:PA_USAGE_TRACKING = '1'

try {
    Import-Module (Join-Path $here 'usage.psm1') -Force -DisableNameChecking

    $fail = 0
    function Check($label, $actual, $expected) {
        if ("$actual" -eq "$expected") { "  ok    $label = $actual"; return }
        "  FAIL  $label = '$actual', expected '$expected'"; $script:fail++
    }
    function CheckNear($label, [double]$actual, [double]$expected) {
        if ([Math]::Abs($actual - $expected) -lt 0.0000001) { "  ok    $label = $actual"; return }
        "  FAIL  $label = '$actual', expected '$expected'"; $script:fail++
    }

    "== price lookup =="
    # gpt-4o: 1M in at 2.50 + 1M out at 10.00 = 12.50
    $c = Get-TokenCost -Model 'gpt-4o' -Provider 'openai' -PromptTokens 1000000 -CompletionTokens 1000000
    CheckNear 'gpt-4o 1M/1M cost' $c.cost 12.50
    Check 'gpt-4o price known' $c.price_known $true
    Check 'gpt-4o matched' $c.matched 'gpt-4o'
    # Cached: 1M prompt of which 400k cached at 1.25, 600k at 2.50, no output
    # = 1.50 + 0.50 = 2.00
    $c = Get-TokenCost -Model 'gpt-4o' -Provider 'openai' -PromptTokens 1000000 -CompletionTokens 0 -CachedTokens 400000
    CheckNear 'gpt-4o cached cost' $c.cost 2.00
    # Wildcard
    $c = Get-TokenCost -Model 'claude-sonnet-4-5' -Provider 'anthropic' -PromptTokens 1000000 -CompletionTokens 0
    CheckNear 'claude-sonnet-* cost' $c.cost 3.00
    Check 'claude-sonnet-* matched' $c.matched 'claude-sonnet-*'
    # Local provider default is zero, and known
    $c = Get-TokenCost -Model 'llama3.2:3b' -Provider 'ollama' -PromptTokens 1000000 -CompletionTokens 1000000
    CheckNear 'ollama local cost' $c.cost 0
    Check 'ollama price known' $c.price_known $true
    # Copilot subscription default is zero
    $c = Get-TokenCost -Model 'copilot' -Provider 'copilot' -PromptTokens 50000 -CompletionTokens 5000
    CheckNear 'copilot cost' $c.cost 0
    # Unknown cloud model: zero but flagged
    $c = Get-TokenCost -Model 'mystery-9000' -Provider 'somecloud' -PromptTokens 1000 -CompletionTokens 1000
    CheckNear 'unknown cost' $c.cost 0
    Check 'unknown price known' $c.price_known $false
    # Cached clamped to prompt
    $c = Get-TokenCost -Model 'gpt-4o' -Provider 'openai' -PromptTokens 100 -CompletionTokens 0 -CachedTokens 999999
    CheckNear 'cached clamp cost' $c.cost (100 * 1.25 / 1000000)

    "== usage fields =="
    $resp = [pscustomobject]@{
        usage = [pscustomobject]@{
            prompt_tokens = 1200; completion_tokens = 300
            prompt_tokens_details = [pscustomobject]@{ cached_tokens = 1000 }
        }
        choices = @([pscustomobject]@{ message = [pscustomobject]@{ content = 'hi'; tool_calls = @(@{}, @{}) } })
    }
    $f = Get-ModelUsageFields $resp
    Check 'openai prompt' $f.prompt_tokens 1200
    Check 'openai completion' $f.completion_tokens 300
    Check 'openai cached' $f.cached_tokens 1000
    Check 'openai tool calls' $f.tool_calls 2
    $f = Get-ModelUsageFields ([pscustomobject]@{ prompt_eval_count = 55; eval_count = 21 })
    Check 'ollama prompt' $f.prompt_tokens 55
    Check 'ollama completion' $f.completion_tokens 21
    $f = Get-ModelUsageFields ([pscustomobject]@{ usage = [pscustomobject]@{ prompt_tokens = 0; completion_tokens = 0 } })
    Check 'zero usage is unreported' ($null -eq $f.prompt_tokens) $true

    "== jsonl append + estimate =="
    $row = Write-TokenUsage -Model 'gpt-4o' -Provider 'openai' -Agent 'debbie' -SessionId 'job_1' `
        -Routine 'curiosity-check-in' -Source 'turn' -PromptTokens 100000 -CompletionTokens 10000 `
        -CachedTokens 40000 -DurationMs 1234 -ToolCalls 3
    Check 'reported not estimated' $row.estimated $false
    # (60000*2.50 + 40000*1.25 + 10000*10.00) / 1e6 = 0.15 + 0.05 + 0.10 = 0.30
    CheckNear 'reported cost' $row.cost 0.30
    Check 'row agent' $row.agent 'debbie'
    Check 'row routine' $row.routine 'curiosity-check-in'

    $row = Write-TokenUsage -Model 'copilot' -Provider 'copilot' -Agent 'debbie' -Source 'ask_copilot' `
        -PromptChars 4000 -CompletionChars 800 -DurationMs 500
    Check 'estimated flag' $row.estimated $true
    Check 'estimated prompt tokens' $row.prompt_tokens 1000
    Check 'estimated completion tokens' $row.completion_tokens 200

    $log = Get-TokenUsageLogPath
    Check 'log exists' (Test-Path -LiteralPath $log) $true
    $lines = @(Get-Content -LiteralPath $log | Where-Object { $_.Trim() })
    Check 'log lines' $lines.Count 2
    $parsed = $lines[0] | ConvertFrom-Json
    Check 'log row model' $parsed.model 'gpt-4o'
    Check 'log row has no prompt field' ($null -eq $parsed.PSObject.Properties['prompt']) $true
    Check 'prices seeded' (Test-Path -LiteralPath (Get-TokenUsagePricePath)) $true

    "== summary =="
    $sum = Get-TokenUsageSummary -Days 7
    Check 'summary calls' $sum.totals.calls 2
    Check 'summary prompt tokens' $sum.totals.prompt_tokens 101000
    Check 'summary completion tokens' $sum.totals.completion_tokens 10200
    Check 'summary estimated calls' $sum.totals.estimated_calls 1
    CheckNear 'summary cost' $sum.totals.cost 0.30
    Check 'summary by_model rows' @($sum.by_model).Count 2
    Check 'summary by_agent rows' @($sum.by_agent).Count 1
    Check 'summary per_day rows' @($sum.per_day).Count 1

    if ($fail -gt 0) { "FAILED: $fail check(s)"; exit 1 }
    "all token-usage checks passed"
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
