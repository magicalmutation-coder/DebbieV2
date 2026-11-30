# diag-write-scope.ps1 - the agent may not create files outside the workspace.
# Run with: pwsh -File .\diag-write-scope.ps1

$root = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'agent-core.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue

$A = New-AgentState -Root $root -Workspace (Join-Path $root 'workspace')
$A.Settings = [pscustomobject]@{ Config = @{}; Engines = @{} }
$Job = [pscustomobject]@{ id = 'scope-test'; step = 1 }

function TryWrite([string]$path, [string]$content) {
    $r = Invoke-FsWrite $script:A $script:Job ([pscustomobject]@{ path = $path; content = $content })
    return $r
}

# 1. new file at the app root: refused
$stray = Join-Path $root 'screenshots\should-not-exist.json'
$r1 = TryWrite $stray '{}'
"1 new file outside workspace: $r1"
"   exists: " + (Test-Path $stray)

# 2. new file inside the workspace: allowed
$r2 = TryWrite 'scope-test.txt' 'inside'
"2 new file in workspace: $r2"
"   exists: " + (Test-Path (Join-Path $A.Workspace 'scope-test.txt'))

# 3. overwriting an existing file in the app folder: allowed (self-editing)
$existing = Join-Path $root 'docs\scope-probe.md'
[System.IO.File]::WriteAllText($existing, 'original', (New-Object System.Text.UTF8Encoding($false)))
$r3 = TryWrite $existing 'edited by the agent'
"3 existing app file: $r3"
"   content: " + [System.IO.File]::ReadAllText($existing)

# 4. same new path with the setting on: allowed
$A.Settings.Config['agent.writeOutsideWorkspace'] = $true
$r4 = TryWrite $stray '{"ok":true}'
"4 setting on, new file outside: $r4"
"   exists: " + (Test-Path $stray)

# clean up
Remove-Item $stray -Force -ErrorAction SilentlyContinue
Remove-Item $existing -Force -ErrorAction SilentlyContinue
Remove-Item (Join-Path $A.Workspace 'scope-test.txt') -Force -ErrorAction SilentlyContinue
$trash = Join-Path $A.Workspace '.trash'
if (Test-Path $trash) { Get-ChildItem $trash -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'scope-probe*' -or $_.Name -like 'should-not-exist*' } | Remove-Item -Force -ErrorAction SilentlyContinue }
