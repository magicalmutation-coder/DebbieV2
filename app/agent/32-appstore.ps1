# agent\32-appstore.ps1
#
# Tools that let the agent extend the app itself: add a feature app (a folder
# under modules\) and add or remove MCP servers (mcp.json). They wrap the same
# operations the Apps tab and Settings perform, so "add an app that shows the
# weather" is an instruction rather than a lesson in the folder layout.
#
# A feature app is deliberately cheap: module.json plus <name>.html is the whole
# contract (REFERENCE 1b, docs\ADDING_APPS.md). Nothing has to be restarted -
# features.psm1 rescans modules\ on every settings read - and nothing in ui.html
# is touched: the dashboard builds the tab from /api/apps.
#
# Dot-sourced into agent-core.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

function Get-AppStoreTools {
    @(
        [pscustomobject]@{
            name        = 'app_list'
            policy      = 'allow'
            description = 'List the feature apps installed under modules\: name, label, whether it has a page, whether it is a dashboard pane, whether it has code (a .psm1), and whether it ships enabled. Use it before app_create and to answer "what apps do I have".'
            parameters  = @{ type = 'object'; properties = @{}; required = @() }
        }
        [pscustomobject]@{
            name        = 'app_create'
            policy      = 'ask'
            description = 'Create a feature app as a folder under modules\<name>\ with module.json and <name>.html, served at /<name>. pane=true also puts it in the dashboard as a tab. page= supplies the whole HTML; without it a working starter page is written. The app appears without a restart and is enabled by default. Ask the operator what it should show before creating it; it never overwrites an existing folder.'
            parameters  = @{
                type = 'object'
                properties = @{
                    name        = @{ type = 'string'; description = 'Folder and URL name: lowercase letters, digits and hyphens, e.g. "garden-log"' }
                    label       = @{ type = 'string'; description = 'Title shown on the tile, the tab and the page' }
                    description = @{ type = 'string'; description = 'One or two sentences: what the app is for' }
                    pane        = @{ type = 'boolean'; description = 'true embeds the page as a tab inside the dashboard; false (default) opens it in its own window' }
                    page        = @{ type = 'string'; description = 'Optional complete HTML document. Omit for a starter page that already renders.' }
                    icon        = @{ type = 'string'; description = 'One emoji for the Apps tile, e.g. a calculator, a leaf, a wrench. Optional.' }
                    symbol      = @{ type = 'string'; description = 'Optional tab glyph name from the dashboard set: agent, apps, editor, help, lab, library, links, mail, monitor, settings.' }
                }
                required = @('name', 'label')
            }
        }
        [pscustomobject]@{
            name        = 'app_remove'
            policy      = 'ask'
            description = 'Remove a feature app: moves modules\<name>\ to workspace\.trash\ and its tile, tab, page, routes and tools go with it. It is recoverable from the trash. Never removes appcreator.'
            parameters  = @{
                type = 'object'
                properties = @{ name = @{ type = 'string'; description = 'The app folder name, as listed by app_list' } }
                required = @('name')
            }
        }
        [pscustomobject]@{
            name        = 'app_import'
            policy      = 'ask'
            description = 'Install a feature app from a folder or .zip package the operator points at. The package is a module folder: module.json plus <name>.html and any code. It is copied into modules\<name>\ and appears without a restart. Refuses to replace an existing app unless force is true.'
            parameters  = @{
                type = 'object'
                properties = @{
                    path  = @{ type = 'string'; description = 'Absolute path to the app folder or .zip' }
                    force = @{ type = 'boolean'; description = 'Replace an existing app of the same name (default false)' }
                }
                required = @('path')
            }
        }
        [pscustomobject]@{
            name        = 'app_export'
            policy      = 'ask'
            description = 'Strip an installed app out as a .zip package (module.json + page + code) so it can be carried to another machine. Returns the zip path.'
            parameters  = @{
                type = 'object'
                properties = @{
                    name   = @{ type = 'string'; description = 'The app folder name, as listed by app_list' }
                    outDir = @{ type = 'string'; description = 'Folder for the zip; defaults to dist\' }
                }
                required = @('name')
            }
        }
        [pscustomobject]@{
            name        = 'app_scaffold'
            policy      = 'allow'
            description = 'Write a starter app package under workspace\apps-build\<name>\ (module.json, <name>.html and a README) that is NOT installed yet. Edit those files (they are in your workspace), then install with app_import. This is how you build an app outside modules\ first, or hand the folder to another agent.'
            parameters  = @{
                type = 'object'
                properties = @{
                    name        = @{ type = 'string'; description = 'Folder and URL name: lowercase letters, digits and hyphens' }
                    label       = @{ type = 'string'; description = 'Title shown on the tile, the tab and the page' }
                    description = @{ type = 'string'; description = 'One or two sentences: what the app is for' }
                    pane        = @{ type = 'boolean'; description = 'true (default) embeds it as a dashboard tab; false opens it in its own window' }
                }
                required = @('name', 'label')
            }
        }
        [pscustomobject]@{
            name        = 'mcp_list'
            policy      = 'allow'
            description = 'List the MCP servers in mcp.json with whether each is enabled and connected, its command, and how many tools it advertises. The config path is included.'
            parameters  = @{ type = 'object'; properties = @{}; required = @() }
        }
        [pscustomobject]@{
            name        = 'mcp_save'
            policy      = 'ask'
            description = 'Add or replace one MCP server in mcp.json and reconnect everything. Arguments are the command and its arguments exactly as you would run the server by hand; env holds any tokens it needs. An existing server with the same name is replaced, the others are untouched.'
            parameters  = @{
                type = 'object'
                properties = @{
                    name    = @{ type = 'string'; description = 'Short unique name, e.g. "github"' }
                    command = @{ type = 'string'; description = 'Executable: npx, node, python, an absolute .exe path' }
                    args    = @{ type = 'array'; items = @{ type = 'string' }; description = 'Arguments, one per entry' }
                    env     = @{ type = 'object'; description = 'Environment variables for the server, e.g. a token' }
                    enabled = @{ type = 'boolean'; description = 'Default true; false keeps the entry but does not start it' }
                }
                required = @('name', 'command')
            }
        }
        [pscustomobject]@{
            name        = 'mcp_remove'
            policy      = 'ask'
            description = 'Remove one MCP server from mcp.json and reconnect everything. Its tools disappear from the next turn. The other servers are untouched.'
            parameters  = @{
                type = 'object'
                properties = @{ name = @{ type = 'string'; description = 'The server name as listed by mcp_list' } }
                required = @('name')
            }
        }
    )
}

function Invoke-AppListTool {
    param($A)

    $rows = @(Get-FeatureAppRows $A.Root)
    if (-not $rows.Count) { return 'no feature apps under modules\' }
    $lines = foreach ($r in $rows) {
        ('{0} | {1} | page={2} pane={3} code={4} routes={5} enabledByDefault={6}' -f
            $r.name, $r.label,
            $(if ($r.page) { 'yes' } else { 'no' }),
            $(if ($r.pane) { 'yes (dashboard tab)' } else { 'no' }),
            $(if ($r.code) { 'yes' } else { 'no' }),
            $(if ($r.routes) { 'yes' } else { 'no' }),
            $(if ($r.enabled) { 'yes' } else { 'no' }))
    }
    return ("{0} app(s) under modules\:`n" -f $rows.Count) + ($lines -join "`n")
}

function Invoke-AppCreateTool {
    param($A, $Job, $ArgsObj)

    $name = ([string]$ArgsObj.name).Trim().ToLowerInvariant()
    $label = ([string]$ArgsObj.label).Trim()
    $description = [string]$ArgsObj.description
    $pane = $false
    if ($null -ne $ArgsObj.pane) { $pane = [bool]$ArgsObj.pane }
    $page = [string]$ArgsObj.page
    $icon = ([string]$ArgsObj.icon).Trim()
    $symbol = ([string]$ArgsObj.symbol).Trim()

    if (-not $name) { return 'name is required' }
    try {
        $app = New-FeatureApp -Root $A.Root -Name $name -Label $label -Description $description `
            -Icon $icon -Symbol $symbol -Pane $pane -Page $page
    } catch {
        return $_.Exception.Message
    }

    $report = @(
        ("created modules\{0}\ : {1}" -f $app.name, $app.label)
        ("page      modules\{0}\{0}.html  ->  {1}" -f $app.name, $app.url)
        ("pane      " + $(if ($app.pane) { 'yes - it becomes a dashboard tab on the next page load' } else { 'no - the page opens in its own window from the Apps tab' }))
        ("icon      " + $(if ($app.icon) { $app.icon } else { 'default for its kind' }) + $(if ($app.symbol) { ' / tab symbol ' + $app.symbol } else { '' }))
        "manifest  enabled by default; the toggle is Settings > Features"
        "checked   the folder is scanned on every settings read, so no restart is needed"
        "next      write the real page, or add modules\$($app.name)\$($app.name).psm1 with an Invoke-ModuleRoute for /api/modules/$($app.name)/* and a toolsFunction for agent tools (docs\ADDING_APPS.md)"
    )
    return ($report -join "`n")
}

function Invoke-AppRemoveTool {
    param($A, $Job, $ArgsObj)

    $name = ([string]$ArgsObj.name).Trim().ToLowerInvariant()
    if (-not $name) { return 'name is required' }
    try {
        $gone = Remove-FeatureApp -Root $A.Root -Name $name -State $A.Settings
    } catch {
        return $_.Exception.Message
    }
    return ("removed modules\{0}\ -> {1}" -f $gone.name, $gone.trash) + "`n" +
        'its tile, tab, page, routes and tools are gone; restore the folder from the trash to bring it back'
}

function Invoke-AppImportTool {
    param($A, $ArgsObj)

    $path = ([string]$ArgsObj.path).Trim()
    if (-not $path) { return 'path is required (an app folder or .zip)' }
    $force = [bool]$ArgsObj.force
    try {
        $app = Import-FeatureAppPackage -Root $A.Root -Path $path -Force:$force
    } catch {
        return $_.Exception.Message
    }
    return ("installed app '{0}' from {1}`npage  {2}`nurl   {3}`nthe folder is scanned on every settings read, so no restart is needed" -f `
        $app.name, $path, $app.page, $app.url)
}

function Invoke-AppScaffoldTool {
    param($A, $ArgsObj)

    $name = ([string]$ArgsObj.name).Trim()
    if (-not $name) { return 'name is required' }
    $label = ''
    if ($ArgsObj -and $ArgsObj.label) { $label = [string]$ArgsObj.label }
    $desc = ''
    if ($ArgsObj -and $ArgsObj.description) { $desc = [string]$ArgsObj.description }
    $pane = $true
    if ($ArgsObj -and $null -ne $ArgsObj.pane) { $pane = [bool]$ArgsObj.pane }
    try {
        $app = New-FeatureAppScaffold -Root $A.Root -Name $name -Label $label -Description $desc -Pane $pane
    } catch {
        return $_.Exception.Message
    }
    return ("scaffolded a package at {0}`n  module.json  {1}`n  page        {2}`nedit it, then install it with app_import {{ path: `"{0}`" }}" -f `
        $app.folder, $app.manifest, $app.page)
}

function Invoke-AppExportTool {
    param($A, $ArgsObj)

    $name = ([string]$ArgsObj.name).Trim().ToLowerInvariant()
    if (-not $name) { return 'name is required' }
    $out = ''
    if ($ArgsObj -and $ArgsObj.outDir) { $out = [string]$ArgsObj.outDir }
    try {
        $pkg = Export-FeatureAppPackage -Root $A.Root -Name $name -OutDir $out
    } catch {
        return $_.Exception.Message
    }
    return ("packaged '{0}' -> {1} ({2} bytes)`ncarry that zip to another machine and install it with app_import" -f $pkg.name, $pkg.zip, $pkg.bytes)
}

function Invoke-McpListTool {
    param($A)

    $defs = @(Get-McpServers $A.Root)
    $status = Get-McpStatus $A
    $byName = @{}
    foreach ($s in @($status.servers)) { if ($s.name) { $byName[[string]$s.name] = $s } }
    # mcp-client's Get-McpConfigPath is private; the path is one Join-Path away.
    $configPath = Join-Path $A.Root 'mcp.json'
    if (-not $defs.Count) { return ("no MCP servers in " + $configPath) }
    $lines = foreach ($d in $defs) {
        $st = $byName[[string]$d.name]
        ('{0} | enabled={1} connected={2} tools={3} | {4} {5}' -f
            $d.name,
            $(if ($d.enabled) { 'yes' } else { 'no' }),
            $(if ($st -and $st.connected) { 'yes' } else { 'no' }),
            $(if ($st) { [int]$st.tools } else { 0 }),
            $d.command,
            ((@($d.args)) -join ' '))
    }
    return ("config    " + $configPath + "`n" +
            ("{0} server(s):" -f $defs.Count) + "`n" + ($lines -join "`n"))
}

function Invoke-McpSaveTool {
    param($A, $ArgsObj)

    $name = ([string]$ArgsObj.name).Trim()
    $command = ([string]$ArgsObj.command).Trim()
    if (-not $name) { return 'name is required' }
    if (-not $command) { return 'command is required - the executable that speaks MCP over stdio' }
    if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,39}$') {
        return "name '$name' is not usable: letters, digits, dot, underscore and hyphen, up to 40 characters"
    }

    # mcp-client's Get-ArrayValue is not exported, and this file is a sibling
    # module scope. Copying args the same way it does is two lines.
    # NOT `$a`: variable names are case-insensitive, so `$a` would be the `$A`
    # parameter and the first argument would overwrite the agent state.
    $argList = @()
    foreach ($argItem in @($ArgsObj.args)) {
        if ($null -ne $argItem -and ([string]$argItem) -ne '') { $argList += [string]$argItem }
    }
    $entry = [pscustomobject]@{
        name    = $name
        command = $command
        args    = $argList
        env     = $ArgsObj.env
        enabled = $(if ($null -ne $ArgsObj.enabled) { [bool]$ArgsObj.enabled } else { $true })
    }
    try {
        $path = Set-McpServerEntry -Root $A.Root -Entry $entry
    } catch {
        return 'could not write mcp.json: ' + $_.Exception.Message
    }
    try { Restart-Mcp $A } catch { }

    $status = Get-McpStatus $A
    $st = @($status.servers | Where-Object { $_.name -eq $name }) | Select-Object -First 1
    return ("saved '{0}' to {1}" -f $name, $path) + "`n" + ("state: " +
        $(if ($st) { 'enabled=' + [bool]$st.enabled + ' connected=' + [bool]$st.connected + ' tools=' + [int]$st.tools } else { 'not in the status list yet' }) +
        $(if ($st -and $st.error) { ' error=' + $st.error } else { '' })) +
        "`nits tools are offered from the next turn (mcp__<server>__<tool>)"
}

function Invoke-McpRemoveTool {
    param($A, $ArgsObj)

    $name = ([string]$ArgsObj.name).Trim()
    if (-not $name) { return 'name is required' }
    $defs = @(Get-McpServers $A.Root)
    if (-not (@($defs | Where-Object { $_.name -eq $name }).Count)) {
        return "no MCP server called '$name'. Known: " + ((@($defs | ForEach-Object { $_.name })) -join ', ')
    }
    try {
        $path = Remove-McpServerEntry -Root $A.Root -Name $name
    } catch {
        return 'could not write mcp.json: ' + $_.Exception.Message
    }
    try { Restart-Mcp $A } catch { }
    return ("removed '{0}' from {1}" -f $name, $path) + "`nits tools are gone from the next turn"
}
