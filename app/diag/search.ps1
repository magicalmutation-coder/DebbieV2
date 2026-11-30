# diag-search.ps1 - what the search tool actually receives, and what it parses.
$root = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'agent-core.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue

$u = 'https://www.bing.com/search?q=' + [uri]::EscapeDataString('homebrew beer label design') + '&count=8'
$r = Invoke-WebRequest $u -UseBasicParsing -TimeoutSec 20 -UserAgent 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120 Safari/537.36'
$html = [string]$r.Content
"status: $($r.StatusCode)  bytes: $($html.Length)"
"b_algo markers: " + ([regex]::Matches($html, '<li class="b_algo"')).Count
$i = $html.IndexOf('<li class="b_algo"')
if ($i -ge 0) {
    $chunk = $html.Substring($i, [Math]::Min(1200, $html.Length - $i))
    "--- first chunk ---"
    $chunk.Substring(0, [Math]::Min(700, $chunk.Length))
}

$A = New-AgentState -Root $root -Workspace (Join-Path $root 'workspace')
$out = Invoke-AgentTool $A $null 'web_search' ([pscustomobject]@{ query = 'homebrew beer label design'; limit = 4 })
"--- tool output ---"
$out.Substring(0, [Math]::Min(700, $out.Length))
