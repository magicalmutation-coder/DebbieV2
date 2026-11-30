# diag-checkpoints.ps1 - proves checkpoint + rewind without a server.
#   pwsh -File .\diag-checkpoints.ps1

$root = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'agent-core.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue

$A = New-AgentState -Root $root -Workspace (Join-Path $root 'workspace')
$Job = [pscustomobject]@{ id = 'ckpt-test'; step = 2 }
$file = Join-Path $A.Workspace 'ckpt-test.txt'

[System.IO.File]::WriteAllText($file, 'before the step', (New-Object System.Text.UTF8Encoding($false)))
Save-Checkpoint $A $Job 'fs_write' ([pscustomobject]@{ path = 'ckpt-test.txt' })
[System.IO.File]::WriteAllText($file, 'after the step', (New-Object System.Text.UTF8Encoding($false)))

'checkpoints:'
foreach ($c in (Get-Checkpoints $A 'ckpt-test')) {
    "  step $($c.step) $($c.tool) $($c.files) file(s)"
}
"before rewind: " + (Get-Content $file)
"rewind: " + (Invoke-Rewind $A $Job ([pscustomobject]@{ step = 2 }))
"after rewind:  " + (Get-Content $file)

# A file the run created has to be removed, not restored.
$newFile = Join-Path $A.Workspace 'ckpt-created.txt'
$Job.step = 3
Save-Checkpoint $A $Job 'fs_write' ([pscustomobject]@{ path = 'ckpt-created.txt' })
[System.IO.File]::WriteAllText($newFile, 'created by the run', (New-Object System.Text.UTF8Encoding($false)))
"created file exists: " + (Test-Path $newFile)
"rewind: " + (Invoke-Rewind $A $Job ([pscustomobject]@{ step = 3 }))
"created file exists after rewind: " + (Test-Path $newFile)

# Clean up (the rewind itself keeps a copy in the trash, which is the point).
Remove-Item $file -Force -ErrorAction SilentlyContinue
Remove-Item (Join-Path $A.JobsDir 'checkpoints\ckpt-test') -Recurse -Force -ErrorAction SilentlyContinue

