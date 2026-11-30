# core\95-browse.ps1
#
# GET /api/browse - the folder picker behind Settings fields that name a folder
# (Settings > RAG "Folders to index", Agent defaults > Workspace folder).
#
# It is deliberately NOT jailed to the app folder the way /api/files is: the
# whole point is to point an index at a share on another machine or at another
# drive. That is a wider read than the editor has, so this endpoint is kept
# narrow in what it will say:
#   - folders only. Never file contents, never a file read, never a write.
#   - it answers with names and paths, nothing else.
# It sits behind the same auth as every other route (loopback is open, a token
# is required when AuthRequired is on).
#
# Dot-sourced into poweragent.psm1 - same scope, same $script: variables.

function Get-BrowseRoots {
    # The drives this machine currently exposes, including mapped network drives
    # (Z: -> \\nas\home) which are exactly what an operator wants to click.
    $out = @()
    $seen = @{}
    foreach ($d in @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)) {
        if (-not $d.Root) { continue }
        $root = [string]$d.Root
        if ($root.Length -lt 2) { continue }
        $key = $root.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true

        $kind = 'drive'
        $note = ''
        $display = ''
        try { $display = [string]$d.DisplayRoot } catch { }
        if ($display -and $display.StartsWith('\\')) { $kind = 'network'; $note = $display }
        elseif ($display -and -not $display.Equals($root, [StringComparison]::OrdinalIgnoreCase)) { $note = $display }

        $out += [pscustomobject]@{ name = ($d.Name + ':'); path = $root; kind = $kind; note = $note }
    }
    return @($out | Sort-Object name)
}

function Get-BrowseShares {
    # "\\server" cannot be listed by Get-ChildItem - only \\server\share can - so
    # ask the redirector. net view is often refused by a NAS (SMB1 browsing is
    # off), so the failure reason travels back with the empty list: typing the
    # share name is the fallback and the dialog has to say so.
    param([string]$Server)

    $shares = @()
    $err = ''
    $lines = @()
    try { $lines = @(& net view $Server 2>&1) } catch { return [pscustomobject]@{ shares = @(); error = [string]$_.Exception.Message } }
    foreach ($l in $lines) {
        if ([string]$l -match '^\\\\([^\\\s]+)\\([^\s]+)') {
            $shares += [pscustomobject]@{ name = [string]$Matches[2]; path = ('\\' + $Matches[1] + '\' + $Matches[2]); kind = 'share' }
        }
    }
    if (-not $shares.Count -and $LASTEXITCODE -ne 0) {
        $why = ($lines | Where-Object { [string]$_ -match 'system error|not found|denied|error' } | Select-Object -First 1)
        $err = 'share browsing is not available on that host'
        if ($why) { $err += ' (' + ([string]$why).Trim() + ')' }
        $err += ' - type the share name, e.g. ' + $Server + '\home'
    }
    return [pscustomobject]@{ shares = @($shares | Sort-Object name -Unique); error = $err }
}

function Get-BrowseEntries {
    # Sub-folders of one path. Hidden and system folders are skipped by default:
    # a picker is for choosing somewhere to read, not for showing $Recycle.Bin.
    param([string]$Path, [switch]$Hidden, [int]$Limit = 500)

    $dirs = @()
    try {
        $dirs = @(Get-ChildItem -LiteralPath $Path -Directory -Force -ErrorAction Stop)
    } catch {
        throw $_.Exception.Message
    }

    $out = @()
    foreach ($d in $dirs) {
        if ($out.Count -ge $Limit) { break }
        $attrs = 0
        try { $attrs = [int]$d.Attributes } catch { }
        if (-not $Hidden) {
            if ($attrs -band [int][System.IO.FileAttributes]::Hidden) { continue }
            if ($attrs -band [int][System.IO.FileAttributes]::System) { continue }
        }
        $out += [pscustomobject]@{ name = $d.Name; path = $d.FullName; kind = 'folder' }
    }
    return @($out | Sort-Object name)
}

function Invoke-BrowseRoute {
    param($Ctx, $S)

    $want = ''
    try { $want = [string]$Ctx.Request.QueryString['path'] } catch { }
    $showHidden = $false
    try { $showHidden = ([string]$Ctx.Request.QueryString['hidden']) -eq '1' } catch { }

    $roots = @(Get-BrowseRoots)

    # No path: the landing view. Drives are the only thing that can be listed
    # without being told where; a share has to be typed once.
    if (-not $want.Trim()) {
        Send-JsonResponse $Ctx ([pscustomobject]@{
            ok      = $true
            path    = ''
            parent  = ''
            roots   = [object[]]$roots
            entries = @()
            note    = 'pick a drive, or type a share such as \\server\home'
        })
        return
    }

    $p = $want.Trim().Trim('"')
    # A typed path may use forward slashes (a URL copied from a browser).
    $p = $p -replace '/', '\'
    if ($p.Length -ge 2 -and $p[1] -eq ':') { } elseif ($p.StartsWith('\\')) { } else {
        # Relative input means "relative to the app folder", the way rag.paths
        # treats it, so docs and scripts can be picked without typing a drive.
        try { $p = Join-Path $script:AppRoot $p } catch { }
    }
    try { $p = [System.IO.Path]::GetFullPath($p) } catch { }
    $p = $p.TrimEnd('\')
    if ($p.Length -eq 2 -and $p[1] -eq ':') { $p = $p + '\' }

    $isShareRoot = $p -match '^\\\\[^\\]+\\[^\\]+$'
    $isServerRoot = $p -match '^\\\\[^\\]+$'

    if ($isServerRoot) {
        $res = Get-BrowseShares -Server $p
        $shares = @($res.shares)
        Send-JsonResponse $Ctx ([pscustomobject]@{
            ok      = $true
            path    = $p
            parent  = ''
            roots   = [object[]]$roots
            entries = [object[]]$shares
            note    = $(if ($shares.Count) { 'shares on ' + $p } else { $res.error })
        })
        return
    }

    if (-not (Test-Path -LiteralPath $p -PathType Container)) {
        # Say which kind of "no" this is. A mapped drive that lost its connection
        # and a typo look the same from Test-Path, and that wastes a minute.
        $why = 'not a folder (or it is not reachable): ' + $p
        if ($p -match '^([A-Za-z]):\\$') {
            $letter = $Matches[1]
            $d = $null
            try { $d = Get-PSDrive -Name $letter -ErrorAction SilentlyContinue } catch { }
            if ($d -and $d.DisplayRoot) {
                $why = $letter + ': is mapped to ' + $d.DisplayRoot + ' but cannot be opened right now - the share is offline or needs credentials'
            } elseif ($d) {
                $why = $letter + ': exists but cannot be opened right now'
            }
        } elseif ($p.StartsWith('\\')) {
            $why = 'cannot open ' + $p + ' - the share is unreachable, the name is wrong, or it needs credentials the redirector does not have'
        }
        Send-JsonResponse $Ctx ([pscustomobject]@{
            ok      = $false
            path    = $p
            parent  = ''
            roots   = [object[]]$roots
            entries = @()
            error   = $why
        })
        return
    }

    try {
        $entries = @(Get-BrowseEntries -Path $p -Hidden:$showHidden)
    } catch {
        Send-JsonResponse $Ctx ([pscustomobject]@{
            ok      = $false
            path    = $p
            parent  = ''
            roots   = [object[]]$roots
            entries = @()
            error   = 'cannot list that folder: ' + $_.Exception.Message
        })
        return
    }

    $parent = ''
    if (-not $isShareRoot) {
        try {
            $pd = [System.IO.Path]::GetDirectoryName($p)
            if ($pd -and ($pd -ne $p)) { $parent = $pd }
        } catch { }
    }

    $note = ''
    if ($entries.Count -ge 500) { $note = 'showing the first 500 folders' }

    Send-JsonResponse $Ctx ([pscustomobject]@{
        ok      = $true
        path    = $p
        parent  = $parent
        roots   = [object[]]$roots
        entries = [object[]]$entries
        note    = $note
    })
}
