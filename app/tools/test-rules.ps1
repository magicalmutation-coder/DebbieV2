# tools\test-rules.ps1
#
# Every game in the house explains itself. The rules live with the pack (rules.md,
# or a file module.json names, or a Get-Rules function), so they cannot drift from
# the code that judges the game - and the route that serves them needs no key,
# because a person deciding whether to sit down is not yet a player.
#
# Run: pwsh -File .\tools\test-rules.ps1
param(
    [string]$HostBase = 'http://127.0.0.1:7795',
    [string]$Base = 'http://192.168.123.132:7795'
)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host ('  ok   ' + $Name) -ForegroundColor DarkGreen }
    else { Write-Host ('  FAIL ' + $Name + ' ' + $Detail) -ForegroundColor Red; $script:fail++ }
}
$token = [string](Get-Content (Join-Path $root 'ollamamon.settings.json') -Raw | ConvertFrom-Json).auth.token
$hostHeaders = @{ Authorization = 'Bearer ' + $token }

$packs = @((Invoke-RestMethod ($HostBase + '/api/modules/games') -Headers $hostHeaders -TimeoutSec 30).packs)
Check 'the house lists its games' ($packs.Count -ge 9) ([string]$packs.Count)

foreach ($p in $packs) {
    $r = $null
    try { $r = Invoke-RestMethod ($Base + '/api/modules/games/rules?pack=' + [uri]::EscapeDataString([string]$p.pack)) -TimeoutSec 30 }
    catch { $r = $null }
    $ok = ($r -and $r.ok -eq $true)
    Check ($p.pack + ': the rules come back without a key') $ok
    if (-not $ok) { continue }
    $md = [string]$r.markdown
    Check ($p.pack + ': there is something to read') ($md.Length -ge 300) ([string]$md.Length)
    Check ($p.pack + ': it has a heading') ($md -match '(?m)^#\s+\S')
    Check ($p.pack + ': it names the seats') ($r.players -match '^\d+-\d+$') ([string]$r.players)
    Check ($p.pack + ': it says how to win') ($md -match '(?im)^##\s+.*(win|victory|scoring|objective)')
    Check ($p.pack + ': no script tags') ($md -notmatch '(?i)<\s*script')
}

$missing = $null
try { Invoke-RestMethod ($Base + '/api/modules/games/rules?pack=not-a-game') -TimeoutSec 20 | Out-Null }
catch { $missing = [int]$_.Exception.Response.StatusCode }
Check 'a game that does not exist is a 404' ($missing -eq 404) ([string]$missing)

if ($fail) { Write-Host ('FAIL (' + $fail + ')') -ForegroundColor Red; exit 1 }
Write-Host 'PASS' -ForegroundColor Green
