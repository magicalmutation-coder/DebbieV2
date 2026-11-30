#Requires -Version 7.0
<#
.SYNOPSIS
    Let another machine reach this dashboard: reserve the URL for your user, open
    one firewall port, and print the addresses to try.

.DESCRIPTION
    The dashboard binds 127.0.0.1 by default, which is why a laptop on the same
    network (or over Tailscale) gets "connection timed out" on every port. Three
    things have to be true, and two of them need an administrator:

      1. the dashboard is started with -BindAddress 0.0.0.0   (no admin needed)
      2. http://+:PORT/ is reserved for your user            (netsh http add urlacl)
      3. the firewall allows inbound TCP on PORT             (New-NetFirewallRule)

    The watcher already does (1) by itself once (2) is true - watch-agent.ps1 asks
    netsh whether the reservation exists and binds 0.0.0.0 only when it does.

    Run this without -Apply to see the exact commands. Add -Apply in an elevated
    PowerShell to run them. -Remove takes both back out.

    Security: a remote browser needs a user and a password (Settings > Me and
    security). Loopback stays exempt; that is intentional, and it is why exposing
    the port is only safe because the auth gate is on for everything else.

.PARAMETER Port
    Dashboard port. Default: read from jobs\server.port, else 7795.

.PARAMETER Apply
    Actually run the netsh and firewall commands (needs an elevated shell).

.PARAMETER Remove
    Delete the reservation and the firewall rule this script adds.

.EXAMPLE
    pwsh -File tools\enable-lan.ps1
    # prints the three commands and the addresses, changes nothing

.EXAMPLE
    # in an elevated PowerShell
    pwsh -File tools\enable-lan.ps1 -Apply
#>
[CmdletBinding()]
param(
    [int]$Port = 0,
    [switch]$Apply,
    [switch]$Remove
)

$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot

if ($Port -le 0) {
    $pf = Join-Path $root 'jobs\server.port'
    if (Test-Path -LiteralPath $pf) {
        try { $Port = [int]((Get-Content -LiteralPath $pf -Raw).Trim()) } catch { }
    }
    if ($Port -le 0) { $Port = 7795 }
}

$url = 'http://+:{0}/' -f $Port
$ruleName = 'PowerAgent dashboard {0}' -f $Port
$admin = $false
try {
    $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
} catch { }

$hasAcl = $false
try { $hasAcl = @(& netsh http show urlacl "url=$url" 2>$null | Where-Object { $_ -match [regex]::Escape($url) }).Count -gt 0 } catch { }

$rule = $null
try { $rule = Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue | Select-Object -First 1 } catch { }

Write-Host ''
Write-Host (" PowerAgent on port {0}" -f $Port) -ForegroundColor Cyan
Write-Host ('   url reservation : ' + $(if ($hasAcl) { 'present' } else { 'MISSING' }))
Write-Host ('   firewall rule   : ' + $(if ($rule) { 'present' } else { 'MISSING' }))
Write-Host ('   elevated shell  : ' + $(if ($admin) { 'yes' } else { 'no' }))
Write-Host ''

if ($Remove) {
    $cmds = @(
        ('netsh http delete urlacl url={0}' -f $url),
        ('Remove-NetFirewallRule -DisplayName "{0}"' -f $ruleName)
    )
} else {
    $cmds = @()
    if (-not $hasAcl) { $cmds += ('netsh http add urlacl url={0} user={1}' -f $url, $env:USERNAME) }
    if (-not $rule) {
        $cmds += ('New-NetFirewallRule -DisplayName "{0}" -Direction Inbound -Action Allow -Protocol TCP -LocalPort {1} -Profile Private,Domain' -f $ruleName, $Port)
    }
}

if (-not $cmds.Count) {
    Write-Host ' Nothing to change: the reservation and the rule are already there.' -ForegroundColor Green
} elseif (-not $Apply) {
    Write-Host ' Run these in an ELEVATED PowerShell (or rerun this with -Apply from one):' -ForegroundColor Yellow
    foreach ($c in $cmds) { Write-Host ('   ' + $c) -ForegroundColor DarkGray }
    Write-Host ''
    Write-Host (' Then restart the dashboard with -BindAddress 0.0.0.0, or let the watcher do it:') -ForegroundColor Yellow
    Write-Host ('   pwsh -File "{0}" -Port {1} -BindAddress 0.0.0.0' -f (Join-Path $root 'poweragent.ps1'), $Port) -ForegroundColor DarkGray
} else {
    if (-not $admin) {
        Write-Host ' Refusing to run: this needs an elevated PowerShell (Run as administrator).' -ForegroundColor Red
        exit 1
    }
    foreach ($c in $cmds) {
        Write-Host (' > ' + $c) -ForegroundColor DarkGray
        try { & ([scriptblock]::Create($c)) } catch { Write-Host ('   failed: ' + $_.Exception.Message) -ForegroundColor Red }
    }
    Write-Host ' Done. Restart the dashboard so it rebinds (the watcher does it within a minute).' -ForegroundColor Green
}

# Where to point the other machine. The first LAN address is usually the one to type.
$addrs = @()
try {
    $addrs = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
        Select-Object -ExpandProperty IPAddress)
} catch { }
Write-Host ''
Write-Host ' Addresses to try from the other machine:' -ForegroundColor Cyan
foreach ($a in $addrs) { Write-Host ('   http://{0}:{1}/' -f $a, $Port) }
$ts = ''
try { $ts = [string](& tailscale ip -4 2>$null | Select-Object -First 1) } catch { }
if ($ts.Trim()) { Write-Host ('   http://{0}:{1}/   (Tailscale)' -f $ts.Trim(), $Port) }
Write-Host ''
Write-Host ' Reminders:' -ForegroundColor Cyan
Write-Host '   - a remote browser needs a user and password (Settings > Me and security);'
Write-Host '     loopback stays exempt, so test from THIS machine without one.'
Write-Host '   - one machine, one mailbox: if the other machine has a copy of jobs\, set'
Write-Host '     Settings > Agent comms > Poll every to 0 there (docs\PULL.md).'
