# modules\mcp\mcp.psm1
#
# MCP servers as an app: what is configured, what can actually run on this host,
# why the rest cannot, and a repair that disables rather than lies.
#
# mcp-client.psm1 already spawns servers, merges their tools and reports an error
# per server; this module does not duplicate any of that. What it adds is the part
# that was missing: a config that cannot be saved with a command this machine will
# never run, a reason beside every server that is not answering, and one action
# that takes a v1 config full of C:\ paths and turns it into an honest one.
#
# The failure being fixed is silence. A server whose command does not exist fails
# to start, contributes no tools, and the old editor showed the same "not
# connected" as a server that simply was not enabled.

$script:AppRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$script:HttpModule = Join-Path $script:AppRoot 'http.psm1'
if (Test-Path -LiteralPath $script:HttpModule) {
    Import-Module $script:HttpModule -Force -DisableNameChecking -WarningAction SilentlyContinue
}
# core\00-bootstrap imports mcp-client.psm1 for the app; importing it here too
# means this module still works standalone (a test, or another app calling it).
if (-not (Get-Command Get-McpServers -ErrorAction SilentlyContinue)) {
    $script:McpClient = Join-Path $script:AppRoot 'mcp-client.psm1'
    if (Test-Path -LiteralPath $script:McpClient) {
        Import-Module $script:McpClient -Force -DisableNameChecking -WarningAction SilentlyContinue
    }
}

$script:OnWindows = ($env:OS -eq 'Windows_NT')

function Get-McpStatePath {
    $dir = Join-Path $script:AppRoot 'jobs'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return (Join-Path $dir 'mcp-state.json')
}

function Read-McpState {
    # Per-server history the client cannot know: when we last tried, and what it
    # said. Kept in jobs\ beside the run index, not in mcp.json, because mcp.json
    # is the operator's file and a timestamp there would be noise they did not ask
    # for.
    $path = Get-McpStatePath
    $doc = [ordered]@{ servers = [ordered]@{} }
    if (Test-Path -LiteralPath $path) {
        try {
            $raw = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            if ($raw -and $raw.servers) {
                foreach ($p in $raw.servers.PSObject.Properties) {
                    $doc.servers[$p.Name] = [pscustomobject]@{
                        lastSpawn = [string]$p.Value.lastSpawn
                        lastError = [string]$p.Value.lastError
                        reason    = [string]$p.Value.reason
                        at        = [string]$p.Value.at
                    }
                }
            }
        } catch { }
    }
    return $doc
}

function Write-McpState {
    param($Doc)
    $path = Get-McpStatePath
    ConvertTo-Json -InputObject $Doc -Depth 6 | Set-Content -LiteralPath $path -Encoding utf8 -ErrorAction Stop
    return $path
}

function Set-McpStateEntry {
    param([string]$Name, [hashtable]$Fields)
    $doc = Read-McpState
    $cur = $doc.servers[$Name]
    $rec = [ordered]@{
        lastSpawn = $(if ($cur) { [string]$cur.lastSpawn } else { '' })
        lastError = $(if ($cur) { [string]$cur.lastError } else { '' })
        reason    = $(if ($cur) { [string]$cur.reason } else { '' })
        at        = $(if ($cur) { [string]$cur.at } else { '' })
    }
    foreach ($k in $Fields.Keys) { $rec[$k] = [string]$Fields[$k] }
    $rec.at = (Get-Date).ToString('o')
    $doc.servers[$Name] = [pscustomobject]$rec
    $null = Write-McpState $doc
}

function Test-McpCommandShape {
    # Everything that makes a configured server impossible on this host, as a list
    # of problems instead of a boolean, because "no" without "why" is what the
    # operator has been getting.
    #
    # Severity decides what save does: an error refuses the save, a warning is
    # reported and allowed (a token file may legitimately be created later).
    param([string]$Command, $ArgList, $Env, [string]$Root = '', [bool]$Enabled = $true)

    $problems = @()
    $cmd = ([string]$Command).Trim()
    if (-not $cmd) {
        return @([pscustomobject]@{ code = 'no-command'; severity = 'error'; message = 'no command is set' })
    }

    # mcp-client.psm1 is a stdio client: it starts a child process and talks JSON-RPC
    # over its pipes. A URL in `command` cannot work, and without this rule it would
    # be reported as "not on PATH", which sends the reader looking for a typo.
    if ($cmd -match '^[A-Za-z][A-Za-z0-9+.-]*://') {
        return @([pscustomobject]@{
            code     = 'remote-endpoint'
            severity = 'error'
            message  = ("'{0}' is a URL, and this MCP client speaks stdio only - use a local command, or a stdio bridge such as mcp-remote" -f $cmd)
        })
    }

    $looksWindows = ($cmd -match '^[A-Za-z]:[\\/]') -or ($cmd -match '\.(exe|cmd|bat|ps1)$') -or
                    ($cmd -match '^(cmd|powershell|pwsh)(\.exe)?$')
    if ($looksWindows -and -not $script:OnWindows) {
        $problems += [pscustomobject]@{
            code     = 'windows-command'
            severity = 'error'
            message  = ("'{0}' is a Windows executable; this host is Linux and cannot run it - point the server at a container-native command" -f $cmd)
        }
    }

    # A path is checked as a file; a bare name is looked up on PATH, which is what
    # the spawn does. Checking this at save time is the difference between a
    # config that works and one that fails at boot with nothing in the UI.
    if (-not ($looksWindows -and -not $script:OnWindows)) {
        $hasPath = ($cmd -match '[\\/]') -and -not ($cmd -match '^[A-Za-z][A-Za-z0-9+.-]*://')
        if ($hasPath) {
            # A relative path is resolved against the app root, which is the
            # directory the server is spawned from. Resolving it against whatever
            # cwd the validator happened to have made "bin/thing" look missing or
            # present depending on the caller.
            $probe = $cmd
            if ($Root -and $probe -notmatch '^[A-Za-z]:[\\/]' -and $probe -notmatch '^[\\/]') {
                $probe = Join-Path $Root $probe
            }
            if (-not (Test-Path -LiteralPath $probe -PathType Leaf)) {
                $problems += [pscustomobject]@{
                    code     = 'missing-command'
                    severity = 'error'
                    message  = ("'{0}' does not exist on this host" -f $cmd)
                }
            }
        } elseif (-not (Get-Command ([string]$cmd) -ErrorAction SilentlyContinue)) {
            $problems += [pscustomobject]@{
                code     = 'missing-command'
                severity = 'error'
                message  = ("'{0}' is not on PATH" -f $cmd)
            }
        }
    }

    # {file:...} values are expanded by the client at spawn; an unreadable file is
    # skipped there without a word, and the server then looks unauthenticated.
    if ($Env) {
        $pairs = @()
        if ($Env -is [System.Collections.IDictionary]) {
            foreach ($k in $Env.Keys) { $pairs += [pscustomobject]@{ Name = [string]$k; Value = [string]$Env[$k] } }
        } else {
            foreach ($p in $Env.PSObject.Properties) { $pairs += [pscustomobject]@{ Name = [string]$p.Name; Value = [string]$p.Value } }
        }
        foreach ($pair in $pairs) {
            if ($pair.Value -match '^\{file:(.+)\}$') {
                $ref = $Matches[1].Trim()
                if ($ref -match '^[A-Za-z]:[\\/]' -and -not $script:OnWindows) {
                    $problems += [pscustomobject]@{
                        code     = 'windows-file-ref'
                        severity = 'error'
                        message  = ("{0} reads a Windows path ('{1}') that this host cannot open" -f $pair.Name, $ref)
                    }
                } elseif (-not (Test-Path -LiteralPath $ref)) {
                    # An enabled server with an unreadable {file:} is guaranteed to
                    # start without its credential: the client skips the value and
                    # the server answers 401 or fails its handshake. That is the
                    # silent failure this app exists to remove, so it is refused.
                    # A disabled entry may legitimately be waiting for a key, and
                    # that stays a warning.
                    $problems += [pscustomobject]@{
                        code     = 'unreadable-file-ref'
                        severity = $(if ($Enabled) { 'error' } else { 'warning' })
                        message  = $(if ($Enabled) {
                            ("{0} points at '{1}', which does not exist - an enabled server would start without it and look unauthenticated; create the file or disable the entry" -f $pair.Name, $ref)
                        } else {
                            ("{0} points at '{1}', which does not exist yet; the value is dropped silently at spawn" -f $pair.Name, $ref)
                        })
                    }
                }
            }
        }
    }

    return @($problems)
}

function Get-McpProblems {
    param($Problems)
    return @(@($Problems) | Where-Object { $_ -and [string]$_.severity -eq 'error' })
}

function Get-McpPresets {
    # The entries the image bakes, as data rather than as a second writer: the pane
    # posts one to /save, so a preset goes through exactly the same validation as a
    # hand-typed entry. `baked` is "the command resolves on this host", which is how
    # an operator sees that the image does not carry it yet.
    param([string]$Root = '')

    $path = Join-Path $PSScriptRoot 'presets.json'
    $empty = [pscustomobject]@{ node = ''; nodeModules = ''; presets = @() }
    if (-not (Test-Path -LiteralPath $path)) { return $empty }
    try {
        $doc = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    } catch {
        return $empty
    }
    if (-not $doc -or -not $doc.presets) { return $empty }

    $rows = @()
    foreach ($p in @($doc.presets)) {
        if (-not $p -or -not $p.name) { continue }
        # "baked" is about the image carrying the binary, so it is judged from the
        # command alone; the env problems are still listed for the reader.
        $cmdProblems = @(Test-McpCommandShape -Command $p.command -ArgList @() -Env $null -Root $Root)
        $problems = @(Test-McpCommandShape -Command $p.command -ArgList $p.args -Env $p.env -Root $Root)
        $rows += [pscustomobject]@{
            name     = [string]$p.name
            label    = [string]$p.label
            package  = [string]$p.package
            command  = [string]$p.command
            args     = @($p.args)
            env      = $p.env
            enabled  = [bool]$p.enabled
            note     = [string]$p.note
            baked    = (@(Get-McpProblems $cmdProblems).Count -eq 0)
            problems = @($problems)
        }
    }
    return [pscustomobject]@{
        node        = [string]$doc.node
        nodeModules = [string]$doc.nodeModules
        presets     = [object[]]$rows
    }
}

function Get-McpAudit {
    # The whole picture in one object: the config, the live connection, the
    # problems, and the history this module keeps.
    param($Agent, [string]$Root = '')

    if (-not $Root) {
        $Root = $(if ($Agent -and $Agent.Root) { [string]$Agent.Root } else { $script:AppRoot })
    }

    $state = Read-McpState
    $live = $null
    try { $live = Get-McpStatus $Agent } catch { $live = $null }
    $byName = @{}
    foreach ($s in @($(if ($live) { $live.servers } else { @() }))) {
        if ($s -and $s.name) { $byName[[string]$s.name] = $s }
    }

    $rows = @()
    foreach ($s in @(Get-McpServers $Root)) {
        if (-not $s) { continue }
        $problems = @(Test-McpCommandShape -Command $s.command -ArgList $s.args -Env $s.env -Root $Root -Enabled ([bool]$s.enabled))
        $l = $byName[[string]$s.name]
        $rec = $state.servers[[string]$s.name]
        $rows += [pscustomobject]@{
            name      = [string]$s.name
            command   = [string]$s.command
            args      = @($s.args)
            enabled   = [bool]$s.enabled
            connected = [bool]($l -and $l.connected)
            tools     = [int]$(if ($l) { $l.tools } else { 0 })
            error     = [string]$(if ($l) { $l.error } else { '' })
            problems  = @($problems)
            runnable  = (@(Get-McpProblems $problems).Count -eq 0)
            lastSpawn = [string]$(if ($rec) { $rec.lastSpawn } else { '' })
            lastError = [string]$(if ($rec) { $rec.lastError } else { '' })
            disabledReason = [string]$(if ($rec) { $rec.reason } else { '' })
        }
    }

    $broken = @($rows | Where-Object { $_.enabled -and -not $_.runnable })
    return [pscustomobject]@{
        ok         = $true
        configPath = $(if ($live -and [string]$live.configPath) { [string]$live.configPath } else { (Join-Path $Root 'mcp.json') })
        ready      = [bool]($live -and $live.ready)
        started    = [string]$(if ($live) { $live.started } else { '' })
        servers    = [object[]]$rows
        tools      = [int]$(if ($live) { $live.tools } else { 0 })
        broken     = [int]$broken.Count
        errors     = [object[]]$(if ($live) { @($live.errors) } else { @() })
    }
}

function Save-McpChecked {
    # Validate, then write. Refusing is the point: a config that cannot run on
    # this host is not a config, and the old editor would happily save one.
    param($Root, $Entry, [switch]$Restart, $Agent)

    if (-not $Entry -or -not $Entry.name -or -not $Entry.command) {
        throw 'name and command are required'
    }
    $name = ([string]$Entry.name).Trim().ToLowerInvariant()
    if ($name -notmatch '^[a-z0-9][a-z0-9._-]*$') {
        throw ("'{0}' is not a usable server name - lower-case letters, digits, dot, dash" -f $Entry.name)
    }

    $problems = @(Test-McpCommandShape -Command $Entry.command -ArgList $Entry.args -Env $Entry.env -Root $Root -Enabled ([bool]$(if ($null -ne $Entry.enabled) { $Entry.enabled } else { $true })))
    $errors = @(Get-McpProblems $problems)
    if ($errors.Count) {
        throw (($errors | ForEach-Object { $_.message }) -join '; ')
    }

    $path = Set-McpServerEntry -Root $Root -Entry ([pscustomobject]@{
        name    = $name
        command = [string]$Entry.command
        args    = @($Entry.args)
        env     = $Entry.env
        enabled = $(if ($null -ne $Entry.enabled) { [bool]$Entry.enabled } else { $true })
    })
    Set-McpStateEntry -Name $name -Fields @{ reason = '' }

    if ($Restart -and $Agent) {
        try {
            Restart-Mcp $Agent
            $live = Get-McpStatus $Agent
            $row = @($live.servers | Where-Object { $_.name -eq $name })[0]
            Set-McpStateEntry -Name $name -Fields @{
                lastSpawn = (Get-Date).ToString('o')
                lastError = [string]$(if ($row) { $row.error } else { '' })
            }
        } catch {
            Set-McpStateEntry -Name $name -Fields @{ lastError = $_.Exception.Message }
            throw
        }
    }

    return [pscustomobject]@{ ok = $true; path = $path; name = $name; warnings = @($problems | Where-Object { $_.severity -eq 'warning' }) }
}

function Repair-Mcp { 
    # Disable (or remove) every enabled server that cannot run here, recording why
    # beside the name. Nothing is rewritten to a "close enough" command: guessing
    # a replacement is how a working server becomes a broken one.
    param($Root, $Agent, [switch]$Remove)

    $actions = @()
    foreach ($s in @(Get-McpServers $Root)) {
        if (-not $s) { continue }
        # A server that is already off has nothing to repair. Disabling it again
        # would report an action, bump the history and make a clean config look
        # like it kept failing.
        if (-not $s.enabled) { continue }
        $problems = @(Test-McpCommandShape -Command $s.command -ArgList $s.args -Env $s.env -Root $Root -Enabled ([bool]$s.enabled))
        $errors = @(Get-McpProblems $problems)
        if (-not $errors.Count) { continue }

        $reason = ($errors | ForEach-Object { $_.message }) -join '; '
        try {
            if ($Remove) {
                $null = Remove-McpServerEntry -Root $Root -Name ([string]$s.name)
            } else {
                $null = Set-McpServerEntry -Root $Root -Entry ([pscustomobject]@{
                    name    = [string]$s.name
                    command = [string]$s.command
                    args    = @($s.args)
                    env     = $s.env
                    enabled = $false
                })
            }
            Set-McpStateEntry -Name ([string]$s.name) -Fields @{ reason = $reason }
            $actions += [pscustomobject]@{
                name   = [string]$s.name
                action = $(if ($Remove) { 'removed' } else { 'disabled' })
                reason = $reason
            }
        } catch {
            $actions += [pscustomobject]@{ name = [string]$s.name; action = 'failed'; reason = $_.Exception.Message }
        }
    }

    if ($actions.Count -and $Agent) {
        try { Restart-Mcp $Agent } catch { }
    }
    return [pscustomobject]@{ ok = $true; actions = [object[]]$actions }
}

function Format-McpAudit {
    param($Audit)

    if (-not $Audit -or -not @($Audit.servers).Count) {
        return 'No MCP servers are configured. Nothing is running, so the agent has no MCP tools.'
    }
    $lines = @()
    $lines += ('{0} server(s), {1} MCP tool(s), config {2}' -f @($Audit.servers).Count, $Audit.tools, $Audit.configPath)
    foreach ($s in @($Audit.servers)) {
        $state = $(if ($s.connected) { 'connected' } elseif (-not $s.enabled) { 'disabled' } else { 'NOT RUNNING' })
        $line = ('  {0}: {1} - {2}' -f $s.name, $state, $s.command)
        $lines += $line
        if ($s.error) { $lines += ('    error: ' + $s.error) }
        foreach ($p in @($s.problems)) {
            if ($p) { $lines += ('    {0}: {1}' -f $p.severity, $p.message) }
        }
        if ($s.disabledReason) { $lines += ('    disabled because: ' + $s.disabledReason) }
    }
    if ($Audit.broken) {
        $lines += ('{0} enabled server(s) cannot run on this host - mcp_repair disables them with the reason kept' -f $Audit.broken)
    }
    return ($lines -join "`n")
}

# ------------------------------------------------------------------ routes
function Invoke-ModuleRoute {
    param($S, $Ctx, [string]$Path, [string]$Method, $Body = $null)

    if ($Path -notlike '/api/modules/mcp/*') { return $false }
    $action = $Path.Substring('/api/modules/mcp/'.Length).Trim('/')
    $root = $(if ($S -and $S.Agent -and $S.Agent.Root) { [string]$S.Agent.Root } else { $script:AppRoot })

    switch ("$Method $action") {
        'GET state' {
            Send-JsonResponse $Ctx (Get-McpAudit -Agent $S.Agent -Root $root)
            return $true
        }
        'GET presets' {
            Send-JsonResponse $Ctx (Get-McpPresets -Root $root)
            return $true
        }
        'POST check' {
            $problems = @(Test-McpCommandShape -Command ([string]$Body.command) -ArgList $Body.args -Env $Body.env -Root $root -Enabled ([bool]$(if ($null -ne $Body.enabled) { $Body.enabled } else { $true })))
            $errors = @(Get-McpProblems $problems)
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok       = ($errors.Count -eq 0)
                problems = @($problems)
            })
            return $true
        }
        'POST save' {
            try {
                $saved = Save-McpChecked -Root $root -Entry $Body -Restart:([bool]$Body.restart) -Agent $S.Agent
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok       = $true
                    name     = $saved.name
                    warnings = @($saved.warnings)
                    state    = (Get-McpAudit -Agent $S.Agent -Root $root)
                })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
            }
            return $true
        }
        'POST repair' {
            $result = Repair-Mcp -Root $root -Agent $S.Agent -Remove:([bool]$Body.remove)
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok      = $true
                actions = @($result.actions)
                state   = (Get-McpAudit -Agent $S.Agent -Root $root)
            })
            return $true
        }
        'POST restart' {
            try {
                Restart-Mcp $S.Agent
                $audit = Get-McpAudit -Agent $S.Agent -Root $root
                foreach ($s in @($audit.servers)) {
                    Set-McpStateEntry -Name $s.name -Fields @{
                        lastSpawn = (Get-Date).ToString('o')
                        lastError = [string]$s.error
                    }
                }
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; state = (Get-McpAudit -Agent $S.Agent -Root $root) })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 500
            }
            return $true
        }
    }
    return $false
}

# ------------------------------------------------------------------ tools
function Get-McpTools {
    return @(
        [pscustomobject]@{
            name        = 'mcp_audit'
            policy      = 'allow'
            description = 'MCP servers: what is configured, which are connected, how many tools each contributes, and - the part that used to be silent - why any enabled server cannot run on this host (a Windows path, a missing binary, an unreadable token file).'
            parameters  = @{ type = 'object'; properties = @{}; required = @() }
            handler     = 'Invoke-McpAuditTool'
        }
        [pscustomobject]@{
            # NOT mcp_save: the app already registers a core mcp_save, and
            # Get-ToolByName returns the FIRST match - core tools come first, so a
            # duplicate name here was silently shadowed by the unvalidated one. One
            # name, one implementation; mcp_apply is the validated writer.
            name        = 'mcp_apply'
            policy      = 'ask'
            description = 'Add or replace one MCP server, validated first: a command this host cannot run, or an enabled entry whose {file:...} cannot be read, is refused with the reason rather than saved. Ask the operator before adding a server, because an MCP server runs with the app''s rights.'
            parameters  = @{
                type       = 'object'
                properties = @{
                    name    = @{ type = 'string'; description = 'Server name, lower-case (letters, digits, dot, dash)' }
                    command = @{ type = 'string'; description = 'Executable on PATH, or a path that exists on this host' }
                    args    = @{ type = 'array'; description = 'Arguments, one string each' }
                    enabled = @{ type = 'boolean'; description = 'Start it at boot (default true)' }
                }
                required   = @('name', 'command')
            }
            handler     = 'Invoke-McpSaveTool'
        }
        [pscustomobject]@{
            name        = 'mcp_repair'
            policy      = 'ask'
            description = 'Disable (or remove) every enabled MCP server whose command cannot run on this host, keeping the reason on the record. Use after a machine move, when a config still points at another machine''s paths.'
            parameters  = @{
                type       = 'object'
                properties = @{ remove = @{ type = 'boolean'; description = 'Remove them instead of disabling (default false)' } }
                required   = @()
            }
            handler     = 'Invoke-McpRepairTool'
        }
        [pscustomobject]@{
            name        = 'mcp_restart'
            policy      = 'ask'
            description = 'Restart every MCP server from mcp.json and report which came up. Use after editing the config by hand.'
            parameters  = @{ type = 'object'; properties = @{}; required = @() }
            handler     = 'Invoke-McpRestartTool'
        }
    )
}

function Invoke-McpAuditTool {
    param($A, $Job, $ArgsObj, $S)
    $root = $(if ($S -and $S.Agent -and $S.Agent.Root) { [string]$S.Agent.Root } else { $script:AppRoot })
    $audit = Get-McpAudit -Agent $(if ($S) { $S.Agent } else { $A }) -Root $root
    return (Format-McpAudit $audit)
}

function Invoke-McpSaveTool {
    param($A, $Job, $ArgsObj, $S)
    $root = $(if ($S -and $S.Agent -and $S.Agent.Root) { [string]$S.Agent.Root } else { $script:AppRoot })
    try {
        $saved = Save-McpChecked -Root $root -Entry $ArgsObj -Agent $(if ($S) { $S.Agent } else { $A })
        $note = $(if (@($saved.warnings).Count) { ' with warnings: ' + ((@($saved.warnings) | ForEach-Object { $_.message }) -join '; ') } else { '' })
        return ('saved ' + $saved.name + '; it starts at the next restart (mcp_restart applies it now)' + $note)
    } catch {
        return ('refused: ' + $_.Exception.Message)
    }
}

function Invoke-McpRepairTool {
    param($A, $Job, $ArgsObj, $S)
    $root = $(if ($S -and $S.Agent -and $S.Agent.Root) { [string]$S.Agent.Root } else { $script:AppRoot })
    $remove = $false
    if ($ArgsObj -and $null -ne $ArgsObj.remove) { $remove = [bool]$ArgsObj.remove }
    $result = Repair-Mcp -Root $root -Agent $(if ($S) { $S.Agent } else { $A }) -Remove:$remove
    if (-not @($result.actions).Count) { return 'Every configured MCP server can run on this host; nothing to repair.' }
    return ((@($result.actions) | ForEach-Object { $_.action + ' ' + $_.name + ' - ' + $_.reason }) -join "`n")
}

function Invoke-McpRestartTool {
    param($A, $Job, $ArgsObj, $S)
    $agent = $(if ($S) { $S.Agent } else { $A })
    Restart-Mcp $agent
    $audit = Get-McpAudit -Agent $agent
    $rows = @($audit.servers | ForEach-Object {
        $_.name + ': ' + $(if ($_.connected) { 'up, ' + $_.tools + ' tool(s)' } else { 'not running' }) + $(if ($_.error) { ' - ' + $_.error } else { '' })
    })
    if (-not $rows.Count) { return 'No MCP servers are configured.' }
    return ($rows -join "`n")
}

Export-ModuleMember -Function @(
    'Get-McpTools', 'Invoke-ModuleRoute',
    'Get-McpAudit', 'Test-McpCommandShape', 'Save-McpChecked', 'Repair-Mcp',
    'Get-McpPresets',
    'Format-McpAudit', 'Read-McpState', 'Write-McpState', 'Set-McpStateEntry',
    'Invoke-McpAuditTool', 'Invoke-McpSaveTool', 'Invoke-McpRepairTool', 'Invoke-McpRestartTool'
)

