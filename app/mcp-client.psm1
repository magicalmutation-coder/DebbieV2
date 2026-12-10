# mcp-client.psm1
# Minimal MCP stdio client: one long-lived child process per server, JSON-RPC
# over newline-delimited stdin/stdout, tools exposed to the agent.
#
# Deliberate limits: no sampling, no roots, no server->client requests. We send
# initialize + notifications/initialized, list tools, and call them. Anything
# else the server sends is ignored, and a timeout kills the process rather than
# leaving a half-read stream that would desynchronise every later call.

$script:MCP_PROTOCOL = '2024-11-05'
$script:MCP_START_TIMEOUT = 20
$script:MCP_CALL_TIMEOUT = 25

function Get-McpConfigPath {
    param([string]$Root)
    # A caller that has no root (a status call before the agent state is fully
    # built, or a module imported without one) must get an empty path rather than
    # Join-Path's "cannot bind argument to parameter 'Path' because it is null".
    $r = ([string]$Root).Trim()
    if (-not $r) { $r = [string]$script:AppRoot }
    if (-not $r) { return '' }
    return (Join-Path $r 'mcp.json')
}

function ConvertFrom-OpenCodeMcp {
    # Read the opencode.json / opencode.jsonc mcp block so the agent can use the
    # servers already installed on this machine instead of a second config.
    param([string]$ConfigPath)

    $out = @()
    if (-not (Test-Path -LiteralPath $ConfigPath)) { return $out }
    $text = Get-Content -LiteralPath $ConfigPath -Raw -ErrorAction SilentlyContinue
    if (-not $text) { return $out }
    $text = [regex]::Replace($text, '(?m)^\s*//.*$', '')

    $cfg = $null
    try { $cfg = $text | ConvertFrom-Json } catch { return $out }
    if (-not $cfg -or -not $cfg.mcp) { return $out }

    foreach ($prop in $cfg.mcp.PSObject.Properties) {
        $v = $prop.Value
        if (-not $v -or $v.type -ne 'local') { continue }
        $cmd = $v.command
        if (-not $cmd) { continue }
        $cmd = @($cmd)
        $envs = @{}
        if ($v.environment) {
            foreach ($e in $v.environment.PSObject.Properties) { $envs[$e.Name] = [string]$e.Value }
        }
        $out += [pscustomobject]@{
            name    = [string]$prop.Name
            command = [string]$cmd[0]
            args    = @($cmd | Select-Object -Skip 1)
            env     = $envs
            enabled = if ($null -ne $v.enabled) { [bool]$v.enabled } else { $false }
        }
    }
    return $out
}

function Get-McpServers {
    param([string]$Root)

    $path = Get-McpConfigPath $Root
    if (-not $path) { return @() }
    if (Test-Path -LiteralPath $path) {
        try {
            $cfg = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            $list = @()
            foreach ($s in (Get-ArrayValue $cfg.servers)) {
                if (-not $s.name -or -not $s.command) { continue }
                $envs = @{}
                if ($s.env) { foreach ($e in $s.env.PSObject.Properties) { $envs[$e.Name] = [string]$e.Value } }
                $list += [pscustomobject]@{
                    name    = [string]$s.name
                    command = [string]$s.command
                    args    = (Get-ArrayValue $s.args)
                    env     = $envs
                    enabled = [bool]$s.enabled
                }
            }
            return $list
        } catch { return @() }
    }

    # No mcp.json: fall back to whatever opencode already has installed. On Linux
    # there is no USERPROFILE - Join-Path with it throws "cannot bind argument to
    # parameter 'Path' because it is null", which is how a fresh container's agent
    # page became a 500 (the MCP status only reads this when nothing has started).
    $home_ = [string]$env:USERPROFILE
    if (-not $home_) { $home_ = [string]$env:HOME }
    if (-not $home_) { return @() }
    $oc = Join-Path $home_ '.config/opencode/opencode.jsonc'
    if (-not (Test-Path -LiteralPath $oc)) { $oc = Join-Path $home_ '.config/opencode/opencode.json' }
    return (ConvertFrom-OpenCodeMcp $oc)
}

function Get-ArrayValue {
    param($Value)
    if ($null -eq $Value) { return ,([object[]]@()) }
    return ,([object[]]@($Value))
}

function Start-McpServer {
    param($Def)

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    # MCP servers installed via a nodeenv are .cmd shims, which CreateProcess
    # cannot execute directly - they have to go through cmd /c.
    $argList = @()
    foreach ($a in (Get-ArrayValue $Def.args)) {
        # An empty string here is never meaningful and some CLIs treat it as a
        # positional argument - which is exactly how context7 failed.
        if ($null -ne $a -and ([string]$a) -ne '') { $argList += [string]$a }
    }

    if ($Def.command -match '\.(cmd|bat)$') {
        $comspec = $env:ComSpec
        if (-not $comspec) { $comspec = 'cmd.exe' }
        $psi.FileName = $comspec
        $psi.ArgumentList.Add('/c')
        $psi.ArgumentList.Add([string]$Def.command)
        foreach ($a in $argList) { $psi.ArgumentList.Add($a) }
    } else {
        $psi.FileName = [string]$Def.command
        foreach ($a in $argList) { $psi.ArgumentList.Add($a) }
    }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    if ($Def.env) {
        foreach ($k in $Def.env.Keys) {
            $v = [string]$Def.env[$k]
            if (-not $v) { continue }
            # {file:C:/path/to/token} is the convention the operator's opencode
            # config already uses. Expanding it here means the token stays in one
            # file instead of being copied into mcp.json; an unreadable file is
            # skipped rather than passing the literal placeholder as a bearer
            # token, which only ever looks like an authentication failure.
            if ($v -match '^\{file:(.+)\}$') {
                $ref = $Matches[1].Trim()
                $text = ''
                try {
                    if (Test-Path -LiteralPath $ref) {
                        $text = (Get-Content -LiteralPath $ref -Raw -ErrorAction Stop).Trim()
                    }
                } catch { }
                if (-not $text) { continue }
                $v = $text
            }
            $psi.Environment[$k] = $v
        }
    }

    $proc = $null
    try { $proc = [System.Diagnostics.Process]::Start($psi) } catch {
        return [pscustomobject]@{ name = $Def.name; ok = $false; error = $_.Exception.Message; proc = $null }
    }

    $conn = [pscustomobject]@{
        name    = $Def.name
        proc    = $proc
        seq     = 0
        ok      = $true
        error   = ''
        tools   = @()
        lock    = New-Object System.Object
        stderr  = $null
        errText = ''
    }

    # Drain stderr in the background. Without this a chatty server fills the
    # pipe buffer, blocks on write, and never answers tools/call - which looks
    # exactly like a hung tool for 120 seconds.
    try { $conn.stderr = $proc.StandardError.ReadToEndAsync() } catch { }

    return $conn
}

function Write-McpLine {
    param($Conn, $Object)
    $line = ConvertTo-Json -InputObject $Object -Depth 20 -Compress
    $Conn.proc.StandardInput.WriteLine($line)
    $Conn.proc.StandardInput.Flush()
}

function Get-McpExitMessage {
    # "mcp 'github' exited" is true and useless. The server's own last words are
    # on stderr, which is already being drained into a task - include the tail so
    # the answer to "why?" is in the dashboard instead of in a manual run.
    param($Conn, [string]$What)

    $msg = "mcp '$($Conn.name)' $What"
    $code = $null
    try { if ($Conn.proc -and $Conn.proc.HasExited) { $code = $Conn.proc.ExitCode } } catch { }
    if ($null -ne $code) { $msg += " (exit code $code)" }
    $tail = ''
    try {
        # The stderr drain is async; give it a moment to finish, or the message
        # arrives with no words from the server at all.
        if ($Conn.stderr) { [void]$Conn.stderr.Wait(700) }
        if ($Conn.stderr -and $Conn.stderr.IsCompleted) {
            $tail = (([string]$Conn.stderr.Result) -replace '\s+', ' ').Trim()
        }
    } catch { }
    if ($tail) {
        if ($tail.Length -gt 400) { $tail = $tail.Substring($tail.Length - 400) }
        $msg += ': ' + $tail
    }
    return $msg
}

function Send-McpRpc {
    param($Conn, [string]$Method, $Params, [int]$TimeoutSec = 30, [switch]$Notification)

    if (-not $Conn -or -not $Conn.proc -or $Conn.proc.HasExited) { throw "mcp '$($Conn.name)' is not running" }

    [System.Threading.Monitor]::Enter($Conn.lock)
    try {
        $Conn.seq++
        $id = $Conn.seq
        $msg = [ordered]@{ jsonrpc = '2.0'; method = $Method }
        if (-not $Notification) { $msg.id = $id }
        if ($null -ne $Params) { $msg.params = $Params }
        Write-McpLine $Conn $msg
        if ($Notification) { return $null }

        $deadline = (Get-Date).AddSeconds($TimeoutSec)
        while ((Get-Date) -lt $deadline) {
            if ($Conn.proc.HasExited) { throw (Get-McpExitMessage $Conn 'exited') }
            $task = $Conn.proc.StandardOutput.ReadLineAsync()
            while (-not $task.Wait(200)) {
                if ((Get-Date) -gt $deadline) { throw "mcp '$($Conn.name)' timed out on $Method" }
                if ($Conn.proc.HasExited) { throw (Get-McpExitMessage $Conn ('exited during ' + $Method)) }
            }
            $text = $task.Result
            if ($null -eq $text) { throw (Get-McpExitMessage $Conn 'closed its output') }
            if (-not $text.Trim()) { continue }

            $obj = $null
            try { $obj = $text | ConvertFrom-Json } catch { continue }
            if ($null -eq $obj) { continue }

            # Notifications and server->client requests are not ours; ignore.
            if ($null -eq $obj.id) { continue }
            if ([int]$obj.id -ne $id) { continue }

            if ($obj.error) { throw ('mcp error: ' + $obj.error.message) }
            return $obj.result
        }
        throw "mcp '$($Conn.name)' timed out on $Method"
    } catch {
        # Do not leave a half-read stream behind: a desynchronised connection
        # would mis-attribute every later response.
        try { if ($Conn.proc -and -not $Conn.proc.HasExited) { $Conn.proc.Kill($true) } } catch { }
        $Conn.ok = $false
        $Conn.error = $_.Exception.Message
        throw
    } finally {
        [System.Threading.Monitor]::Exit($Conn.lock)
    }
}

function Initialize-McpConnection {
    param($Conn)

    $init = Send-McpRpc $Conn 'initialize' ([ordered]@{
        protocolVersion = $script:MCP_PROTOCOL
        capabilities    = [ordered]@{}
        clientInfo      = [ordered]@{ name = 'poweragent'; version = '1.0' }
    }) $script:MCP_START_TIMEOUT

    Send-McpRpc $Conn 'notifications/initialized' $null -TimeoutSec 10 -Notification | Out-Null

    $list = Send-McpRpc $Conn 'tools/list' ([ordered]@{}) 30
    $tools = @()
    foreach ($t in (Get-ArrayValue $list.tools)) {
        if (-not $t.name) { continue }
        $tools += [pscustomobject]@{
            server      = $Conn.name
            name        = [string]$t.name
            description = [string]$t.description
            inputSchema = $t.inputSchema
        }
    }
    $Conn.tools = $tools
    return $tools
}

function Stop-McpConnections {
    param($Mcp)

    if (-not $Mcp) { return }
    foreach ($k in @($Mcp.conns.Keys)) {
        $c = $Mcp.conns[$k]
        try { if ($c.proc -and -not $c.proc.HasExited) { $c.proc.Kill($true) } } catch { }
    }
    $Mcp.conns = @{}
    $Mcp.tools = @()
    $Mcp.ready = $false
}

function Initialize-Mcp {
    # Idempotent: starts every enabled server once per monitor process and
    # caches its tool list. A server that fails to start contributes no tools
    # and does not stop the others.
    param($A)

    if (-not $A) { return }
    if (-not $A.Mcp) {
        $A.Mcp = @{
            lock    = New-Object System.Object
            conns   = @{}
            tools   = @()
            ready   = $false
            defs    = @(Get-McpServers $A.Root)
            errors  = @()
            started = 0.0
        }
    }
    $mcp = $A.Mcp
    if ($mcp.ready) { return }

    [System.Threading.Monitor]::Enter($mcp.lock)
    try {
        if ($mcp.ready) { return }
        $mcp.errors = @()
        $mcp.started = (Get-Date).ToString('s')

        foreach ($def in (Get-ArrayValue $mcp.defs)) {
            if (-not $def.enabled) { continue }
            $conn = $null
            try {
                $conn = Start-McpServer $def
                if (-not $conn -or -not $conn.proc) {
                    $mcp.errors += [pscustomobject]@{ server = $def.name; error = $(if ($conn) { $conn.error } else { 'could not start' }) }
                    continue
                }
                $tools = Initialize-McpConnection $conn
                $mcp.conns[$def.name] = $conn
                $mcp.tools += $tools
            } catch {
                $mcp.errors += [pscustomobject]@{ server = $def.name; error = $_.Exception.Message }
                if ($conn) { try { if ($conn.proc -and -not $conn.proc.HasExited) { $conn.proc.Kill($true) } } catch { } }
            }
        }
        $mcp.ready = $true
    } finally {
        [System.Threading.Monitor]::Exit($mcp.lock)
    }
}

function Get-McpToolName {
    # OpenAI function names are limited to [a-zA-Z0-9_-], so the server and tool
    # are folded into one flat, reversible-enough name.
    param([string]$Server, [string]$Tool)
    $s = ($Server -replace '[^a-zA-Z0-9_]', '_')
    $t = ($Tool -replace '[^a-zA-Z0-9_]', '_')
    $name = "mcp__${s}__${t}"
    if ($name.Length -gt 64) { $name = $name.Substring(0, 64) }
    return $name
}

function Get-McpToolDefinitions {
    param($A)

    $out = @()
    if (-not $A -or -not $A.Mcp) { return $out }
    foreach ($t in (Get-ArrayValue $A.Mcp.tools)) {
        $schema = $t.inputSchema
        if (-not $schema) { $schema = [pscustomobject]@{ type = 'object'; properties = [pscustomobject]@{} } }
        $out += [pscustomobject]@{
            name        = (Get-McpToolName $t.server $t.name)
            policy      = 'ask'
            description = ("[$($t.server)] " + $t.description)
            parameters  = $schema
            mcpServer   = $t.server
            mcpTool     = $t.name
        }
    }
    return $out
}

function Invoke-McpTool {
    param($A, [string]$Server, [string]$Tool, $ArgsObj)

    if (-not $A -or -not $A.Mcp) { return 'mcp is not initialised' }
    Initialize-Mcp $A

    $conn = $A.Mcp.conns[$Server]
    if (-not $conn -or -not $conn.proc -or $conn.proc.HasExited) {
        # A server that died should be brought back rather than poisoning the
        # rest of the run.
        $def = $null
        foreach ($d in (Get-ArrayValue $A.Mcp.defs)) { if ($d.name -eq $Server) { $def = $d; break } }
        if (-not $def) { return "mcp server '$Server' is not configured" }
        try {
            $conn = Start-McpServer $def
            $tools = Initialize-McpConnection $conn
            $A.Mcp.conns[$Server] = $conn
            $kept = @()
            foreach ($t in (Get-ArrayValue $A.Mcp.tools)) { if ($t.server -ne $Server) { $kept += $t } }
            $A.Mcp.tools = @($kept + $tools)
        } catch {
            return ("mcp server '$Server' could not start: " + $_.Exception.Message)
        }
    }

    $arguments = [ordered]@{}
    if ($ArgsObj) {
        foreach ($p in $ArgsObj.PSObject.Properties) { $arguments[$p.Name] = $p.Value }
    }

    try {
        $result = Send-McpRpc $conn 'tools/call' ([ordered]@{
            name      = $Tool
            arguments = $arguments
        }) $script:MCP_CALL_TIMEOUT
    } catch {
        return ('mcp call failed: ' + $_.Exception.Message)
    }

    # MCP returns content parts; text is what matters for a model turn.
    $text = ''
    foreach ($part in (Get-ArrayValue $result.content)) {
        if ($part.type -eq 'text' -and $part.text) { $text += [string]$part.text + "`n" }
        elseif ($part.type) { $text += "[$($part.type) content]`n" }
    }
    if (-not $text) {
        try { $text = ConvertTo-Json -InputObject $result -Depth 8 -Compress } catch { $text = '(no content)' }
    }
    return $text.Trim()
}

function Import-OpenCodeMcp {
    # Merge the servers OpenCode already has installed into mcp.json. Existing
    # entries win, so a hand-tuned command or env block is never clobbered.
    param([string]$Root)

    $home_ = [string]$env:USERPROFILE
    if (-not $home_) { $home_ = [string]$env:HOME }
    if (-not $home_) { return [pscustomobject]@{ added = @(); skipped = @(); error = 'no home directory' } }
    $configPath = Join-Path $home_ '.config/opencode/opencode.jsonc'
    if (-not (Test-Path -LiteralPath $configPath)) {
        $configPath = Join-Path $home_ '.config/opencode/opencode.json'
    }
    if (-not (Test-Path -LiteralPath $configPath)) {
        return [pscustomobject]@{ added = @(); skipped = @(); error = 'no opencode config found' }
    }

    $imported = @(ConvertFrom-OpenCodeMcp $configPath)
    if (-not $imported) {
        return [pscustomobject]@{ added = @(); skipped = @(); error = 'no local mcp servers in the opencode config' }
    }

    $existing = @(Get-McpServers $Root)
    $byName = @{}
    foreach ($s in $existing) { $byName[$s.name] = $s }

    $added = @()
    $skipped = @()
    foreach ($s in $imported) {
        if ($byName.ContainsKey($s.name)) { $skipped += $s.name; continue }
        $existing += [pscustomobject]@{
            name    = $s.name
            command = $s.command
            args    = (Get-ArrayValue $s.args)
            env     = $s.env
            enabled = $false      # imported dormant: keys and side effects need a look first
        }
        $added += $s.name
    }

    if ($added.Count -gt 0) { [void](Save-McpServers -Root $Root -Servers $existing) }
    return [pscustomobject]@{ added = $added; skipped = $skipped; error = '' }
}

function Get-McpStatus {
    param($A)

    if (-not $A) {
        return [pscustomobject]@{
            ready = $false; started = ''; configPath = ''
            servers = @(); tools = 0; errors = @()
        }
    }

    # A fresh install can reach this before Root is set; never Join-Path a null.
    $root = ([string]$A.Root).Trim()
    if (-not $root) { $root = [string]$script:AppRoot }
    $configPath = Get-McpConfigPath $root
    $ready = $false
    $started = ''
    $errors = @()
    $toolCount = 0
    $conns = @{}
    $defs = @()

    if ($A.Mcp) {
        $defs = Get-ArrayValue $A.Mcp.defs
        $conns = $A.Mcp.conns
        $errors = Get-ArrayValue $A.Mcp.errors
        $ready = [bool]$A.Mcp.ready
        $started = $A.Mcp.started
        $toolCount = @($A.Mcp.tools).Count
    } else {
        # Nothing started yet: read the file so the editor can show the servers
        # before anything has been launched.
        $defs = @(Get-McpServers $root)
    }

    $servers = @()
    foreach ($def in $defs) {
        $conn = $conns[$def.name]
        $err = ''
        foreach ($e in $errors) { if ($e.server -eq $def.name) { $err = [string]$e.error; break } }
        $servers += [pscustomobject]@{
            name      = $def.name
            enabled   = [bool]$def.enabled
            connected = [bool]$conn
            command   = [string]$def.command
            args      = [object[]](Get-ArrayValue $def.args)
            tools     = $(if ($conn) { @($conn.tools).Count } else { 0 })
            error     = $err
        }
    }

    return [pscustomobject]@{
        ready      = $ready
        started    = $started
        configPath = $configPath
        servers    = [object[]]$servers
        tools      = $toolCount
        errors     = [object[]]$errors
    }
}

function Save-McpServers {
    # Writes mcp.json from a list of server records. Used by the editor.
    param([string]$Root, $Servers)

    $path = Join-Path $Root 'mcp.json'
    $out = @()

    foreach ($s in (Get-ArrayValue $Servers)) {
        if (-not $s -or -not $s.name -or -not $s.command) { continue }

        $argList = @()
        foreach ($a in (Get-ArrayValue $s.args)) {
            if ($null -ne $a -and ([string]$a) -ne '') { $argList += [string]$a }
        }

        $envs = [ordered]@{}
        if ($s.env) {
            # Get-McpServers hands back a hashtable; a manifest or a tool call can
            # hand back a PSCustomObject. Iterating a hashtable's PSObject.Properties
            # yields its *metadata* (IsReadOnly, Keys, Values ...) and writing that
            # back destroyed every server's environment - including the tokens -
            # the first time the MCP editor saved (fixed 2026-11-22).
            $pairs = @()
            if ($s.env -is [System.Collections.IDictionary]) {
                foreach ($k in $s.env.Keys) { $pairs += [pscustomobject]@{ Name = [string]$k; Value = $s.env[$k] } }
            } else {
                foreach ($p in $s.env.PSObject.Properties) { $pairs += [pscustomobject]@{ Name = [string]$p.Name; Value = $p.Value } }
            }
            foreach ($e in $pairs) {
                if ($null -ne $e.Value -and ([string]$e.Value) -ne '') { $envs[$e.Name] = [string]$e.Value }
            }
        }

        $out += [ordered]@{
            name    = [string]$s.name
            command = [string]$s.command
            args    = $argList
            env     = $envs
            enabled = [bool]$s.enabled
        }
    }

    $doc = [ordered]@{
        _comment = 'MCP servers the agent may use. Each enabled entry is a child process that stays resident.'
        servers  = $out
    }

    ConvertTo-Json -InputObject $doc -Depth 8 |
        Set-Content -LiteralPath $path -Encoding utf8 -ErrorAction Stop
    return $path
}

function Set-McpServerEntry {
    # Adds or replaces one server by name, leaving the rest untouched.
    param([string]$Root, $Entry)

    if (-not $Entry -or -not $Entry.name -or -not $Entry.command) {
        throw 'name and command are required'
    }

    $servers = @(Get-McpServers $Root)
    $kept = @()
    foreach ($s in $servers) {
        if ($s.name -ne $Entry.name) { $kept += $s }
    }
    $kept += [pscustomobject]@{
        name    = [string]$Entry.name
        command = [string]$Entry.command
        args    = (Get-ArrayValue $Entry.args)
        env     = $Entry.env
        enabled = $(if ($null -ne $Entry.enabled) { [bool]$Entry.enabled } else { $true })
    }
    return (Save-McpServers -Root $Root -Servers $kept)
}

function Remove-McpServerEntry {
    param([string]$Root, [string]$Name)

    $servers = @(Get-McpServers $Root)
    $kept = @()
    foreach ($s in $servers) { if ($s.name -ne $Name) { $kept += $s } }
    return (Save-McpServers -Root $Root -Servers $kept)
}

function Restart-Mcp {
    # Reload mcp.json and reconnect everything. Used after editing the config.
    param($A)

    if (-not $A) { return }
    if (-not $A.Mcp) { Initialize-Mcp $A; return }

    Stop-McpConnections $A.Mcp
    $A.Mcp.defs = @(Get-McpServers $A.Root)
    $A.Mcp.ready = $false
    $A.Mcp.errors = @()
    Initialize-Mcp $A
}

Export-ModuleMember -Function @(
    'Get-McpServers', 'Initialize-Mcp', 'Get-McpToolDefinitions',
    'Invoke-McpTool', 'Get-McpStatus', 'Stop-McpConnections',
    'Get-McpToolName', 'ConvertFrom-OpenCodeMcp', 'Import-OpenCodeMcp',
    'Save-McpServers', 'Set-McpServerEntry', 'Remove-McpServerEntry', 'Restart-Mcp'
)
