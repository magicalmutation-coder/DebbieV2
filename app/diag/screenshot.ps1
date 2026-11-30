# diag-screenshot.ps1 - the screenshot tool against a local page.
$root = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'agent-core.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue

$A = New-AgentState -Root $root -Workspace (Join-Path $root 'workspace')
$Job = [hashtable]::Synchronized(@{ id = 'shot-test'; workDir = (Join-Path $root 'workspace') })

$out = Invoke-AgentTool $A $Job 'screenshot' ([pscustomobject]@{ path = 'testproject\index.html'; width = 900; height = 600 })
$out
$shots = @(Get-ChildItem (Join-Path $root 'workspace') -Filter 'shot-*.png' -File -ErrorAction SilentlyContinue)
"files: " + $shots.Count
if ($shots.Count) { $shots | ForEach-Object { "  $($_.Name) $([math]::Round($_.Length/1KB,1)) KB" } }
