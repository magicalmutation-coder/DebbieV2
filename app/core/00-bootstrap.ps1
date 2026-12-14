# core\00-bootstrap.ps1
#
# Module imports. Runs first: every later file calls into these.
#
# Dot-sourced into poweragent.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

# poweragent.psm1
#
# Core logic for poweragent: the Ollama/LM Studio live monitor plus the agent
# jobs, tools and approval gate.
# Every function is stateless except for the monitor state hashtable ($S)
# that is created by New-MonitorState and passed in explicitly, so the same
# code can run inside any runspace of the server's pool.

# The agent half lives in its own module; importing it here puts its functions
# in this module's scope, which is where the HTTP router calls them.
# HTTP primitives first: every layer above uses them.
$script:HttpModulePath = Join-Path $script:AppRoot 'http.psm1'
if (Test-Path -LiteralPath $script:HttpModulePath) {
    Import-Module $script:HttpModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

# The feature-app folder contract (create/scan/remove a modules\<name>\ folder).
# Shared with agent-core and any module that manages apps, so the rules live in
# one place: appstore.psm1.
$script:AppStoreModulePath = Join-Path $script:AppRoot 'appstore.psm1'
if (Test-Path -LiteralPath $script:AppStoreModulePath) {
    Import-Module $script:AppStoreModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

# Log rotation primitives first: the router reports log sizes and the audit log
# uses the same writer.
$script:LogsModulePath = Join-Path $script:AppRoot 'logs.psm1'
if (Test-Path -LiteralPath $script:LogsModulePath) {
    Import-Module $script:LogsModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

# Managed child processes (the Copilot bridge). Same package style as the rest:
# start, stop, state, and a log nobody has to hunt for.
# Per-turn token/cost accounting. Shared with agent-core and the feature
# modules, so the rules (log path, price table, estimate flag) live once.
$script:UsageModulePath = Join-Path $script:AppRoot 'usage.psm1'
if (Test-Path -LiteralPath $script:UsageModulePath) {
    Import-Module $script:UsageModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

$script:BridgesModulePath = Join-Path $script:AppRoot 'bridges.psm1'
if (Test-Path -LiteralPath $script:BridgesModulePath) {
    Import-Module $script:BridgesModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

# Auto-detected feature modules (modules\<name>). Imported code is enabled by
# settings, so this module only provides the registry.
$script:FeaturesModulePath = Join-Path $script:AppRoot 'features.psm1'
if (Test-Path -LiteralPath $script:FeaturesModulePath) {
    Import-Module $script:FeaturesModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

# Python apps (modules\<name> with "runtime": "python") are child processes with
# a port, a log and a proxy; the runtime is imported here so the router, the
# Settings page and the agent all see the same one.
$script:PythonAppsModulePath = Join-Path $script:AppRoot 'python-apps.psm1'
if (Test-Path -LiteralPath $script:PythonAppsModulePath) {
    Import-Module $script:PythonAppsModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

$script:AgentModulePath = Join-Path $script:AppRoot 'agent-core.psm1'
if (Test-Path -LiteralPath $script:AgentModulePath) {
    Import-Module $script:AgentModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
    $script:AgentAvailable = $true
} else {
    $script:AgentAvailable = $false
}

$script:McpModulePath = Join-Path $script:AppRoot 'mcp-client.psm1'
if (Test-Path -LiteralPath $script:McpModulePath) {
    Import-Module $script:McpModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

$script:McpServerModulePath = Join-Path $script:AppRoot 'mcp-server.psm1'
if (Test-Path -LiteralPath $script:McpServerModulePath) {
    Import-Module $script:McpServerModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

$script:SandboxModulePath = Join-Path $script:AppRoot 'sandbox.psm1'
if (Test-Path -LiteralPath $script:SandboxModulePath) {
    Import-Module $script:SandboxModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

# Settings schema. Imported before the router so /api/settings has its functions.
$script:ConfigModulePath = Join-Path $script:AppRoot 'config.psm1'
if (Test-Path -LiteralPath $script:ConfigModulePath) {
    Import-Module $script:ConfigModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

# --------------------------------------------------------------------------
# a feature module's command, callable from core\
# --------------------------------------------------------------------------
function Invoke-CoreGraph {
    # Graph lives in modules\graph and is imported into features.psm1's own session
    # state, so a core\ function cannot see Invoke-Graph unless some earlier route
    # happened to import it into *this* one. That made the "mail" and "calendar"
    # routine triggers silently dead - Test-RoutineTrigger catches the
    # command-not-found and reports "no hit" - and the first mail ticker failed the
    # same way ("Invoke-Graph is not recognized"). Load the module once, then call
    # inside its scope so its token store, profiles and error sentences stay
    # authoritative.
    param(
        $S,
        [string]$Path,
        [string]$Method = 'GET',
        $Body = $null,
        [int]$TimeoutSec = 20,
        [string]$GraphProfile = 'me'
    )

    if (-not $script:CoreGraphModule) {
        $p = Join-Path $script:AppRoot 'modules\graph\graph.psm1'
        if (-not (Test-Path -LiteralPath $p)) { throw 'the graph module is not installed' }
        Import-Module $p -DisableNameChecking -WarningAction SilentlyContinue
        $script:CoreGraphModule = Get-Module -Name 'graph' -ErrorAction SilentlyContinue | Select-Object -Last 1
    }
    if (-not $script:CoreGraphModule) { throw 'the graph module did not load' }

    $params = @{ Path = $Path; Method = $Method; Body = $Body; TimeoutSec = $TimeoutSec; GraphProfile = $GraphProfile }
    try {
        return (& $script:CoreGraphModule { param($State, $P) Invoke-Graph -S $State @P } $S $params)
    } catch {
        # A module reimported with -Force leaves this reference pointing at the old
        # instance; drop it so the next attempt loads the live one.
        $script:CoreGraphModule = $null
        throw
    }
}

