# modules\graph\graph-drive.ps1
#
# The server side of the OneDrive file manager: the folder tree, item metadata,
# previews, a download redirect, search with snippets, and the write operations
# the page's buttons call. graph-web.ps1 keeps the route switch it already had;
# this file owns the drive actions and is called first from Invoke-ModuleRoute.
#
# Nothing here trusts a browser-supplied URL. A page token from @odata.nextLink
# is checked against graph.microsoft.com before it is fetched with the token.

# ---- helpers ---------------------------------------------------------------

function Get-GraphQueryValue {
    param($Ctx, [string]$Name, [string]$Default = '')
    try {
        $v = [string]$Ctx.Request.QueryString[$Name]
        if ($null -ne $v -and $v -ne '') { return $v }
    } catch { }
    return $Default
}

function Get-GraphDriveBase {
    param([string]$DriveId)
    if ($DriveId) { return '/drives/' + [System.Uri]::EscapeDataString($DriveId) }
    return '/me/drive'
}

function Get-GraphDriveItemShape {
    # One shape for a driveItem, whichever endpoint produced it. The page needs
    # enough to draw a row and decide what the preview can be; the raw Graph
    # object is deliberately not sent to the browser.
    param($Item)

    if (-not $Item) { return $null }

    $parentPath = ''
    $parentId = ''
    $parentName = ''
    try {
        if ($Item.parentReference) {
            $parentPath = [string]$Item.parentReference.path
            $parentId = [string]$Item.parentReference.id
            $parentName = [string]$Item.parentReference.name
        }
    } catch { }
    # /me/drive reports /drive/root:/Docs; a drive-scoped call reports
    # /drives/<id>/root:/Docs. Both are the same place, and neither belongs in
    # the path the page shows.
    if ($parentPath -match '^/drives/[^/]+/root:?') { $parentPath = $parentPath -replace '^/drives/[^/]+/root:?', '' }
    elseif ($parentPath -match '^/drive/root:?') { $parentPath = $parentPath -replace '^/drive/root:?', '' }
    try { $parentPath = [System.Uri]::UnescapeDataString($parentPath) } catch { }
    $parentPath = $parentPath.Trim('/')

    $name = [string]$Item.name
    $mime = ''
    $quick = ''
    $sha1 = ''
    try { $mime = [string]$Item.file.mimeType } catch { }
    try { $quick = [string]$Item.file.hashes.quickXorHash } catch { }
    try { $sha1 = [string]$Item.file.hashes.sha1Hash } catch { }

    $isFolder = $false
    $childCount = 0
    try { if ($Item.folder) { $isFolder = $true; $childCount = [int]$Item.folder.childCount } } catch { }

    $imgW = 0; $imgH = 0
    try { if ($Item.image) { $imgW = [int]$Item.image.width; $imgH = [int]$Item.image.height } } catch { }

    $path = '/' + $name
    if ($parentPath) { $path = '/' + $parentPath + '/' + $name }

    return [pscustomobject]@{
        id            = [string]$Item.id
        name          = $name
        isFolder      = $isFolder
        childCount    = $childCount
        size          = [double]$Item.size
        modified      = [string]$Item.lastModifiedDateTime
        created       = [string]$Item.createdDateTime
        mimeType      = $mime
        ext           = ([System.IO.Path]::GetExtension($name)).ToLowerInvariant().TrimStart('.')
        path          = $path
        parentId      = $parentId
        parentName    = $parentName
        driveId       = $(try { [string]$Item.parentReference.driveId } catch { '' })
        webUrl        = [string]$Item.webUrl
        isShared      = [bool]$Item.shared
        imageWidth    = $imgW
        imageHeight   = $imgH
        quickXorHash  = $quick
        sha1Hash      = $sha1
        modifiedBy    = $(try { [string]$Item.lastModifiedBy.user.displayName } catch { '' })
        createdBy     = $(try { [string]$Item.createdBy.user.displayName } catch { '' })
    }
}

function Get-GraphDriveItemInfo {
    # Metadata for one item. ItemId 'root' is the drive root; the returned id is
    # the real root id, so callers that navigate should keep 'root' as the crumb
    # id rather than storing this one.
    param($S, $A, [string]$DriveId, [string]$ItemId)

    $base = Get-GraphDriveBase $DriveId
    $target = if (-not $ItemId -or $ItemId -eq 'root') { $base + '/root' } else { $base + '/items/' + [System.Uri]::EscapeDataString($ItemId) }
    $select = 'id,name,size,createdDateTime,lastModifiedDateTime,webUrl,parentReference,folder,file,image,shared,createdBy,lastModifiedBy'
    $r = Invoke-Graph -S $S -A $A -Path ($target + '?$select=' + $select)
    return (Get-GraphDriveItemShape $r)
}

function Get-GraphDriveChildrenPage {
    # One page of a folder, with the nextLink kept opaque. The caller checks it
    # before passing it back (see Invoke-GraphDriveRoute) so a crafted URL cannot
    # make the server fetch somewhere else with a bearer token.
    param($S, $A, [string]$DriveId, [string]$FolderId = 'root', [int]$Top = 200, [string]$Next = '')

    if ($Next) {
        if ($Next -notmatch '^https://graph\.microsoft\.com/v1\.0/') { throw 'that page token is not a Graph URL' }
        $r = Invoke-Graph -S $S -A $A -Path $Next
    } else {
        $base = Get-GraphDriveBase $DriveId
        $target = if (-not $FolderId -or $FolderId -eq 'root') { $base + '/root' } else { $base + '/items/' + [System.Uri]::EscapeDataString($FolderId) }
        $select = 'id,name,size,createdDateTime,lastModifiedDateTime,webUrl,parentReference,folder,file,image,shared,createdBy,lastModifiedBy'
        $r = Invoke-Graph -S $S -A $A -Path ($target + '/children?$top=' + [Math]::Max(1, [Math]::Min(999, $Top)) + '&$select=' + $select)
    }

    $items = @($r.value | ForEach-Object { Get-GraphDriveItemShape $_ } | Where-Object { $_ })
    return [pscustomobject]@{
        items = [object[]]$items
        next  = [string]$r.'@odata.nextLink'
    }
}

function Get-GraphDriveDownloadUrl {
    param($S, $A, [string]$DriveId, [string]$ItemId)

    $base = Get-GraphDriveBase $DriveId
    $target = if (-not $ItemId -or $ItemId -eq 'root') { $base + '/root' } else { $base + '/items/' + [System.Uri]::EscapeDataString($ItemId) }
    # The @microsoft.graph.downloadUrl annotation is not reliably selectable; a
    # full item returns it, and this is one request either way.
    $r = Invoke-Graph -S $S -A $A -Path $target
    return [string]$r.'@microsoft.graph.downloadUrl'
}

function Test-GraphTextLike {
    param([string]$Name, [string]$Mime)
    $ext = ([System.IO.Path]::GetExtension([string]$Name)).ToLowerInvariant()
    $texty = @(
        '.txt', '.md', '.markdown', '.csv', '.tsv', '.json', '.log', '.xml', '.yml', '.yaml',
        '.ps1', '.psm1', '.psd1', '.js', '.mjs', '.cjs', '.ts', '.jsx', '.tsx', '.html', '.htm',
        '.css', '.scss', '.less', '.sql', '.ini', '.conf', '.cfg', '.env', '.gitignore',
        '.php', '.py', '.cs', '.java', '.rb', '.sh', '.bash', '.bat', '.cmd', '.ps', '.go',
        '.rs', '.lua', '.toml', '.diff', '.patch', '.reg', '.vue', '.svelte', '.dockerfile'
    )
    if ($texty -contains $ext) { return $true }
    if ($Mime -like 'text/*') { return $true }
    if ($Mime -eq 'application/json' -or $Mime -eq 'application/xml') { return $true }
    return $false
}

function Get-GraphDriveSnippet {
    # The tenant index returns a summary; a personal OneDrive's drive search does
    # not. For a text file we can fetch a bounded amount and show the words around
    # the hit, which is the difference between "a result" and "the line I meant".
    param($S, $A, [string]$DriveId, [string]$ItemId, [string]$Query, [string]$Name, [string]$Mime, [double]$MaxBytes = 2MB)

    if (-not (Test-GraphTextLike $Name $Mime)) { return '' }
    try {
        # A 200 MB log file is a search result, not a snippet. Bounded before the
        # download so one result cannot hold the request open for its timeout.
        if ($MaxBytes -gt 0) {
            $meta = Get-GraphDriveItemInfo -S $S -A $A -DriveId $DriveId -ItemId $ItemId
            if ($meta -and ([double]$meta.size) -gt $MaxBytes) { return '' }
        }
        $caller = if ($A) { $A } else { $S }
        $r = Get-GraphDriveText -A $caller -DriveId $DriveId -ItemId $ItemId
        $text = [string]$r.text
        if (-not $text) { return '' }
        if ($text.Length -gt 80000) { $text = $text.Substring(0, 80000) }
        $needle = ([string]$Query).Trim()
        if (-not $needle) { return '' }
        $at = $text.IndexOf($needle, [System.StringComparison]::OrdinalIgnoreCase)
        if ($at -lt 0) {
            foreach ($word in @($needle -split '\s+' | Where-Object { $_.Length -ge 3 })) {
                $at = $text.IndexOf($word, [System.StringComparison]::OrdinalIgnoreCase)
                if ($at -ge 0) { break }
            }
        }
        if ($at -lt 0) { return '' }
        $from = [Math]::Max(0, $at - 90)
        $len = [Math]::Min(260, $text.Length - $from)
        $s = $text.Substring($from, $len) -replace '\s+', ' '
        $s = $s.Trim()
        if ($from -gt 0) { $s = '...' + $s }
        if (($from + $len) -lt $text.Length) { $s = $s + '...' }
        return $s
    } catch {
        return ''
    }
}

function Get-GraphDriveSearchPage {
    # Tenant index first (it has summaries and covers SharePoint), then the
    # drive's own search, which is what a personal account has. Both search names
    # and indexed content; the drive search is where the content hits come from
    # on this account.
    param($S, $A, [string]$DriveId, [string]$FolderId, [string]$Query, [int]$Top = 25, [bool]$Snippets = $true)

    $q = ([string]$Query).Trim()
    if (-not $q) { throw 'q is required' }
    $size = [Math]::Max(1, [Math]::Min(50, $Top))
    $rows = @()
    $source = ''

    # A personal account answers 'not supported for MSA' to the tenant index.
    # Remember that for the life of this process instead of paying the failed
    # round-trip on every search.
    if (-not $script:GraphSearchIndexOff) {
        try {
            $body = @{ requests = @(@{ entityTypes = @('driveItem'); query = @{ queryString = $q }; from = 0; size = $size }) }
            $r = Invoke-Graph -S $S -A $A -Path '/search/query' -Method POST -Body $body
            $hits = @()
            foreach ($c in @($r.value)) { foreach ($h in @($c.hitsContainers)) { $hits += @($h.hits) } }
            $rows = @($hits | ForEach-Object {
                    $res = $_.resource
                    $item = Get-GraphDriveItemShape $res
                    if ($item) {
                        $item | Add-Member -NotePropertyName summary -NotePropertyValue (([string]$_.summary -replace '<[^>]+>', ' ' -replace '\s+', ' ').Trim()) -Force
                        $item
                    }
                })
            $source = 'tenant index'
        } catch {
            if ($_.Exception.Message -notmatch 'not supported for MSA|BadRequest') { throw }
            $script:GraphSearchIndexOff = $true
        }
    }

    if (-not $rows.Count) {
        $base = Get-GraphDriveBase $DriveId
        $enc = [System.Uri]::EscapeDataString("'" + $q + "'")
        $scope = if ($FolderId -and $FolderId -ne 'root') { $base + '/items/' + [System.Uri]::EscapeDataString($FolderId) + '/search(q=' + $enc + ')' } else { $base + '/root/search(q=' + $enc + ')' }
        $r2 = Invoke-Graph -S $S -A $A -Path ($scope + '?$top=' + $size)
        $rows = @($r2.value | ForEach-Object {
                $item = Get-GraphDriveItemShape $_
                if ($item) {
                    $item | Add-Member -NotePropertyName summary -NotePropertyValue '' -Force
                    $item
                }
            })
        $source = 'drive search'
    }

    # One entry per item: a tenant index can return the same driveItem from more
    # than one hit container.
    $seen = @{}
    $out = @()
    foreach ($row in $rows) {
        if (-not $row -or $seen.ContainsKey([string]$row.id)) { continue }
        $seen[[string]$row.id] = $true
        $match = 'content'
        if ([string]$row.name -match [regex]::Escape($q)) { $match = 'name' }
        $row | Add-Member -NotePropertyName match -NotePropertyValue $match -Force
        $out += $row
    }

    # The folder-scoped search endpoint is documented as searching the folder,
    # but a personal drive answers with the whole drive. Filter on the result
    # path so 'this folder' means this folder.
    if ($FolderId -and $FolderId -ne 'root') {
        try {
            $folderItem = Get-GraphDriveItemInfo -S $S -A $A -DriveId $DriveId -ItemId $FolderId
            if ($folderItem -and $folderItem.path) {
                $prefix = ([string]$folderItem.path).TrimEnd('/') + '/'
                $out = @($out | Where-Object {
                        $p = [string]$_.path
                        $p -eq $folderItem.path -or $p.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)
                    })
            }
        } catch { }
    }

    if ($Snippets) {
        $budget = 4
        foreach ($row in $out) {
            if ($budget -le 0) { break }
            if ($row.isFolder) { continue }
            # The tenant index already produced a summary; only the drive-search
            # fallback needs a snippet fetched from the file.
            if ([string]$row.summary) { continue }
            try {
                $snip = Get-GraphDriveSnippet -S $S -A $A -DriveId $(if ($row.driveId) { $row.driveId } else { $DriveId }) -ItemId $row.id -Query $q -Name $row.name -Mime $row.mimeType
                if ($snip) {
                    $row | Add-Member -NotePropertyName summary -NotePropertyValue $snip -Force
                    $budget--
                }
            } catch { }
        }
    }

    return [pscustomobject]@{ results = [object[]]$out; source = $source }
}

function Get-GraphDrivePreviewInfo {
    # What the right-hand pane should draw. Text is returned as text; images and
    # PDFs get a same-origin URL the page can put in img/iframe; Office documents
    # use Graph's own embed viewer, which is the only thing that renders them.
    param($S, $A, [string]$DriveId, [string]$ItemId)

    $item = Get-GraphDriveItemInfo -S $S -A $A -DriveId $DriveId -ItemId $ItemId
    if (-not $item) { throw 'no such item' }
    if ($item.isFolder) {
        return [pscustomobject]@{ ok = $true; kind = 'folder'; item = $item; url = ''; text = $null; thumb = ''; note = '' }
    }

    $ext = ([System.IO.Path]::GetExtension($item.name)).ToLowerInvariant()
    $mime = [string]$item.mimeType
    $thumb = ''
    try {
        $th = Invoke-Graph -S $S -A $A -Path ((Get-GraphDriveBase $DriveId) + '/items/' + [System.Uri]::EscapeDataString($ItemId) + '/thumbnails')
        $first = @($th.value)[0]
        if ($first -and $first.large) { $thumb = [string]$first.large.url }
    } catch { }

    if (Test-GraphTextLike $item.name $mime) {
        try {
            $t = Get-GraphDriveText -A $(if ($A) { $A } else { $S }) -DriveId $DriveId -ItemId $ItemId
            if ($null -ne $t.text) {
                return [pscustomobject]@{ ok = $true; kind = 'text'; item = $item; url = ''; text = [string]$t.text; thumb = $thumb; note = [string]$t.note }
            }
        } catch { }
    }

    if ($mime -like 'image/*') {
        # The thumbnail is a direct, pre-signed Microsoft URL. Using it keeps a
        # big image from occupying this server's single request loop, and 800 px
        # is the right size for the pane; the raw route is only the fallback.
        $src = $(if ($thumb) { $thumb } else { '/api/modules/graph/raw?driveId=' + [System.Uri]::EscapeDataString($DriveId) + '&itemId=' + [System.Uri]::EscapeDataString($ItemId) })
        return [pscustomobject]@{ ok = $true; kind = 'image'; item = $item; url = $src; text = $null; thumb = $thumb; note = '' }
    }
    if ($mime -eq 'application/pdf' -or $ext -eq '.pdf') {
        # The browser's own PDF viewer is the reliable one. The raw route serves
        # the bytes inline; the Office embed page was a SharePoint shell that did
        # not produce a viewer for a personal account in this browser.
        return [pscustomobject]@{ ok = $true; kind = 'pdf'; item = $item; url = ('/api/modules/graph/raw?driveId=' + [System.Uri]::EscapeDataString($DriveId) + '&itemId=' + [System.Uri]::EscapeDataString($ItemId)); text = $null; thumb = $thumb; note = '' }
    }
    if ($mime -like 'audio/*' -or $mime -like 'video/*') {
        $dl = Get-GraphDriveDownloadUrl -S $S -A $A -DriveId $DriveId -ItemId $ItemId
        return [pscustomobject]@{ ok = $true; kind = 'media'; item = $item; url = $dl; text = $null; thumb = $thumb; note = '' }
    }

    $officeExt = @('.doc', '.docx', '.xls', '.xlsx', '.ppt', '.pptx', '.odt', '.ods', '.odp', '.rtf')
    if (($officeExt -contains $ext) -or $mime -match 'officedocument|ms-word|ms-excel|ms-powerpoint|opendocument') {
        try {
            # Convert now so the pane either gets a PDF or a clear sentence; the
            # iframe request then finds the cached file, so it is one conversion.
            $null = Get-GraphDriveConvertedPdf -S $S -A $A -DriveId $DriveId -ItemId $ItemId
            return [pscustomobject]@{
                ok    = $true
                kind  = 'pdf'
                item  = $item
                url   = ('/api/modules/graph/convert?driveId=' + [System.Uri]::EscapeDataString($DriveId) + '&itemId=' + [System.Uri]::EscapeDataString($ItemId))
                text  = $null
                thumb = $thumb
                note  = 'Office document converted to PDF for preview'
            }
        } catch {
            return [pscustomobject]@{ ok = $true; kind = 'none'; item = $item; url = ''; text = $null; thumb = $thumb; note = 'could not convert this document for preview - open it in OneDrive' }
        }
    }

    return [pscustomobject]@{ ok = $true; kind = 'none'; item = $item; url = ''; text = $null; thumb = $thumb; note = 'no preview for this type - open it in OneDrive' }
}

function Get-GraphDriveConvertedPdf {
    # Office Online in an iframe is unreliable for a personal OneDrive (the
    # viewer's own bundle fetch answers 406 here). Graph can convert Word,
    # Excel, PowerPoint and OpenDocument to PDF, which the browser's own PDF
    # viewer renders without any third-party page. Converted files are cached by
    # item id + modified time, so opening the same document twice is one fetch.
    param($S, $A, [string]$DriveId, [string]$ItemId)

    $item = Get-GraphDriveItemInfo -S $S -A $A -DriveId $DriveId -ItemId $ItemId
    if (-not $item) { throw 'no such item' }
    $dir = Join-Path $script:GraphRoot 'jobs\graph\converted'
    if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    $safe = ($ItemId -replace '[^A-Za-z0-9]', '_')
    $stamp = ([string]$item.modified -replace '[^0-9]', '')
    if (-not $stamp) { $stamp = '0' }
    $path = Join-Path $dir ($safe + '-' + $stamp + '.pdf')

    if (-not (Test-Path -LiteralPath $path)) {
        $base = Get-GraphDriveBase $DriveId
        $uri = 'https://graph.microsoft.com/v1.0' + $base + '/items/' + [System.Uri]::EscapeDataString($ItemId) + '/content?format=pdf'
        $token = Update-GraphAccessToken $S $A
        $tmp = $path + '.tmp'
        try {
            Invoke-WebRequest -Uri $uri -Headers @{ Authorization = 'Bearer ' + $token } -OutFile $tmp -TimeoutSec 120
            $head = [System.IO.File]::ReadAllBytes($tmp)
            if ($head.Length -lt 4 -or [System.Text.Encoding]::ASCII.GetString($head, 0, 4) -ne '%PDF') {
                throw 'Graph did not return a PDF for that document'
            }
            Move-Item -LiteralPath $tmp -Destination $path -Force
        } finally {
            if (Test-Path -LiteralPath $tmp) { try { Remove-Item -LiteralPath $tmp -Force } catch { } }
        }
        # A cache that grows forever is a disk-full bug on a timer.
        try {
            Get-ChildItem -LiteralPath $dir -Filter '*.pdf' -File |
                Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-7) } |
                Remove-Item -Force -ErrorAction SilentlyContinue
        } catch { }
    }
    return [pscustomobject]@{ path = $path; item = $item }
}

function Get-GraphDriveAncestors {
    # The crumb chain for an item: [{id,name,isFolder}]. The root is reported as
    # id 'root' so the page can navigate back to it with the same id it uses for
    # the API, even though Graph's real root has its own id.
    param($S, $A, [string]$DriveId, [string]$ItemId)

    $chain = @()
    $id = $ItemId
    $guard = 0
    while ($id -and $guard -lt 30) {
        $it = Get-GraphDriveItemInfo -S $S -A $A -DriveId $DriveId -ItemId $id
        if (-not $it) { break }
        $chain = @([pscustomobject]@{ id = [string]$it.id; name = [string]$it.name; isFolder = [bool]$it.isFolder }) + $chain
        if (-not $it.parentId) { break }
        $id = [string]$it.parentId
        $guard++
    }
    if ($chain.Count -gt 0) {
        $chain[0].id = 'root'
        $chain[0].name = 'My files'
        $chain[0].isFolder = $true
    }
    return [object[]]$chain
}

# ---- write operations ------------------------------------------------------

function New-GraphDriveFolder {
    param($S, $A, [string]$DriveId, [string]$ParentId, [string]$Name)

    $n = ([string]$Name).Trim()
    if (-not $n) { throw 'a folder name is required' }
    if ($n -match '[\\/:*?"<>|]') { throw 'a folder name cannot contain \ / : * ? " < > |' }
    $base = Get-GraphDriveBase $DriveId
    $target = if (-not $ParentId -or $ParentId -eq 'root') { $base + '/root/children' } else { $base + '/items/' + [System.Uri]::EscapeDataString($ParentId) + '/children' }
    $body = @{ name = $n; folder = @{}; '@microsoft.graph.conflictBehavior' = 'rename' }
    $r = Invoke-Graph -S $S -A $A -Path $target -Method POST -Body $body
    return (Get-GraphDriveItemShape $r)
}

function Rename-GraphDriveItem {
    param($S, $A, [string]$DriveId, [string]$ItemId, [string]$Name)

    $n = ([string]$Name).Trim()
    if (-not $n) { throw 'a name is required' }
    if ($n -match '[\\/:*?"<>|]') { throw 'a name cannot contain \ / : * ? " < > |' }
    $base = Get-GraphDriveBase $DriveId
    $r = Invoke-Graph -S $S -A $A -Path ($base + '/items/' + [System.Uri]::EscapeDataString($ItemId)) -Method PATCH -Body @{ name = $n }
    return (Get-GraphDriveItemShape $r)
}

function Move-GraphDriveItem {
    param($S, $A, [string]$DriveId, [string]$ItemId, [string]$ParentId)

    if ($ItemId -eq $ParentId) { throw 'a folder cannot be moved into itself' }
    $base = Get-GraphDriveBase $DriveId
    $body = @{ parentReference = @{ id = $ParentId } }
    $r = Invoke-Graph -S $S -A $A -Path ($base + '/items/' + [System.Uri]::EscapeDataString($ItemId)) -Method PATCH -Body $body
    return (Get-GraphDriveItemShape $r)
}

function Copy-GraphDriveItem {
    # Graph copies asynchronously: 202 means accepted, not finished. The page
    # says so and refreshes; a large folder is the case where that matters.
    param($S, $A, [string]$DriveId, [string]$ItemId, [string]$ParentId, [string]$Name)

    if ($ItemId -eq $ParentId) { throw 'a folder cannot be copied into itself' }
    $base = Get-GraphDriveBase $DriveId
    $body = @{ parentReference = @{ id = $ParentId } }
    if ($Name) { $body['name'] = ([string]$Name).Trim() }
    $null = Invoke-Graph -S $S -A $A -Path ($base + '/items/' + [System.Uri]::EscapeDataString($ItemId) + '/copy') -Method POST -Body $body
    return [pscustomobject]@{ ok = $true; async = $true }
}

function Remove-GraphDriveItem {
    param($S, $A, [string]$DriveId, [string]$ItemId)

    if (-not $ItemId -or $ItemId -eq 'root') { throw 'the root cannot be deleted' }
    $base = Get-GraphDriveBase $DriveId
    $null = Invoke-Graph -S $S -A $A -Path ($base + '/items/' + [System.Uri]::EscapeDataString($ItemId)) -Method DELETE
    return [pscustomobject]@{ ok = $true }
}

function Save-GraphDriveUpload {
    # The browser sends the bytes as base64 because the module route reads JSON.
    # Capped at 20 MB: that is the same cap drive_write uses, and it keeps one
    # request from turning into a memory problem. Bigger files belong in the sync
    # or the OneDrive client.
    param($S, $A, [string]$DriveId, [string]$ParentId, [string]$Name, [string]$DataBase64)

    $n = ([string]$Name).Trim()
    if (-not $n) { throw 'a name is required' }
    if ($n -match '[\\/:*?"<>|]') { throw 'a name cannot contain \ / : * ? " < > |' }
    if (-not $DataBase64) { throw 'the upload is empty' }
    $bytes = $null
    try { $bytes = [System.Convert]::FromBase64String($DataBase64) } catch { throw 'the upload is not valid base64' }
    $size = $bytes.Length
    if ($size -gt (20 * 1MB)) { throw ('that file is ' + (Format-GraphSize $size) + ', over the 20 MB upload cap') }

    $dir = Join-Path $script:GraphRoot 'jobs\graph\uploads'
    if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    $tmp = Join-Path $dir ([guid]::NewGuid().ToString('N') + '.bin')
    [System.IO.File]::WriteAllBytes($tmp, $bytes)
    try {
        $base = Get-GraphDriveBase $DriveId
        $parent = if (-not $ParentId -or $ParentId -eq 'root') { $base + '/root' } else { $base + '/items/' + [System.Uri]::EscapeDataString($ParentId) }
        $encodedName = [System.Uri]::EscapeDataString($n)
        $token = Update-GraphAccessToken $S $A

        if ($size -le (4 * 1MB)) {
            $uri = 'https://graph.microsoft.com/v1.0' + $parent + ':/' + $encodedName + ':/content'
            $r = Invoke-RestMethod -Method Put -Uri $uri -Headers @{ Authorization = 'Bearer ' + $token } -InFile $tmp -ContentType 'application/octet-stream' -TimeoutSec 300
            return (Get-GraphDriveItemShape $r)
        }

        $session = Invoke-Graph -S $S -A $A -Path ($parent + ':/' + $encodedName + ':/createUploadSession') -Method POST -Body @{ item = @{ '@microsoft.graph.conflictBehavior' = 'replace' } }
        $url = [string]$session.uploadUrl
        if (-not $url) { throw 'Graph did not return an upload URL' }
        $chunkSize = 5 * 1024 * 1024
        $stream = [System.IO.File]::OpenRead($tmp)
        $sent = 0
        $last = $null
        try {
            $buffer = New-Object byte[] $chunkSize
            while ($sent -lt $size) {
                $want = [int][Math]::Min($chunkSize, ($size - $sent))
                $read = $stream.Read($buffer, 0, $want)
                if ($read -le 0) { break }
                $body = New-Object byte[] $read
                [Array]::Copy($buffer, $body, $read)
                $range = 'bytes ' + $sent + '-' + ($sent + $read - 1) + '/' + [long]$size
                $last = Invoke-RestMethod -Uri $url -Method Put -Body $body -TimeoutSec 300 -ContentType 'application/octet-stream' -Headers @{ 'Content-Range' = $range }
                $sent += $read
            }
        } finally {
            try { $stream.Dispose() } catch { }
        }
        if ($last) { return (Get-GraphDriveItemShape $last) }
        return (Get-GraphDriveItemInfo -S $S -A $A -DriveId $DriveId -ItemId $ParentId)
    } finally {
        try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch { }
    }
}

function New-GraphDriveShareLink {
    param($S, $A, [string]$DriveId, [string]$ItemId, [string]$Type = 'view', [string]$Scope = 'anonymous')

    $t = if ($Type -in @('view', 'edit')) { $Type } else { 'view' }
    $sc = if ($Scope -in @('anonymous', 'organization')) { $Scope } else { 'anonymous' }
    $base = Get-GraphDriveBase $DriveId
    $r = Invoke-Graph -S $S -A $A -Path ($base + '/items/' + [System.Uri]::EscapeDataString($ItemId) + '/createLink') -Method POST -Body @{ type = $t; scope = $sc }
    return [pscustomobject]@{ ok = $true; url = [string]$r.link.webUrl; type = $t; scope = $sc }
}

function Get-GraphDriveVersions {
    param($S, $A, [string]$DriveId, [string]$ItemId)

    $base = Get-GraphDriveBase $DriveId
    $r = Invoke-Graph -S $S -A $A -Path ($base + '/items/' + [System.Uri]::EscapeDataString($ItemId) + '/versions')
    return @($r.value | ForEach-Object {
            [pscustomobject]@{
                id      = [string]$_.id
                modified = [string]$_.lastModifiedDateTime
                size    = [double]$_.size
                by      = $(try { [string]$_.lastModifiedBy.user.displayName } catch { '' })
            }
        })
}

function Restore-GraphDriveVersion {
    param($S, $A, [string]$DriveId, [string]$ItemId, [string]$VersionId)

    $base = Get-GraphDriveBase $DriveId
    $r = Invoke-Graph -S $S -A $A -Path ($base + '/items/' + [System.Uri]::EscapeDataString($ItemId) + '/versions/' + [System.Uri]::EscapeDataString($VersionId) + '/restore') -Method POST -Body @{}
    return (Get-GraphDriveItemShape $r)
}

# ---- route -----------------------------------------------------------------

function Send-GraphInlineFile {
    # Inline on purpose: a PDF in an iframe and an image in an img must render,
    # not download. SVG gets a restrictive CSP so a drawing cannot become a page.
    param($Ctx, [byte[]]$Bytes, [string]$ContentType, [string]$FileName)

    try {
        $safe = (($FileName -replace '[^\x20-\x7E]', '_') -replace '"', '')
        $Ctx.Response.StatusCode = 200
        $Ctx.Response.ContentType = $ContentType
        $Ctx.Response.ContentLength64 = $Bytes.Length
        $Ctx.Response.Headers.Add('Content-Disposition', ('inline; filename="{0}"' -f $safe))
        $Ctx.Response.Headers.Add('Cache-Control', 'private, max-age=300')
        $Ctx.Response.Headers.Add('X-Content-Type-Options', 'nosniff')
        if ($ContentType -like 'image/svg*') {
            $Ctx.Response.Headers.Add('Content-Security-Policy', "default-src 'none'; style-src 'unsafe-inline'")
        }
        $Ctx.Response.OutputStream.Write($Bytes, 0, $Bytes.Length)
        $Ctx.Response.OutputStream.Flush()
    } catch { }
    finally { try { $Ctx.Response.Close() } catch { } }
}

function Invoke-GraphDriveRoute {
    # Returns $true only when it answered. graph-web.ps1 calls this before its own
    # switch, so the mail and calendar routes are untouched by the drive work.
    param($S, $Ctx, [string]$Action, [string]$Method, $Body)

    $actions = @('drive', 'children', 'item', 'preview', 'download', 'raw', 'convert', 'search', 'snippet', 'path', 'versions',
        'mkdir', 'rename', 'move', 'copy', 'delete', 'upload', 'share', 'restore')
    if ($actions -notcontains $Action) { return $false }

    try {
        switch ("$Method $Action") {

            'GET drive' {
                $d = Invoke-Graph -S $S -Path '/me/drive?$select=id,name,driveType,quota,owner,webUrl'
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; drive = $d })
                return $true
            }

            'GET children' {
                $folder = Get-GraphQueryValue $Ctx 'folder' 'root'
                $driveId = Get-GraphQueryValue $Ctx 'driveId' ''
                $top = 200
                try { if ($Ctx.Request.QueryString['top']) { $top = [int]$Ctx.Request.QueryString['top'] } } catch { }
                $next = Get-GraphQueryValue $Ctx 'next' ''
                $page = Get-GraphDriveChildrenPage -S $S -DriveId $driveId -FolderId $folder -Top $top -Next $next
                $meta = $null
                if ($folder -ne 'root') {
                    try { $meta = Get-GraphDriveItemInfo -S $S -DriveId $driveId -ItemId $folder } catch { }
                }
                Send-JsonResponse $Ctx ([pscustomobject]@{
                        ok       = $true
                        folder   = $meta
                        folderId = $folder
                        children = [object[]]$page.items
                        next     = $page.next
                    })
                return $true
            }

            'GET item' {
                $driveId = Get-GraphQueryValue $Ctx 'driveId' ''
                $itemId = Get-GraphQueryValue $Ctx 'itemId' ''
                if (-not $itemId) { throw 'itemId is required' }
                $item = Get-GraphDriveItemInfo -S $S -DriveId $driveId -ItemId $itemId
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; item = $item })
                return $true
            }

            'GET preview' {
                $driveId = Get-GraphQueryValue $Ctx 'driveId' ''
                $itemId = Get-GraphQueryValue $Ctx 'itemId' ''
                if (-not $itemId) { throw 'itemId is required' }
                $p = Get-GraphDrivePreviewInfo -S $S -DriveId $driveId -ItemId $itemId
                Send-JsonResponse $Ctx $p
                return $true
            }

            'GET download' {
                $driveId = Get-GraphQueryValue $Ctx 'driveId' ''
                $itemId = Get-GraphQueryValue $Ctx 'itemId' ''
                if (-not $itemId) { throw 'itemId is required' }
                $url = Get-GraphDriveDownloadUrl -S $S -DriveId $driveId -ItemId $itemId
                if (-not $url) { throw 'Graph did not return a download URL for that item' }
                $Ctx.Response.StatusCode = 302
                $Ctx.Response.RedirectLocation = $url
                $Ctx.Response.Close()
                return $true
            }

            'GET raw' {
                $driveId = Get-GraphQueryValue $Ctx 'driveId' ''
                $itemId = Get-GraphQueryValue $Ctx 'itemId' ''
                if (-not $itemId) { throw 'itemId is required' }
                $item = Get-GraphDriveItemInfo -S $S -DriveId $driveId -ItemId $itemId
                if ($item.isFolder) { throw 'a folder has no raw content' }
                $mime = [string]$item.mimeType
                $inline = ($mime -like 'image/*' -or $mime -eq 'application/pdf')
                $url = Get-GraphDriveDownloadUrl -S $S -DriveId $driveId -ItemId $itemId
                if (-not $url) { throw 'Graph did not return a download URL for that item' }
                # A large file goes straight to Microsoft; proxying 200 MB through
                # PowerShell to set one header is not a good trade.
                if (-not $inline -or ([double]$item.size) -gt (25 * 1MB)) {
                    $Ctx.Response.StatusCode = 302
                    $Ctx.Response.RedirectLocation = $url
                    $Ctx.Response.Close()
                    return $true
                }
                $dir = Join-Path $script:GraphRoot 'jobs\graph\tmp'
                if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
                $tmp = Join-Path $dir ([guid]::NewGuid().ToString('N') + '.raw')
                try {
                    Invoke-WebRequest -Uri $url -OutFile $tmp -TimeoutSec 120
                    $bytes = [System.IO.File]::ReadAllBytes($tmp)
                    Send-GraphInlineFile $Ctx $bytes $mime ([string]$item.name)
                } finally {
                    try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch { }
                }
                return $true
            }

            'GET convert' {
                $driveId = Get-GraphQueryValue $Ctx 'driveId' ''
                $itemId = Get-GraphQueryValue $Ctx 'itemId' ''
                if (-not $itemId) { throw 'itemId is required' }
                $r = Get-GraphDriveConvertedPdf -S $S -DriveId $driveId -ItemId $itemId
                $bytes = [System.IO.File]::ReadAllBytes($r.path)
                $name = [System.IO.Path]::GetFileNameWithoutExtension([string]$r.item.name) + '.pdf'
                Send-GraphInlineFile $Ctx $bytes 'application/pdf' $name
                return $true
            }

            'GET search' {
                $q = Get-GraphQueryValue $Ctx 'q' ''
                if (-not $q.Trim()) { throw 'q is required' }
                $driveId = Get-GraphQueryValue $Ctx 'driveId' ''
                $folderId = Get-GraphQueryValue $Ctx 'folderId' ''
                $top = 25
                try { if ($Ctx.Request.QueryString['top']) { $top = [int]$Ctx.Request.QueryString['top'] } } catch { }
                $snip = $true
                try { if ([string]$Ctx.Request.QueryString['snippets'] -eq '0') { $snip = $false } } catch { }
                $res = Get-GraphDriveSearchPage -S $S -DriveId $driveId -FolderId $folderId -Query $q -Top $top -Snippets $snip
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; results = [object[]]$res.results; source = $res.source })
                return $true
            }

            'GET snippet' {
                $driveId = Get-GraphQueryValue $Ctx 'driveId' ''
                $itemId = Get-GraphQueryValue $Ctx 'itemId' ''
                $q = Get-GraphQueryValue $Ctx 'q' ''
                if (-not $itemId -or -not $q.Trim()) { throw 'itemId and q are required' }
                $name = Get-GraphQueryValue $Ctx 'name' ''
                $mime = Get-GraphQueryValue $Ctx 'mime' ''
                if (-not $name -or -not $mime) {
                    $meta = Get-GraphDriveItemInfo -S $S -DriveId $driveId -ItemId $itemId
                    if ($meta) { if (-not $name) { $name = $meta.name }; if (-not $mime) { $mime = $meta.mimeType } }
                }
                $snippet = Get-GraphDriveSnippet -S $S -DriveId $driveId -ItemId $itemId -Query $q -Name $name -Mime $mime
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; snippet = $snippet })
                return $true
            }

            'GET path' {
                $driveId = Get-GraphQueryValue $Ctx 'driveId' ''
                $itemId = Get-GraphQueryValue $Ctx 'itemId' ''
                if (-not $itemId) { throw 'itemId is required' }
                $chain = Get-GraphDriveAncestors -S $S -DriveId $driveId -ItemId $itemId
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; chain = [object[]]$chain })
                return $true
            }

            'GET versions' {
                $driveId = Get-GraphQueryValue $Ctx 'driveId' ''
                $itemId = Get-GraphQueryValue $Ctx 'itemId' ''
                if (-not $itemId) { throw 'itemId is required' }
                $rows = @(Get-GraphDriveVersions -S $S -DriveId $driveId -ItemId $itemId)
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; versions = [object[]]$rows })
                return $true
            }

            'POST mkdir' {
                $driveId = [string]$Body.driveId
                $parentId = [string]$Body.parentId
                $name = [string]$Body.name
                $item = New-GraphDriveFolder -S $S -DriveId $driveId -ParentId $parentId -Name $name
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; item = $item })
                return $true
            }

            'POST rename' {
                $driveId = [string]$Body.driveId
                $itemId = [string]$Body.itemId
                $name = [string]$Body.name
                if (-not $itemId) { throw 'itemId is required' }
                $item = Rename-GraphDriveItem -S $S -DriveId $driveId -ItemId $itemId -Name $name
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; item = $item })
                return $true
            }

            'POST move' {
                $driveId = [string]$Body.driveId
                $itemId = [string]$Body.itemId
                $parentId = [string]$Body.parentId
                if (-not $itemId -or -not $parentId) { throw 'itemId and parentId are required' }
                $item = Move-GraphDriveItem -S $S -DriveId $driveId -ItemId $itemId -ParentId $parentId
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; item = $item })
                return $true
            }

            'POST copy' {
                $driveId = [string]$Body.driveId
                $itemId = [string]$Body.itemId
                $parentId = [string]$Body.parentId
                $name = [string]$Body.name
                if (-not $itemId -or -not $parentId) { throw 'itemId and parentId are required' }
                $r = Copy-GraphDriveItem -S $S -DriveId $driveId -ItemId $itemId -ParentId $parentId -Name $name
                Send-JsonResponse $Ctx $r
                return $true
            }

            'POST delete' {
                $driveId = [string]$Body.driveId
                $itemId = [string]$Body.itemId
                if (-not $itemId) { throw 'itemId is required' }
                $r = Remove-GraphDriveItem -S $S -DriveId $driveId -ItemId $itemId
                Send-JsonResponse $Ctx $r
                return $true
            }

            'POST upload' {
                $driveId = [string]$Body.driveId
                $parentId = [string]$Body.parentId
                $name = [string]$Body.name
                $data = [string]$Body.dataBase64
                $item = Save-GraphDriveUpload -S $S -DriveId $driveId -ParentId $parentId -Name $name -DataBase64 $data
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; item = $item })
                return $true
            }

            'POST share' {
                $driveId = [string]$Body.driveId
                $itemId = [string]$Body.itemId
                $type = [string]$Body.type
                $scope = [string]$Body.scope
                if (-not $itemId) { throw 'itemId is required' }
                $r = New-GraphDriveShareLink -S $S -DriveId $driveId -ItemId $itemId -Type $type -Scope $scope
                Send-JsonResponse $Ctx $r
                return $true
            }

            'POST restore' {
                $driveId = [string]$Body.driveId
                $itemId = [string]$Body.itemId
                $versionId = [string]$Body.versionId
                if (-not $itemId -or -not $versionId) { throw 'itemId and versionId are required' }
                $item = Restore-GraphDriveVersion -S $S -DriveId $driveId -ItemId $itemId -VersionId $versionId
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; item = $item })
                return $true
            }
        }
    } catch {
        try { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400 } catch { }
        return $true
    }

    return $false
}
