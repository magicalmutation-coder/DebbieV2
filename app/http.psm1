# http.psm1
#
# The three HTTP primitives every part of the app needs: write JSON, write text,
# read a JSON body. They live in their own module because feature modules
# (modules\*) are separate module scopes - a module cannot see a function that
# poweragent.psm1 happens to have imported, so the helpers have to be imported
# by whoever needs them.
#
# Each module gets its own copy of these functions. They are stateless, so that
# is harmless; the alternative (a shared session state) is how you get a bug
# that only appears when two modules load in the wrong order.

function Send-JsonResponse {
    param($Ctx, $Object, [int]$StatusCode = 200)

    $json = 'null'
    try { $json = ConvertTo-Json -InputObject $Object -Depth 12 -Compress } catch { $json = '{"error":"serialisation failed"}' }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    try {
        $Ctx.Response.StatusCode = $StatusCode
        $Ctx.Response.ContentType = 'application/json; charset=utf-8'
        $Ctx.Response.ContentLength64 = $bytes.Length
        $Ctx.Response.Headers.Add('Cache-Control', 'no-store')
        $Ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
        $Ctx.Response.OutputStream.Flush()
    } catch { }
    finally { try { $Ctx.Response.Close() } catch { } }
}

function Send-TextResponse {
    param($Ctx, [int]$StatusCode, [string]$ContentType, [string]$Text)

    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    try {
        $Ctx.Response.StatusCode = $StatusCode
        $Ctx.Response.ContentType = $ContentType
        $Ctx.Response.ContentLength64 = $bytes.Length
        # An HTML page is code that changes with every edit. Without this the
        # browser serves yesterday's atlas.html after a change and the operator
        # reports the feature as missing.
        if ($ContentType -like 'text/html*') { $Ctx.Response.Headers.Add('Cache-Control', 'no-store') }
        $Ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
        $Ctx.Response.OutputStream.Flush()
    } catch { }
    finally { try { $Ctx.Response.Close() } catch { } }
}

function Send-StaticFile {
    # A file on disk that changes when someone edits it. `no-cache` means the
    # browser keeps it but revalidates, and the ETag makes that revalidation a
    # 304 - so a 421 KB ui.html is parsed once and only re-sent when its bytes
    # actually change. `no-store` (what this used to do) throws the copy away and
    # re-downloads the whole file on every single load.
    param($Ctx, [string]$Path, [string]$ContentType = 'application/octet-stream')

    try {
        $info = Get-Item -LiteralPath $Path -ErrorAction Stop
        $etag = '"{0}-{1}"' -f $info.Length.ToString('x'), $info.LastWriteTimeUtc.Ticks.ToString('x')
        $sent = ''
        try { $sent = [string]$Ctx.Request.Headers['If-None-Match'] } catch { }
        if ($sent) {
            $sent = $sent.Trim()
            if ($sent -eq '*' -or $sent -eq $etag -or ($sent -replace '^W/', '') -eq $etag) {
                $Ctx.Response.StatusCode = 304
                $Ctx.Response.Headers.Add('ETag', $etag)
                $Ctx.Response.Headers.Add('Cache-Control', 'no-cache')
                $Ctx.Response.Close()
                return
            }
        }
        $bytes = [System.IO.File]::ReadAllBytes($info.FullName)
        $Ctx.Response.StatusCode = 200
        $Ctx.Response.ContentType = $ContentType
        $Ctx.Response.Headers.Add('ETag', $etag)
        $Ctx.Response.Headers.Add('Cache-Control', 'no-cache')
        # ui.html is ~780 KB of inline CSS and JS. Over the LAN that is nothing;
        # over Tailscale Funnel it is the whole first paint. Compress text files
        # when the client says it can take it.
        $accept = ''
        try { $accept = [string]$Ctx.Request.Headers['Accept-Encoding'] } catch { }
        $compressible = $bytes.Length -gt 4096 -and $ContentType -match '^(text/|application/(json|javascript|xml))'
        if ($compressible -and $accept -match '(?i)\bgzip\b') {
            try {
                $ms = New-Object System.IO.MemoryStream
                $gz = New-Object System.IO.Compression.GZipStream($ms, [System.IO.Compression.CompressionLevel]::Fastest, $true)
                $gz.Write($bytes, 0, $bytes.Length)
                $gz.Dispose()
                $packed = $ms.ToArray()
                $ms.Dispose()
                if ($packed.Length -gt 0 -and $packed.Length -lt $bytes.Length) {
                    $bytes = $packed
                    $Ctx.Response.Headers.Add('Content-Encoding', 'gzip')
                    $Ctx.Response.Headers.Add('Vary', 'Accept-Encoding')
                }
            } catch { }
        }
        $Ctx.Response.ContentLength64 = $bytes.Length
        $Ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
        $Ctx.Response.OutputStream.Flush()
    } catch {
        try { Send-TextResponse $Ctx 500 'text/plain; charset=utf-8' 'could not read that file' } catch { }
    } finally { try { $Ctx.Response.Close() } catch { } }
}

function Send-BytesResponse {
    # For downloads: the editor hands a file back to the browser untouched.
    param($Ctx, [byte[]]$Bytes, [string]$ContentType = 'application/octet-stream', [string]$FileName = '')

    try {
        $Ctx.Response.StatusCode = 200
        $Ctx.Response.ContentType = $ContentType
        $Ctx.Response.ContentLength64 = $Bytes.Length
        if ($FileName) {
            # Quotes around the name, and the ASCII fallback: a Windows path can
            # contain spaces, and Content-Disposition is an ASCII header.
            $safe = ($FileName -replace '[^\x20-\x7E]', '_') -replace '"', ''
            $Ctx.Response.Headers.Add('Content-Disposition', ('attachment; filename="{0}"' -f $safe))
        }
        $Ctx.Response.Headers.Add('Cache-Control', 'no-store')
        $Ctx.Response.OutputStream.Write($Bytes, 0, $Bytes.Length)
        $Ctx.Response.OutputStream.Flush()
    } catch { }
    finally { try { $Ctx.Response.Close() } catch { } }
}

function Read-JsonBody {    # Consumes the request stream: call it once per request and pass the result
    # around, never twice.
    param($Ctx)

    if (-not $Ctx.Request.HasEntityBody) { return $null }
    try {
        $ms = New-Object System.IO.MemoryStream
        $Ctx.Request.InputStream.CopyTo($ms)
        $text = [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
        $ms.Dispose()
        if (-not $text.Trim()) { return $null }
        return ($text | ConvertFrom-Json)
    } catch { return $null }
}

Export-ModuleMember -Function @('Send-JsonResponse', 'Send-TextResponse', 'Send-StaticFile', 'Send-BytesResponse', 'Read-JsonBody')
