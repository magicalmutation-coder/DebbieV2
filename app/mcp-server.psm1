# mcp-server.psm1
#
# Minimal MCP *server* for DebbieV2: the mirror of mcp-client.psm1.
# JSON-RPC 2.0, MCP protocol 2024-11-05, newline-delimited over stdio, plus a
# payload handler the dashboard router can mount over HTTP (POST /mcp).
#
# Deliberate limits, same spirit as the client: tools only. No resources, no
# prompts, no sampling, no server->client requests, no listChanged
# notifications. initialize / notifications/initialized / ping / tools/list /
# tools/call is the whole surface.
#
# Exposure rule (the security boundary - read before widening):
#   A tool is exposed only when ALL of these hold:
#     1. its *declared* policy is 'allow'  (agent\30-tools.ps1 / plugin defs)
#     2. its *effective* policy is 'allow' (Settings > Tools override in
#        data\tool-policy.json can remove a tool, never add one: an operator
#        who set shell=allow for the local agent did not thereby agree to
#        offer shell to every MCP client)
#     3. it is not on the built-in deny list below (meta/delegation tools
#        that could reach further than their own policy suggests)
#     4. if PA_MCP_TOOLS is set, it is named there (allowlist mode)
#     5. it is not named in PA_MCP_DENY_TOOLS
#   'ask' tools are never exposed in v1: MCP has no approval channel here,
#   and dispatching one would either hang on the dashboard approval bar or
#   silently auto-approve. Neither is acceptable, so they are simply absent
#   from tools/list and refused by tools/call.
#
# Dispatch goes through Invoke-AgentTool (agent\60-dispatch.ps1), NOT
# directly to Invoke-PluginTool, so the policy gate, audit log, scope and
# unattended guards all still apply exactly as for a local run. Plugin and
# feature-module tools reach their handlers through that same path
# (Invoke-PluginTool is the dispatcher's default branch).
#
# stdout is the protocol channel in stdio mode: nothing in this file may
# Write-Host / Write-Output outside a function's return value. Diagnostics
# go to [Console]::Error.

$script:MCP_SERVER_PROTOCOL = '2024-11-05'
$script:MCP_SERVER_NAME = 'debbiev2'
$script:MCP_SERVER_VERSION = '0.1.0'

# Tools that are policy=allow for the local agent but must not be offered to
# an MCP client by default:
#   tools_run/tools_search - a second, unaudited-by-name dispatch path that
#                            would make the exposure list above a fiction
#   ask_*/second_opinion   - delegation: another agent/model run, which can
#                            itself reach ask tools and spends tokens
#   spawn_*                - sub-agents (ask today, listed so a policy
#                            change cannot quietly expose them)
#   routine_save/skill_save- persistence: writing future unattended work
#   mcp_save/mcp_remove    - reconfiguring MCP servers is code-exec by proxy
#   app_create/app_remove/app_import/app_scaffold - installing code
# Prefixes: mcp__ (proxying other MCP servers back out, recursion),
#           cred_  (credential material, whatever its declared policy)
$script:McpDenyNames = @(
    'tools_run', 'tools_search',
    'ask_agent', 'ask_helper', 'ask_copilot', 'ask_coder', 'second_opinion',
    'spawn_agent', 'spawn_agents',
    'routine_save', 'skill_save',
    'mcp_save', 'mcp_remove', 'mcp_list',
    'app_create', 'app_remove', 'app_import', 'app_scaffold'
)
$script:McpDenyPrefixes = @('mcp__', 'cred_')

function Write-McpServerLog {
    param([string]$Message)
    try { [Console]::Error.WriteLine('[mcp-server] ' + $Message) } catch { }
}

function Get-McpProp {
    # Property read that works for pscustomobject (ConvertFrom-Json) and
    # hashtable/ordered-dictionary tool definitions alike.
    param($Obj, [string]$Name)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name)) { return $Obj[$Name] }
        return $null
    }
    $p = $Obj.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}

function Test-McpHasProp {
    param($Obj, [string]$Name)
    if ($null -eq $Obj) { return $false }
    if ($Obj -is [System.Collections.IDictionary]) { return $Obj.Contains($Name) }
    return ($null -ne $Obj.PSObject.Properties[$Name])
}

function Get-McpNameList {
    # "a, b ,c" -> @('a','b','c'); empty/unset -> @()
    param([string]$Text)
    $out = @()
    foreach ($part in (([string]$Text) -split ',')) {
        $n = $part.Trim()
        if ($n) { $out += $n }
    }
    return $out
}

function Test-McpToolExposed {
    param(
        [string]$Name,
        [string]$DeclaredPolicy,
        [string]$EffectivePolicy,
        [string[]]$AllowList = @(),
        [string[]]$ExtraDeny = @()
    )
    if (-not $Name) { return $false }
    if (([string]$DeclaredPolicy).Trim().ToLowerInvariant() -ne 'allow') { return $false }
    if (([string]$EffectivePolicy).Trim().ToLowerInvariant() -ne 'allow') { return $false }
    if ($script:McpDenyNames -contains $Name) { return $false }
    foreach ($prefix in $script:McpDenyPrefixes) {
        if ($Name.StartsWith($prefix)) { return $false }
    }
    if (@($ExtraDeny) -contains $Name) { return $false }
    if (@($AllowList).Count -gt 0 -and (@($AllowList) -notcontains $Name)) { return $false }
    return $true
}

function Get-McpExposedTools {
    # Filter raw tool definitions (the Get-AgentTools shape:
    # name/description/parameters/policy[/handler/plugin/module]) down to
    # the exposed set. $EffectivePolicyResolver, when given, is called as
    # (& $resolver $name $declaredPolicy) and must return the effective
    # policy string; without one the declared policy is used for both.
    param(
        $Tools,
        [scriptblock]$EffectivePolicyResolver = $null,
        [string[]]$AllowList = $null,
        [string[]]$ExtraDeny = $null
    )
    if ($null -eq $AllowList) { $AllowList = @(Get-McpNameList $env:PA_MCP_TOOLS) }
    if ($null -eq $ExtraDeny) { $ExtraDeny = @(Get-McpNameList $env:PA_MCP_DENY_TOOLS) }

    $out = @()
    $seen = @{}
    foreach ($t in @($Tools)) {
        if ($null -eq $t) { continue }
        $name = [string](Get-McpProp $t 'name')
        if (-not $name -or $seen.ContainsKey($name)) { continue }
        $declared = [string](Get-McpProp $t 'policy')
        if (-not $declared) { $declared = 'ask' }
        $effective = $declared
        if ($EffectivePolicyResolver) {
            try { $effective = [string](& $EffectivePolicyResolver $name $declared) } catch { $effective = $declared }
        }
        if (-not (Test-McpToolExposed -Name $name -DeclaredPolicy $declared `
                -EffectivePolicy $effective -AllowList $AllowList -ExtraDeny $ExtraDeny)) {
            continue
        }
        $seen[$name] = $true
        $out += $t
    }
    return $out
}

function ConvertTo-McpInputSchema {
    # Tool `parameters` is already a JSON-Schema object in DebbieV2; MCP
    # calls the same thing inputSchema and requires type=object.
    param($Parameters)
    $schema = [ordered]@{}
    if ($Parameters -is [System.Collections.IDictionary]) {
        foreach ($k in $Parameters.Keys) { $schema[[string]$k] = $Parameters[$k] }
    } elseif ($null -ne $Parameters -and $Parameters.PSObject) {
        foreach ($p in $Parameters.PSObject.Properties) { $schema[$p.Name] = $p.Value }
    }
    if (-not $schema.Contains('type')) { $schema['type'] = 'object' }
    if (-not $schema.Contains('properties')) {
        $schema['properties'] = [pscustomobject]@{}
    }
    return $schema
}

function ConvertTo-McpToolDefinition {
    param($Tool)
    return [ordered]@{
        name        = [string](Get-McpProp $Tool 'name')
        description = [string](Get-McpProp $Tool 'description')
        inputSchema = (ConvertTo-McpInputSchema (Get-McpProp $Tool 'parameters'))
    }
}

function New-McpResult {
    param($Id, $Result)
    return [ordered]@{ jsonrpc = '2.0'; id = $Id; result = $Result }
}

function New-McpError {
    param($Id, [int]$Code, [string]$Message)
    return [ordered]@{
        jsonrpc = '2.0'; id = $Id
        error   = [ordered]@{ code = $Code; message = $Message }
    }
}

function Invoke-McpServerMessage {
    # One parsed JSON-RPC message -> one response object, or $null when the
    # message is a notification (notifications never get a response).
    #   $ListTools: scriptblock, no args, returns exposed raw tool defs
    #   $CallTool:  scriptblock ($Name, $ArgsObj) -> result text (string);
    #               throw 'MCP_NOT_EXPOSED: ...' for a refused tool
    param($Message, [scriptblock]$ListTools, [scriptblock]$CallTool)

    $isNotification = -not (Test-McpHasProp $Message 'id')
    $id = Get-McpProp $Message 'id'
    $method = [string](Get-McpProp $Message 'method')

    if (-not $method) {
        if ($isNotification) { return $null }
        return (New-McpError $id -32600 'Invalid Request: missing method')
    }
    if ($isNotification) {
        # notifications/initialized, notifications/cancelled, anything else:
        # acknowledged by silence, per JSON-RPC.
        return $null
    }

    $params = Get-McpProp $Message 'params'

    switch ($method) {
        'initialize' {
            # Answer with the one version we speak. If the client asked for
            # something else it decides whether to continue (MCP lifecycle);
            # echoing an unsupported version would be a lie.
            return (New-McpResult $id ([ordered]@{
                protocolVersion = $script:MCP_SERVER_PROTOCOL
                capabilities    = [ordered]@{
                    tools = [ordered]@{ listChanged = $false }
                }
                serverInfo      = [ordered]@{
                    name    = $script:MCP_SERVER_NAME
                    version = $script:MCP_SERVER_VERSION
                }
                instructions    = 'DebbieV2 agent tools. Only policy=allow tools are exposed; ask/deny tools are not available over MCP.'
            }))
        }
        'ping' {
            return (New-McpResult $id ([ordered]@{}))
        }
        'tools/list' {
            # No pagination: the exposed set is small enough for one page,
            # and a cursor we do not honour would be worse than none.
            $defs = @()
            foreach ($t in @(& $ListTools)) {
                if ($null -ne $t) { $defs += (ConvertTo-McpToolDefinition $t) }
            }
            return (New-McpResult $id ([ordered]@{ tools = @($defs) }))
        }
        'tools/call' {
            $name = [string](Get-McpProp $params 'name')
            if (-not $name) {
                return (New-McpError $id -32602 'Invalid params: tools/call needs params.name')
            }
            $argsObj = Get-McpProp $params 'arguments'
            if ($null -eq $argsObj) { $argsObj = [pscustomobject]@{} }
            if ($argsObj -is [string] -or $argsObj -is [System.Array]) {
                return (New-McpError $id -32602 'Invalid params: params.arguments must be an object')
            }

            # Re-check exposure at call time; a name from an old tools/list
            # (or invented by the client) must not reach the dispatcher.
            $exposed = $false
            foreach ($t in @(& $ListTools)) {
                if ([string](Get-McpProp $t 'name') -eq $name) { $exposed = $true; break }
            }
            if (-not $exposed) {
                return (New-McpError $id -32602 ("Unknown or unexposed tool: " + $name))
            }

            $text = ''
            $isError = $false
            try {
                $text = [string](& $CallTool $name $argsObj)
            } catch {
                if ($_.Exception.Message -like 'MCP_NOT_EXPOSED:*') {
                    return (New-McpError $id -32602 ("Unknown or unexposed tool: " + $name))
                }
                # Tool execution failures are results with isError, not
                # JSON-RPC errors (MCP tools/call semantics).
                $text = 'tool error: ' + $_.Exception.Message
                $isError = $true
            }
            # Invoke-AgentTool reports refusals as text; surface the obvious
            # ones as isError so clients do not treat them as answers.
            if (-not $isError -and $text -match '^(refused:|unknown tool:|tool error:)') {
                $isError = $true
            }
            $cap = 60000
            try {
                if ($env:PA_MCP_MAX_RESULT_CHARS) {
                    $cap = [Math]::Max(1000, [int]$env:PA_MCP_MAX_RESULT_CHARS)
                }
            } catch { }
            if ($text.Length -gt $cap) {
                $text = $text.Substring(0, $cap) + "`n[truncated by mcp-server at $cap chars]"
            }
            return (New-McpResult $id ([ordered]@{
                content = @([ordered]@{ type = 'text'; text = $text })
                isError = $isError
            }))
        }
        default {
            return (New-McpError $id -32601 ("Method not found: " + $method))
        }
    }
}

function Invoke-McpServerPayload {
    # Raw JSON text (one stdio line, or one HTTP body) -> response JSON
    # text, or $null when there is nothing to send back (notification).
    # Supports a JSON-RPC batch array, as 2024-11-05 permits.
    param([string]$Text, [scriptblock]$ListTools, [scriptblock]$CallTool)

    $parsed = $null
    try {
        $parsed = $Text | ConvertFrom-Json -ErrorAction Stop
    } catch {
        $err = New-McpError $null -32700 'Parse error'
        return (ConvertTo-Json -InputObject $err -Depth 30 -Compress)
    }

    try {
        if ($parsed -is [System.Array]) {
            $responses = @()
            foreach ($msg in $parsed) {
                $r = Invoke-McpServerMessage $msg $ListTools $CallTool
                if ($null -ne $r) { $responses += $r }
            }
            if ($responses.Count -eq 0) { return $null }
            return (ConvertTo-Json -InputObject @($responses) -Depth 30 -Compress)
        }
        $single = Invoke-McpServerMessage $parsed $ListTools $CallTool
        if ($null -eq $single) { return $null }
        return (ConvertTo-Json -InputObject $single -Depth 30 -Compress)
    } catch {
        Write-McpServerLog ('payload failed: ' + $_.Exception.Message)
        $err = New-McpError $null -32603 ('Internal error: ' + $_.Exception.Message)
        return (ConvertTo-Json -InputObject $err -Depth 30 -Compress)
    }
}

function Start-McpStdioServer {
    # Newline-delimited JSON-RPC on stdin/stdout - the exact framing
    # mcp-client.psm1 speaks (Write-McpLine / ReadLineAsync), so Debbie can
    # be her own client in tests. Local-only by construction: whoever can
    # spawn this process already has the machine. No token is checked here;
    # PA_MCP_TOKEN guards the HTTP variant only.
    param([scriptblock]$ListTools, [scriptblock]$CallTool)

    Write-McpServerLog ("stdio server ready (protocol " + $script:MCP_SERVER_PROTOCOL + ")")
    while ($true) {
        $line = $null
        try { $line = [Console]::In.ReadLine() } catch { break }
        if ($null -eq $line) { break }
        if (-not $line.Trim()) { continue }
        $response = Invoke-McpServerPayload -Text $line -ListTools $ListTools -CallTool $CallTool
        if ($null -ne $response) {
            [Console]::Out.WriteLine($response)
            [Console]::Out.Flush()
        }
    }
}

function Test-McpBearerToken {
    param([string]$AuthorizationHeader, [string]$ExpectedToken)
    if (-not $ExpectedToken) { return $false }
    $provided = ([string]$AuthorizationHeader).Trim()
    if ($provided -match '^(?i)Bearer\s+(.+)$') { $provided = $Matches[1].Trim() }
    if (-not $provided) { return $false }
    $a = [System.Text.Encoding]::UTF8.GetBytes($provided)
    $b = [System.Text.Encoding]::UTF8.GetBytes($ExpectedToken)
    if ($a.Length -ne $b.Length) { return $false }
    # Constant-time compare by hand: FixedTimeEquals takes ReadOnlySpan,
    # which PowerShell cannot bind a byte[] to.
    $diff = 0
    for ($i = 0; $i -lt $a.Length; $i++) { $diff = $diff -bor ($a[$i] -bxor $b[$i]) }
    return ($diff -eq 0)
}

function Invoke-McpHttpPayload {
    # HTTP variant core, transport-free so the router only has to read the
    # body and write the answer: returns @{ status = <int>; body = <string> }.
    # Fail-closed: with PA_MCP_TOKEN unset the endpoint does not exist
    # (503), it does not become open. A notification gets 202 + empty body.
    param(
        [string]$Text,
        [string]$AuthorizationHeader,
        [scriptblock]$ListTools,
        [scriptblock]$CallTool
    )
    $token = [string]$env:PA_MCP_TOKEN
    if (-not $token) {
        return @{ status = 503; body = '{"error":"mcp http disabled: PA_MCP_TOKEN is not set"}' }
    }
    if (-not (Test-McpBearerToken -AuthorizationHeader $AuthorizationHeader -ExpectedToken $token)) {
        return @{ status = 401; body = '{"error":"unauthorized"}' }
    }
    $response = Invoke-McpServerPayload -Text $Text -ListTools $ListTools -CallTool $CallTool
    if ($null -eq $response) { return @{ status = 202; body = '' } }
    return @{ status = 200; body = $response }
}

function New-McpSyntheticJob {
    # The smallest job Invoke-AgentTool and the tool handlers will accept.
    # schedule='mcp-server' matters: Request-Approval treats a scheduled
    # job as unattended and refuses immediately instead of waiting five
    # minutes for a dashboard click that cannot come, and the dispatcher's
    # unattended guard refuses irreversible tools. autoApprove stays false.
    # A fresh job per call keeps the per-run tool-call cap and repetition
    # guard from leaking across unrelated MCP clients.
    param([string]$Workspace = '')
    return [hashtable]::Synchronized(@{
        id            = ('mcp-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        objective     = 'MCP tools/call'
        model         = ''
        engine        = ''
        status        = 'running'
        workDir       = $Workspace
        schedule      = 'mcp-server'
        crew          = ''
        parent        = ''
        depth         = 0
        autoApprove   = $false
        autoCount     = 0
        toolCallsUsed = 0
        lastToolKey   = ''
        lastToolCount = 0
        plan          = $null
        pending       = $null
        decision      = $null
        gate          = $null
        cancelled     = $false
        steps         = [System.Collections.Generic.List[object]]::new()
        messages      = [System.Collections.Generic.List[object]]::new()
    })
}

function New-McpAgentHandlers {
    # Wire the protocol core to a live agent state ($S.Agent in the
    # dashboard process, or the standalone state mcp-server.ps1 builds).
    # Returns @{ ListTools = <scriptblock>; CallTool = <scriptblock> }.
    #
    # INTEGRATION POINT: this is the only place that knows about
    # Get-AgentTools / Get-EffectiveToolPolicy / Invoke-AgentTool. If the
    # registry or dispatcher signatures change, change them here.
    param($AgentState)

    $A = $AgentState
    $listTools = {
        $tools = @(Get-AgentTools -A $A -Profile 'full')
        $resolver = {
            param($Name, $Declared)
            if (Get-Command Get-EffectiveToolPolicy -CommandType Function -ErrorAction SilentlyContinue) {
                return [string](Get-EffectiveToolPolicy $A $Name $Declared)
            }
            return [string]$Declared
        }.GetNewClosure()
        return @(Get-McpExposedTools -Tools $tools -EffectivePolicyResolver $resolver)
    }.GetNewClosure()

    $callTool = {
        param($Name, $ArgsObj)
        # Defence in depth: the protocol core already checked exposure,
        # but re-check against a fresh registry before dispatching.
        $found = $false
        foreach ($t in @(& $listTools)) {
            if ([string](Get-McpProp $t 'name') -eq $Name) { $found = $true; break }
        }
        if (-not $found) { throw ('MCP_NOT_EXPOSED: ' + $Name) }
        $workspace = ''
        try { $workspace = [string]$A.Workspace } catch { }
        $job = New-McpSyntheticJob -Workspace $workspace
        return [string](Invoke-AgentTool $A $job $Name $ArgsObj)
    }.GetNewClosure()

    return @{ ListTools = $listTools; CallTool = $callTool }
}

Export-ModuleMember -Function @(
    # Get-McpProp is exported because the handler closures returned by
    # New-McpAgentHandlers run outside this module's session state.
    'Get-McpProp',
    'Get-McpExposedTools', 'Test-McpToolExposed', 'ConvertTo-McpToolDefinition',
    'Invoke-McpServerMessage', 'Invoke-McpServerPayload',
    'Start-McpStdioServer', 'Invoke-McpHttpPayload', 'Test-McpBearerToken',
    'New-McpSyntheticJob', 'New-McpAgentHandlers', 'Write-McpServerLog'
)
