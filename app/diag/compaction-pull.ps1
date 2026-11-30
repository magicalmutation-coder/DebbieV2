# diag-compaction-pull.ps1
# - Invoke-ContextCompaction against the local Ollama (real call, small)
# - the pull status/route error path (no download)

$root = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'agent-core.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue

$Job = [pscustomobject]@{ model = 'qwen3.5:4b'; host = 'http://127.0.0.1:11434'; step = 9 }
$msgs = @(
    @{ role = 'system'; content = 'You are poweragent.' },
    @{ role = 'user'; content = 'Rename every .md file in docs and update the index.' }
)
for ($i = 0; $i -lt 8; $i++) {
    $msgs += @{ role = 'assistant'; content = "step ${i}: I read file${i}.md and decided to keep the heading order." }
    $msgs += @{ role = 'user'; content = "tool result ${i}: ok" }
}
$msgs += @{ role = 'assistant'; content = 'last turn' }

"messages in: $($msgs.Count)"
$before = Get-Date
$out = Invoke-ContextCompaction $null $Job $msgs 4
"took: $([math]::Round(((Get-Date) - $before).TotalSeconds,1))s"
if ($out) {
    "messages out: $($out.Count)"
    "compacted block:`n" + ($out[1].content.Substring(0, [Math]::Min(600, $out[1].content.Length)))
} else {
    'compaction returned null (fallback would trim)'
}

# Pull: a name that cannot exist fails fast and leaves a readable status.
$mod = Join-Path $root 'modules\modellab\modellab.psm1'
Import-Module $mod -Force -DisableNameChecking -WarningAction SilentlyContinue
$S = [hashtable]::Synchronized(@{ Engines = @{ ollama = @{ host = 'http://127.0.0.1:11434'; kind = 'ollama'; label = 'Ollama' } } })
$statusFile = Join-Path $root 'jobs\lab-pull.json'
Remove-Item $statusFile -Force -ErrorAction SilentlyContinue
$start = Start-LabPull $S 'definitely-not-a-real-model:0b'
"pull start: ok=$($start.ok) error=[$($start.error)]"
Start-Sleep -Seconds 6
$st = Get-LabPullStatus
"status: model=$($st.model) state=$($st.status) done=$($st.done) err=" + ([string]$st.error).Substring(0, [Math]::Min(120, ([string]$st.error).Length))
Remove-Item $statusFile -Force -ErrorAction SilentlyContinue
