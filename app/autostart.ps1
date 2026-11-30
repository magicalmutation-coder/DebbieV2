# autostart.ps1
#
# Register (or remove) the logon task that brings the WhatsApp bridge back after a
# reboot. The bridge is the one part of this app that must be running when nobody is
# looking: a linked device that stops receiving is a broken feature, not a sleeping one.
#
#   pwsh -File .\autostart.ps1 -Install    # per-user scheduled task, runs at logon
#   pwsh -File .\autostart.ps1 -Status
#   pwsh -File .\autostart.ps1 -Remove
#
# It is a per-user task in the user's own context, because the bridge reads a session
# file in this checkout and is useless as SYSTEM. No admin rights are needed; if Task
# Scheduler refuses, the script says so and prints the schtasks equivalent.

param(
    [switch]$Install,
    [switch]$Remove,
    [switch]$Status
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$taskName = 'PowerAgent WhatsApp'
$startScript = Join-Path $root 'start-whatsapp.ps1'

function Get-PwshPath {
    $cmd = Get-Command pwsh -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $fallback = Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'
    if (Test-Path -LiteralPath $fallback) { return $fallback }
    return ''
}

function Show-Status {
    $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if (-not $task) {
        Write-Host " no '$taskName' task is registered" -ForegroundColor Yellow
        Write-Host '   add one with:  pwsh -File .\autostart.ps1 -Install' -ForegroundColor DarkGray
        return $false
    }
    $info = Get-ScheduledTaskInfo -TaskName $taskName
    $action = ($task.Actions | Select-Object -First 1)
    Write-Host " $taskName" -ForegroundColor Green
    Write-Host ('   state      : ' + $task.State)
    Write-Host ('   runs       : ' + $action.Execute + ' ' + $action.Arguments)
    Write-Host ('   last run   : ' + $info.LastRunTime + '  result ' + $info.LastTaskResult)
    Write-Host ('   next run   : ' + $info.NextRunTime)
    return $true
}

if ($Remove) {
    if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        Write-Host " removed the '$taskName' task" -ForegroundColor Green
    } else {
        Write-Host " nothing to remove - '$taskName' is not registered" -ForegroundColor Yellow
    }
    exit 0
}

if ($Status -or (-not $Install)) {
    [void](Show-Status)
    exit 0
}

$pwsh = Get-PwshPath
if (-not $pwsh) {
    Write-Host ' PowerShell 7 (pwsh) was not found; a scheduled task needs its full path.' -ForegroundColor Red
    Write-Host '   winget install --id Microsoft.PowerShell' -ForegroundColor Yellow
    exit 1
}
if (-not (Test-Path -LiteralPath $startScript)) {
    Write-Host (' start-whatsapp.ps1 is missing from ' + $root) -ForegroundColor Red
    exit 1
}

$args = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $startScript + '"'
try {
    $taskAction = New-ScheduledTaskAction -Execute $pwsh -Argument $args
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name)
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)
    Register-ScheduledTask -TaskName $taskName -Action $taskAction -Trigger $trigger -Settings $settings `
        -Description 'Starts the poweragent WhatsApp bridge shortly after logon, so a linked device keeps receiving messages when the dashboard is closed.' `
        -Force | Out-Null
    Write-Host (" installed '" + $taskName + "' - it runs at logon as " + ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name)) -ForegroundColor Green
    Write-Host ('   command: ' + $pwsh + ' ' + $args) -ForegroundColor DarkGray
    Write-Host '   test it now:  Start-ScheduledTask -TaskName "PowerAgent WhatsApp"' -ForegroundColor DarkGray
} catch {
    Write-Host (' could not register the task: ' + $_.Exception.Message) -ForegroundColor Red
    Write-Host '   the equivalent without Task Scheduler cmdlets:' -ForegroundColor DarkGray
    Write-Host ('   schtasks /create /tn "' + $taskName + '" /sc onlogon /tr "\"' + $pwsh + '\" ' + $args.Replace('"', '\"') + '" /f') -ForegroundColor DarkGray
    exit 1
}
