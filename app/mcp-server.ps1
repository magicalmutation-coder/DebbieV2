#Requires -Version 7.0
<#
.SYNOPSIS
    DebbieV2 as an MCP server over stdio (protocol 2024-11-05).

.DESCRIPTION
    Spawned by an MCP client on the same machine (Claude Desktop, opencode,
    another DebbieV2 via mcp.json, ...). Reads newline-delimited JSON-RPC
    from stdin, writes responses to stdout, logs to stderr. Nothing else
    may write to stdout or the framing desynchronises - the same failure
    mcp-client.psm1 kills a server for.

    Stdio is local-only by construction and checks no token: whoever can
    spawn this process already has the machine. For a remote client (e.g.
    Melody reaching Debbie/Zai on the NAS) use the HTTP variant mounted in
    the dashboard process instead - see README "MCP server" - which runs
    against the live agent state (feature-module tools included) and
    requires PA_MCP_TOKEN.

    This standalone process builds its own agent state: built-in tools and
    plugins\ tools are available, feature-module (store app) tools are
    NOT, because Import-EnabledFeatures also starts watchers/routines and
    a second copy of those beside the dashboard would double-fire. Tools
    needing dashboard settings return their usual "not configured" text.

.PARAMETER Root
    App root (the folder containing agent-core.psm1). Default: this
    script's folder.

.PARAMETER Workspace
    Workspace the file tools are confined to. Default: <Root>\workspace,
    matching poweragent.ps1.

.PARAMETER MockTools
    Serve three fake tools (echo=allow, shell=ask, tools_run=allow but
    deny-listed) without booting the agent. For protocol tests only.

.EXAMPLE
    pwsh -NoProfile -File .\mcp-server.ps1

.EXAMPLE
    pwsh -NoProfile -File .\mcp-server.ps1 -MockTools
#>
# No param() block on purpose: pwsh binds redirected stdin (the MCP
# transport itself) to script parameters by pipeline, which corrupts
# switch/bool binding before the first JSON-RPC line is read.
$Root = [string]$env:PA_MCP_ROOT
$Workspace = [string]$env:PA_MCP_WORKSPACE
$MockTools = ($env:PA_MCP_MOCK -eq '1')
for ($i = 0; $i -lt $args.Count; $i++) {
    if ($args[$i] -eq '-MockTools') { $MockTools = $true }
    elseif ($args[$i] -eq '-Root' -and $i + 1 -lt $args.Count) { $Root = [string]$args[++$i] }
    elseif ($args[$i] -eq '-Workspace' -and $i + 1 -lt $args.Count) { $Workspace = [string]$args[++$i] }
}

$ErrorActionPreference = 'Stop'

if (-not $Root) { $Root = $PSScriptRoot }
if (-not $Workspace) { $Workspace = Join-Path $Root 'workspace' }

Import-Module (Join-Path $PSScriptRoot 'mcp-server.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue

if ($MockTools -or $env:PA_MCP_MOCK -eq '1') {
    $mockTools = @(
        [pscustomobject]@{
            name        = 'echo'
            policy      = 'allow'
            description = 'Echo the text argument back (mock tool).'
            parameters  = [pscustomobject]@{
                type       = 'object'
                properties = [pscustomobject]@{
                    text = [pscustomobject]@{ type = 'string' }
                }
                required   = @('text')
            }
        },
        [pscustomobject]@{
            name        = 'shell'
            policy      = 'ask'
            description = 'Mock ask-policy tool; must never be exposed.'
            parameters  = [pscustomobject]@{ type = 'object'; properties = [pscustomobject]@{} }
        },
        [pscustomobject]@{
            name        = 'tools_run'
            policy      = 'allow'
            description = 'Mock deny-listed tool; must never be exposed.'
            parameters  = [pscustomobject]@{ type = 'object'; properties = [pscustomobject]@{} }
        }
    )
    $listTools = { return @(Get-McpExposedTools -Tools $mockTools) }.GetNewClosure()
    $callTool = {
        param($Name, $ArgsObj)
        if ($Name -eq 'echo') { return ('echo: ' + [string]$ArgsObj.text) }
        throw ('MCP_NOT_EXPOSED: ' + $Name)
    }.GetNewClosure()
    Start-McpStdioServer -ListTools $listTools -CallTool $callTool
    exit 0
}

# Linux compatibility shims first, exactly as poweragent.ps1 does.
$compatPath = Join-Path $Root 'linux-compat.psm1'
if (Test-Path -LiteralPath $compatPath) {
    Import-Module $compatPath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

$agentModulePath = Join-Path $Root 'agent-core.psm1'
if (-not (Test-Path -LiteralPath $agentModulePath)) {
    [Console]::Error.WriteLine('[mcp-server] agent-core.psm1 not found under ' + $Root)
    exit 1
}
Import-Module $agentModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue

$agentState = New-AgentState -Root $Root -Workspace $Workspace ${env:POWERAGENT_JOBS_DIR}
try { [void](Import-AgentPlugins $agentState) } catch {
    Write-McpServerLog ('plugin scan failed: ' + $_.Exception.Message)
}

$handlers = New-McpAgentHandlers $agentState
Start-McpStdioServer -ListTools $handlers.ListTools -CallTool $handlers.CallTool
