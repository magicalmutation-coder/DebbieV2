# transcribe module: Whisper on the host GPU.
#
# The container cannot see the Windows GPU, so the transcriber is a local
# service on the host (D:\tools\whisper\whisper-serve.py, port 8098) and this
# module is the one authenticated door to it. The service's shared key lives in
# /data/transcribe-key and never appears in a response or a log.
#
#   POST /api/modules/transcribe/run     {"audio":"<base64>"} -> text + segments
#                                        {"path":"<file under /data>"} also works
#   GET  /api/modules/transcribe/health  is the host service up, and which model
#
# The body must be JSON: core reads every POST body before feature dispatch, so
# a raw audio stream is already consumed by the time a module is asked. An hour
# of AAC is tens of megabytes and therefore tens of megabytes of base64 - the
# phone uploads it in one request, on a LAN or tailnet.

$script:TranscribeUrl = 'http://host.docker.internal:8098'
$script:TranscribeKeyFile = '/data/transcribe-key'

function Get-TranscribeKey {
    try {
        if (Test-Path -LiteralPath $script:TranscribeKeyFile) {
            return (Get-Content -LiteralPath $script:TranscribeKeyFile -Raw).Trim()
        }
    } catch { }
    return ''
}

function Send-TranscribeJson {
    # Core's Send-JsonResponse lives in the http module's scope and is not visible
    # from a feature module, so each module writes its own JSON. Same contract:
    # set the code and type, write the bytes, close.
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

function Invoke-ModuleRoute {
    # Return $true only when this module answered.
    param($S, $Ctx, $Path, $Method, $Body)

    $base = '/api/modules/transcribe/'
    if ($Path -notlike ($base + '*')) { return $false }
    $action = $Path.Substring($base.Length).Trim('/').ToLowerInvariant()
    $key = Get-TranscribeKey

    if ($action -eq 'health' -and $Method -eq 'GET') {
        try {
            $h = @{}
            if ($key) { $h['X-Whisper-Key'] = $key }
            $r = Invoke-RestMethod -Uri ($script:TranscribeUrl + '/health') -Headers $h -TimeoutSec 10
            Send-TranscribeJson $Ctx ([pscustomobject]@{ ok = $true; upstream = $r })
        } catch {
            Send-TranscribeJson $Ctx ([pscustomobject]@{
                    ok    = $false
                    error = ('the transcriber is not answering on the host: ' + $_.Exception.Message)
                }) 502
        }
        return $true
    }

    if ($action -eq 'run' -and $Method -eq 'POST') {
        $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('pa-transcribe-' + [guid]::NewGuid().ToString('N') + '.audio')
        try {
            $bytes = $null
            if ($Body -and $Body.audio) {
                $bytes = [Convert]::FromBase64String([string]$Body.audio)
            } elseif ($Body -and $Body.path) {
                # A file already inside the agent (workspace/notes) - no upload.
                $candidate = [string]$Body.path
                if ($candidate -like '/data/*' -and (Test-Path -LiteralPath $candidate)) {
                    $bytes = [System.IO.File]::ReadAllBytes($candidate)
                } else {
                    Send-TranscribeJson $Ctx ([pscustomobject]@{ ok = $false; error = 'path must be a file under /data' }) 400
                    return $true
                }
            } else {
                Send-TranscribeJson $Ctx ([pscustomobject]@{ ok = $false; error = 'give base64 in "audio", or a "path" under /data' }) 400
                return $true
            }
            if (-not $bytes -or $bytes.Length -eq 0) {
                Send-TranscribeJson $Ctx ([pscustomobject]@{ ok = $false; error = 'empty audio' }) 400
                return $true
            }
            [System.IO.File]::WriteAllBytes($tmp, $bytes)
            $headers = @{}
            if ($key) { $headers['X-Whisper-Key'] = $key }
            $result = Invoke-RestMethod -Uri ($script:TranscribeUrl + '/transcribe') -Method Post `
                -InFile $tmp -ContentType 'application/octet-stream' -Headers $headers -TimeoutSec 1800
            Send-TranscribeJson $Ctx $result
        } catch {
            Send-TranscribeJson $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 502
        } finally {
            try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch { }
        }
        return $true
    }

    if ($action -eq 'chunk' -and $Method -eq 'POST') {
        # Chunked upload for a long recording: a phone should not have to build
        # one 40 MB base64 string. Parts append in order; "done" transcribes.
        if (-not $Body -or -not $Body.upload) {
            Send-TranscribeJson $Ctx ([pscustomobject]@{ ok = $false; error = 'an upload id is required' }) 400
            return $true
        }
        $id = ([string]$Body.upload -replace '[^A-Za-z0-9_-]', '')
        if (-not $id) {
            Send-TranscribeJson $Ctx ([pscustomobject]@{ ok = $false; error = 'bad upload id' }) 400
            return $true
        }
        $tmpDir = Join-Path '/data/tmp' 'transcribe'
        try { New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null } catch { }
        $target = Join-Path $tmpDir ($id + '.audio')
        try {
            if ($Body.done) {
                if (-not (Test-Path -LiteralPath $target)) {
                    Send-TranscribeJson $Ctx ([pscustomobject]@{ ok = $false; error = 'no uploaded audio for that id' }) 400
                    return $true
                }
                $headers = @{}
                if ($key) { $headers['X-Whisper-Key'] = $key }
                $result = Invoke-RestMethod -Uri ($script:TranscribeUrl + '/transcribe') -Method Post `
                    -InFile $target -ContentType 'application/octet-stream' -Headers $headers -TimeoutSec 1800
                Send-TranscribeJson $Ctx $result
                return $true
            }
            if ($null -eq $Body.audio) {
                Send-TranscribeJson $Ctx ([pscustomobject]@{ ok = $false; error = 'a part needs "audio"' }) 400
                return $true
            }
            $bytes = [Convert]::FromBase64String([string]$Body.audio)
            $stream = [System.IO.File]::Open($target, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write)
            try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Close() }
            $size = (Get-Item -LiteralPath $target).Length
            Send-TranscribeJson $Ctx ([pscustomobject]@{ ok = $true; received = $size })
        } catch {
            Send-TranscribeJson $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 502
        } finally {
            if ($Body.done) { try { Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue } catch { } }
        }
        return $true
    }

    return $false
}

Export-ModuleMember -Function @('Invoke-ModuleRoute')
