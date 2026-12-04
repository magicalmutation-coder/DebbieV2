# features.psm1
#
# Auto-detected feature modules.
#
# A module is a folder under modules\ with these files:
#   module.json  - name, label, description, version, enabledByDefault,
#                  toolsFunction (optional), routes (bool), pane (optional)
#   module.psm1  - exported functions (optional: a page-only app needs none)
#   <name>.html  - optional page, served at /<name>; "pane": true embeds it
#
# The dashboard scans the folder on every settings read, so dropping a folder
# in is all it takes to make a feature appear. Enable state is stored in
# settings (modules.<name>) and defaults to the manifest, which means a new
# module can ship off and be turned on from the Settings tab - never by editing
# a config file.
#
# A module may contribute:
#   * agent tools        - toolsFunction returns the same shape plugins use
#   * HTTP routes        - Invoke-ModuleRoute returns $true when it handled one
#   * nothing at all     - a card in the UI can call its routes directly

function Get-FeaturesRoot {
    param([string]$Root = $PSScriptRoot)
    return (Join-Path $Root 'modules')
}

function Write-FeatureLog {
    # Failures here are otherwise invisible: the server's stdout goes nowhere
    # useful and a swallowed route error looks exactly like a missing module.
    # Rotates like every other log - see logs.psm1.
    param([string]$Message)

    try {
        $dir = Join-Path $PSScriptRoot 'jobs'
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $line = ('{0}  {1}' -f (Get-Date).ToString('s'), $Message)
        if (-not (Get-Command Write-RotatingLog -CommandType Function -ErrorAction SilentlyContinue)) {
            Import-Module (Join-Path $PSScriptRoot 'logs.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue
        }
        Write-RotatingLog -Path (Join-Path $dir 'feature.log') -Text $line -MaxBytes 2MB -Keep 3
    } catch { }
}

function Get-FeatureManifests {
    param([string]$Root = $PSScriptRoot)

    $dir = Get-FeaturesRoot $Root
    if (-not (Test-Path -LiteralPath $dir)) { return @() }

    $out = @()
    foreach ($folder in @(Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
        $manifestPath = Join-Path $folder.FullName 'module.json'
        # Each module is its own .psm1 named after the folder. All of them being
        # "module.psm1" would give every one the same module name, and
        # Import-Module -Force would silently replace the previous feature.
        $modulePath = Join-Path $folder.FullName ($folder.Name + '.psm1')
        if (-not (Test-Path -LiteralPath $modulePath)) { $modulePath = Join-Path $folder.FullName 'module.psm1' }
        if (-not (Test-Path -LiteralPath $manifestPath)) { continue }
        try {
            $m = Get-Content -LiteralPath $manifestPath -Raw -ErrorAction Stop | ConvertFrom-Json
        } catch { continue }
        if (-not $m.name) { $m = [pscustomobject]@{ name = $folder.Name } }

        $out += [pscustomobject]@{
            name             = ([string]$m.name).ToLowerInvariant()
            label            = $(if ($m.label) { [string]$m.label } else { [string]$m.name })
            description      = [string]$m.description
            version          = [string]$m.version
            enabledByDefault = [bool]$m.enabledByDefault
            toolsFunction    = [string]$m.toolsFunction
            routes           = [bool]$m.routes
            # A page is optional; "pane": true asks the dashboard to embed that
            # page as a tab instead of opening it in its own window. icon names a
            # <symbol> in ui.html when the module has one of its own; without it
            # the tab gets the generic apps glyph.
            pane             = [bool]$m.pane
            icon             = [string]$m.icon
            symbol           = [string]$m.symbol
            # "tabLabel": "Files" names the top-level tab differently from the
            # app (the tile and the store keep the app label). "tabQuery" is
            # appended to the page URL for that tab only, e.g. view=files&embed=1,
            # so the same app can open on a particular view in the bar.
            tabLabel         = [string]$m.tabLabel
            tabQuery         = [string]$m.tabQuery
            # "tabGroup": "comms" puts the pane under the Comms menu instead of a
            # top-level button. The page still needs "pane": true.
            tabGroup         = [string]$m.tabGroup
            category         = [string]$m.category
            # "settings": true means the app belongs in the Settings tab (rendered as
            # one section there) rather than on the main bar.
            settings         = [bool]$m.settings
            # settingsSection: which Settings section to sit in. "Me and security" means
            # the app's page is appended to that section instead of making its own.
            settingsSection  = [string]$m.settingsSection
            # "runtime": "python" means the folder is an app this dashboard runs
            # as a child process rather than a .psm1 it imports (python-apps.psm1).
            # "entry" is the script, "health" the path that proves it is up, and
            # "args" anything it needs on its command line.
            runtime          = [string]$m.runtime
            entry            = $(if ($m.entry) { [string]$m.entry } else { 'app.py' })
            health           = [string]$m.health
            args             = [object[]]@($m.args)
            # A python app answers GET /tools; this says whether its tools may be
            # collected. A compare copy ("add beside, then swap") must say false, or
            # it would register a second set of the same tool names.
            tools            = [bool]$m.tools
            # The name the app's own /api/health reports, when it differs from the
            # folder name - a compare copy (daybook-py) says "daybook" here.
            appName          = [string]$m.appName
            # A module that owns a child process (the TLS proxy) can ask to be
            # started at boot with "startFunction": a function in its own module.
            startFunction    = [string]$m.startFunction
            # A module that owns state outside its folder - a routine in
            # schedules.json, a sidecar, a bot's defaults - declares
            # "syncFunction". It runs at boot and after a settings save, so an
            # interval changed in Settings takes effect without a restart and a
            # fresh install creates what it needs. Must be idempotent.
            syncFunction     = [string]$m.syncFunction
            # The app's own bot and its one-line "use me for", so the agent's
            # prompt can name the app instead of only its tools. Both are
            # optional; a page-only app can still be listed without them.
            bot              = $m.bot
            guidance         = [string]$m.guidance
            # Help an app owns: steps, fixes, shortcuts and slash commands, rendered on
            # the Help tab under the app's own label and gone when the app is disabled
            # or removed. See docs/ADDING_APPS.md.
            help             = $m.help
            folder           = $folder.FullName
            modulePath       = $modulePath
            hasModule        = (Test-Path -LiteralPath $modulePath)
        }
    }
    return @($out)
}

function Get-FeatureEnabled {
    param($S, $Manifest)

    if ($S -and $S.Modules -and $S.Modules.ContainsKey($Manifest.name)) {
        return [bool]$S.Modules[$Manifest.name]
    }
    return [bool]$Manifest.enabledByDefault
}

function Activate-FeatureApp {
    # Installing the folder is not the same as using it. The manifests are read
    # from disk, so the app appears in Apps and its bot appears in the roster at
    # once - but its module is not imported, so its tools do not exist until the
    # next settings save, toggle or restart. This closes that window: import the
    # code now and run every syncFunction so a routine the app owns is created
    # immediately. Follows the manifest's enabledByDefault; a shipped-off app
    # stays off.
    param($S)

    if (-not $S) { return $false }
    try { [void](Import-EnabledFeatures $S) } catch { }
    try { [void](Invoke-FeatureSync $S) } catch { }
    return $true
}

function Set-AppOwnedRoutines {
    # An app cannot reconcile its own routine once its module has been unloaded, so
    # a feature toggle off switches off the routines it owns ("from": "<app>").
    # Turning it back on calls Invoke-FeatureSync, which restores them from the
    # app's own setting. Plain file I/O for the same reason Sync-InvestSetup uses
    # it: this runs in a handler runspace and must not depend on core helpers.
    param($S, [string]$Name, [bool]$Enabled)

    if (-not $S -or -not $Name) { return 0 }
    $root = ''
    try { $root = [string]$S.Agent.Root } catch { }
    if (-not $root) { try { $root = [string]$S.Root } catch { } }
    if (-not $root) { return 0 }
    $path = Join-Path $root 'schedules.json'
    if (-not (Test-Path -LiteralPath $path)) { return 0 }
    $doc = $null
    try { $doc = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json } catch { return 0 }
    if (-not $doc -or -not $doc.schedules) { return 0 }

    $changed = 0
    $kept = @()
    foreach ($e in @($doc.schedules)) {
        if ($e -and ([string]$e.from -eq $Name) -and ([bool]$e.enabled -ne $Enabled)) {
            $e | Add-Member -NotePropertyName enabled -NotePropertyValue $Enabled -Force
            $changed++
        }
        $kept += $e
    }
    if (-not $changed) { return 0 }
    $comment = ''
    try { $comment = [string]$doc._comment } catch { }
    if (-not $comment) { $comment = 'Runs started automatically on a timer.' }
    try {
        $out = [pscustomobject]@{ _comment = $comment; schedules = [object[]]$kept }
        [System.IO.File]::WriteAllText($path, ($out | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
        return $changed
    } catch { return 0 }
}

function Set-FeatureEnabled {
    param($S, [string]$Name, [bool]$On)

    if (-not $S) { throw 'state is required' }
    if (-not $S.Modules) { $S.Modules = @{} }
    $key = $Name.ToLowerInvariant()
    $S.Modules[$key] = $On
    [void](Import-EnabledFeatures $S)
    if (-not $On) { try { [void](Set-AppOwnedRoutines -S $S -Name $key -Enabled $false) } catch { } }
    try { [void](Invoke-FeatureSync $S) } catch { }
    return $true
}

function Invoke-FeatureSync {
    # "syncFunction" in a manifest: the app reconciles the state it owns outside
    # its folder - a routine in schedules.json, a sidecar file, a bot default.
    # Called at boot, after a settings save and after a feature toggle, so a new
    # install creates what it needs and an interval changed in Settings takes
    # effect without a restart. Contract: idempotent and cheap when nothing has
    # changed, because it runs far more often than a startFunction.
    param($S)

    if (-not $S) { return @() }
    $done = @()
    foreach ($fm in @(Get-FeatureManifests)) {
        if (-not $fm.syncFunction) { continue }
        try { if (-not (Get-FeatureEnabled $S $fm)) { continue } } catch { continue }
        $fmod = Get-Module -Name $fm.name -ErrorAction SilentlyContinue | Select-Object -Last 1
        if (-not $fmod) { continue }
        try {
            & $fmod { param($state, $fn) & (Get-Command $fn -ErrorAction Stop) $state } $S $fm.syncFunction | Out-Null
            $done += $fm.name
        } catch {
            # A silent catch would hide the one clue that an app did not sync.
            try { Write-FeatureLog ($fm.name + ' sync: ' + $_.Exception.Message) } catch { }
        }
    }
    return @($done)
}

function Get-FeatureView {
    # What the Settings tab shows. `loaded` is the truth about whether the
    # module's code is in the process, not just whether the box is ticked.
    param($S)

    $out = @()
    foreach ($m in (Get-FeatureManifests)) {
        $enabled = Get-FeatureEnabled $S $m
        $loaded = $false
        $error_ = ''
        if ($S -and $S.FeatureLoaded -and $S.FeatureLoaded.ContainsKey($m.name)) {
            $loaded = [bool]$S.FeatureLoaded[$m.name]
        }
        # A page-only app (a folder with module.json and <name>.html, no code)
        # is a feature too: there is nothing to import, so a missing .psm1 is
        # only an error when the manifest promised tools or routes.
        if ($enabled -and -not $m.hasModule -and ($m.toolsFunction -or $m.routes)) { $error_ = 'module .psm1 is missing' }

        $toolCount = 0
        if ($S -and $S.Agent -and $S.Agent.FeatureTools) {
            $toolCount = @($S.Agent.FeatureTools | Where-Object { $_.module -eq $m.name }).Count
        }

        $out += [pscustomobject]@{
            name        = $m.name
            label       = $m.label
            description = $m.description
            version     = $m.version
            enabled     = $enabled
            loaded      = $loaded
            tools       = $toolCount
            pane        = [bool]$m.pane
            icon        = [string]$m.icon
            symbol      = [string]$m.symbol
            tabLabel    = [string]$m.tabLabel
            tabQuery    = [string]$m.tabQuery
            tabGroup    = [string]$m.tabGroup
            category    = [string]$m.category
            # "settings": true puts the app's page inside the Settings tab instead of
            # the main bar - the dashboard renders one section per such app, so a
            # feature that is configuration (the primary user) lives where people
            # look for configuration and never adds a tab of its own.
            settings    = [bool]$m.settings
            settingsSection = [string]$m.settingsSection
            # The absolute folder lets a caller (the app menu, App Creator)
            # name the real files to a chat instead of guessing a path relative
            # to the agent's workspace.
            folder      = [string]$m.folder
            # A page-only app has no .psm1; "not loaded" would then describe it
            # wrongly, both in Settings and on its Apps tile.
            code        = [bool]$m.hasModule
            # A python app's "code" is its folder, not an imported module: the
            # Settings page needs to offer Install/Start instead of a toggle that
            # only changes a flag.
            runtime     = [string]$m.runtime
            entry       = [string]$m.entry
            error       = $error_
        }
    }
    return @($out)
}

function Import-EnabledFeatures {
    # Import the code for every enabled module, then rebuild the tool list the
    # agent sees. Safe to call repeatedly: Import-Module -Force, tools rebuilt
    # from scratch.
    param($S, [string]$Root = $PSScriptRoot)

    $tools = @()
    if ($S -and -not $S.FeatureLoaded) { $S.FeatureLoaded = @{} }
    foreach ($m in (Get-FeatureManifests $Root)) {
        if ($S) { $S.FeatureLoaded[$m.name] = $false }
        if (-not (Get-FeatureEnabled $S $m)) { continue }
        if (-not $m.hasModule) { continue }
        try {
            Import-Module $m.modulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
            $mod = Get-Module -Name $m.name -ErrorAction SilentlyContinue | Select-Object -Last 1
            if ($S) { $S.FeatureLoaded[$m.name] = [bool]$mod }
        } catch {
            if ($S -and $S.Agent) { $S.Agent.LastError = "feature $($m.name): $($_.Exception.Message)" }
            continue
        }
        if (-not $mod) {
            if ($S -and $S.Agent) { $S.Agent.LastError = "feature $($m.name): imported but Get-Module could not see it" }
            continue
        }

        if ($m.toolsFunction) {
            try {
                # Run the tools function INSIDE the module's own session state.
                # Importing a module does not put its functions in this scope, and
                # a module-qualified name does not resolve across session states.
                $defs = & $mod { param($fn) & (Get-Command $fn -CommandType Function -ErrorAction Stop) } $m.toolsFunction
                foreach ($t in @($defs)) {
                    if (-not $t -or -not $t.name) { continue }
                    $tools += [pscustomobject]@{
                        name        = $t.name
                        policy      = $(if ($t.policy) { $t.policy } else { 'ask' })
                        description = [string]$t.description
                        parameters  = $t.parameters
                        # Plain name: job runspaces import the module themselves
                        # (Initialize-FeatureModules), so it resolves there.
                        handler     = [string]$t.handler
                        plugin      = ('module:' + $m.name)
                        module      = $m.name
                    }
                }
            } catch {
                if ($S -and $S.Agent) { $S.Agent.LastError = "feature $($m.name) tools: $($_.Exception.Message)" }
            }
        }
    }

    # A python app owns its tools over HTTP (GET /tools, POST /tool) instead of a
    # toolsFunction - papy\docs\CONTRACT.md. Same descriptor shape, so nothing
    # downstream needs to know: handler stays empty and pythonApp names the app for
    # the dispatcher. Skipped entirely when python-apps.psm1 cannot be loaded, so a
    # broken optional module cannot take the feature list with it.
    try {
        $pyPath = Join-Path $Root 'python-apps.psm1'
        if (Test-Path -LiteralPath $pyPath) {
            if (-not (Get-Command Get-PyAppTools -ErrorAction SilentlyContinue)) {
                Import-Module $pyPath -Force -DisableNameChecking -WarningAction SilentlyContinue
            }
            $pyTools = @(Get-PyAppTools $S)
            $tools += $pyTools
            # Worth a line: a ported app that is not up contributes nothing, and a
            # list that doubles means two copies of it are being scanned. Both look
            # like "the tool disappeared" from the outside.
            if ($pyTools.Count) {
                try { Write-FeatureLog ('python tools: ' + $pyTools.Count + ' -> ' + (($pyTools | ForEach-Object { $_.name }) -join ', ')) } catch { }
            }
        }
    } catch {
        if ($S -and $S.Agent) { $S.Agent.LastError = 'python app tools: ' + $_.Exception.Message }
    }

    if ($S -and $S.Agent) {
        $S.Agent.FeatureTools = [object[]]$tools
        # A job runs in its own runspace, which has its own module table, so it
        # needs the paths to re-import for itself.
        $S.Agent.FeatureModulePaths = [object[]]@(
            foreach ($m in (Get-FeatureManifests $Root)) {
                if ($m.hasModule -and (Get-FeatureEnabled $S $m)) { $m.modulePath }
            }
        )
    }
    return $tools
}

function Invoke-FeatureRoutes {
    # Hand a request to each enabled module that declared routes. The first one
    # to answer owns the response. A throwing module is logged, not fatal: one
    # broken feature must not take the dashboard down.
    param($S, $Ctx, [string]$Path, [string]$Method, $Body = $null)

    foreach ($m in (Get-FeatureManifests)) {
        if (-not $m.routes) { continue }
        # A Python app (runtime=python) serves its routes from its own process
        # through /api/py/<name>/; it has no .psm1 to import, so trying would log
        # "is enabled but not loaded" on every route call and hide real failures.
        if ([string]$m.runtime -eq 'python' -or -not $m.hasModule) { continue }
        if (-not (Get-FeatureEnabled $S $m)) { continue }
        $mod = Get-Module -Name $m.name -ErrorAction SilentlyContinue | Select-Object -Last 1
        if (-not $mod) {
            # Each runspace in the pool has its own module table, and the router
            # does not necessarily run in the one that imported features at
            # startup. Import here, on first use in this runspace.
            try {
                Import-Module $m.modulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
                $mod = Get-Module -Name $m.name -ErrorAction SilentlyContinue | Select-Object -Last 1
            } catch {
                Write-FeatureLog ("import $($m.name) for route ${Path} failed: " + $_.Exception.Message)
            }
        }
        if (-not $mod) { Write-FeatureLog "route ${Path}: module $($m.name) is enabled but not loaded"; continue }
        try {
            # Invoke inside the module so its own helpers and state are in scope.
            $handled = & $mod {
                param($State, $Context, $PathText, $MethodText, $BodyObj)
                if (-not (Get-Command Invoke-ModuleRoute -CommandType Function -ErrorAction SilentlyContinue)) { return $false }
                return [bool](Invoke-ModuleRoute -S $State -Ctx $Context -Path $PathText -Method $MethodText -Body $BodyObj)
            } $S $Ctx $Path $Method $Body
            if ($handled) { return $true }
        } catch {
            Write-FeatureLog ("route $Path in $($m.name) failed: " + $_.Exception.Message)
        }
    }
    return $false
}

function Get-AppContextText {
    # What the main agent needs to know about the apps that are installed. A tool
    # list says how to call one thing; it does not say that Home exists or that
    # Dawn is where a port scan belongs. Generated from the manifests, so a store
    # install is visible without editing a prompt by hand.
    param($S, [int]$MaxApps = 16, [int]$MaxChars = 180)

    # A compact catalogue for a slow card or a small window. The page path and the
    # category are for a human reading a menu, and 180 characters of prose per app
    # is about a quarter of the whole system prompt. What the agent acts on - which
    # bot, which tools, the one line saying when to use it - stays in both modes.
    $compact = $false
    try { if ([string]$S.Agent.Settings.Config['agent.promptDetail'] -eq 'compact') { $compact = $true } } catch { }
    if ($compact -and $MaxChars -gt 90) { $MaxChars = 90 }

    $tools = @{}
    if ($S -and $S.Agent -and $S.Agent.FeatureTools) {
        foreach ($ft in @($S.Agent.FeatureTools)) {
            $mod = [string]$ft.module
            if (-not $mod) { continue }
            if (-not $tools.ContainsKey($mod)) { $tools[$mod] = @() }
            $tools[$mod] += [string]$ft.name
        }
    }

    $top = @()
    $pageOnly = @()
    foreach ($m in (Get-FeatureManifests)) {
        if (-not (Get-FeatureEnabled $S $m)) { continue }
        $label = [string]$m.label
        if (-not $label) { $label = [string]$m.name }
        $botSlug = ''
        try { if ($m.bot -and $m.bot.slug) { $botSlug = [string]$m.bot.slug } } catch { }
        $names = @()
        if ($tools.ContainsKey($m.name)) { $names = @($tools[$m.name] | Where-Object { $_ }) }
        $guide = [string]$m.guidance
        if ($guide.Length -gt 160) { $guide = $guide.Substring(0, 160).TrimEnd() + '...' }

        # A page nobody can call is the least useful line here. Rank by what the
        # agent can actually do with the app - ask its bot, call its tools, or at
        # least open its page - so a later alphabet does not bury the useful ones.
        if (-not $botSlug -and -not $names.Count -and -not $guide) { $pageOnly += $label; continue }

        $desc = ([string]$m.description).Trim()
        if ($desc.Length -gt $MaxChars) { $desc = $desc.Substring(0, $MaxChars).TrimEnd() + '...' }
        $page = $(if ([string]$m.runtime -eq 'python') { '/api/py/' + $m.name + '/' } else { '/' + $m.name })
        $category = $(if ($m.category) { [string]$m.category } else { 'app' })
        if ($compact) {
            $line = '- ' + $label + ' (' + $m.name + '): ' + $desc
        } else {
            $line = '- ' + $label + ' (' + $m.name + ') [' + $category + '; page ' + $page + ']: ' + $desc
        }
        if ($botSlug) { $line += '  Bot: ' + $botSlug + '.' }
        if ($names.Count) { $line += '  Tools: ' + ($names -join ', ') + '.' }
        if ($guide) { $line += '  Use for: ' + $guide }
        $tier = $(if ($botSlug) { 0 } elseif ($names.Count) { 1 } else { 2 })
        $top += [pscustomobject]@{ label = $label; name = [string]$m.name; tier = $tier; line = $line }
    }

    # The cap is for tokens, but it used to cut the list alphabetically: Trading,
    # Tuya, Weather and anything late in the alphabet were missing entirely, so the
    # agent did not know the app existed. Detail the first MaxApps and *name* the
    # rest - presence is cheap, detail is not.
    $sorted = @($top | Sort-Object @{ Expression = 'tier' }, @{ Expression = 'name' })
    $lines = @()
    $shown = @($sorted | Select-Object -First $MaxApps)
    foreach ($t in $shown) { $lines += $t.line }
    $hidden = @($sorted | Select-Object -Skip $MaxApps)
    $withCode = @($hidden | Where-Object { $_.tier -lt 2 } | ForEach-Object { $_.label })
    if ($withCode.Count) { $lines += ('- also installed, with tools or a bot: ' + ($withCode -join ', ') + '.') }
    # A guidance-only app that fell past the cap goes in the page-only line too;
    # otherwise "name the rest" would still omit exactly the apps it promised.
    $pageOnly += @($hidden | Where-Object { $_.tier -eq 2 } | ForEach-Object { $_.label })
    if ($pageOnly.Count) { $lines += ('- also installed, page only: ' + (($pageOnly | Select-Object -Unique) -join ', ') + '.') }
    if (-not $lines.Count) { return '' }
    return ("INSTALLED APPS (already available here; use their tools or ask their bot before improvising):`n" + ($lines -join "`n"))
}

Export-ModuleMember -Function @(
    'Get-FeaturesRoot', 'Get-FeatureManifests', 'Get-FeatureEnabled', 'Set-FeatureEnabled',
    'Get-FeatureView', 'Import-EnabledFeatures', 'Invoke-FeatureRoutes', 'Get-AppContextText',
    'Invoke-FeatureSync', 'Activate-FeatureApp'
)
