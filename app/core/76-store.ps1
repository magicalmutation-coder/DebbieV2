# core\76-store.ps1
#
# An app store on top of git. A store is a folder (usually a clone of a git
# repository) that holds app packages and an index.json catalogue. Pull fetches
# the repositories, install copies an app into modules\, publish copies an
# installed app back into a store and (when the store has a url) commits and
# pushes it. Nothing here runs unless the operator asks: the routes are behind
# the store page and the tools are 'ask'.

function Get-StoreConfigPath {
    param($S)
    $root = ''
    if ($S -and $S.Agent) { $root = [string]$S.Agent.Root }
    elseif ($S -and $S.Root) { $root = [string]$S.Root }
    if (-not $root) { return '' }
    return (Join-Path $root 'store.json')
}

function Read-StoreConfig {
    param($S)
    $path = Get-StoreConfigPath $S
    if (-not $path) { return [pscustomobject]@{ stores = @() } }
    if (-not (Test-Path -LiteralPath $path)) {
        $root = Split-Path -Parent $path
        # Two stores out of the box: the local folder, and the project's own catalogue.
        # A fresh install used to come up with an empty App Store because only the local
        # one existed, so "browse the store" showed nothing until someone typed a URL.
        $doc = [pscustomobject]@{
            _comment = 'App stores: a folder with app packages and an index.json. url makes it a git remote; pull fetches, publish commits and pushes. The local store needs no git.'
            stores   = @(
                [pscustomobject]@{ name = 'local'; label = 'Local store'; url = ''; path = 'data\store\local'; branch = 'main'; certified = $false },
                [pscustomobject]@{ name = 'pas'; label = 'PAS - PowerAgent Store'; url = 'https://github.com/magicalmutation-coder/pas.git'; path = 'data\store\pas'; branch = 'main'; certified = $false }
            )
        }
        try {
            [System.IO.File]::WriteAllText($path, ($doc | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
        } catch { }
        return $doc
    }
    try { return (Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json) } catch {
        return [pscustomobject]@{ stores = @() }
    }
}

function Save-StoreConfig {
    param($S, $Doc)
    $path = Get-StoreConfigPath $S
    if (-not $path) { return $false }
    try {
        [System.IO.File]::WriteAllText($path, ($Doc | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
        return $true
    } catch { return $false }
}

function Resolve-StorePath {
    param($S, $Store)
    $root = ''
    if ($S -and $S.Agent) { $root = [string]$S.Agent.Root }
    elseif ($S -and $S.Root) { $root = [string]$S.Root }
    $p = [string]$Store.path
    if (-not $p) { $p = Join-Path 'data\store' ([string]$Store.name) }
    if (-not [System.IO.Path]::IsPathRooted($p)) { $p = Join-Path $root $p }
    return [System.IO.Path]::GetFullPath($p)
}

function Read-StoreIndex {
    param($Path)
    $index = Join-Path $Path 'index.json'
    if (Test-Path -LiteralPath $index) {
        try { return (Get-Content -LiteralPath $index -Raw | ConvertFrom-Json) } catch { }
    }
    return $null
}

function Get-AppPackagePaths {
    # Every file a package ships, as relative paths with '/' separators. A store
    # folder is copied verbatim on install, so this is exactly what a person gets.
    # -Name gives paths relative to the folder, which is the only way that survives
    # an 8.3 root ("C:\Users\USER_C~1\..."): FullName comes back long and a
    # length-based Substring then cuts the wrong number of characters, so the same
    # package hashed differently depending on how its path was spelled.
    param([string]$Path)
    $root = ([string]$Path).Trim()
    if (-not $root -or -not (Test-Path -LiteralPath $root)) { return @() }
    $out = @()
    foreach ($name in @(Get-ChildItem -LiteralPath $root -Recurse -File -Force -Name -ErrorAction SilentlyContinue)) {
        $rel = ([string]$name) -replace '\\', '/'
        if (($rel -split '/') -contains '.git') { continue }
        $out += [pscustomobject]@{ rel = $rel; file = (Join-Path $root $name); ext = [System.IO.Path]::GetExtension($rel).ToLowerInvariant() }
    }
    return @($out | Sort-Object -Property rel)
}

function Get-AppPackageTextBytes {
    # CRLF folded to LF, in the bytes, for every file. Doing it per extension was
    # wrong twice over: .py was not in the list, and a package can carry anything.
    # git rewrites line endings on checkout, so a digest that kept them would refuse
    # every honest install from a fresh clone.
    param([byte[]]$Bytes)
    if (-not $Bytes -or $Bytes.Length -eq 0) { return [byte[]]@() }
    $n = $Bytes.Length
    $out = New-Object byte[] $n
    $j = 0
    for ($i = 0; $i -lt $n; $i++) {
        $b = $Bytes[$i]
        if ($b -eq 13 -and ($i + 1) -lt $n -and $Bytes[$i + 1] -eq 10) { continue }
        $out[$j] = $b
        $j++
    }
    if ($j -eq $n) { return $Bytes }
    if ($j -eq 0) { return [byte[]]@() }
    $trim = New-Object byte[] $j
    [Array]::Copy($out, $trim, $j)
    return $trim
}

function Get-AppPackageDigest {
    # A content hash over the package, not a zip hash: the store holds folders, and
    # a clone rewrites line endings, so the bytes are CRLF-folded first. The result
    # is "the same source", not "the same bytes on disk" - which is what a checkout
    # can promise. Any file added, removed or edited changes it.
    param([string]$Path)
    $root = ([string]$Path).Trim()
    if (-not $root -or -not (Test-Path -LiteralPath $root)) { return '' }
    $rows = New-Object System.Collections.Generic.List[string]
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        foreach ($item in @(Get-AppPackagePaths $root)) {
            $bytes = Get-AppPackageTextBytes ([System.IO.File]::ReadAllBytes($item.file))
            $hex = ([System.BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
            $rows.Add((([string]$item.rel).ToLowerInvariant()) + "`t" + $hex)
        }
        $canon = [System.Text.Encoding]::UTF8.GetBytes(($rows | Sort-Object) -join "`n")
        return (([System.BitConverter]::ToString($sha.ComputeHash($canon))).Replace('-', '').ToLowerInvariant())
    } finally {
        $sha.Dispose()
    }
}

function Get-AppPackageCapabilities {
    # What an install would be able to do, measured from the package itself rather
    # than trusted from the manifest: a page shares the dashboard origin, a .psm1
    # runs with the server's rights, a startFunction runs it at boot. A manifest may
    # also declare permissions; both lists are shown, so an app cannot quietly
    # understate what it ships.
    param([string]$Path, $Manifest = $null)
    $root = [System.IO.Path]::GetFullPath([string]$Path)
    if (-not (Test-Path -LiteralPath $root)) { return @() }
    $files = @(Get-AppPackagePaths $root)
    $exts = @($files | ForEach-Object { $_.ext })
    $caps = @()
    if ($exts -contains '.html' -or $exts -contains '.htm') { $caps += 'page.sameorigin' }
    if ($exts -contains '.psm1' -or $exts -contains '.ps1') { $caps += 'server.code' }
    if ($Manifest -and $Manifest.routes -eq $true) { $caps += 'http.routes' }
    if ($Manifest -and $Manifest.startFunction) { $caps += 'server.boot' }
    # A syncFunction runs at boot and after a settings save, with the same rights
    # as startFunction, so a package cannot ship one quietly either.
    if ($Manifest -and $Manifest.syncFunction) { $caps += 'server.boot' }
    if ($Manifest -and $Manifest.runtime -eq 'python') { $caps += 'process.python' }
    if ($exts -contains '.py') { $caps += 'python.code' }
    if (@(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'avatars' }).Count) { $caps += 'assets.write' }
    # A personality pack is data, but it changes what the agent says on every
    # run, so the install dialog names it rather than hiding it inside 'page'.
    if (@(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'personality-packs' }).Count) { $caps += 'personalities' }
    return @($caps | Sort-Object)
}

function ConvertTo-AppVersionParts {
    # "1.10.2" -> 1,10,2. A suffix (-beta, +build) is dropped: a store version is
    # compared as numbers, and "1.0-beta" is not a [version] to PowerShell.
    param([string]$Version)
    $v = ([string]$Version).Trim()
    if (-not $v) { return @() }
    $m = [regex]::Match($v, '^\d+(\.\d+)*')
    if (-not $m.Success) { return @() }
    return @($m.Value.Split('.') | ForEach-Object { [int]$_ })
}

function Compare-AppVersion {
    # 1 when A is newer than B, 0 equal, -1 older. Missing parts are zero, so
    # 1.2 == 1.2.0, and 1.10 is newer than 1.9 - which a string compare gets
    # backwards, and that is exactly the tenth release of an app.
    param([string]$A, [string]$B)
    $pa = @(ConvertTo-AppVersionParts $A)
    $pb = @(ConvertTo-AppVersionParts $B)
    if (-not $pa.Count -and -not $pb.Count) { return 0 }
    if (-not $pa.Count) { return -1 }
    if (-not $pb.Count) { return 1 }
    $n = [Math]::Max($pa.Count, $pb.Count)
    for ($i = 0; $i -lt $n; $i++) {
        $x = 0
        $y = 0
        if ($i -lt $pa.Count) { $x = [int]$pa[$i] }
        if ($i -lt $pb.Count) { $y = [int]$pb[$i] }
        if ($x -gt $y) { return 1 }
        if ($x -lt $y) { return -1 }
    }
    return 0
}

function Get-StoreUpdates {
    # Every installed app whose store version is newer, across all stores. Read
    # only: the update itself is an install, with the same hash check and the same
    # confirmation, because replacing running code is not a background chore.
    param($S)
    $out = @()
    $doc = Read-StoreConfig $S
    foreach ($st in @($doc.stores)) {
        foreach ($a in @(Get-StoreApps $S $st)) {
            if (-not $a.updateAvailable) { continue }
            $out += [pscustomobject]@{
                store            = [string]$a.store
                name             = [string]$a.name
                label            = [string]$a.label
                installedVersion = [string]$a.installedVersion
                version          = [string]$a.version
                requires         = [object[]]@($a.requires)
                capabilities     = [object[]]@($a.capabilities)
                sha256           = [string]$a.sha256
            }
        }
    }
    return @($out | Sort-Object -Property label)
}

function Get-StoreApps {
    # The catalogue: every folder in the store with a module.json, plus the
    # certified/description facts from index.json when it has an entry.
    param($S, $Store)
    $path = Resolve-StorePath $S $Store
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    $appRoot = ''
    if ($S -and $S.Agent) { $appRoot = [string]$S.Agent.Root } elseif ($S -and $S.Root) { $appRoot = [string]$S.Root }
    $index = Read-StoreIndex $path
    $byName = @{}
    if ($index -and $index.apps) {
        foreach ($a in @($index.apps)) { if ($a -and $a.name) { $byName[[string]$a.name] = $a } }
    }
    $out = @()
    foreach ($dir in @(Get-ChildItem -LiteralPath $path -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
        $manifest = Join-Path $dir.FullName 'module.json'
        if (-not (Test-Path -LiteralPath $manifest)) { continue }
        $m = $null
        try { $m = Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json } catch { continue }
        $name = $dir.Name.ToLowerInvariant()
        $extra = $null
        if ($byName.ContainsKey($name)) { $extra = $byName[$name] }
        $ver = [string]$(if ($extra -and $extra.version) { $extra.version } else { $m.version })
        # What is installed, so the page can offer an update instead of a blind
        # reinstall. Read from the installed manifest, not from settings: the folder
        # is the truth about the version a person is running.
        $installedPath = Join-Path (Join-Path $appRoot 'modules') $name
        $installed = Test-Path -LiteralPath $installedPath
        $installedVersion = ''
        if ($installed -and (Test-Path -LiteralPath (Join-Path $installedPath 'module.json'))) {
            try { $im = Get-Content -LiteralPath (Join-Path $installedPath 'module.json') -Raw | ConvertFrom-Json; $installedVersion = [string]$im.version } catch { }
        }
        $out += [pscustomobject]@{
            name        = $name
            label       = $(if ($m.label) { [string]$m.label } else { $name })
            description = $(if ($extra -and $extra.description) { [string]$extra.description } else { [string]$m.description })
            category    = $(if ($extra -and $extra.category) { [string]$extra.category } else { [string]$m.category })
            version     = $ver
            author      = $(if ($extra -and $extra.author) { [string]$extra.author } else { [string]$m.author })
            certified   = [bool]$(if ($extra -and $null -ne $extra.certified) { $extra.certified } else { $m.certified })
            folder      = $dir.FullName
            store       = [string]$Store.name
            installed   = $installed
            installedVersion = $installedVersion
            updateAvailable  = [bool]($installedVersion -and $ver -and ((Compare-AppVersion $ver $installedVersion) -gt 0))
            sha256      = [string]$(if ($extra -and $extra.sha256) { $extra.sha256 } else { '' })
            hashAlgo    = [string]$(if ($extra -and $extra.hashAlgo) { $extra.hashAlgo } else { '' })
            declared    = [object[]]@($(if ($m.permissions) { @($m.permissions) } else { @() }))
            # What the install needs beyond copying files. "docker" means the app
            # is a launcher and the thing it launches is a container started
            # separately; the page says so before anyone installs it.
            requires    = [object[]]@($(if ($m.requires) { @($m.requires) } elseif ($extra -and $extra.requires) { @($extra.requires) } else { @() }))
            capabilities = [object[]]@(Get-AppPackageCapabilities $dir.FullName $m)
            # A package that contributes tools is a *tool pack* in the catalogue:
            # the store can then be read as "what can this agent do" as well as
            # "what can I open". hasPage separates a capability with a screen
            # (StarLanes) from one that is only tools.
            kind        = $(if ($m.toolsFunction) { 'tools' } else { 'app' })
            hasPage     = [bool](Test-Path -LiteralPath (Join-Path $dir.FullName ($name + '.html')))
            # Declared by the package so the store can say what an install adds
            # before any of its code runs.
            tools       = [object[]]@($(if ($m.tools) { @($m.tools) } else { @() }))
        }
    }
    return @($out)
}

function Test-StoreIntegrity {
    # What index.json promises, checked against the folders that are actually there.
    #
    # The store is a working git clone, so a published folder stays writable: a file
    # can land after the hash was written, and the entry then refuses to install for a
    # reason nobody sees until they try. `starlanes` was in exactly that state - a
    # README and a compose file added days after the index was written - and nothing
    # said so. This is the check that says so, cheap enough to run after every pull,
    # which is precisely when new files arrive.
    #
    # It reports four kinds of trouble, because they need different answers:
    #   drifted       the folder changed after publishing; recompute and republish
    #   missing       the index lists a folder that is not there
    #   not-in-index  a package nobody published; it exists but is never offered
    #   no-hash       published without a sha256, so nothing can be verified
    # The last two only make sense for a store with a url - a local folder store is
    # not promising anything.
    param($S, $Store)

    $path = Resolve-StorePath $S $Store
    $result = [pscustomobject]@{
        ok        = $true
        store     = [string]$Store.name
        root      = $path
        verified  = 0
        drifted   = 0
        missing   = 0
        unhashed  = 0
        untracked = 0
        problems  = @()
    }
    if (-not (Test-Path -LiteralPath $path)) {
        $result.ok = $false
        $result.problems = @([pscustomobject]@{ name = ''; problem = 'no-store'; detail = ('nothing at ' + $path) })
        return $result
    }

    $problems = @()
    # A local store is a folder you drop packages into, not a published catalogue:
    # an app with no hash and no index entry is the normal case there, and saying so
    # would put a permanent warning on screen for something that is not wrong. Only
    # a store with a url is promising hashes.
    $published = [bool]([string]$Store.url)
    $index = Read-StoreIndex $path
    $indexed = @{}
    if ($index -and $index.apps) {
        foreach ($a in @($index.apps)) {
            if (-not $a -or -not $a.name) { continue }
            $name = [string]$a.name
            $indexed[$name.ToLowerInvariant()] = $true
            $folder = Join-Path $path $name
            if (-not (Test-Path -LiteralPath $folder)) {
                $result.missing++
                $problems += [pscustomobject]@{ name = $name; problem = 'missing'; detail = 'the index lists it but the folder is not in the store' }
                continue
            }
            $want = ([string]$a.sha256).Trim().ToLowerInvariant()
            if (-not $want) {
                if ($published) {
                    $result.unhashed++
                    $problems += [pscustomobject]@{ name = $name; problem = 'no-hash'; detail = 'published without a sha256, so an install can only be unverified' }
                }
                continue
            }
            $got = Get-AppPackageDigest $folder
            if ($got -eq $want) { $result.verified++; continue }
            $result.drifted++
            $problems += [pscustomobject]@{
                name    = $name
                problem = 'drifted'
                detail  = ('index says ' + $want.Substring(0, [Math]::Min(12, $want.Length)) +
                    ', the folder hashes to ' + $got.Substring(0, [Math]::Min(12, $got.Length)) +
                    ' - installing it will be refused until the entry is rewritten')
            }
        }
    }
    foreach ($dir in @(Get-ChildItem -LiteralPath $path -Directory -ErrorAction SilentlyContinue)) {
        if ($dir.Name -eq '.git') { continue }
        if (-not (Test-Path -LiteralPath (Join-Path $dir.FullName 'module.json'))) { continue }
        if ($indexed.ContainsKey($dir.Name.ToLowerInvariant())) { continue }
        if (-not $published) { continue }
        $result.untracked++
        $problems += [pscustomobject]@{ name = $dir.Name; problem = 'not-in-index'; detail = 'the folder is in the store but index.json has no entry for it, so it is never offered' }
    }

    $result.problems = [object[]]$problems
    if ($result.drifted -or $result.missing -or $result.untracked -or $result.unhashed) { $result.ok = $false }
    return $result
}

function Get-StoreGitAuthArgs {
    # A store repo is usually private, like the app repo itself. The core
    # updater (85-update.ps1) already keeps a read-only token on the volume
    # at /data/git-token and sends it as an x-access-token header; a store
    # pull that clones without it fails on a private repo, and used to fail
    # silently because the git output was reported as success either way.
    # No token file (a Windows install, say) means no header: git's own
    # credential helper, if any, still gets its chance.
    $file = '/data/git-token'
    if (-not (Test-Path -LiteralPath $file)) { return @() }
    try {
        $token = ([System.IO.File]::ReadAllText($file)).Trim()
        if (-not $token) { return @() }
        $basic = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes('x-access-token:' + $token))
        return @('-c', ('http.extraheader=AUTHORIZATION: basic ' + $basic))
    } catch { return @() }
}

function Invoke-StorePull {
    # git pull (or clone) one store. A store with no url is just a folder; it is
    # rescanned, which is the point of the local store.
    param($S, $Store)
    $path = Resolve-StorePath $S $Store
    $url = [string]$Store.url
    $branch = [string]$Store.branch
    if (-not $branch) { $branch = 'main' }
    $git = Get-Command git -ErrorAction SilentlyContinue
    if (-not $url) {
        if (-not (Test-Path -LiteralPath $path)) { New-Item -ItemType Directory -Path $path -Force | Out-Null }
        $int = $null
        try { $int = Test-StoreIntegrity $S $Store } catch { }
        return [pscustomobject]@{ ok = $true; store = [string]$Store.name; note = 'local folder rescanned'; output = ''; integrity = $int }
    }
    if (-not $git) { return [pscustomobject]@{ ok = $false; store = [string]$Store.name; error = 'git is not installed on this machine' } }
    $oldPrompt = $env:GIT_TERMINAL_PROMPT
    try {
        # Never let git sit waiting for a username on a dashboard request:
        # with no credentials it must fail at once, and say so below.
        $env:GIT_TERMINAL_PROMPT = '0'
        $auth = @(Get-StoreGitAuthArgs)
        if (-not (Test-Path -LiteralPath (Join-Path $path '.git'))) {
            New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
            $out = (& git @auth clone --branch $branch $url $path 2>&1 | Out-String)
        } else {
            $out = (& git @auth -C $path pull --ff-only 2>&1 | Out-String)
        }
        if ($LASTEXITCODE -ne 0) {
            $msg = $out.Trim()
            if (-not $msg) { $msg = 'git exited with code ' + $LASTEXITCODE }
            return [pscustomobject]@{ ok = $false; store = [string]$Store.name; error = ('store pull failed: ' + $msg); output = $msg }
        }
        # A pull is exactly when new files arrive, so this is where the promise in
        # index.json can quietly stop matching the folder. Check now, not the first
        # time somebody tries to install.
        $int = $null
        try { $int = Test-StoreIntegrity $S $Store } catch { }
        return [pscustomobject]@{ ok = $true; store = [string]$Store.name; output = $out.Trim(); integrity = $int }
    } catch {
        return [pscustomobject]@{ ok = $false; store = [string]$Store.name; error = $_.Exception.Message }
    } finally {
        $env:GIT_TERMINAL_PROMPT = $oldPrompt
    }
}

function Install-StoreApp {
    # Verify before copying. A store that publishes a sha256 is making a promise
    # about the folder; a folder that no longer matches it is refused even when the
    # app installs cleanly, because that is exactly what a tampered package looks
    # like. A store with no hash is not refused - most existing entries predate
    # this - but the result says 'unverified' so the page can say so.
    param($S, [string]$StoreName, [string]$AppName, [bool]$Force = $false)
    $doc = Read-StoreConfig $S
    $store = @($doc.stores) | Where-Object { $_.name -eq $StoreName } | Select-Object -First 1
    if (-not $store) { throw ("no store called '{0}'" -f $StoreName) }
    $path = Resolve-StorePath $S $store
    $folder = Join-Path $path $AppName
    if (-not (Test-Path -LiteralPath $folder)) { throw ("no app called '{0}' in store '{1}'" -f $AppName, $StoreName) }

    $index = Read-StoreIndex $path
    $entry = $null
    if ($index -and $index.apps) {
        $entry = @($index.apps) | Where-Object { $_ -and ([string]$_.name).ToLowerInvariant() -eq $AppName.ToLowerInvariant() } | Select-Object -First 1
    }
    $want = ''
    if ($entry -and $entry.sha256) { $want = ([string]$entry.sha256).Trim().ToLowerInvariant() }
    $got = Get-AppPackageDigest $folder
    $verified = $false
    if ($want) {
        if ($want -ne $got) {
            throw ("'{0}' does not match the hash in the store's index.json - the folder was changed after it was published (wanted {1}, found {2}). Refusing to install it." -f $AppName, $want.Substring(0, [Math]::Min(12, $want.Length)), $got.Substring(0, [Math]::Min(12, $got.Length)))
        }
        $verified = $true
    }

    $root = ''
    if ($S -and $S.Agent) { $root = [string]$S.Agent.Root } elseif ($S -and $S.Root) { $root = [string]$S.Root }
    $app = Import-FeatureAppPackage -Root $root -Path $folder -Force:$Force
    # Make it usable now: import the code and let the app reconcile what it owns,
    # instead of leaving its tools missing until the next settings save or boot.
    try { [void](Activate-FeatureApp $S) } catch { }
    $m = $null
    try { $m = Get-Content -LiteralPath (Join-Path $folder 'module.json') -Raw | ConvertFrom-Json } catch { }
    return [pscustomobject]@{
        name         = [string]$app.name
        label        = [string]$app.label
        folder       = [string]$app.folder
        version      = $(if ($m -and $m.version) { [string]$m.version } else { '' })
        sha256       = $got
        verified     = $verified
        declared     = [object[]]@($(if ($m -and $m.permissions) { @($m.permissions) } else { @() }))
        requires     = [object[]]@($(if ($m -and $m.requires) { @($m.requires) } else { @() }))
        capabilities = [object[]]@(Get-AppPackageCapabilities $folder $m)
    }
}

function Remove-StoreApp {
    # Take an app out of a store: the package folder goes, the index entry goes
    # with it, and (for a git store) the removal is committed so a clone sees the
    # same catalogue. This is curation, not uninstalling - the app stays
    # installed; the store exists to install apps onto poweragent, and one that
    # ships with poweragent does not belong in it.
    param($S, [string]$AppName, [string]$StoreName, [bool]$Commit = $true)
    $doc = Read-StoreConfig $S
    $store = @($doc.stores) | Where-Object { $_.name -eq $StoreName } | Select-Object -First 1
    if (-not $store) { throw ("no store called '{0}'" -f $StoreName) }
    $root = Resolve-StorePath $S $store
    $dest = Join-Path $root $AppName
    if (-not (Test-Path -LiteralPath $dest)) { throw ("'{0}' is not in store '{1}'" -f $AppName, $StoreName) }

    Remove-Item -LiteralPath $dest -Recurse -Force
    $indexPath = Join-Path $root 'index.json'
    $index = Read-StoreIndex $root
    $apps = @()
    if ($index -and $index.apps) {
        foreach ($a in @($index.apps)) { if ($a -and $a.name -ne $AppName) { $apps += $a } }
    }
    $out = [pscustomobject]@{ apps = [object[]]($apps | Sort-Object name) }
    [System.IO.File]::WriteAllText($indexPath, ($out | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))

    $note = 'removed from the store folder'
    $pushed = $false
    $git = Get-Command git -ErrorAction SilentlyContinue
    if ($Commit -and [string]$store.url -and $git) {
        try {
            $o = (& git -C $root add $AppName index.json 2>&1 | Out-String)
            $o += (& git -C $root commit -m ("app: remove " + $AppName) 2>&1 | Out-String)
            $o += (& git -C $root push 2>&1 | Out-String)
            $pushed = ($LASTEXITCODE -eq 0)
            $note = $(if ($pushed) {
                'removed and pushed: ' + $o.Trim()
            } else {
                'removed here and committed in the store clone, but the PUSH failed - other machines will not see it until someone pushes from a clone that has credentials: ' + $o.Trim()
            })
        } catch {
            $note = ('removed but the commit failed: ' + $_.Exception.Message)
        }
    }
    return [pscustomobject]@{ ok = $true; name = $AppName; store = $StoreName; note = $note; pushed = $pushed }
}

function Get-StoreNextVersion {
    # A store must not serve two different builds under one version number.
    # Increment the last numeric component; 1.0 -> 1.1, 1.2.3 -> 1.2.4.
    param([string]$Version)
    $v = ([string]$Version).Trim()
    if (-not $v) { return '1.0.1' }
    $parts = $v.Split('.')
    for ($i = $parts.Count - 1; $i -ge 0; $i--) {
        if ($parts[$i] -match '^\d+$') {
            $parts[$i] = [string]([int]$parts[$i] + 1)
            return ($parts -join '.')
        }
    }
    return ($v + '.1')
}

function Copy-StoreAppTree {
    # A published app is source, not a running install. Never copy a venv,
    # __pycache__, node modules, runtime logs, or the app's own publishExclude
    # entries (the TLS app names bin and data, where Caddy and its ACME keys live).
    param([string]$Source, [string]$Destination, [string[]]$Exclude = @())

    $srcFull = [System.IO.Path]::GetFullPath($Source)
    if (-not (Test-Path -LiteralPath $srcFull)) { throw ("no app folder: " + $Source) }
    $destFull = [System.IO.Path]::GetFullPath($Destination)
    if (-not (Test-Path -LiteralPath $destFull)) { New-Item -ItemType Directory -Path $destFull -Force | Out-Null }
    $defaultDirs = @('.venv', '__pycache__', 'node_modules', '.pytest_cache', '.git')
    $extra = @($Exclude | Where-Object { $_ })
    foreach ($file in @(Get-ChildItem -LiteralPath $srcFull -Recurse -File -Force -ErrorAction SilentlyContinue)) {
        $rel = $file.FullName.Substring($srcFull.Length).TrimStart('\')
        $parts = $rel -split '\\'
        if (@($parts | Where-Object { $defaultDirs -contains $_ }).Count) { continue }
        if ($file.Extension -eq '.pyc' -or $file.Extension -eq '.log') { continue }
        $skip = $false
        foreach ($pattern in $extra) {
            $p = (([string]$pattern).Trim()) -replace '/', '\'
            $p = $p.TrimStart('\')
            if (-not $p) { continue }
            if ($rel -like $p -or $rel -like ($p + '\*') -or $rel -like ('*\' + $p + '\*')) { $skip = $true; break }
        }
        if ($skip) { continue }
        $target = Join-Path $destFull $rel
        $dir = Split-Path -Parent $target
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Copy-Item -LiteralPath $file.FullName -Destination $target -Force
    }
}

function Publish-StoreApp {
    # Copy an installed app into a store, keep index.json current, and commit and
    # push when the store is a git clone with a remote.
    param($S, [string]$AppName, [string]$StoreName, [bool]$Commit = $true)
    $doc = Read-StoreConfig $S
    $store = @($doc.stores) | Where-Object { $_.name -eq $StoreName } | Select-Object -First 1
    if (-not $store) { throw ("no store called '{0}'" -f $StoreName) }
    $root = ''
    if ($S -and $S.Agent) { $root = [string]$S.Agent.Root } elseif ($S -and $S.Root) { $root = [string]$S.Root }
    $src = Join-Path (Join-Path $root 'modules') $AppName
    if (-not (Test-Path -LiteralPath $src)) { throw ("no installed app called '{0}'" -f $AppName) }
    $dest = Join-Path (Resolve-StorePath $S $store) $AppName

    # Read and bump the manifest *before* copying, so the installed app and the
    # store entry carry the same new version.
    $manifestPath = Join-Path $src 'module.json'
    $m = $null
    try { $m = Get-Content -LiteralPath $manifestPath -Raw -ErrorAction Stop | ConvertFrom-Json } catch { throw 'the app has no readable module.json' }
    # A manifest can refuse publication outright. Checked before the version bump
    # so a refused app is left exactly as it was.
    if ($m.noPublish -eq $true) { throw ("'{0}' is marked noPublish in its manifest and is never published to a store" -f $AppName) }
    $newVersion = Get-StoreNextVersion ([string]$m.version)
    $m.version = $newVersion
    [System.IO.File]::WriteAllText($manifestPath, ($m | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))

    if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
    $exclude = @()
    if ($m.publishExclude) { $exclude = @($m.publishExclude) }
    Copy-StoreAppTree -Source $src -Destination $dest -Exclude $exclude

    # index.json: one entry per app, merged, certified taken from the manifest.
    # The entry carries the content hash of what was just copied, so an install
    # can tell a published package from a folder somebody edited afterwards.
    $indexPath = Join-Path (Resolve-StorePath $S $store) 'index.json'
    $index = Read-StoreIndex (Resolve-StorePath $S $store)
    $entry = [pscustomobject]@{
        name         = $AppName
        label        = [string]$(if ($m.label) { $m.label } else { $AppName })
        description  = [string]$m.description
        category     = [string]$m.category
        version      = [string]$newVersion
        author       = [string]$m.author
        certified    = [bool]$m.certified
        sha256       = (Get-AppPackageDigest $dest)
        hashAlgo     = 'content-lf-sha256/1'
        permissions  = [object[]]@($(if ($m.permissions) { @($m.permissions) } else { @() }))
        requires     = [object[]]@($(if ($m.requires) { @($m.requires) } else { @() }))
        capabilities = [object[]]@(Get-AppPackageCapabilities $dest $m)
    }
    $apps = @()
    if ($index -and $index.apps) {
        foreach ($a in @($index.apps)) { if ($a -and $a.name -ne $AppName) { $apps += $a } }
    }
    $apps += $entry
    $doc = [pscustomobject]@{ apps = [object[]]($apps | Sort-Object name) }
    [System.IO.File]::WriteAllText($indexPath, ($doc | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))

    $note = 'published to the store folder'
    $pushed = $false
    $git = Get-Command git -ErrorAction SilentlyContinue
    if ($Commit -and [string]$store.url -and $git) {
        try {
            $out = (& git -C (Resolve-StorePath $S $store) add $AppName index.json 2>&1 | Out-String)
            $out += (& git -C (Resolve-StorePath $S $store) commit -m ("app: publish " + $AppName) 2>&1 | Out-String)
            $out += (& git -C (Resolve-StorePath $S $store) push 2>&1 | Out-String)
            # A push can fail while the commit succeeds (the container clone has no
            # credentials, for one). Claiming "pushed" then is a lie the operator
            # only discovers when another machine never sees the update.
            $pushed = ($LASTEXITCODE -eq 0)
            $note = $(if ($pushed) {
                'published and pushed: ' + $out.Trim()
            } else {
                'published in the store clone and committed there, but the PUSH failed - nothing has reached the remote yet. Push from a clone that has credentials: ' + $out.Trim()
            })
        } catch {
            $note = ('copied but the commit failed: ' + $_.Exception.Message)
        }
    }
    return [pscustomobject]@{ ok = $true; name = $AppName; store = $StoreName; dest = $dest; note = $note; pushed = $pushed }
}
