# core\10-constants.ps1
#
# Constants, log-line regexes and the small stateless helpers.
#
# Dot-sourced into poweragent.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

# --------------------------------------------------------------------------
# constants
# --------------------------------------------------------------------------

$script:APP_NAME        = 'poweragent'
$script:SAMPLE_SECONDS  = 1.0
$script:HISTORY_LIMIT   = 3600
$script:SEED_BYTES      = 256 * 1024
$script:TEXT_CAP        = 60000
$script:WIRE_TEXT_CAP   = 14000
$script:META_PATHS      = @('/api/ps', '/api/version', '/api/tags', '/api/show')

$script:GPU_FIELDS = @(
    'name', 'utilization.gpu', 'utilization.memory', 'memory.used',
    'memory.total', 'temperature.gpu', 'power.draw', 'clocks.sm',
    'clocks.mem', 'fan.speed'
)

$script:SCALE = @{
    'ns' = 1e-9; 'us' = 1e-6; ([char]0x00B5 + 's') = 1e-6; 'ms' = 1e-3
    's' = 1.0; 'm' = 60.0; 'h' = 3600.0
}

# --------------------------------------------------------------------------
# log line patterns (ollama 0.40 / llama.cpp style output)
# --------------------------------------------------------------------------

$script:RE_TIMING = [regex]'slot print_timing:\s*id\s+(\d+)\s*\|\s*task\s+(-?\d+)\s*\|\s*n_gen\s*=\s*(\d+),\s*tg\s*=\s*([\d.]+)\s*t/s,\s*tg_3s\s*=\s*([\d.]+)\s*t/s'
$script:RE_PP = [regex]'slot print_timing:\s*id\s+(\d+)\s*\|\s*task\s+(-?\d+)\s*\|\s*prompt eval time\s*=\s*([\d.]+)\s*ms\s*/\s*(\d+)\s*tokens(?:\s*\(\s*[\d.]+\s*ms per token,\s*([\d.]+)\s*tokens per second\))?'
$script:RE_EVAL = [regex]'slot print_timing:\s*id\s+(\d+)\s*\|\s*task\s+(-?\d+)\s*\|\s+eval time\s*=\s*([\d.]+)\s*ms\s*/\s*(\d+)\s*tokens(?:\s*\(\s*[\d.]+\s*ms per token,\s*([\d.]+)\s*tokens per second\))?'
$script:RE_NEW_PROMPT = [regex]'slot\s+operator\(\):\s*id\s+(\d+)\s*\|\s*task\s+(\d+)\s*\|\s*new prompt.*?n_ctx_slot\s*=\s*(\d+).*?task\.n_tokens\s*=\s*(\d+)'
$script:RE_MODEL_LOADED = [regex]'srv\s+server_run_i:\s*model loaded'
$script:RE_LOAD_INIT = [regex]'srv\s+load_model:\s*initializing.*?n_slots\s*=\s*(\d+).*?n_ctx_slot\s*=\s*(\d+)'
$script:RE_OFFLOAD = [regex]'load_tensors:\s*offloaded\s+(\d+)/(\d+)\s+layers to GPU'
$script:RE_BUFFER = [regex]'load_tensors:\s+(\S+) model buffer size\s*=\s*([\d.]+) MiB'
$script:RE_MEMBREAK = [regex]'common_memory_breakdown_print:\s*\|\s*-\s*CUDA(\d+)\s*\(([^)]*)\)\s*\|\s*(-?\d+)\s*=\s*(-?\d+)\s*\+\s*\((-?\d+)\s*=\s*(-?\d+)\s*\+\s*(-?\d+)\s*\+\s*(-?\d+)\)\s*\+\s*(-?\d+)'
$script:RE_HOSTBREAK = [regex]'common_memory_breakdown_print:\s*\|\s*-\s*Host\s*\|\s*(-?\d+)\s*=\s*(-?\d+)\s*\+\s*(-?\d+)\s*\+\s*(-?\d+)'
$script:RE_GIN = [regex]'\[GIN\]\s+(\d{4}/\d{2}/\d{2})\s+-\s+(\d{2}:\d{2}:\d{2})\s*\|\s*(\d{3})\s*\|\s*(\S+)\s*\|\s*(\S+)\s*\|\s*(\w+)\s+"([^"]*)"'
$script:RE_DUR = [regex]'([\d.]+)\s*(ns|us|ms|s|m|h)'
$script:RE_ERR = [regex]'\b(?:error|failed|panic|fatal)\b|ERROR|FAIL'
$script:RE_WARN = [regex]'WARNING:|warning:'

# --------------------------------------------------------------------------
# small helpers
# --------------------------------------------------------------------------

function Snapshot {
    # PowerShell 7.7.0 throws "Argument types do not match" for @($list) on a
    # List[object], so take list snapshots explicitly.
    #
    # Every branch is wrapped in a leading comma. Without it PowerShell unrolls
    # a single-element array on return, so the JSON contract breaks exactly when
    # one model is loaded: the dashboard then receives "models":{...} instead of
    # "models":[{...}], and any `for (const m of st.models)` throws.
    param($Value)
    if ($null -eq $Value) { return ,([object[]]@()) }
    # An array must not be passed through @(): this build wraps it into a single
    # item, which would turn a five-message transcript into one blob when jobs
    # are re-read from disk.
    if ($Value -is [System.Array]) { return ,([object[]]$Value) }
    if ($Value -is [System.Collections.Generic.List[object]] -or
        $Value -is [System.Collections.ArrayList]) {
        return ,([object[]]$Value.ToArray())
    }
    return ,([object[]]@($Value))
}
function Now-Sec {
    [double]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) / 1000.0
}

function Enter-StateLock($S) { [System.Threading.Monitor]::Enter($S.Lock) }
function Exit-StateLock($S)  { [System.Threading.Monitor]::Exit($S.Lock) }

function ConvertFrom-Duration([string]$Text) {
    $total = 0.0
    foreach ($m in $script:RE_DUR.Matches($Text)) {
        $unit = $m.Groups[2].Value
        $scale = $script:SCALE[$unit]
        if ($null -ne $scale) {
            $total += ([double]$m.Groups[1].Value) * $scale
        }
    }
    return $total
}

function ConvertTo-IntOrNull([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $v = 0.0
    if ([double]::TryParse($Text, [ref]$v)) { return $v }
    return $null
}

function Get-DefaultLogPath {
    $base = $env:LOCALAPPDATA
    if (-not $base) { $base = $env:USERPROFILE }
    if (-not $base) { $base = $env:HOME }
    if (-not $base) { $base = '/tmp' }
    if ($IsWindows) { return (Join-Path $base 'Ollama\server.log') }
    return (Join-Path $base 'ollama/server.log')
}

function ConvertTo-OllamaHost([string]$Value) {
    # OLLAMA_HOST is often a bind address such as 0.0.0.0:11434; connect to
    # loopback in that case because 0.0.0.0 is not a valid destination.
    $v = "$Value".Trim()
    if (-not $v) { $v = '127.0.0.1:11434' }
    if ($v -notmatch '://') { $v = 'http://' + $v }
    $uri = $null
    if (-not [uri]::TryCreate($v, [System.UriKind]::Absolute, [ref]$uri)) {
        return 'http://127.0.0.1:11434'
    }
    $hostName = $uri.Host
    if ($hostName -in @('0.0.0.0', '::', '[::]')) { $hostName = '127.0.0.1' }
    $port = $uri.Port
    if ($port -le 0) { $port = 11434 }
    return ('http://{0}:{1}' -f $hostName, $port)
}

function Invoke-JsonGet([string]$Url, [int]$TimeoutMs = 2000) {
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Method = 'GET'
    $req.Proxy = $null
    $req.KeepAlive = $false
    $req.Timeout = $TimeoutMs
    $req.ReadWriteTimeout = $TimeoutMs
    $resp = $req.GetResponse()
    try {
        $stream = $resp.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
        try { $text = $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally {
        $resp.Close()
    }
    if (-not $text) { return $null }
    return ($text | ConvertFrom-Json)
}

