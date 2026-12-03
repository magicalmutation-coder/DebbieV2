# appstore.psm1
#
# The feature-app folder contract in one place: what an app folder looks like,
# how one is created from a name and a page, and how one is removed.
#
# Three callers need exactly this and none of them can see the others' scope:
#   * core\80-router.ps1        - the Apps registry and POST /api/apps/remove
#   * agent\32-appstore.ps1     - the app_create / app_list / app_remove tools
#   * modules\appcreator\       - the creator page's own routes
# so it is a module, like http.psm1, instead of three copies that drift.
#
# A feature app is modules\<name>\ with module.json and <name>.html. There is no
# registry to update: features.psm1 scans the folder, the page is served at
# /<name>, and "pane": true asks the dashboard to embed it as a tab.

$script:AppNamePattern = '^[a-z0-9][a-z0-9-]{1,39}$'

function New-FeatureApp {
    # Writes the folder. Refuses an existing one, validates the name, and makes
    # sure the page links the shared theme and knows when it is inside a pane.
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Name,
        [string]$Label = '',
        [string]$Description = '',
        [string]$Icon = '',
        [string]$Symbol = '',
        [bool]$Pane = $false,
        [string]$Page = ''
    )

    $name = $Name.Trim().ToLowerInvariant()
    if ($name -notmatch $script:AppNamePattern) {
        throw ("name '{0}' is not usable: 2-40 characters, lowercase letters, digits and hyphens, starting with a letter or digit" -f $name)
    }
    if (-not $Label) { $Label = $name }
    if ($Symbol -and $Symbol -notmatch '^[a-z0-9-]{1,24}$') { $Symbol = '' }

    $modules = Join-Path $Root 'modules'
    $folder = Join-Path $modules $name
    if (Test-Path -LiteralPath $folder) {
        throw ("modules\{0} already exists - pick another name, or edit that app instead of replacing it" -f $name)
    }

    if (-not $Page.Trim()) { $Page = Get-FeatureAppStarterPage -Name $name -Label $Label -Description $Description }

    # The model (or a hand-written page) does not always remember the two shared
    # files. Adding them is cheap and not doing it is a page that looks broken.
    if ($Page -notmatch '/assets/theme\.css') {
        $Page = [regex]::Replace($Page, '(?i)</head>', ('<link rel="stylesheet" href="/assets/theme.css">' + "`n" + '</head>'), 1)
    }
    if ($Page -notmatch '/assets/embed\.js') {
        $Page = [regex]::Replace($Page, '(?i)</head>', ('<script src="/assets/embed.js"></script>' + "`n" + '</head>'), 1)
    }
    # A model that returns "<html>" without a doctype puts the page in quirks
    # mode, where the theme's box model and heights go wrong. Every page this
    # writes is a standards-mode document, whatever the author remembered.
    if ($Page -notmatch '(?im)^\s*<!doctype') { $Page = "<!doctype html>`n" + $Page.TrimStart() }

    $manifest = [ordered]@{
        name             = $name
        label            = $Label
        description      = $Description
        version          = '1.0'
        enabledByDefault = $true
        routes           = $false
        pane             = [bool]$Pane
    }
    if ($Icon) { $manifest.icon = $Icon }
    if ($Symbol) { $manifest.symbol = $Symbol }

    $utf8 = New-Object System.Text.UTF8Encoding($false)
    New-Item -ItemType Directory -Path $folder -Force -ErrorAction Stop | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $folder 'module.json'), (ConvertTo-Json -InputObject $manifest -Depth 5), $utf8)
    $pagePath = Join-Path $folder ($name + '.html')
    [System.IO.File]::WriteAllText($pagePath, $Page, $utf8)

    return [pscustomobject]@{
        name     = $name
        label    = $Label
        icon     = $Icon
        symbol   = $Symbol
        pane     = [bool]$Pane
        folder   = $folder
        page     = $pagePath
        url      = '/' + $name
        bytes    = ([System.IO.FileInfo]$pagePath).Length
    }
}

function Get-FeatureAppStarterPage {
    # A page that already renders: theme, a heading, and a live status line read
    # from /api/apps, so the first version proves the plumbing before anyone
    # writes the real thing.
    param([string]$Name, [string]$Label, [string]$Description = '')

    $enc = [System.Net.WebUtility]
    $template = @'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>__LABEL__ - poweragent</title>
<link rel="stylesheet" href="/assets/theme.css">
<script src="/assets/embed.js"></script>
<style>
  main{max-width:860px;margin:0 auto;padding:26px 22px}
  h1{font:600 20px var(--sans);margin:0 0 6px}
  .lede{color:var(--dim);margin:0 0 20px;line-height:1.6}
  .card{background:var(--panel);border:1px solid var(--line);border-radius:12px;padding:18px;line-height:1.6}
  code{font:12px var(--mono);color:#a5f3fc}
</style>
</head>
<body>
<main>
  <h1>__LABEL__</h1>
  <p class="lede">__DESCRIPTION__</p>
  <div class="card">
    <p>This page is served at <code>/__NAME__</code> and lives in
       <code>modules\__NAME__\__NAME__.html</code>. Replace this markup with the app,
       or add <code>__NAME__.psm1</code> for routes and agent tools
       (docs\ADDING_APPS.md).</p>
    <p>app status: <code id="status">checking...</code></p>
  </div>
</main>
<script>
fetch("/api/apps", { cache: "no-store" }).then(function (r) { return r.json(); }).then(function (r) {
  var me = (r.apps || []).filter(function (a) { return a.name === "module:__NAME__"; })[0];
  document.getElementById("status").textContent = me ? me.status : "not in the app list yet";
}).catch(function () { document.getElementById("status").textContent = "could not read /api/apps"; });
</script>
</body>
</html>
'@
    return $template.Replace('__NAME__', $Name).Replace('__LABEL__', $enc::HtmlEncode($Label)).Replace('__DESCRIPTION__', $enc::HtmlEncode($Description))
}

function Get-FeatureAppRows {
    # One row per modules\<name>\ folder, read from its manifest. The Apps tab
    # (/api/apps) also knows about panes, bridges and external programs, which
    # are core concepts; this is the module folder view.
    param([string]$Root)

    $dir = Join-Path $Root 'modules'
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    $rows = @()
    foreach ($folder in @(Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
        $manifestPath = Join-Path $folder.FullName 'module.json'
        if (-not (Test-Path -LiteralPath $manifestPath)) { continue }
        $m = $null
        try { $m = Get-Content -LiteralPath $manifestPath -Raw -ErrorAction Stop | ConvertFrom-Json } catch { continue }
        $name = $folder.Name.ToLowerInvariant()
        $rows += [pscustomobject]@{
            name    = $name
            label   = $(if ($m.label) { [string]$m.label } else { $name })
            page    = (Test-Path -LiteralPath (Join-Path $folder.FullName ($name + '.html')))
            pane    = [bool]$m.pane
            code    = ((Test-Path -LiteralPath (Join-Path $folder.FullName ($name + '.psm1'))) -or (Test-Path -LiteralPath (Join-Path $folder.FullName 'module.psm1')))
            enabled = [bool]$m.enabledByDefault
            icon    = [string]$m.icon
            symbol  = [string]$m.symbol
            tools   = [string]$m.toolsFunction
            routes  = [bool]$m.routes
        }
    }
    return @($rows)
}

function Remove-AppOwnedRoutines {
    # What an app created outside its folder must not outlive it. The routine
    # carries "from": "<app>"; once modules\<app> is in the trash its syncFunction
    # can never run again, so the entry is removed here with plain file I/O - no
    # module has to be loadable. A routine the operator wrote by hand has no
    # "from" and is never touched.
    param([string]$Root, [string]$Name)

    if (-not $Root -or -not $Name) { return 0 }
    $path = Join-Path $Root 'schedules.json'
    if (-not (Test-Path -LiteralPath $path)) { return 0 }
    $doc = $null
    try { $doc = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json } catch { return 0 }
    if (-not $doc -or -not $doc.schedules) { return 0 }
    $before = @($doc.schedules).Count
    $kept = @($doc.schedules | Where-Object { $_ -and ([string]$_.from -ne $Name) })
    $removed = $before - $kept.Count
    if ($removed -le 0) { return 0 }
    $comment = ''
    try { $comment = [string]$doc._comment } catch { }
    if (-not $comment) { $comment = 'Runs started automatically on a timer.' }
    try {
        $out = [pscustomobject]@{ _comment = $comment; schedules = [object[]]$kept }
        [System.IO.File]::WriteAllText($path, ($out | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
    } catch { return 0 }
    return $removed
}

function Get-AppRemovedFile {
    # Removals are permanent across rebuilds: feature apps live in /data/modules
    # (entrypoint.sh seeds them from the image once), and this file is what stops
    # the entrypoint restoring a name the operator deleted. An install clears it.
    param([string]$Root)
    $p = [string]$env:PA_APPS_REMOVED
    if ($p) { return $p }
    return (Join-Path (Join-Path $Root 'data') 'apps-removed.txt')
}

function Set-AppRemovedMark {
    param([string]$Root, [string]$Name, [bool]$Removed = $true)
    $file = Get-AppRemovedFile $Root
    try {
        $names = @()
        if (Test-Path -LiteralPath $file) {
            $names = @(Get-Content -LiteralPath $file -ErrorAction SilentlyContinue |
                Where-Object { $_.Trim() } | ForEach-Object { $_.Trim() })
        }
        $names = @($names | Where-Object { $_ -ne $Name })
        if ($Removed) { $names += $Name }
        $dir = Split-Path -Parent $file
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [System.IO.File]::WriteAllLines($file, [string[]]$names, (New-Object System.Text.UTF8Encoding($false)))
        return $true
    } catch { return $false }
}

function Remove-FeatureApp {
    # Moves the folder to the trash the rest of the app uses, never deletes in
    # place. Refuses a name that could climb out and refuses to remove the app
    # doing the removing.
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Name,
        [string]$TrashRoot = '',
        # Passed on to a manifest's removeFunction. A pack whose product is a
        # settings entry (personalities) cannot clean up without it.
        $State = $null
    )

    $name = $Name.Trim().ToLowerInvariant()
    if ($name -notmatch $script:AppNamePattern) {
        throw ("name '{0}' is not a usable app name" -f $name)
    }
    if ($name -eq 'appcreator') {
        throw 'appcreator is removing itself - stop the app in Settings > Features instead'
    }
    $folder = Join-Path (Join-Path $Root 'modules') $name
    if (-not (Test-Path -LiteralPath $folder -PathType Container)) {
        throw ("no app called '{0}' under modules\" -f $name)
    }

    if (-not $TrashRoot) { $TrashRoot = Join-Path $Root 'workspace\.trash' }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $dest = Join-Path $TrashRoot ('appstore-' + $stamp)
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    $target = Join-Path $dest $name

    # An app folder cannot clean up what it does not own: the bundled game's
    # server is a child of the container, an avatar pack puts files in
    # assets/avatars, a personality pack merges into settings. So a manifest may
    # name a removeFunction, which this calls BEFORE the folder moves (the
    # function is still resolvable then). A hook that throws is reported, not
    # fatal - a half-removed app is worse than an untidy one.
    $hookNote = ''
    $hook = ''
    try {
        $manifest = Join-Path $folder 'module.json'
        if (Test-Path -LiteralPath $manifest) {
            $m = Get-Content -LiteralPath $manifest -Raw -ErrorAction Stop | ConvertFrom-Json
            $hook = [string]$m.removeFunction
        }
    } catch { }
    if ($hook) {
        try {
            # A feature module is imported under its folder name, so its functions
            # live in that module's scope, not in this one - Get-Command here finds
            # nothing. Ask the module itself, the same way features.psm1 runs a
            # syncFunction. If it was never loaded, import it from the folder
            # before the folder moves.
            $fmod = Get-Module -Name $name -ErrorAction SilentlyContinue | Select-Object -Last 1
            if (-not $fmod) {
                $candidate = Join-Path $folder ($name + '.psm1')
                if (-not (Test-Path -LiteralPath $candidate)) { $candidate = Join-Path $folder 'module.psm1' }
                if (Test-Path -LiteralPath $candidate) {
                    Import-Module $candidate -Force -DisableNameChecking -WarningAction SilentlyContinue
                    $fmod = Get-Module -Name $name -ErrorAction SilentlyContinue | Select-Object -Last 1
                }
            }
            if ($fmod) {
                $hookNote = [string](& $fmod { param($fn, $st) & (Get-Command $fn -CommandType Function -ErrorAction Stop) $st } $hook $State)
            }
            if (-not $hookNote) { $hookNote = $hook + ' ran' }
        } catch {
            $hookNote = $hook + ' failed: ' + $_.Exception.Message
        }
    }

    # An avatar pack copies its SVGs into assets/avatars when it installs, so
    # moving the folder alone leaves those files behind. Remove only the files
    # this app shipped, and only if no other installed app also ships that name -
    # two packs may share an avatar, and an uninstall must not take it from the
    # one that stays.
    try {
        $avSrc = Join-Path $folder 'avatars'
        if (Test-Path -LiteralPath $avSrc -PathType Container) {
            $avDest = Join-Path (Join-Path $Root 'assets') 'avatars'
            $mine = @(Get-ChildItem -LiteralPath $avSrc -Filter '*.svg' -File -ErrorAction SilentlyContinue |
                Select-Object -ExpandProperty Name)
            $others = @(Get-ChildItem -LiteralPath (Join-Path $Root 'modules') -Directory -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -ne $name } |
                ForEach-Object { Get-ChildItem -LiteralPath (Join-Path $_.FullName 'avatars') -Filter '*.svg' -File -ErrorAction SilentlyContinue } |
                Select-Object -ExpandProperty Name)
            $gone = 0
            foreach ($f in $mine) {
                if ($others -contains $f) { continue }
                $p = Join-Path $avDest $f
                if (Test-Path -LiteralPath $p) {
                    Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
                    $gone++
                }
            }
            if ($gone) {
                $note = 'removed ' + $gone + ' avatar file(s)'
                $hookNote = $(if ($hookNote) { $hookNote + '; ' + $note } else { $note })
            }
        }
    } catch { }

    Move-Item -LiteralPath $folder -Destination $target -Force -ErrorAction Stop

    # Remember the removal so a rebuild does not restore the app from the image.
    [void](Set-AppRemovedMark -Root $Root -Name $name -Removed $true)

    # The bot goes on the next roster read (agent\63-crew.ps1 removes a bot whose
    # "from" app folder is gone). A routine has no such sweep, so it is done here.
    $routines = 0
    try { $routines = Remove-AppOwnedRoutines -Root $Root -Name $name } catch { $routines = 0 }

    return [pscustomobject]@{
        name     = $name
        folder   = $folder
        trash    = $target
        routines = $routines
        hook     = $hookNote
        at       = (Get-Date).ToString('s')
    }
}

function Set-FeatureAppMenu {
    # Add an app to the dashboard's menu bar, take it out, or move it under one
    # of the menus. The only stored fact is the manifest: "pane": true makes the
    # dashboard build a tab (ui.html buildModuleTabs), and "tabGroup" puts that
    # tab under Apps or Comms instead of giving it one of its own. No restart is
    # needed - features.psm1 reads module.json on every settings read.
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Name,
        [bool]$Pane = $true,
        [string]$Group = ''
    )

    $name = ($Name.Trim().ToLowerInvariant() -replace '^module:', '')
    if ($name -notmatch $script:AppNamePattern) {
        throw ("name '{0}' is not a usable app name" -f $name)
    }
    $group = $Group.Trim().ToLowerInvariant()
    if (-not $Pane) { $group = '' }
    # A page can be filed under a built-in menu or under any menu the operator
    # made on the tab bar (data\menus.json), as "custom:<id>". The menus are read
    # here rather than hard-coded so a new menu is a home the moment it exists,
    # and a deleted one is refused instead of orphaning the app.
    $builtinGroups = @('chat', 'llm', 'apps', 'links', 'comms')
    if ($group -and $group -notin $builtinGroups) {
        $menuId = ''
        if ($group -like 'custom:*') { $menuId = ($group.Substring(7)).Trim() }
        $known = @()
        $menusPath = Join-Path (Join-Path $Root 'data') 'menus.json'
        if (Test-Path -LiteralPath $menusPath -PathType Leaf) {
            try {
                $docs = @(Get-Content -LiteralPath $menusPath -Raw -ErrorAction Stop | ConvertFrom-Json)
                $known = @($docs | ForEach-Object { [string]$_.id } | Where-Object { $_ })
            } catch { }
        }
        if (-not $menuId -or $known -notcontains $menuId) {
            $names = if ($known.Count) { ($known -join ', ') } else { 'none yet' }
            throw ("no menu called '{0}' - use {1}, a menu on the bar (custom:<id>: {2}), or an empty group for its own tab" -f $group, ($builtinGroups -join ', '), $names)
        }
        $group = 'custom:' + $menuId
    }

    $folder = Join-Path (Join-Path $Root 'modules') $name
    $manifest = Join-Path $folder 'module.json'
    if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) {
        throw ("no app called '{0}' under modules\" -f $name)
    }
    try {
        $m = Get-Content -LiteralPath $manifest -Raw -ErrorAction Stop | ConvertFrom-Json
    } catch {
        throw ("module.json for '{0}' is not valid JSON: {1}" -f $name, $_.Exception.Message)
    }
    if (-not $m.name) { $m | Add-Member -NotePropertyName name -NotePropertyValue $name -Force }
    $m | Add-Member -NotePropertyName pane -NotePropertyValue ([bool]$Pane) -Force
    if ($group) {
        $m | Add-Member -NotePropertyName tabGroup -NotePropertyValue $group -Force
    } elseif ($m.PSObject.Properties['tabGroup']) {
        $m.PSObject.Properties.Remove('tabGroup')
    }

    # Rewrite in place, UTF-8 without a BOM: ConvertFrom-Json/ConvertTo-Json is
    # the only safe editor for a manifest, and the app's own page may be served
    # from this folder while it happens. The write is a replace, so a reader
    # never sees half a file.
    $json = ($m | ConvertTo-Json -Depth 20) + [Environment]::NewLine
    $tmp = $manifest + '.tmp'
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $manifest -Force

    return [pscustomobject]@{
        name     = $name
        pane     = [bool]$Pane
        group    = $group
        manifest = $manifest
    }
}

function Set-FeatureAppCategory {
    # Put an app in a tidy-up category on the Apps page. The category is stored in
    # the manifest, so it travels with the app when it is exported. An empty
    # category removes the field and the app falls back to its kind.
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Name,
        [string]$Category = ''
    )

    $name = ($Name.Trim().ToLowerInvariant() -replace '^module:', '')
    if ($name -notmatch $script:AppNamePattern) { throw ("name '{0}' is not a usable app name" -f $name) }
    $cat = $Category.Trim()
    if ($cat.Length -gt 40 -or ($cat -and $cat -notmatch '^[A-Za-z0-9 &._-]+$')) {
        throw 'a category is up to 40 letters, digits, spaces, and . _ - &'
    }
    $folder = Join-Path (Join-Path $Root 'modules') $name
    $manifest = Join-Path $folder 'module.json'
    if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) { throw ("no app called '{0}' under modules\" -f $name) }
    try { $m = Get-Content -LiteralPath $manifest -Raw -ErrorAction Stop | ConvertFrom-Json } catch {
        throw ("module.json for '{0}' is not valid JSON: {1}" -f $name, $_.Exception.Message)
    }
    if (-not $m.name) { $m | Add-Member -NotePropertyName name -NotePropertyValue $name -Force }
    if ($cat) { $m | Add-Member -NotePropertyName category -NotePropertyValue $cat -Force }
    elseif ($m.PSObject.Properties['category']) { $m.PSObject.Properties.Remove('category') }
    $json = ($m | ConvertTo-Json -Depth 20) + [Environment]::NewLine
    $tmp = $manifest + '.tmp'
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $manifest -Force
    return [pscustomobject]@{ name = $name; category = $cat; manifest = $manifest }
}

function New-FeatureAppScaffold {
    # Write the *package* for an app outside modules\, where the agent can edit
    # it freely (it may write the workspace, not the app root). Import it with
    # Import-FeatureAppPackage when it is ready. This is the "build it elsewhere,
    # then bring it in" half: an external agent or the operator can work on this
    # folder, or hand you a zip of it.
    param(
        $Root,
        [Parameter(Mandatory)][string]$Name,
        [string]$Label = '',
        [string]$Description = '',
        [bool]$Pane = $true,
        [string]$Page = ''
    )

    $name = $Name.Trim().ToLowerInvariant()
    if ($name -notmatch $script:AppNamePattern) { throw ("name '{0}' is not usable: lowercase letters, digits and hyphens" -f $name) }
    if (-not $Label) { $Label = $name }
    if (-not $Page.Trim()) { $Page = Get-FeatureAppStarterPage -Name $name -Label $Label -Description $Description }
    if ($Page -notmatch '/assets/theme\.css') { $Page = [regex]::Replace($Page, '(?i)</head>', ('<link rel="stylesheet" href="/assets/theme.css">' + "`n" + '</head>'), 1) }
    if ($Page -notmatch '/assets/embed\.js') { $Page = [regex]::Replace($Page, '(?i)</head>', ('<script src="/assets/embed.js"></script>' + "`n" + '</head>'), 1) }
    if ($Page -notmatch '(?im)^\s*<!doctype') { $Page = "<!doctype html>`n" + $Page.TrimStart() }

    $buildDir = Join-Path (Join-Path $Root 'workspace') 'apps-build'
    $folder = Join-Path $buildDir $name
    if (Test-Path -LiteralPath $folder) { throw ("workspace\apps-build\{0} already exists - clear it or pick another name" -f $name) }
    New-Item -ItemType Directory -Path $folder -Force | Out-Null

    $manifest = [ordered]@{
        name             = $name
        label            = $Label
        description      = $Description
        version          = '1.0'
        enabledByDefault = $true
        pane             = $Pane
        routes           = $false
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText((Join-Path $folder 'module.json'), (ConvertTo-Json -InputObject $manifest -Depth 5), $utf8)
    [System.IO.File]::WriteAllText((Join-Path $folder ($name + '.html')), $Page, $utf8)
    [System.IO.File]::WriteAllText((Join-Path $folder 'README.md'), (Get-FeatureAppPackageReadme $name $Label), $utf8)

    return [pscustomobject]@{
        name   = $name
        folder = $folder
        page   = (Join-Path $folder ($name + '.html'))
        manifest = (Join-Path $folder 'module.json')
    }
}

function Get-FeatureAppPackageReadme {
    param([string]$Name, [string]$Label)
    $t = @'
# __LABEL__ (app package)

This folder is an app package for PowerAgent. Import it with:

    app_import { path: "<absolute path to this folder>" }
    (or Apps > import app, or POST /api/apps/import {"path":"..."})

## What is in it

- `module.json` - the manifest. `name` is the folder and URL (`/<name>`),
  `label` is the title, `pane: true` embeds the page as a dashboard tab,
  `routes: true` only if you also ship `<name>.psm1`.
- `__NAME__.html` - the page. It must start with `<!doctype html>` and link
  `/assets/theme.css` in <head>. `/assets/embed.js` hides the "back" link when
  the page is embedded as a pane.
- `<__NAME__>.psm1` (optional) - server code. Export `Invoke-ModuleRoute` for
  `/api/modules/__NAME__/*`, and optionally a `toolsFunction` for agent tools.

## Rules

- The page runs in the dashboard's origin and any `.psm1` runs server-side, so
  only import packages you trust.
- Do not overwrite an installed app unless you pass `force`.
- A page-only app needs no code; `module.json` + the HTML is enough.
'@
    return $t.Replace('__LABEL__', $Label).Replace('__NAME__', $Name)
}

function Export-FeatureAppPackage {
    # Strip an installed app out as a zip you can carry to another machine.
    # The package is the module folder as-is: module.json, the page and any code.
    param($Root, [string]$Name, [string]$OutDir = '')

    $name = ([string]$Name).Trim().ToLowerInvariant()
    if (-not $name -or $name -notmatch '^[a-z0-9][a-z0-9._-]{0,48}$') { throw 'invalid app name' }
    $folder = Join-Path (Join-Path $Root 'modules') $name
    if (-not (Test-Path -LiteralPath $folder)) { throw "no app called $name" }
    if (-not (Test-Path -LiteralPath (Join-Path $folder 'module.json'))) { throw "$name has no module.json" }
    if (-not $OutDir) { $OutDir = Join-Path $Root 'dist' }
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    $zip = Join-Path $OutDir ($name + '-app.zip')
    if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
    Compress-Archive -Path (Join-Path $folder '*') -DestinationPath $zip -Force
    return [pscustomobject]@{ name = $name; zip = $zip; bytes = (Get-Item -LiteralPath $zip).Length }
}

function Import-FeatureAppPackage {
    # Install an app from a folder or a .zip. The package must carry module.json
    # and the page named after it. Nothing is overwritten unless -Force.
    param($Root, [string]$Path, [switch]$Force)

    $src = ([string]$Path).Trim()
    if (-not $src) { throw 'a folder or .zip path is required' }
    if (-not (Test-Path -LiteralPath $src)) { throw "not found: $src" }

    $temp = ''
    try {
        $item = Get-Item -LiteralPath $src
        $stage = $src
        if ($item.PSIsContainer) {
            $stage = $item.FullName
        } else {
            if ([System.IO.Path]::GetExtension($src).ToLowerInvariant() -ne '.zip') { throw 'the package must be a folder or a .zip' }
            $temp = Join-Path ([System.IO.Path]::GetTempPath()) ('pa-app-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $temp -Force | Out-Null
            Expand-Archive -LiteralPath $src -DestinationPath $temp -Force
            $stage = $temp
        }

        # The manifest may be at the root or inside one folder (a zip of the app).
        $manifest = Join-Path $stage 'module.json'
        if (-not (Test-Path -LiteralPath $manifest)) {
            $sub = @(Get-ChildItem -LiteralPath $stage -Directory | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'module.json') })
            if ($sub.Count -eq 1) { $stage = $sub[0].FullName; $manifest = Join-Path $stage 'module.json' }
        }
        if (-not (Test-Path -LiteralPath $manifest)) { throw 'the package has no module.json' }

        $m = Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json
        $name = ([string]$m.name).Trim().ToLowerInvariant()
        if (-not $name) { $name = (Get-Item -LiteralPath $stage).Name.ToLowerInvariant() }
        if ($name -notmatch '^[a-z0-9][a-z0-9._-]{0,48}$') { throw 'the manifest name is not a safe folder name' }
        # A page is required only when the app has one to ship. Some apps are server
        # code and tools with no page (notes, rss, browser), and a Python app's page
        # is served by its own process through /api/py/<name>/, so "pane": true is
        # legitimate without a .html. A package with neither a page nor anything to
        # serve one is still refused - that was the shape of the bug that made about
        # twenty store packages uninstallable.
        $page = Join-Path $stage ($name + '.html')
        if (-not (Test-Path -LiteralPath $page)) {
            $anyHtml = @(Get-ChildItem -LiteralPath $stage -Filter '*.html' -File)
            if ($anyHtml.Count -eq 1) { $page = $anyHtml[0].FullName }
            elseif ($m.runtime -or [string]$m.toolsFunction -or $m.routes -eq $true -or $m.startFunction -or $m.avatars -eq $true) { $page = '' }
            elseif ($m.pane -eq $true) { throw "the package has no $name.html page" }
            else { throw "the package has no $name.html page and no server code (runtime, toolsFunction, routes, startFunction or avatars)" }
        }

        $modulesDir = Join-Path $Root 'modules'
        New-Item -ItemType Directory -Path $modulesDir -Force | Out-Null
        $dest = Join-Path $modulesDir $name
        if ((Test-Path -LiteralPath $dest) -and -not $Force) { throw "an app called $name already exists (pass force to replace it)" }
        if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }

        Copy-Item -LiteralPath $stage -Destination $dest -Recurse -Force
        # An avatar pack carries an avatars\ folder; those files belong in
        # assets\avatars\ so /api/agent/avatars sees them and the picker lists them.
        $avSrc = Join-Path $dest 'avatars'
        if (Test-Path -LiteralPath $avSrc -PathType Container) {
            $avDest = Join-Path (Join-Path $Root 'assets') 'avatars'
            if (-not (Test-Path -LiteralPath $avDest)) { New-Item -ItemType Directory -Path $avDest -Force | Out-Null }
            foreach ($av in @(Get-ChildItem -LiteralPath $avSrc -Filter '*.svg' -File -ErrorAction SilentlyContinue)) {
                Copy-Item -LiteralPath $av.FullName -Destination (Join-Path $avDest $av.Name) -Force
            }
        }
        # A package may have arrived as <name>.html with a different case; make the
        # canonical page name exist so the /<name> route finds it. A page-less app
        # has nothing to copy.
        $canon = Join-Path $dest ($name + '.html')
        if ($page -and -not (Test-Path -LiteralPath $canon) -and (Test-Path -LiteralPath $page)) {
            Copy-Item -LiteralPath $page -Destination $canon -Force
        }

        # An install undoes a removal: the entrypoint refuses to restore a name
        # listed in apps-removed.txt, so if that line were left behind the app
        # would disappear again the next time the volume is reseeded from the image.
        [void](Set-AppRemovedMark -Root $Root -Name $name -Removed $false)

        return [pscustomobject]@{
            name   = $name
            label  = [string]$(if ($m.label) { $m.label } else { $name })
            folder = $dest
            page   = $canon
            url    = '/' + $name
        }
    } finally {
        if ($temp -and (Test-Path -LiteralPath $temp)) { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Export-ModuleMember -Function @(
    'New-FeatureApp', 'Get-FeatureAppStarterPage', 'Get-FeatureAppRows', 'Remove-FeatureApp',
    'Set-FeatureAppMenu', 'Set-FeatureAppCategory', 'Import-FeatureAppPackage', 'Export-FeatureAppPackage',
    'New-FeatureAppScaffold'
)
