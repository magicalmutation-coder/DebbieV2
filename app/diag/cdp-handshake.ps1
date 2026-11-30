# diag-cdp-handshake.ps1
#
# Why does the DevTools WebSocket upgrade answer 500? Starts its own Edge on a
# scratch port and speaks the handshake by hand, one variant at a time, so the
# browser's own reason is printed instead of a .NET exception summary.
#
#   pwsh -File .\diag-cdp-handshake.ps1            # headless
#   pwsh -File .\diag-cdp-handshake.ps1 -Headed    # a window you can see
#
# Leaves no browser running and no profile behind.

param(
    [int]$Port = 9401,
    [switch]$Headed
)

$ErrorActionPreference = 'Stop'

$exe = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
if (-not (Test-Path -LiteralPath $exe)) { $exe = 'C:\Program Files\Microsoft\Edge\Application\msedge.exe' }
if (-not (Test-Path -LiteralPath $exe)) { throw 'Microsoft Edge not found.' }
$ver = (Get-Item -LiteralPath $exe).VersionInfo.ProductVersion

$profileDir = Join-Path $env:TEMP ('cdpdiag-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $profileDir -Force | Out-Null

$flags = @(
    "--remote-debugging-port=$Port"
    "--user-data-dir=`"$profileDir`""
    '--remote-allow-origins=*'
    '--no-first-run'
    '--no-default-browser-check'
)
if (-not $Headed) { $flags += '--headless=new' }
$argLine = ($flags -join ' ') + ' about:blank'

Write-Host "edge $ver  port $Port  headless $(-not $Headed)" -ForegroundColor Cyan
$proc = Start-Process -FilePath $exe -ArgumentList $argLine -PassThru -WindowStyle Hidden
Write-Host "started pid $($proc.Id), profile $profileDir"

function Get-JsonQuiet {
    param([string]$Url)
    try { return (Invoke-RestMethod -Uri $Url -TimeoutSec 3 -ErrorAction Stop) } catch { return $null }
}

$deadline = [datetime]::UtcNow.AddSeconds(20)
$version = $null
while ([datetime]::UtcNow -lt $deadline) {
    $version = Get-JsonQuiet "http://127.0.0.1:$Port/json/version"
    if ($version) { break }
    Start-Sleep -Milliseconds 250
}
if (-not $version) { Write-Host 'CDP never answered on /json/version.' -ForegroundColor Red }
else { Write-Host "browser: $($version.Browser)" -ForegroundColor Green }

$page = $null
$list = Get-JsonQuiet "http://127.0.0.1:$Port/json/list"
if ($list) { $page = @($list | Where-Object { $_.type -eq 'page' -and $_.webSocketDebuggerUrl })[0] }
$wsUrl = if ($page) { [string]$page.webSocketDebuggerUrl } else { "ws://127.0.0.1:$Port/devtools/browser/whatever" }
Write-Host "ws target: $wsUrl"

function Invoke-RawHandshake {
    param([string]$Url, [string]$Origin, [string]$Protocol)

    $u = [uri]$Url
    $client = [System.Net.Sockets.TcpClient]::new()
    $client.ReceiveTimeout = 4000
    $client.SendTimeout = 4000
    $client.Connect($u.Host, $u.Port)
    $stream = $client.GetStream()

    $rnd = New-Object byte[] 16
    [System.Random]::new(4).NextBytes($rnd)
    $key = [Convert]::ToBase64String($rnd)

    $lines = @(
        "GET $($u.PathAndQuery) HTTP/1.1"
        "Host: $($u.Host):$($u.Port)"
        'Upgrade: websocket'
        'Connection: Upgrade'
        "Sec-WebSocket-Key: $key"
        'Sec-WebSocket-Version: 13'
    )
    if ($Origin) { $lines += "Origin: $Origin" }
    if ($Protocol) { $lines += "Sec-WebSocket-Protocol: $Protocol" }
    $req = ($lines -join "`r`n") + "`r`n`r`n"

    $bytes = [System.Text.Encoding]::ASCII.GetBytes($req)
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()

    Start-Sleep -Milliseconds 350
    $buf = New-Object byte[] 16384
    $text = ''
    try {
        $n = $stream.Read($buf, 0, $buf.Length)
        if ($n -gt 0) { $text = [System.Text.Encoding]::UTF8.GetString($buf, 0, $n) }
    } catch {
        $text = 'READ FAILED: ' + $_.Exception.Message
    }
    try { $client.Close() } catch { }
    return $text
}

function Show-Result {
    param([string]$Label, [string]$Response)
    $first = ($Response -split "`r?`n")[0]
    $code = if ($first -match '^HTTP/1\.[01] (\d{3})') { $Matches[1] } else { '???' }
    $colour = if ($code -eq '101') { 'Green' } else { 'Red' }
    Write-Host ("--- {0}: {1} ({2})" -f $Label, $code, $first) -ForegroundColor $colour
    # The reason lives in the body for a DevTools 500.
    $body = ($Response -split "`r?`n`r?`n", 2)[1]
    if ($body) {
        $flat = ($body -replace '\s+', ' ').Trim()
        if ($flat.Length -gt 500) { $flat = $flat.Substring(0, 500) + '...' }
        Write-Host ("    body: " + $flat)
    }
}

$variants = @(
    @{ Label = 'no Origin';             Origin = $null }
    @{ Label = 'Origin 127.0.0.1';      Origin = "http://127.0.0.1:$Port" }
    @{ Label = 'Origin localhost';      Origin = "http://localhost:$Port" }
    @{ Label = 'Origin null';           Origin = 'null' }
    @{ Label = 'Origin example.com';    Origin = 'https://example.com' }
    @{ Label = 'Origin + subprotocol';  Origin = 'https://example.com'; Protocol = 'chat' }
)

foreach ($v in $variants) {
    try {
        $resp = Invoke-RawHandshake -Url $wsUrl -Origin $v.Origin -Protocol $v.Protocol
        Show-Result -Label $v.Label -Response $resp
    } catch {
        Write-Host ("--- {0}: threw {1}" -f $v.Label, $_.Exception.Message) -ForegroundColor Red
    }
}

# The exact client cdp.psm1 uses, for comparison.
Write-Host '--- .NET ClientWebSocket (what cdp.psm1 uses)' -ForegroundColor Cyan
$ws = [System.Net.WebSockets.ClientWebSocket]::new()
$cts = [System.Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(6))
try {
    $null = $ws.ConnectAsync([uri]$wsUrl, $cts.Token).GetAwaiter().GetResult()
    Write-Host "    state: $($ws.State)" -ForegroundColor Green
} catch {
    Write-Host ("    failed: " + $_.Exception.GetBaseException().Message) -ForegroundColor Red
} finally {
    $cts.Dispose()
    try { $ws.Dispose() } catch { }
}

# Leave nothing behind.
try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch { }
Get-CimInstance Win32_Process -Filter "Name='msedge.exe'" |
    Where-Object { $_.CommandLine -and $_.CommandLine -like "*$profileDir*" } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Start-Sleep -Milliseconds 500
try { Remove-Item -LiteralPath $profileDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
Write-Host 'cleaned up.'
