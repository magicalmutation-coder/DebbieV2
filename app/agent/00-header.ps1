# agent\00-header.ps1
#
# Module imports (MCP, sandbox, plugins) and the design notes.
#
# Dot-sourced into agent-core.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

# agent-core.psm1
# The agent half of poweragent: jobs, a tool registry with a safety policy, the
# decide -> act -> observe loop, and the executors.
#
# Design notes that matter:
#   * The loop runs server-side, in a runspace from the monitor's pool, so a run
#     survives the browser tab being closed.
#   * Every model call goes through the OpenAI-compatible /v1/chat/completions
#     surface, because Ollama and LM Studio both speak it and both support tools.
#   * Nothing is executed without a policy decision. "ask" blocks the loop on a
#     ManualResetEvent until the dashboard answers, and times out to DENY.

$script:ToolOutputCap = 8000
$script:ToolHeadTail  = 4000

# Log files rotate into an archive\ folder rather than growing forever. Shared
# by the audit log, the feature log and the entry script's own error log.
$script:LogsModulePath = Join-Path $script:AppRoot 'logs.psm1'
if (Test-Path -LiteralPath $script:LogsModulePath) {
    Import-Module $script:LogsModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

# The settings schema, so Apply-AgentConfig can read what the Settings tab wrote.
# Per-turn token/cost accounting (usage.psm1): every model call a run makes
# appends one row to /data/usage/token-usage.jsonl. Imported here because a
# job runspace imports only this module.
$script:UsageModulePath = Join-Path $script:AppRoot 'usage.psm1'
if (Test-Path -LiteralPath $script:UsageModulePath) {
    Import-Module $script:UsageModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

$script:ConfigModulePath = Join-Path $script:AppRoot 'config.psm1'
if (Test-Path -LiteralPath $script:ConfigModulePath) {
    Import-Module $script:ConfigModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

# The feature-app folder contract: app_create / app_remove use the same
# create/scan/trash rules as the core router and the appcreator page.
$script:AppStoreModulePath = Join-Path $script:AppRoot 'appstore.psm1'
if (Test-Path -LiteralPath $script:AppStoreModulePath) {
    Import-Module $script:AppStoreModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

# MCP lives in its own module; importing it here makes its functions available
# wherever agent-core is imported (the loader runspace and the server).
$script:McpModulePath = Join-Path $script:AppRoot 'mcp-client.psm1'
if (Test-Path -LiteralPath $script:McpModulePath) {
    Import-Module $script:McpModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

# MCP server (mirror of the client): protocol core + HTTP payload handler.
$script:McpServerModulePath = Join-Path $script:AppRoot 'mcp-server.psm1'
if (Test-Path -LiteralPath $script:McpServerModulePath) {
    Import-Module $script:McpServerModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

# Python apps: a job runspace dispatches a papy tool with Invoke-PyAppTool, which
# lives here, and the tool list is built from GET /tools (papy\docs\CONTRACT.md).
$script:PyAppsModulePath = Join-Path $script:AppRoot 'python-apps.psm1'
if (Test-Path -LiteralPath $script:PyAppsModulePath) {
    Import-Module $script:PyAppsModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

$script:SandboxModulePath = Join-Path $script:AppRoot 'sandbox.psm1'
if (Test-Path -LiteralPath $script:SandboxModulePath) {
    Import-Module $script:SandboxModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
}

# Plugins must be importable wherever a job runs, not only in the session that
# scanned them: the job runspace resolves the handler by name at call time.
$script:PluginRoot = Join-Path $script:AppRoot 'plugins'
if (Test-Path -LiteralPath $script:PluginRoot) {
    foreach ($folder in @(Get-ChildItem -LiteralPath $script:PluginRoot -Directory -ErrorAction SilentlyContinue)) {
        $modulePath = Join-Path $folder.FullName 'plugin.psm1'
        if (Test-Path -LiteralPath $modulePath) {
            try { Import-Module $modulePath -Force -DisableNameChecking -WarningAction SilentlyContinue } catch { }
        }
    }
}

