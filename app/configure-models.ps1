# configure-models.ps1
#
# Where the models come from, asked once and written into settings.
#
#   pwsh -File .\configure-models.ps1                     # ask: local, online or hybrid
#   pwsh -File .\configure-models.ps1 -Mode local         # nothing to do, says so
#   pwsh -File .\configure-models.ps1 -Mode online -Provider ollama-cloud
#   pwsh -File .\configure-models.ps1 -Mode online -Provider ollama-cloud -Key <key>
#
# An online or hybrid choice adds a *remote provider* and fills Models by task
# with models that provider actually serves, so a machine with no useful local
# model can still work. The key is never asked on the command line when the user
# is present: with no -Key it prompts. A key passed with -Key is accepted for a
# scripted install (it lands in the settings file either way - that is where the
# app keeps it).
#
# Written separately from install.ps1 so it can be tested and re-run on its own,
# which is also how a second machine gets pointed at a first one's Ollama.

param(
    [ValidateSet('', 'local', 'online', 'hybrid')]
    [string]$Mode = '',
    [string]$Provider = '',
    [string]$Key = '',
    [string]$Settings = '',
    [switch]$Yes
)

$ErrorActionPreference = 'Stop'
$root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
if (-not $Settings) { $Settings = Join-Path $root 'ollamamon.settings.json' }

function Say([string]$Text, [string]$Colour = 'Gray') { Write-Host ('  ' + $Text) -ForegroundColor $Colour }
function Ask([string]$Q, [string]$Default = '') {
    try {
        $a = Read-Host ('  ' + $Q + $(if ($Default) { ' [' + $Default + ']' } else { '' }))
        if (-not $a) { return $Default }
        return $a
    } catch { return $Default }
}

# What a provider is, and the cheapest model in its catalogue that is actually
# good at each seat. "Cheap but usable" is the rule: the top tier is several
# times the price per token and nothing here needs it.
$PRESETS = @{
    'ollama-cloud' = @{
        label = 'Ollama Cloud'; url = 'https://ollama.com/v1'; key = $true
        docs  = 'https://ollama.com/settings/keys'
        models = @{
            tools  = 'deepseek-v4.1-flash'
            chat   = 'deepseek-v4.1-flash'
            code   = 'kimi-k2.7-code'
            vision = 'gemma4:31b'
            reply  = 'deepseek-v4.1-flash'
            stack  = 'deepseek-v4.1-flash,gpt-oss:20b'
        }
    }
    'openai' = @{
        label = 'OpenAI'; url = 'https://api.openai.com/v1'; key = $true
        docs  = 'https://platform.openai.com/api-keys'
        models = @{
            tools = 'gpt-4.1-mini'; chat = 'gpt-4.1-mini'; code = 'gpt-4.1-mini'
            vision = 'gpt-4.1-mini'; reply = 'gpt-4.1-mini'; stack = 'gpt-4.1-mini,gpt-4.1'
        }
    }
    'openrouter' = @{
        label = 'OpenRouter'; url = 'https://openrouter.ai/api/v1'; key = $true
        docs  = 'https://openrouter.ai/keys'
        models = @{
            tools = 'deepseek/deepseek-chat-v3'; chat = 'deepseek/deepseek-chat-v3'
            code = 'qwen/qwen3-coder'; vision = 'google/gemini-2.5-flash'
            reply = 'deepseek/deepseek-chat-v3'; stack = 'deepseek/deepseek-chat-v3'
        }
    }
    'ollama-lan' = @{
        label = 'Ollama on another machine'; url = 'http://192.168.1.10:11434/v1'; key = $false
        docs  = 'the other machine must serve OLLAMA_HOST=0.0.0.0'
        models = @{
            tools = ''; chat = ''; code = ''; vision = ''; reply = ''; stack = ''
        }
    }
}

if (-not (Test-Path -LiteralPath $Settings)) {
    Say ('no settings file at ' + $Settings + ' - run install.ps1 first') 'Red'
    exit 1
}

if (-not $Mode) {
    Write-Host ''
    Say 'where should the models come from?' 'Cyan'
    Say '  1  local   - only models on this machine (Ollama)'
    Say '  2  online  - only a remote provider (Ollama Cloud, OpenAI, OpenRouter...)'
    Say '  3  hybrid  - local first, a remote provider when it runs out'
    $pick = Ask 'choose 1, 2 or 3' '1'
    $Mode = switch ($pick) { '2' { 'online' } '3' { 'hybrid' } default { 'local' } }
}

if ($Mode -eq 'local') {
    Say 'local only: Models by task will list whatever this machine has installed.'
    exit 0
}

# Which provider. Only the ones we have a sensible model table for are offered;
# a custom OpenAI-compatible URL is still available from Settings later.
$names = @('ollama-cloud', 'openai', 'openrouter', 'ollama-lan')
if (-not $Provider) {
    Write-Host ''
    Say 'which provider?' 'Cyan'
    for ($i = 0; $i -lt $names.Count; $i++) {
        $p = $PRESETS[$names[$i]]
        Say ('  ' + ($i + 1) + '  ' + $p.label + '   ' + $p.url)
    }
    $pick = Ask ('choose 1-' + $names.Count) '1'
    $idx = 1
    if ([int]::TryParse($pick, [ref]$idx) -and $idx -ge 1 -and $idx -le $names.Count) { $Provider = $names[$idx - 1] }
    else { $Provider = $pick }
}
if (-not $PRESETS.ContainsKey($Provider)) {
    Say ('unknown provider "' + $Provider + '" - one of: ' + ($names -join ', ')) 'Red'
    exit 1
}
$preset = $PRESETS[$Provider]

$url = $preset.url
if ($Provider -eq 'ollama-lan') {
    $url = Ask 'address of that Ollama (http://host:11434)' $preset.url
}
if ($preset.key -and -not $Key) {
    Say ('needs a key from ' + $preset.docs) 'Yellow'
    try { $sec = Read-Host ('  paste the key') -AsSecureString; $Key = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)) } catch { $Key = '' }
    if (-not $Key) { Say 'no key - the provider will be added but will not answer until one is set in Settings'; }
}

# --- write it -----------------------------------------------------------------
$cfg = Get-Content -LiteralPath $Settings -Raw | ConvertFrom-Json
if (-not $cfg.PSObject.Properties['providers']) { $cfg | Add-Member -NotePropertyName providers -NotePropertyValue @() -Force }
if (-not $cfg.config) { $cfg | Add-Member -NotePropertyName config -NotePropertyValue ([pscustomobject]@{}) -Force }

$entry = [pscustomobject]@{ name = $Provider; label = $preset.label; baseUrl = $url; apiKey = [string]$Key }
$providers = @(@($cfg.providers) | Where-Object { $_ -and $_.name -ne $Provider })
$providers += $entry
$cfg | Add-Member -NotePropertyName providers -NotePropertyValue @($providers) -Force

# Models by task. A local host keeps its own models; an online/hybrid one uses
# the provider's cheap-but-usable set, and hybrid leaves the stack to fall back
# to whatever is installed locally.
if ($Mode -ne 'local') {
    $m = $preset.models
    foreach ($pair in @(
            @('model.tools', $m.tools), @('model.chat', $m.chat), @('model.code', $m.code),
            @('model.vision', $m.vision), @('agentcomms.replyModel', $m.reply))) {
        if ($pair[1]) { $cfg.config | Add-Member -NotePropertyName $pair[0] -NotePropertyValue $pair[1] -Force }
    }
    if ($m.stack) { $cfg.config | Add-Member -NotePropertyName 'model.stack' -NotePropertyValue $m.stack -Force }
    if ($Mode -eq 'online') { $cfg.config | Add-Member -NotePropertyName 'model.localOnly' -NotePropertyValue $false -Force }
    $cfg | Add-Member -NotePropertyName backend -NotePropertyValue $Provider -Force
    $cfg | Add-Member -NotePropertyName lastModel -NotePropertyValue $m.tools -Force
}

$cfg | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $Settings -Encoding utf8

Write-Host ''
Say ('provider added: ' + $preset.label + '  ' + $url) 'Green'
if ($Mode -ne 'local') {
    Say ('Models by task: tools=' + $m.tools + '  chat=' + $m.chat + '  code=' + $m.code + '  vision=' + $m.vision) 'Green'
    Say ('fallback: ' + $m.stack + $(if ($Mode -eq 'hybrid') { '  (local models still win where they exist)' } else { '' }))
}
Say 'restart the app to pick these up (the dashboard reloads settings at startup).'
