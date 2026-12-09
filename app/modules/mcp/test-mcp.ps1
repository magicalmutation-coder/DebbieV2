# Isolated test for modules\mcp: a scratch app root, a v1-style mcp.json full of
# Windows paths, and the host pretending to be Linux so the refusal paths run.
#
# The script finds its own app root and a platform temp directory, so it runs
# from any checkout and inside the container (where $env:TEMP does not exist and
# a hard-coded Z: path would not either):
#
#   pwsh -File .\modules\mcp\test-mcp.ps1
#   docker run --rm -v <app>/modules/mcp:/app/modules/mcp:ro --entrypoint pwsh \
#     debbiev2:local -File /app/modules/mcp/test-mcp.ps1
#
# The real mcp.json is never touched, and no server is spawned: this covers the
# validation, the audit, the save and the repair, which is what this module adds
# to mcp-client.psm1.
$ErrorActionPreference = 'Stop'

$src = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
if (-not (Test-Path (Join-Path $src 'mcp-client.psm1'))) {
    throw ("no mcp-client.psm1 above {0} - run this from modules\mcp in the app tree" -f $PSScriptRoot)
}
$root = Join-Path ([System.IO.Path]::GetTempPath()) 'mcp-module-test/app'
if (Test-Path $root) { Remove-Item $root -Recurse -Force }
# Built with two Join-Path calls rather than 'modules\mcp' so the same script runs
# on Windows and in the Linux container (a backslash is a literal there).
$modDir = Join-Path (Join-Path $root 'modules') 'mcp'
$binDir = Join-Path $root 'bin'
New-Item -ItemType Directory -Path $modDir -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $root 'jobs') -Force | Out-Null
New-Item -ItemType Directory -Path $binDir -Force | Out-Null

Copy-Item (Join-Path (Join-Path (Join-Path $src 'modules') 'mcp') 'mcp.psm1') $modDir -Force
Copy-Item (Join-Path (Join-Path (Join-Path $src 'modules') 'mcp') 'module.json') $modDir -Force
Copy-Item (Join-Path (Join-Path (Join-Path $src 'modules') 'mcp') 'presets.json') $modDir -Force
Copy-Item (Join-Path $src 'mcp-client.psm1') $root -Force

# A command that exists and does not look like a Windows executable.
Set-Content -LiteralPath (Join-Path $binDir 'mcpserver') -Value '#!/bin/sh' -Encoding ascii

$v1 = @'
{
  "_comment": "the v1 file, as it really is",
  "servers": [
    { "name": "perplexity", "command": "C:\\Users\\operator\\.local\\bin\\perplexity-mcp.exe",
      "args": [], "env": { "PERPLEXITY_SESSION_TOKEN": "{file:C:/Users/operator/.config/opencode/perplexity-session-token}" },
      "enabled": true },
    { "name": "context7", "command": "C:\\Users\\operator\\nodeenv\\context7.cmd", "args": [], "env": {}, "enabled": true },
    { "name": "ghost", "command": "not-a-real-binary-xyz", "args": [], "env": {}, "enabled": true },
    { "name": "offone", "command": "C:\\gone\\tool.exe", "args": [], "env": {}, "enabled": false },
    { "name": "goodone", "command": "bin/mcpserver", "args": ["--stdio"], "env": {}, "enabled": true }
  ]
}
'@
Set-Content -LiteralPath (Join-Path $root 'mcp.json') -Value $v1 -Encoding utf8

$script:fails = 0
function Check($name, $got, $want) {
    if ("$got" -eq "$want") { "PASS  $name" }
    else { "FAIL  $name`n      got:  $got`n      want: $want"; $script:fails++ }
}
function CheckTrue($name, $value, $detail = '') {
    if ($value) { "PASS  $name" }
    else { "FAIL  $name`n      $detail"; $script:fails++ }
}

# Pretend to be Linux so the Windows-command refusals are exercised on this PC.
$savedOs = $env:OS
$savedLocation = (Get-Location).Path
try {
    $env:OS = ''
    Set-Location $root
    Import-Module (Join-Path $modDir 'mcp.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue

    "--- the audit ---"
    $audit = Get-McpAudit -Agent $null -Root $root
    Check 'five servers in the config' @($audit.servers).Count 5
    Check 'three enabled ones cannot run' $audit.broken 3
    Check 'nothing is connected without an agent' @($audit.servers | Where-Object { $_.connected }).Count 0

    $perp = @($audit.servers | Where-Object { $_.name -eq 'perplexity' })[0]
    CheckTrue 'perplexity is flagged as a Windows command' (@($perp.problems | Where-Object { $_.code -eq 'windows-command' }).Count -eq 1)
    CheckTrue 'perplexity token file is flagged as a Windows ref' (@($perp.problems | Where-Object { $_.code -eq 'windows-file-ref' }).Count -eq 1)
    CheckTrue 'perplexity is not runnable' (-not $perp.runnable)

    $ghost = @($audit.servers | Where-Object { $_.name -eq 'ghost' })[0]
    Check 'a missing binary says so' (@($ghost.problems | Where-Object { $_.code -eq 'missing-command' })[0].message -like '*not on PATH*') $true

    $off = @($audit.servers | Where-Object { $_.name -eq 'offone' })[0]
    CheckTrue 'a disabled server is still reported as broken' (-not $off.runnable)
    CheckTrue 'but it does not count against the broken total' ($off.enabled -eq $false)

    $good = @($audit.servers | Where-Object { $_.name -eq 'goodone' })[0]
    CheckTrue 'an existing linux-style command is runnable' $good.runnable

    "--- the report a person reads ---"
    $text = Format-McpAudit $audit
    CheckTrue 'the report names the config' ($text -like '*mcp.json*')
    CheckTrue 'the report says three cannot run' ($text -like '*3 enabled server(s) cannot run*')

    "--- save refuses what cannot run ---"
    $refused = ''
    try {
        $null = Save-McpChecked -Root $root -Entry ([pscustomobject]@{
            name = 'newthing'; command = 'C:\Tools\thing.exe'; args = @(); env = @{}
        }) -Agent $null
        $refused = 'saved'
    } catch { $refused = $_.Exception.Message }
    CheckTrue 'a Windows executable is refused with the reason' ($refused -like '*Windows executable*') $refused

    $refused2 = ''
    try {
        $null = Save-McpChecked -Root $root -Entry ([pscustomobject]@{
            name = 'ghost2'; command = 'no-such-binary-abc'; args = @(); env = @{}
        }) -Agent $null
        $refused2 = 'saved'
    } catch { $refused2 = $_.Exception.Message }
    CheckTrue 'a missing binary is refused' ($refused2 -like '*not on PATH*') $refused2

    $refused3 = ''
    try {
        $null = Save-McpChecked -Root $root -Entry ([pscustomobject]@{
            name = 'Bad Name'; command = 'bin/mcpserver'; args = @(); env = @{}
        }) -Agent $null
        $refused3 = 'saved'
    } catch { $refused3 = $_.Exception.Message }
    CheckTrue 'an unusable name is refused' ($refused3 -like '*not a usable server name*') $refused3

    # A URL looks like a perfectly good MCP endpoint and cannot work here: the client
    # is stdio only. Saying that beats reporting it as a missing binary.
    $refused4 = ''
    try {
        $null = Save-McpChecked -Root $root -Entry ([pscustomobject]@{
            name = 'remote'; command = 'https://api.githubcopilot.com/mcp/'; args = @(); env = @{}
        }) -Agent $null
        $refused4 = 'saved'
    } catch { $refused4 = $_.Exception.Message }
    CheckTrue 'a URL is refused as stdio-only' ($refused4 -like '*stdio only*') $refused4

    "--- save accepts what can run, and keeps the rest ---"
    $ok = Save-McpChecked -Root $root -Entry ([pscustomobject]@{
        name = 'added'; command = 'bin/mcpserver'; args = @('--serve'); env = @{}; enabled = $true
    }) -Agent $null
    Check 'the save reports the name' $ok.name 'added'
    $doc = Get-Content (Join-Path $root 'mcp.json') -Raw | ConvertFrom-Json
    Check 'the config grew by one' @($doc.servers).Count 6
    Check 'the new entry kept its argument' (@($doc.servers | Where-Object { $_.name -eq 'added' })[0].args -join ',') '--serve'
    Check 'nothing else was dropped' (@($doc.servers | Where-Object { $_.name -eq 'perplexity' }).Count) 1

    "--- a missing credential: refused when enabled, warned when disabled ---"
    $credErr = ''
    try {
        $null = Save-McpChecked -Root $root -Entry ([pscustomobject]@{
            name    = 'credserver'
            command = 'bin/mcpserver'
            args    = @()
            env     = @{ GITHUB_TOKEN = '{file:/no/such/token}' }
            enabled = $true
        }) -Agent $null
        $credErr = 'saved'
    } catch { $credErr = $_.Exception.Message }
    CheckTrue 'an enabled entry with a missing token file is refused' ($credErr -like '*does not exist*') $credErr

    $waiting = $null
    $waitErr = ''
    try {
        $waiting = Save-McpChecked -Root $root -Entry ([pscustomobject]@{
            name    = 'waiting'
            command = 'bin/mcpserver'
            args    = @()
            env     = @{ GITHUB_TOKEN = '{file:/no/such/token}' }
            enabled = $false
        }) -Agent $null
    } catch { $waitErr = $_.Exception.Message }
    CheckTrue 'a disabled entry may wait for its key' ($null -ne $waiting -and -not $waitErr)
    Check 'and it is reported as a warning' @($waiting.warnings).Count 1

    "--- repair disables rather than deletes ---"
    $repair = Repair-Mcp -Root $root -Agent $null
    Check 'three servers were acted on' @($repair.actions).Count 3
    Check 'all of them disabled' (@($repair.actions | Where-Object { $_.action -eq 'disabled' }).Count) 3

    $after = Get-McpAudit -Agent $null -Root $root
    Check 'the config still holds every server' @($after.servers).Count 7
    Check 'nothing enabled is broken now' $after.broken 0
    $perpAfter = @($after.servers | Where-Object { $_.name -eq 'perplexity' })[0]
    CheckTrue 'the disabled one keeps the reason' ($perpAfter.disabledReason -like '*Windows executable*') $perpAfter.disabledReason
    $goodAfter = @($after.servers | Where-Object { $_.name -eq 'goodone' })[0]
    CheckTrue 'a server that could run is untouched' $goodAfter.enabled
    CheckTrue 'and is still runnable' $goodAfter.runnable

    $state = Read-McpState
    CheckTrue 'the history records the repair' ($null -ne $state.servers['perplexity'])

    "--- the tools this module adds ---"
    $tools = @(Get-McpTools)
    Check 'four tools' $tools.Count 4
    Check 'audit is allow' (@($tools | Where-Object { $_.name -eq 'mcp_audit' })[0].policy) 'allow'
    Check 'apply asks' (@($tools | Where-Object { $_.name -eq 'mcp_apply' })[0].policy) 'ask'
    Check 'repair asks' (@($tools | Where-Object { $_.name -eq 'mcp_repair' })[0].policy) 'ask'
    Check 'restart asks' (@($tools | Where-Object { $_.name -eq 'mcp_restart' })[0].policy) 'ask'

    $manifest = Get-Content (Join-Path $modDir 'module.json') -Raw | ConvertFrom-Json
    Check 'the manifest lists the same four tool names' ((@($manifest.tools) | Sort-Object) -join ',') ((@($tools | ForEach-Object { $_.name }) | Sort-Object) -join ',')
    Check 'the manifest declares the tools function' $manifest.toolsFunction 'Get-McpTools'

    "--- the presets ---"
    $pre = Get-McpPresets -Root $root
    Check 'four presets are listed' @($pre.presets).Count 4
    Check 'each has a command, a package and a note' (@($pre.presets | Where-Object { $_.command -and $_.package -and $_.note }).Count) 4
    Check 'the preset names are unique' (@($pre.presets | Select-Object -ExpandProperty name -Unique).Count) 4
    CheckTrue 'every preset runs through an absolute interpreter' (@($pre.presets | Where-Object { -not ([string]$_.command).StartsWith('/') }).Count -eq 0)

    $gh = @($pre.presets | Where-Object { $_.name -eq 'github' })[0]
    CheckTrue 'the github preset does not put a token in its arguments' (-not (($gh.args -join ' ') -match 'Bearer [A-Za-z0-9]'))
    CheckTrue 'it takes the token from a file' ([string]$gh.env.GITHUB_PERSONAL_ACCESS_TOKEN -like '{file:*')

    # The gate is the gate for presets too: this one names a command that exists on
    # no host, so it must be refused rather than written and left to fail at boot.
    $unbaked = ''
    try {
        $null = Save-McpChecked -Root $root -Entry ([pscustomobject]@{
            name = 'unbaked'; command = '/nonexistent/node'; args = @(); env = @{}
        }) -Agent $null
        $unbaked = 'saved'
    } catch { $unbaked = $_.Exception.Message }
    CheckTrue 'an unbaked preset is refused like any other entry' ($unbaked -like '*does not exist*') $unbaked

    "--- the route table ---"
    # http.psm1 is the app's real responder; a stub here lets the route be called
    # without a live context, and only asserts what the module decides: which paths
    # are its own.
    function global:Send-JsonResponse { param($Ctx, $Obj, $Code = 200) $global:mcpTestReply = $Obj }
    $global:mcpTestReply = $null
    CheckTrue 'the module claims its own paths' ((Invoke-ModuleRoute -S $null -Ctx ([pscustomobject]@{}) -Path '/api/modules/mcp/state' -Method 'GET') -eq $true)
    CheckTrue 'and answers the state route' ($null -ne $global:mcpTestReply -and @($global:mcpTestReply.servers).Count -eq 7)
    $global:mcpTestReply = $null
    CheckTrue 'it answers the presets route' ((Invoke-ModuleRoute -S $null -Ctx ([pscustomobject]@{}) -Path '/api/modules/mcp/presets' -Method 'GET') -eq $true)
    CheckTrue 'with the four presets' ($null -ne $global:mcpTestReply -and @($global:mcpTestReply.presets).Count -eq 4)
    CheckTrue 'and declines a foreign one' ((Invoke-ModuleRoute -S $null -Ctx ([pscustomobject]@{}) -Path '/api/modules/other/state' -Method 'GET') -eq $false)
} finally {
    Remove-Module mcp -Force -ErrorAction SilentlyContinue
    Set-Location $savedLocation
    $env:OS = $savedOs
}

""
if ($script:fails) { "FAILURES: $($script:fails)"; exit 1 } else { 'ALL MCP CHECKS PASSED' }
