# modules\portable\portable.psm1
#
# "Copy this install to another machine" - the dashboard side.
#
# The bundle is built by the host service pa-portable (scripts\portable-service.py),
# not by this container: the agent has no Docker socket, and giving it one would
# be root on the host. This module only asks the service for status, asks it to
# build, and streams a finished file to the operator's browser.

# A module is its own scope: http.psm1 must be imported here or Send-JsonResponse
# is not found when a route answers (and the caller only sees "no module handled
# that route" - which is what this page did first).
$script:AppRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$script:HttpModule = Join-Path $script:AppRoot 'http.psm1'
if (Test-Path -LiteralPath $script:HttpModule) {
    Import-Module $script:HttpModule -Force -DisableNameChecking -WarningAction SilentlyContinue
}

$script:PortableBase = ''

function Get-PortableBase {
    if ($script:PortableBase) { return $script:PortableBase }
    $u = [string]$env:PA_PORTABLE_URL
    if (-not $u) { $u = 'http://host.docker.internal:7798' }
    $script:PortableBase = $u.TrimEnd('/')
    return $script:PortableBase
}

function Get-PortableToken { return [string]$env:PA_PORTABLE_TOKEN }

function Invoke-PortableCall {
    param([string]$Method, [string]$Path, [int]$TimeoutSec = 20)

    $token = Get-PortableToken
    if (-not $token) { throw 'PA_PORTABLE_TOKEN is not set - the bundle service is not configured' }
    $headers = @{ 'X-Token' = $token }
    $url = (Get-PortableBase) + $Path
    if ($Method -eq 'POST') {
        return (Invoke-RestMethod -Uri $url -Method Post -Headers $headers -TimeoutSec $TimeoutSec)
    }
    return (Invoke-RestMethod -Uri $url -Method Get -Headers $headers -TimeoutSec $TimeoutSec)
}

function Send-PortableFile {
    # Stream one bundle file to the browser. Not Invoke-RestMethod: a 7 GB tarball
    # must not be buffered in memory.
    param($Ctx, [string]$Name)

    $allowed = @('image.tar', 'state.tar.gz', 'docker-compose.yml', 'env.original',
        'SHA256SUMS', 'PORTABLE.md', 'import-portable.sh', 'backup-data.sh', 'sandbox-service.py')
    if ($allowed -notcontains $Name) {
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'not a bundle file' }) 400
        return
    }

    $client = [System.Net.Http.HttpClient]::new()
    $client.Timeout = [TimeSpan]::FromHours(3)
    try {
        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get,
            ((Get-PortableBase) + '/file/' + $Name))
        [void]$req.Headers.Add('X-Token', (Get-PortableToken))
        $resp = $client.SendAsync($req,
            [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        if (-not $resp.IsSuccessStatusCode) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = ('the bundle service said ' + [int]$resp.StatusCode) }) 404
            return
        }
        $Ctx.Response.ContentType = 'application/octet-stream'
        $Ctx.Response.AddHeader('Content-Disposition', ('attachment; filename="' + $Name + '"'))
        $stream = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $stream.CopyTo($Ctx.Response.OutputStream)
        $Ctx.Response.OutputStream.Close()
    } catch {
        try { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) } catch { }
    } finally {
        $client.Dispose()
    }
}

function Invoke-ModuleRoute {
    param($S, $Ctx, [string]$Path, [string]$Method, $Body = $null)

    if ($Path -notlike '/api/modules/portable/*') { return $false }
    $action = $Path.Substring('/api/modules/portable/'.Length).Trim('/')

    try {
        if ($Method -eq 'GET' -and $action -eq 'status') {
            try {
                $st = Invoke-PortableCall 'GET' '/status'
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; status = $st })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok = $false
                    error = $_.Exception.Message
                    configured = [bool](Get-PortableToken)
                })
            }
            return $true
        }

        if ($Method -eq 'POST' -and $action -eq 'build') {
            $r = Invoke-PortableCall 'POST' '/bundle' 30
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = [bool]$r.ok; started = [bool]$r.started; error = [string]$r.error })
            return $true
        }

        if ($Method -eq 'GET' -and $action -eq 'file') {
            $name = [string]$Ctx.Request.QueryString['name']
            if (-not $name) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'name is required' }) 400
                return $true
            }
            Send-PortableFile $Ctx $name
            return $true
        }

        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'unknown portable action' }) 404
    } catch {
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
    }
    return $true
}

Export-ModuleMember -Function @('Invoke-ModuleRoute', 'Get-PortableBase', 'Invoke-PortableCall')
