[CmdletBinding()]
param(
    [string]$BaseUrl = $env:DAWN_URL,
    [string]$PairingCode = $env:DAWN_PAIRING_CODE,
    [string]$Name = 'Sally',
    [switch]$SelfTest,
    [switch]$Once,
    [switch]$NoGui,
    [switch]$DebugLog,
    [object]$InternalUiEvents,
    [object]$InternalStopEvent,
    [switch]$InternalGui
)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$script:MaxXmlChars = 1048576
$script:MaxFindings = 5000
$sharedUiEventsVariable = Get-Variable -Name 'SallySharedUiEvents' -Scope Global -ErrorAction SilentlyContinue
$sharedStopEventVariable = Get-Variable -Name 'SallySharedStopEvent' -Scope Global -ErrorAction SilentlyContinue
$sharedUiEvents = $null
$sharedStopEvent = $null
if ($sharedUiEventsVariable) { $sharedUiEvents = $sharedUiEventsVariable.Value }
if ($sharedStopEventVariable) { $sharedStopEvent = $sharedStopEventVariable.Value }
if ($null -ne $InternalUiEvents) { $script:UiEvents = $InternalUiEvents }
elseif ($null -ne $sharedUiEvents) { $script:UiEvents = $sharedUiEvents }
else { $script:UiEvents = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]' }
if ($null -ne $InternalStopEvent) { $script:StopEvent = $InternalStopEvent }
elseif ($null -ne $sharedStopEvent) { $script:StopEvent = $sharedStopEvent }
else { $script:StopEvent = New-Object System.Threading.ManualResetEvent($false) }
$script:DebugLogPath = $null
$script:CloseWhenStopped = $false
$script:GuiActive = [bool]$InternalGui

function Publish-SallyEvent {
    param(
        [string]$Type,
        [string]$Text = '',
        [int]$Percent = -1,
        [object]$Data = $null
    )
    $entry = [pscustomobject]@{
        Type = $Type
        Text = $Text
        Percent = $Percent
        Data = $Data
        Timestamp = [DateTime]::Now
    }
    if ($Type -in @('activity', 'error')) { Write-Host $Text }
    if ($null -ne $script:UiEvents) { $script:UiEvents.Enqueue($entry) }
    if ($script:DebugLogPath) {
        try {
            if ((Test-Path -LiteralPath $script:DebugLogPath) -and
                (Get-Item -LiteralPath $script:DebugLogPath).Length -gt 2097152) {
                $previousLog = $script:DebugLogPath + '.1'
                Remove-Item -LiteralPath $previousLog -Force -ErrorAction SilentlyContinue
                Move-Item -LiteralPath $script:DebugLogPath -Destination $previousLog -Force
            }
            $line = '[{0:yyyy-MM-dd HH:mm:ss.fff}] [{1}] {2}' -f $entry.Timestamp, $Type.ToUpperInvariant(), $Text
            [IO.File]::AppendAllText($script:DebugLogPath, $line + [Environment]::NewLine)
        }
        catch { }
    }
}

function Request-SallyInput {
    param([string]$Prompt, [string]$Default = '', [switch]$Confirm)
    if (-not $script:GuiActive) {
        $promptText = if ($Default) { '{0} [{1}]' -f $Prompt, $Default } else { $Prompt }
        $answer = Read-Host $promptText
        if (-not $answer -and $Default) { return $Default }
        return $answer
    }
    $signal = New-Object System.Threading.ManualResetEvent($false)
    $request = [pscustomobject]@{
        Type = 'prompt'; Text = $Prompt; Default = $Default; Confirm = [bool]$Confirm
        Signal = $signal; Result = $null
    }
    $script:UiEvents.Enqueue($request)
    try {
        while (-not $signal.WaitOne(250)) {
            if ($script:StopEvent.WaitOne(0)) { return '' }
        }
        return [string]$request.Result
    }
    finally { $signal.Dispose() }
}

function Convert-IPv4ToNumber([string]$Address) {
    $parsed = $null
    if (-not [Net.IPAddress]::TryParse($Address, [ref]$parsed) -or
        $parsed.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) {
        throw 'Invalid IPv4 address.'
    }
    $b = $parsed.GetAddressBytes()
    return ([uint64]$b[0] * 16777216) + ([uint64]$b[1] * 65536) +
        ([uint64]$b[2] * 256) + [uint64]$b[3]
}

function Convert-NumberToIPv4([uint64]$Value) {
    return ('{0}.{1}.{2}.{3}' -f [int](($Value -shr 24) -band 255),
        [int](($Value -shr 16) -band 255), [int](($Value -shr 8) -band 255),
        [int]($Value -band 255))
}

function Get-IPv4Range([string]$Cidr) {
    if ($Cidr -notmatch '^([^/]+)/([0-9]{1,2})$') { throw 'CIDR must be IPv4/prefix.' }
    $address = Convert-IPv4ToNumber $Matches[1]
    $prefix = [int]$Matches[2]
    if ($prefix -lt 0 -or $prefix -gt 32) { throw 'IPv4 prefix must be 0 through 32.' }
    [uint64]$size = [uint64][math]::Pow(2, 32 - $prefix)
    [uint64]$network = [uint64]([math]::Floor($address / $size) * $size)
    [uint64]$broadcast = $network + $size - 1
    [uint64]$first = $network
    [uint64]$last = $broadcast
    if ($prefix -ge 1 -and $prefix -le 30) { $first++; $last-- }
    return [pscustomobject]@{ Network=$network; Broadcast=$broadcast; Prefix=$prefix; First=$first; Last=$last; Count=($last - $first + 1) }
}

function Get-ValidatedTargets([string]$Target) {
    if (-not $Target -or $Target -match '[\s;|&<>`$()"'']') { throw 'Invalid target.' }
    $result = New-Object 'System.Collections.Generic.List[string]'
    $targetCount = 0
    $tokens = $Target.Split(',')
    if ($tokens.Count -gt 64) { throw 'Too many target entries.' }

    foreach ($raw in $tokens) {
        $token = $raw.Trim()
        if (-not $token -or $token.StartsWith('-')) { throw 'Invalid target entry.' }
        if ($token.Contains('/')) {
            $range = Get-IPv4Range $token
            if ($range.Count -gt 4094) { throw 'Target CIDR exceeds 4094 usable hosts.' }
            if (($targetCount + $range.Count) -gt 4094) { throw 'Resolved target count exceeds 4094 hosts.' }
            $targetCount += [int]$range.Count
            $result.Add($token)
            continue
        }

        $ip = $null
        if ([Net.IPAddress]::TryParse($token, [ref]$ip)) {
            if ($ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) { throw 'Target must use IPv4.' }
            $targetCount++
            if ($targetCount -gt 4094) { throw 'Resolved target count exceeds 4094 hosts.' }
            $result.Add($ip.ToString())
            continue
        }

        if ($token.Length -gt 253 -or
            $token -notmatch '^(?=.{1,253}$)([A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)(\.([A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?))*\.?$') {
            throw 'Target must be an IPv4 address, CIDR, or hostname.'
        }
        try {
            $addresses = @([Net.Dns]::GetHostAddresses($token) |
                Where-Object { $_.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork } |
                ForEach-Object { $_.ToString() } | Sort-Object -Unique)
        }
        catch { throw 'Hostname resolution failed.' }
        if (-not $addresses) { throw 'Hostname returned no IPv4 addresses.' }
        foreach ($address in $addresses) {
            $targetCount++
            if ($targetCount -gt 4094) { throw 'Resolved target count exceeds 4094 hosts.' }
            $result.Add($address)
        }
    }

    $unique = @($result | Select-Object -Unique)
    if ($unique.Count -eq 0 -or $unique.Count -gt 4094) { throw 'Resolved target count is outside the allowed range.' }
    return $unique
}

function Test-PortList([string]$Ports) {
    if ($Ports -notmatch '^(?:\d{1,5}(?:-\d{1,5})?)(?:,\d{1,5}(?:-\d{1,5})?)*$') { return $false }
    foreach ($part in $Ports.Split(',')) {
        $ends = $part.Split('-')
        $first = [int]$ends[0]
        $last = if ($ends.Count -eq 2) { [int]$ends[1] } else { $first }
        if ($first -lt 1 -or $last -gt 65535 -or $last -lt $first -or ($last - $first) -gt 1023) { return $false }
    }
    return $true
}

function Get-ValidatedNmapArgs {
    param([string]$Mode, [object[]]$NmapArguments)
    $a = @($NmapArguments | ForEach-Object { [string]$_ })
    switch ($Mode) {
        'passive' {
            $expected = @('-sn','-Pn','-T4','--max-retries','1','-oX','-')
            if (($a -join '|') -cne ($expected -join '|')) { throw 'Invalid passive Nmap profile.' }
            return $expected
        }
        'intrusive' {
            $expected = @('-sV','-sC','-Pn','-T4','--max-retries','1','-oX','-')
            if (($a -join '|') -cne ($expected -join '|')) { throw 'Invalid intrusive Nmap profile.' }
            return $expected
        }
        'full_infiltration' {
            $discovery = @('-sV','-sC','-Pn','-T4','--max-retries','1','-oX','-')
            if (($a -join '|') -ceq ($discovery -join '|')) { return $discovery }
            $prefix = @('-sV','-sC','-A','-Pn','-T4','--max-retries','1','--script-timeout','20s','-p')
            if ($a.Count -ne 14) { throw 'Invalid full-infiltration Nmap profile.' }
            for ($i=0; $i -lt $prefix.Count; $i++) { if ($a[$i] -cne $prefix[$i]) { throw 'Invalid full-infiltration Nmap profile.' } }
            if (-not (Test-PortList $a[10]) -or $a[11] -cne '-oX' -or $a[12] -cne '-' -or $a[13] -cne '--script=vuln') {
                throw 'Invalid full-infiltration Nmap profile.'
            }
            return $a
        }
        default { throw 'Unsupported scan mode.' }
    }
}

function Invoke-TokenTest {
    if ((Get-ApiBaseUrl 'https://dawn.example') -cne 'https://dawn.example/dawnui' -or
        (Get-ApiBaseUrl 'https://dawn.example/dawnui/') -cne 'https://dawn.example/dawnui') {
        throw 'Dawn HTTPS base URL normalization self-test failed.'
    }
    $range = Get-IPv4Range '192.168.122.16/23'
    if ($range.Count -ne 510 -or (Convert-NumberToIPv4 $range.First) -cne '192.168.122.1' -or
        (Convert-NumberToIPv4 $range.Last) -cne '192.168.123.254') { throw 'CIDR /23 self-test failed.' }
    $targets = @(Get-ValidatedTargets '192.168.122.16/23')
    if ($targets.Count -ne 1 -or $targets[0] -cne '192.168.122.16/23') {
        throw 'CIDR validation self-test failed.'
    }
    $unlistedTarget = @(Get-ValidatedTargets '192.168.124.1')
    if ($unlistedTarget.Count -ne 1 -or $unlistedTarget[0] -cne '192.168.124.1') {
        throw 'Operator-managed target validation self-test failed.'
    }
    $unsafeRejected = $false
    try { [void](Get-ValidatedTargets '192.168.124.1;whoami') } catch { $unsafeRejected = $true }
    if (-not $unsafeRejected) { throw 'Unsafe target self-test failed.' }
    [void](Get-ValidatedNmapArgs 'passive' @('-sn','-Pn','-T4','--max-retries','1','-oX','-'))
    [void](Get-ValidatedNmapArgs 'intrusive' @('-sV','-sC','-Pn','-T4','--max-retries','1','-oX','-'))
    [void](Get-ValidatedNmapArgs 'full_infiltration' @('-sV','-sC','-Pn','-T4','--max-retries','1','-oX','-'))
    [void](Get-ValidatedNmapArgs 'full_infiltration' @('-sV','-sC','-A','-Pn','-T4','--max-retries','1','--script-timeout','20s','-p','80,443','-oX','-','--script=vuln'))
    $unsafeRejected = $false
    try { [void](Get-ValidatedNmapArgs 'intrusive' @('-sV','-oA','out')) } catch { $unsafeRejected = $true }
    if (-not $unsafeRejected) { throw 'Nmap allowlist self-test failed.' }
    $xmlFindings = @(ConvertFrom-NmapXml '<?xml version="1.0"?><!DOCTYPE nmaprun><nmaprun><host><status state="up"/><address addr="192.0.2.7" addrtype="ipv4"/><ports><port protocol="tcp" portid="443"><state state="open"/><service name="https"/></port></ports></host><host><status state="up"/><address addr="192.0.2.8" addrtype="ipv4"/></host></nmaprun>')
    # --- Nmap-free fallback self-tests ---
    $fallbackPorts = @(Get-SallyFallbackPortList 'intrusive' @())
    if ($fallbackPorts.Count -lt 20) { throw 'Fallback port list self-test failed.' }
    if (@(Get-SallyFallbackPortList 'passive' @()).Count -ne 0) { throw 'Fallback passive mode must not probe ports.' }
    $honouredPorts = @(Get-SallyFallbackPortList 'full_infiltration' @('-sV','-p','80,443-445','-oX','-'))
    if ($honouredPorts.Count -ne 4 -or $honouredPorts[1] -ne 443 -or $honouredPorts[3] -ne 445) {
        throw 'Fallback -p list self-test failed.'
    }
    $fallbackXml = ConvertTo-SallyNmapXml @('192.0.2.10','192.0.2.11') @(,[pscustomobject]@{ Address='192.0.2.10'; Port=443 })
    if ($fallbackXml -notmatch 'scanner="sally-fallback"') { throw 'Fallback XML header self-test failed.' }
    if ($fallbackXml -match 'product=') { throw 'Fallback XML must never invent a product.' }
    # One host with an open port (1 finding) plus one host with none (1
    # host-discovery finding) = 2 rows, not 3.
    $fallbackParsed = @(ConvertFrom-NmapXml $fallbackXml)
    if ($fallbackParsed.Count -ne 2) { throw 'Fallback XML must round-trip through the parser.' }
    if ($fallbackParsed[0].service -cne 'https' -or $fallbackParsed[0].product -cne '') { throw 'Fallback service-name self-test failed.' }
    if ($fallbackParsed[1].state -cne 'host_discovery') { throw 'Fallback host-discovery finding self-test failed.' }
    $escapedXml = ConvertTo-SallyNmapXml @('192.0.2.1&<test>') @()
    if ($escapedXml -notmatch '&amp;' -or $escapedXml -notmatch '&lt;test&gt;') { throw 'Fallback XML escaping self-test failed.' }
    $sweepRange = @(Get-SallyFallbackSweepRange '192.168.123.50')
    if ($sweepRange.Count -ne 254 -or $sweepRange[0] -cne '192.168.123.1') { throw 'Fallback sweep-range self-test failed.' }
    if (@(Get-SallyFallbackSweepRange $null).Count -ne 0) { throw 'Fallback sweep-range must be empty without a local address.' }
    $singleTargetSweep = @('192.0.2.222')
    $routabilityChecked = @(Get-SallyFallbackLiveHosts $singleTargetSweep 300)
    if ($routabilityChecked.Count -gt 1) { throw 'Fallback liveness must not union the ARP cache for a single host.' }
    # Loopback is always up, so it is a deterministic liveness fixture.
    if (@(Get-SallyFallbackLiveHosts @('127.0.0.1') 400).Count -ne 1) { throw 'Fallback liveness self-test failed.' }
    $closedProbe = @(Test-SallyFallbackPorts @('127.0.0.1') @(9) 500)
    if ($closedProbe.Count -ne 0) { throw 'Fallback must not report a closed port as open.' }
    $roundTripHost = Invoke-SallyFallbackScan -Targets @('127.0.0.1') -Mode 'passive'
    if ($roundTripHost.Hosts -ne 1 -or $roundTripHost.OpenPorts -ne 0) { throw 'Fallback passive scan must report hosts and no ports.' }
    if (@(ConvertFrom-NmapXml $roundTripHost.Xml).Count -ne 1) { throw 'Fallback passive XML must round-trip.' }
    if ($xmlFindings.Count -ne 2 -or $xmlFindings[0].host -cne '192.0.2.7' -or
        $xmlFindings[0].port -ne 443 -or $xmlFindings[1].state -cne 'host_discovery') {
        throw 'Nmap XML parsing self-test failed.'
    }
    $runner = [SallyProcessRunnerV2]::Run($env:ComSpec, '/c echo sally-self-test', 5000, 1024, $null)
    if ($runner.TimedOut -or $runner.ExitCode -ne 0 -or $runner.Stdout -notmatch 'sally-self-test') {
        throw 'Nmap process runner self-test failed.'
    }
    Write-Output 'Sally self-test passed.'
}

function Get-ApiBaseUrl([string]$Value) {
    $candidate = [string]$Value
    while ($true) {
        if (-not $candidate.Trim()) {
            $defaultUrl = if ($env:DAWN_URL) { $env:DAWN_URL } else { 'https://your-host.tailnet.ts.net:8443/dawnui' }
            $candidate = Request-SallyInput 'Dawn private HTTPS URL (press Enter to use default)' $defaultUrl
            if (-not $candidate.Trim()) {
                throw "Dawn URL is required. Open Dawn through its HTTPS address and run the command from Agents, or set DAWN_URL to that HTTPS URL."
            }
        }
        $uri = $null
        $reason = ''
        if (-not [Uri]::TryCreate($candidate.Trim(), [UriKind]::Absolute, [ref]$uri)) {
            $reason = 'That is not a full URL.'
        }
        elseif ($uri.Scheme -cne 'https') {
            $reason = 'Dawn URL must use HTTPS. Do not use the sidecar HTTP port (:5000) or a plain HTTP router address.'
        }
        elseif ($uri.UserInfo -or $uri.Query -or $uri.Fragment) {
            $reason = 'Dawn URL must not include credentials, a query string, or a fragment.'
        }
        else {
            $base = $uri.GetLeftPart([UriPartial]::Authority) + $uri.AbsolutePath.TrimEnd('/')
            if ($base -notmatch '/dawnui$') { $base += '/dawnui' }
            return $base
        }
        Publish-SallyEvent 'error' ($reason + ' Enter the HTTPS address shown in Dawn, usually ending in /dawnui.')
        $candidate = Request-SallyInput ($reason + "`nEnter Dawn's private HTTPS URL (for example https://your-host/dawnui)")
        if (-not $candidate.Trim()) {
            throw ($reason + ' Use the HTTPS address shown in Dawn, usually ending in /dawnui.')
        }
    }
}

function Get-UnixTimestamp {
    $epoch = [DateTime]::SpecifyKind([datetime]'1970-01-01', [DateTimeKind]::Utc)
    return ([DateTime]::UtcNow - $epoch).TotalSeconds
}

function Invoke-DawnJson {
    param([string]$Method, [string]$Path, [hashtable]$Headers, [object]$Body, [int]$TimeoutSec = 35)
    if ($Path -notmatch '^/api/agent/') { throw 'Invalid Dawn agent API path.' }
    $request = [System.Net.WebRequest]::Create([Uri]($script:BaseUrl + $Path)) -as [System.Net.HttpWebRequest]
    if (-not $request) { throw 'Could not create the Dawn HTTPS request.' }
    $request.Method = $Method
    $request.Accept = 'application/json'
    $request.AllowAutoRedirect = $false
    $request.Timeout = [math]::Max(1000, $TimeoutSec * 1000)
    $request.ReadWriteTimeout = [math]::Max(1000, $TimeoutSec * 1000)
    foreach ($headerName in @('X-Agent-Token', 'X-Agent-Pairing')) {
        if ($Headers -and $Headers.ContainsKey($headerName) -and $Headers[$headerName]) {
            $request.Headers[$headerName] = [string]$Headers[$headerName]
        }
    }
    if ($null -ne $Body -and $Method -notin @('GET', 'HEAD')) {
        $request.ContentType = 'application/json'
        $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Body -Depth 12 -Compress))
        $request.ContentLength = $bytes.Length
        $requestStream = $null
        try {
            $requestStream = $request.GetRequestStream()
            $requestStream.Write($bytes, 0, $bytes.Length)
        }
        finally {
            if ($requestStream) { $requestStream.Dispose() }
        }
    }

    $response = $null
    try {
        $response = $request.GetResponse()
    }
    catch {
        $caught = $_
        $failure = $caught.Exception
        while ($failure -and $null -eq $response) {
            if ($failure -is [Net.WebException]) {
                $response = $failure.Response
            }
            elseif ($failure.PSObject.Properties['Response']) {
                $response = $failure.Response
            }
            if ($null -eq $response) { $failure = $failure.InnerException }
        }
        if ($null -eq $response) {
            if ($script:DebugLogPath) {
                Publish-SallyEvent 'debug' ("HTTP {0} {1} failed: {2}" -f $Method, $Path, $caught.Exception.GetBaseException().Message)
            }
            throw 'Dawn HTTPS request failed; check the URL, certificate trust, and connectivity.'
        }
    }

    try {
        $raw = ''
        $responseStream = $response.GetResponseStream()
        if ($responseStream) {
            $reader = New-Object System.IO.StreamReader($responseStream, [Text.Encoding]::UTF8)
            try { $raw = $reader.ReadToEnd() }
            finally { $reader.Dispose() }
        }
        $parsedBody = $null
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            try { $parsedBody = ConvertFrom-Json -InputObject $raw }
            catch { $parsedBody = $null }
        }
        return [pscustomobject]@{ Status = [int]$response.StatusCode; Body = $parsedBody }
    }
    finally {
        if ($response) { $response.Dispose() }
    }
}

function Get-CredentialPath {
    if ([string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) { throw 'LOCALAPPDATA is unavailable.' }
    $directory = Join-Path $env:LOCALAPPDATA 'DawnAgent'
    if (-not (Test-Path -LiteralPath $directory)) { [void](New-Item -ItemType Directory -Path $directory -Force) }
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    if (-not $sid) { throw 'Unable to determine current Windows account.' }
    & icacls.exe $directory '/inheritance:r' '/grant:r' ('*{0}:(OI)(CI)F' -f $sid) '*S-1-5-18:(OI)(CI)F' *> $null
    if ($LASTEXITCODE -ne 0) { throw 'Unable to secure Sally credential directory.' }
    return Join-Path $directory 'credentials.json'
}

function Get-NmapExecutable {
    $command = Get-Command nmap.exe -ErrorAction SilentlyContinue
    if ($command -and $command.Source) { return $command.Source }
    $candidates = @(
        (Join-Path $env:ProgramFiles 'Nmap\nmap.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Nmap\nmap.exe')
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) { return $candidate }
    }
    return $null
}

function Install-NmapInteractively {
    $answer = Request-SallyInput 'Nmap is missing. Download and install the official signed package now?' -Confirm
    if ($answer -notmatch '^(y|yes)$') { throw 'Nmap installation declined.' }
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $page = Invoke-WebRequest -Uri 'https://nmap.org/download.html' -UseBasicParsing -TimeoutSec 30
    if ($page.BaseResponse.ResponseUri.Scheme -ne 'https' -or $page.BaseResponse.ResponseUri.Host -ne 'nmap.org') {
        throw 'Could not verify the official Nmap download page.'
    }
    $match = [regex]::Match([string]$page.Content, '(?i)href=["''](?<path>(?:https://nmap\.org)?/dist/nmap-[0-9]+(?:\.[0-9]+)*-setup\.exe)["'']')
    if (-not $match.Success) { throw 'No official Windows Nmap installer link was found.' }
    $downloadUrl = $match.Groups['path'].Value
    if ($downloadUrl.StartsWith('/')) { $downloadUrl = 'https://nmap.org' + $downloadUrl }
    $downloadUri = [Uri]$downloadUrl
    if ($downloadUri.Scheme -ne 'https' -or $downloadUri.Host -ne 'nmap.org') { throw 'Nmap installer URL is not on nmap.org.' }
    $installer = Join-Path $env:TEMP ('nmap-' + [guid]::NewGuid().ToString('N') + '.exe')
    try {
        $download = Invoke-WebRequest -Uri $downloadUrl -OutFile $installer -UseBasicParsing -TimeoutSec 120
        if ($download.BaseResponse.ResponseUri.Scheme -ne 'https' -or $download.BaseResponse.ResponseUri.Host -ne 'nmap.org') {
            throw 'Nmap installer download redirected away from nmap.org.'
        }
        $signature = Get-AuthenticodeSignature -FilePath $installer
        if ($signature.Status -ne [Management.Automation.SignatureStatus]::Valid) {
            throw 'Nmap installer signature is invalid.'
        }
        if ($signature.SignerCertificate.Subject -notmatch '(?i)Insecure\.Com') {
            throw 'Nmap installer is not signed by the expected Nmap publisher.'
        }
        Write-Host 'The signed official Nmap installer will open. Review its Npcap/admin prompts.'
        $process = Start-Process -FilePath $installer -Verb RunAs -Wait -PassThru
        if ($process.ExitCode -ne 0) { throw 'Nmap installation failed.' }
    }
    finally { Remove-Item -LiteralPath $installer -Force -ErrorAction SilentlyContinue }
    $path = Get-NmapExecutable
    if (-not $path) { throw 'Nmap was not found after installation.' }
    return $path
}

if (-not ('SallyProcessRunnerV2' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
public sealed class SallyRunResultV2 {
    public int ExitCode;
    public string Stdout;
    public string Stderr;
    public bool TimedOut;
    public bool Truncated;
    public bool Cancelled;
}
public static class SallyProcessRunnerV2 {
    private static void Drain(StreamReader reader, StringBuilder output, int limit, bool[] truncated) {
        char[] buffer = new char[4096];
        int count;
        while ((count = reader.Read(buffer, 0, buffer.Length)) > 0) {
            lock (output) {
                int remaining = limit - output.Length;
                if (remaining > 0) output.Append(buffer, 0, Math.Min(count, remaining));
                if (count > remaining) truncated[0] = true;
            }
        }
    }
    public static SallyRunResultV2 Run(string executable, string arguments, int timeoutMs, int outputLimit, WaitHandle cancelHandle) {
        ProcessStartInfo info = new ProcessStartInfo();
        info.FileName = executable;
        info.Arguments = arguments;
        info.UseShellExecute = false;
        info.CreateNoWindow = true;
        info.RedirectStandardOutput = true;
        info.RedirectStandardError = true;
        Process process = new Process();
        process.StartInfo = info;
        StringBuilder stdout = new StringBuilder();
        StringBuilder stderr = new StringBuilder();
        bool[] outTruncated = new bool[] { false };
        bool[] errTruncated = new bool[] { false };
        SallyRunResultV2 result = new SallyRunResultV2();
        try {
            process.Start();
            Task outTask = Task.Factory.StartNew(() => Drain(process.StandardOutput, stdout, outputLimit, outTruncated), TaskCreationOptions.LongRunning);
            Task errTask = Task.Factory.StartNew(() => Drain(process.StandardError, stderr, 65536, errTruncated), TaskCreationOptions.LongRunning);
            DateTime deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
            while (!process.HasExited) {
                if (cancelHandle != null && cancelHandle.WaitOne(100)) {
                    result.Cancelled = true;
                    try { process.Kill(); } catch { }
                    break;
                }
                int remaining = (int)(deadline - DateTime.UtcNow).TotalMilliseconds;
                if (remaining <= 0) {
                    result.TimedOut = true;
                    try { process.Kill(); } catch { }
                    break;
                }
                process.WaitForExit(Math.Min(250, remaining));
            }
            process.WaitForExit();
            Task.WaitAll(outTask, errTask);
            result.ExitCode = process.ExitCode;
            result.Stdout = stdout.ToString();
            result.Stderr = stderr.ToString();
            result.Truncated = outTruncated[0] || errTruncated[0];
            return result;
        }
        finally {
            if (!process.HasExited) { try { process.Kill(); } catch { } }
            process.Dispose();
        }
    }
}
'@
}

function Invoke-Nmap([string]$NmapPath, [string[]]$Arguments, [int]$TimeoutSeconds = 900) {
    foreach ($argument in $Arguments) {
        if ($argument -match '[\s";&|<>`$()]') { throw 'Unsafe argument reached the Nmap process boundary.' }
    }
    $line = $Arguments -join ' '
    return [SallyProcessRunnerV2]::Run($NmapPath, $line, $TimeoutSeconds * 1000,
        $script:MaxXmlChars, $script:StopEvent)
}

# ---------------------------------------------------------------------------
# Nmap-free fallback scanner
# ---------------------------------------------------------------------------
# Used only when Nmap cannot be installed (no admin rights, locked-down host,
# unsupported platform). It is markedly slower and far less informative: no
# version detection, no NSE scripts, no OS fingerprinting. It answers the same
# two questions - which hosts are up, and which of them answer on a port - and
# emits Nmap-shaped XML so the rest of the pipeline is unchanged.
#
# Deliberately honest: it reports a service NAME from the port number and never
# invents a product or version, because a guessed product would let Dawn's
# module selector treat a guess as a detection.

$script:FallbackServiceNames = @{
    21='ftp'; 22='ssh'; 23='telnet'; 25='smtp'; 53='domain'; 80='http'; 110='pop3';
    111='rpcbind'; 135='msrpc'; 139='netbios-ssn'; 143='imap'; 389='ldap'; 443='https';
    445='microsoft-ds'; 465='smtps'; 514='shell'; 587='submission'; 631='ipp'; 636='ldaps';
    993='imaps'; 995='pop3s'; 1433='ms-sql-s'; 1521='oracle'; 1883='mqtt'; 2049='nfs';
    3000='http'; 3306='mysql'; 3389='ms-wbt-server'; 5000='http'; 5432='postgresql';
    5900='vnc'; 5901='vnc'; 6379='redis'; 8000='http-alt'; 8008='http-alt'; 8080='http-proxy';
    8081='http-alt'; 8443='https-alt'; 8888='http-alt'; 9000='cslistener'; 9090='zeus-admin';
    9100='jetdirect'; 9200='elasticsearch'; 27017='mongod'; 32764='rtspd'; 49152='msrpc'
}

$script:FallbackDefaultPorts = @(
    21,22,23,25,53,80,110,111,135,137,139,143,389,443,445,465,587,636,993,995,
    1433,1883,2049,3000,3306,3389,5000,5432,5900,5901,6379,8000,8008,8080,8081,
    8443,8888,9000,9090,9100,9200,27017,49152
)

$script:FallbackMaxHosts = 254

function Get-SallyFallbackPortList([string]$Mode, [object[]]$NmapArguments) {
    # Honour a -p list supplied by Dawn (used for the deep-scan phase) so the
    # fallback still follows the same port scope Nmap would have used.
    if ($NmapArguments) {
        for ($i = 0; $i -lt ($NmapArguments.Count - 1); $i++) {
            if ([string]$NmapArguments[$i] -ceq '-p' -and (Test-PortList ([string]$NmapArguments[$i + 1]))) {
                $expanded = New-Object 'System.Collections.Generic.List[int]'
                foreach ($part in ([string]$NmapArguments[$i + 1]).Split(',')) {
                    $ends = $part.Split('-')
                    $first = [int]$ends[0]
                    $last = if ($ends.Count -gt 1) { [int]$ends[1] } else { $first }
                    if (($last - $first) -gt 2047) { $last = $first + 2047 }
                    for ($p = $first; $p -le $last; $p++) { $expanded.Add($p) }
                }
                return @($expanded.ToArray() | Select-Object -Unique)
            }
        }
    }
    if ($Mode -ceq 'passive') { return @() }
    return $script:FallbackDefaultPorts
}

function Get-SallyLocalIPv4 {
    try {
        $adapters = [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()
        foreach ($adapter in $adapters) {
            if ($adapter.OperationalStatus -ne [Net.NetworkInformation.OperationalStatus]::Up) { continue }
            foreach ($address in $adapter.GetIPProperties().UnicastAddresses) {
                if ($address.Address.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) { continue }
                $candidate = $address.Address.ToString()
                if ($candidate.StartsWith('127.')) { continue }
                if ($candidate.StartsWith('169.254.')) { continue }
                return $candidate
            }
        }
    }
    catch { }
    return $null
}

function Get-SallyFallbackSweepRange([string]$LocalIPv4) {
    # Derive the local /24 rather than trusting the operator's target, so a
    # single-host scan cannot fan out across the whole estate.
    if (-not $LocalIPv4) { return @() }
    $octets = $LocalIPv4.Split('.')
    if ($octets.Count -ne 4) { return @() }
    $prefix = [string]$octets[0] + '.' + [string]$octets[1] + '.' + [string]$octets[2] + '.'
    $hosts = New-Object 'System.Collections.Generic.List[string]'
    for ($i = 1; $i -le 254; $i++) {
        $hosts.Add($prefix + [string]$i)
        if ($hosts.Count -ge $script:FallbackMaxHosts) { break }
    }
    return @($hosts.ToArray())
}

function Get-SallyFallbackLiveHosts([string[]]$Addresses, [int]$PingTimeoutMs = 400, [switch]$AllowArpMerge) {
    # SendPingAsync (not SendAsync, which returns nothing usable through the
    # PowerShell adapter) fires every probe at once and we wait on the shared
    # completion handle rather than polling each task, so a /24 costs one
    # timeout rather than 254 sequential ones.
    $ping = New-Object Net.NetworkInformation.Ping
    $pending = New-Object 'System.Collections.Generic.List[object]'
    foreach ($address in $Addresses) {
        try {
            $task = $ping.SendPingAsync($address, $PingTimeoutMs)
            if ($task) { $pending.Add([pscustomobject]@{ Address=$address; Task=$task }) }
        }
        catch { }
    }

    if ($pending.Count -gt 0) {
        $handles = New-Object 'System.Collections.Generic.List[object]'
        foreach ($entry in $pending) {
            try {
                $handle = $entry.Task.AsyncWaitHandle
                if ($handle) { $handles.Add([pscustomobject]@{ Handle=$handle; Entry=$entry }) }
            }
            catch { }
        }
        if ($handles.Count -gt 0) {
            $array = [System.Threading.WaitHandle[]]::new($handles.Count)
            for ($i = 0; $i -lt $handles.Count; $i++) { $array[$i] = $handles[$i].Handle }
            try { [void][Threading.WaitHandle]::WaitAll($array, $PingTimeoutMs + 2000) } catch { }
        }
    }

    $live = New-Object 'System.Collections.Generic.List[string]'
    foreach ($entry in $pending) {
        try {
            if ($entry.Task.IsCompleted -and $entry.Task.Result.Status -eq [Net.NetworkInformation.IPStatus]::Success) {
                $live.Add($entry.Address)
            }
        }
        catch { }
    }
    try { $ping.Dispose() } catch { }

    # A ping sweep misses anything that drops ICMP. The local ARP cache catches
    # neighbours we have recently spoken to, so union the two - but only within
    # the /24 actually being swept, and never when the caller asked about one
    # specific host.
    if ($AllowArpMerge -and $Addresses.Count -gt 1) {
        try {
            $prefix = ($Addresses[0].Split('.'))[0..2] -join '.'
            $wanted = New-Object 'System.Collections.Generic.HashSet[string]'
            foreach ($address in $Addresses) { [void]$wanted.Add([string]$address) }
            $arp = & arp.exe -a 2>$null
            foreach ($line in $arp) {
                if ($line -match '(?<ip>\d{1,3}(?:\.\d{1,3}){3})\s+([0-9a-f]{2}-){5}[0-9a-f]{2}') {
                    $candidate = $Matches['ip']
                    $candidatePrefix = ($candidate.Split('.'))[0..2] -join '.'
                    if ($candidatePrefix -eq $prefix -and $wanted.Contains($candidate) -and -not $live.Contains($candidate)) {
                        $live.Add($candidate)
                    }
                }
            }
        }
        catch { }
    }
    return @($live.ToArray() | Sort-Object -Unique)
}

function Test-SallyFallbackPorts([string[]]$Targets, [int[]]$Ports, [int]$ConnectTimeoutMs = 900, [int]$BatchSize = 200) {
    $open = New-Object 'System.Collections.Generic.List[object]'
    if (-not $Targets -or -not $Ports) { return @($open.ToArray()) }
    # '$host' is a reserved automatic variable in PowerShell, so the per-pair
    # field is named Address instead.
    $pairs = New-Object 'System.Collections.Generic.List[object]'
    foreach ($target in $Targets) {
        foreach ($port in $Ports) { $pairs.Add([pscustomobject]@{ Address=$target; Port=[int]$port }) }
    }

    for ($offset = 0; $offset -lt $pairs.Count; $offset += $BatchSize) {
        if ($script:StopEvent.WaitOne(0)) { break }
        $last = [math]::Min($offset + $BatchSize - 1, $pairs.Count - 1)
        $slice = @($pairs[$offset..$last])
        $entries = New-Object 'System.Collections.Generic.List[object]'
        $handles = New-Object 'System.Collections.Generic.List[object]'
        foreach ($pair in $slice) {
            try {
                $address = [Net.IPAddress]::Parse($pair.Address)
                $socket = New-Object Net.Sockets.Socket([Net.Sockets.AddressFamily]::InterNetwork, [Net.Sockets.SocketType]::Stream, [Net.Sockets.ProtocolType]::Tcp)
                # The wait handle lives on the IAsyncResult, not on the Socket.
                # Reading $socket.AsyncWaitHandle throws, which previously meant
                # the batch never waited and fast connects were missed.
                $asyncResult = $socket.BeginConnect($address, $pair.Port, $null, $null)
                $entry = [pscustomobject]@{ Socket=$socket; Pair=$pair; Async=$asyncResult }
                $entries.Add($entry)
                if ($asyncResult) { $handles.Add($asyncResult.AsyncWaitHandle) }
            }
            catch {
                try { if ($socket) { $socket.Close() } } catch { }
            }
        }
        if ($handles.Count -gt 0) {
            $array = [System.Threading.WaitHandle[]]::new($handles.Count)
            for ($i = 0; $i -lt $handles.Count; $i++) { $array[$i] = $handles[$i] }
            try { [void][Threading.WaitHandle]::WaitAll($array, $ConnectTimeoutMs) } catch { }
        }

        # Anything whose connect had not completed by the batch deadline is
        # retried once on its own. WaitAll gives up on the whole batch when the
        # slowest entry is still pending, which otherwise loses fast responders.
        $unfinished = New-Object 'System.Collections.Generic.List[object]'
        foreach ($entry in $entries) {
            $connected = $false
            $settled = $false
            try {
                if ($entry.Socket.Connected) { $connected = $true; $settled = $true }
                elseif ($entry.Async -and $entry.Async.AsyncWaitHandle.WaitOne(0)) {
                    $entry.Socket.EndConnect($entry.Async)
                    $connected = $entry.Socket.Connected
                    $settled = $true
                }
            }
            catch { $settled = $true }
            if ($connected) { $open.Add($entry.Pair) }
            try { $entry.Socket.Close() } catch { }
            if (-not $settled) { $unfinished.Add($entry.Pair) }
        }

        foreach ($pair in $unfinished) {
            $connected = $false
            $socket = $null
            try {
                $address = [Net.IPAddress]::Parse($pair.Address)
                $socket = New-Object Net.Sockets.Socket([Net.Sockets.AddressFamily]::InterNetwork, [Net.Sockets.SocketType]::Stream, [Net.Sockets.ProtocolType]::Tcp)
                $asyncResult = $socket.BeginConnect($address, $pair.Port, $null, $null)
                if ($asyncResult -and $asyncResult.AsyncWaitHandle.WaitOne($ConnectTimeoutMs)) {
                    $socket.EndConnect($asyncResult)
                    $connected = $socket.Connected
                }
            }
            catch { $connected = $false }
            finally { try { if ($socket) { $socket.Close() } } catch { } }
            if ($connected) { $open.Add($pair) }
        }
    }
    return @($open.ToArray())
}

function ConvertTo-SallyNmapXml([object[]]$LiveHosts, [object[]]$OpenPorts) {
    # Emits the same subset of Nmap's XML that ConvertFrom-NmapXml consumes, so
    # Dawn's parser, report and product-aware module selection need no changes.
    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('<?xml version="1.0" encoding="UTF-8"?>')
    [void]$builder.Append('<nmaprun scanner="sally-fallback" args="fallback" start="0" version="7.0">')
    # Normalise both inputs: a single-element array passed positionally collapses
    # to a scalar, which would break .Count under StrictMode.
    $hostList = @($LiveHosts)
    $portList = @($OpenPorts)
    $withPorts = @{}
    foreach ($pair in $portList) {
        if (-not $pair) { continue }
        if (-not $withPorts.ContainsKey($pair.Address)) { $withPorts[$pair.Address] = New-Object 'System.Collections.Generic.List[int]' }
        $withPorts[$pair.Address].Add([int]$pair.Port)
    }
    foreach ($liveHost in $hostList) {
        [void]$builder.Append('<host><status state="up" reason="salley-fallback"/>')
        [void]$builder.Append('<address addr="' + [Security.SecurityElement]::Escape([string]$liveHost) + '" addrtype="ipv4"/>')
        # Wrap the whole conditional: an if-expression unrolls a single-element
        # array into a scalar, which then has no .Count under StrictMode.
        $ports = @(if ($withPorts.ContainsKey($liveHost)) { $withPorts[$liveHost] | Sort-Object -Unique })
        if ($ports.Count -gt 0) {
            [void]$builder.Append('<ports>')
            foreach ($port in $ports) {
                $name = if ($script:FallbackServiceNames.ContainsKey([int]$port)) { $script:FallbackServiceNames[[int]$port] } else { '' }
                [void]$builder.Append('<port protocol="tcp" portid="' + [string]$port + '"><state state="open" reason="syn-ack"/>')
                if ($name) { [void]$builder.Append('<service name="' + $name + '" method="table" conf="3"/>') }
                [void]$builder.Append('</port>')
            }
            [void]$builder.Append('</ports>')
        }
        [void]$builder.Append('</host>')
    }
    [void]$builder.Append('</nmaprun>')
    return $builder.ToString()
}

function Invoke-SallyFallbackScan {
    param(
        [string[]]$Targets,
        [string]$Mode = 'passive',
        [object[]]$NmapArguments = @()
    )
    $ports = @(Get-SallyFallbackPortList $Mode $NmapArguments)
    $local = Get-SallyLocalIPv4
    $live = New-Object 'System.Collections.Generic.List[string]'

    # Single explicit host: skip discovery entirely.
    $explicitHost = $null
    if ($Targets.Count -eq 1 -and $Targets[0] -notmatch '/') { $explicitHost = $Targets[0] }

    if ($Mode -ceq 'passive' -and $explicitHost) {
        $live.Add($explicitHost)
    }
    else {
        $candidates = $New = $null
        if ($explicitHost) { $candidates = @($explicitHost) }
        else {
            $sweep = @(Get-SallyFallbackSweepRange $local)
            if ($Targets.Count -eq 1 -and $Targets[0] -match '/') {
                # Restrict the sweep to the operator's CIDR when one was given.
                $range = Get-IPv4Range $Targets[0]
                if ($range.Count -le $script:FallbackMaxHosts) {
                    $filtered = New-Object 'System.Collections.Generic.List[string]'
                    for ($n = $range.First; $n -le $range.Last; $n++) { $filtered.Add((Convert-NumberToIPv4 $n)) }
                    $sweep = @($filtered.ToArray())
                }
                else { $sweep = @() }
            }
            $candidates = $sweep
        }
        if ($candidates.Count -gt 0) {
            $allowMerge = $candidates.Count -gt 1
            foreach ($address in @(Get-SallyFallbackLiveHosts $candidates 400 -AllowArpMerge:$allowMerge)) { $live.Add($address) }
        }
    }

    $open = @()
    if ($live.Count -gt 0 -and $ports.Count -gt 0) {
        $open = @(Test-SallyFallbackPorts $live.ToArray() $ports)
    }
    return [pscustomobject]@{
        Xml = ConvertTo-SallyNmapXml $live.ToArray() $open
        Hosts = $live.Count
        OpenPorts = $open.Count
        PortCount = $ports.Count
    }
}

function ConvertFrom-NmapXml([string]$Xml) {
    $results = New-Object 'System.Collections.Generic.List[object]'
    if (-not $Xml) { return @() }
    $settings = New-Object System.Xml.XmlReaderSettings
    $settings.DtdProcessing = [System.Xml.DtdProcessing]::Ignore
    $settings.XmlResolver = $null
    $stringReader = New-Object System.IO.StringReader($Xml)
    $reader = [System.Xml.XmlReader]::Create($stringReader, $settings)
    try {
        $document = New-Object System.Xml.XmlDocument
        $document.XmlResolver = $null
        $document.Load($reader)
        foreach ($hostNode in $document.SelectNodes('/nmaprun/host')) {
            $hostFindingStart = $results.Count
            $addressNode = $hostNode.SelectSingleNode("address[@addrtype='ipv4']")
            if (-not $addressNode) { $addressNode = $hostNode.SelectSingleNode('address') }
            $hostAddress = if ($addressNode) { [string]$addressNode.GetAttribute('addr') } else { '' }
            $hostStatus = $hostNode.SelectSingleNode('status')
            $hostState = if ($hostStatus) { [string]$hostStatus.GetAttribute('state') } else { 'unknown' }
            foreach ($portNode in $hostNode.SelectNodes('ports/port')) {
                if ($results.Count -ge $script:MaxFindings) { break }
                $portId = 0
                if (-not [int]::TryParse($portNode.GetAttribute('portid'), [ref]$portId)) { continue }
                $stateNode = $portNode.SelectSingleNode('state')
                $serviceNode = $portNode.SelectSingleNode('service')
                $results.Add([pscustomobject]@{
                    host = $hostAddress
                    host_state = $hostState
                    port = $portId
                    protocol = [string]$portNode.GetAttribute('protocol')
                    state = if ($stateNode) { [string]$stateNode.GetAttribute('state') } else { 'unknown' }
                    service = if ($serviceNode) { [string]$serviceNode.GetAttribute('name') } else { '' }
                    product = if ($serviceNode) { [string]$serviceNode.GetAttribute('product') } else { '' }
                    version = if ($serviceNode) { [string]$serviceNode.GetAttribute('version') } else { '' }
                })
            }
            if ($results.Count -eq $hostFindingStart -and $hostAddress) {
                $results.Add([pscustomobject]@{
                    host = $hostAddress
                    host_state = $hostState
                    port = 0
                    protocol = ''
                    state = 'host_discovery'
                    service = 'host discovery'
                    product = ''
                    version = ''
                })
            }
            if ($results.Count -ge $script:MaxFindings) { break }
        }
    }
    finally { $reader.Dispose(); $stringReader.Dispose() }
    return @($results.ToArray())
}

function Save-SallyCredentials([string]$Path, [string]$AgentId, [string]$Token) {
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) { [void](New-Item -ItemType Directory -Path $directory -Force) }
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    & icacls.exe $directory '/inheritance:r' '/grant:r' ('*{0}:(OI)(CI)F' -f $sid) '*S-1-5-18:(OI)(CI)F' *> $null
    if ($LASTEXITCODE -ne 0) { throw 'Unable to restrict the Sally credential directory ACL.' }
    $temporary = $Path + '.tmp'
    $json = ConvertTo-Json -InputObject ([ordered]@{ agent_id=$AgentId; agent_token=$Token }) -Compress
    try {
        [IO.File]::WriteAllText($temporary, $json, (New-Object Text.UTF8Encoding($false)))
        & icacls.exe $temporary '/inheritance:r' '/grant:r' ('*{0}:F' -f $sid) '*S-1-5-18:F' *> $null
        if ($LASTEXITCODE -ne 0) { throw 'ACL update failed.' }
        Move-Item -LiteralPath $temporary -Destination $Path -Force
        & icacls.exe $Path '/inheritance:r' '/grant:r' ('*{0}:F' -f $sid) '*S-1-5-18:F' *> $null
        if ($LASTEXITCODE -ne 0) { throw 'ACL verification failed.' }
    }
    catch {
        Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        throw 'Unable to save Sally credentials securely.'
    }
}

function Start-SallyCore {
    param(
        [string]$BaseUrl = $script:BaseUrl,
        [string]$PairingCode = $script:PairingCode,
        [string]$Name = $script:Name,
        [switch]$Once = $script:Once,
        [switch]$DebugLog = $script:DebugLog
    )
    $BaseUrl = if ($BaseUrl) { $BaseUrl } else { $env:DAWN_URL }
    $PairingCode = if ($PairingCode) { $PairingCode } else { $env:DAWN_PAIRING_CODE }
    Publish-SallyEvent 'stage' 'Initialising Sally' 5
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $script:BaseUrl = Get-ApiBaseUrl $BaseUrl
    $credentialsPath = Get-CredentialPath
    if ($DebugLog) {
        $script:DebugLogPath = Join-Path (Split-Path -Parent $credentialsPath) 'Sally.log'
        Publish-SallyEvent 'activity' ("Debug log: {0}" -f $script:DebugLogPath)
    }
    $agentId = $null
    $agentToken = $null
    if (Test-Path -LiteralPath $credentialsPath -PathType Leaf) {
        try {
            $saved = Get-Content -LiteralPath $credentialsPath -Raw | ConvertFrom-Json
            $agentId = [string]$saved.agent_id
            $agentToken = [string]$saved.agent_token
        }
        catch { Write-Host 'Saved credentials could not be read; Sally will enroll with a fresh pairing code.' }
    }
    if (-not $agentToken) { $agentId = $null }
    if (-not $agentId) { $agentId = [guid]::NewGuid().ToString() }
    if (-not $agentToken -and -not $PairingCode) { $PairingCode = Request-SallyInput 'Enter the one-time Dawn pairing code' }
    if (-not $PairingCode -and -not $agentToken) { throw 'A pairing code is required for first enrollment.' }

    $body = @{ agent_id=$agentId; name=$Name; hostname=$env:COMPUTERNAME; os='Windows'; version='1.0'; remote_addr='' }
    $headers = @{}
    if ($agentToken) { $headers['X-Agent-Token'] = $agentToken }
    else { $headers['X-Agent-Pairing'] = $PairingCode }
    $response = Invoke-DawnJson 'POST' '/api/agent/register' $headers $body
    if ($response.Status -eq 401 -and $agentToken -and -not $PairingCode) {
        $PairingCode = Request-SallyInput 'Saved credential rejected. Enter a fresh pairing code to rotate it'
    }
    if ($response.Status -eq 401 -and $PairingCode) {
        $body.rotate_token = [bool]$agentToken
        $response = Invoke-DawnJson 'POST' '/api/agent/register' @{ 'X-Agent-Pairing'=$PairingCode } $body
    }
    if ($response.Status -lt 200 -or $response.Status -ge 300 -or -not $response.Body.agent_id) {
        throw 'Dawn enrollment failed.'
    }
    $agentId = [string]$response.Body.agent_id
    $issuedToken = $response.Body.PSObject.Properties['agent_token']
    if ($issuedToken -and $issuedToken.Value) { $agentToken = [string]$issuedToken.Value }
    if (-not $agentToken) { throw 'Dawn enrollment returned no scoped agent token.' }
    Save-SallyCredentials $credentialsPath $agentId $agentToken
    $PairingCode = $null
    Remove-Item Env:DAWN_PAIRING_CODE -ErrorAction SilentlyContinue

    # Confirm Dawn connectivity and enrollment before asking to install Nmap.
    # Nmap is strongly preferred: it detects versions, runs NSE scripts and
    # fingerprints operating systems. A declined/failed install falls back to
    # the built-in scanner instead of ending an otherwise-connected agent.
    $script:UseFallbackScanner = $false
    $script:NmapPath = Get-NmapExecutable
    if (-not $script:NmapPath) {
        try { $script:NmapPath = Install-NmapInteractively }
        catch {
            $script:UseFallbackScanner = $true
            Publish-SallyEvent 'activity' ("Nmap unavailable ({0}); using the slower built-in scanner." -f $_.Exception.Message)
            Write-Host ("Nmap unavailable; using the slower built-in scanner. " + $_.Exception.Message)
        }
    }

    $runMode = if ($Once) { 'one-shot poll' } else { 'continuous polling; press Stop to exit' }
    Publish-SallyEvent 'activity' ("Sally {0} enrolled. Targets are operator-managed. Mode: {1}." -f $Name,$runMode)
    Publish-SallyEvent 'stage' 'Connected' 10 ("Agent {0} online" -f $agentId)
    Write-Host ("Sally {0} enrolled. Targets are operator-managed. Mode: {1}." -f $Name,$runMode)
    $poll = '/api/agent/' + [Uri]::EscapeDataString($agentId) + '/jobs?wait=20'
    while (-not $script:StopEvent.WaitOne(0)) {
        Publish-SallyEvent 'stage' 'Polling' 0 'Connected; waiting for a queued job'
        try { $jobResponse = Invoke-DawnJson 'GET' $poll @{ 'X-Agent-Token'=$agentToken } $null 35 }
        catch {
            if ($Once) { throw 'One-shot Dawn poll failed.' }
            Publish-SallyEvent 'activity' 'Dawn poll failed; retrying in 3 seconds.'
            if ($DebugLog) { Publish-SallyEvent 'debug' $_.Exception.Message }
            Write-Host 'Dawn poll failed; retrying in 3 seconds.'
            Start-Sleep -Seconds 3
            continue
        }
        if ($jobResponse.Status -eq 401) { throw 'Dawn rejected Sally credentials; generate a fresh pairing code.' }
        if ($jobResponse.Status -lt 200 -or $jobResponse.Status -ge 300) {
            if ($Once) { throw ("One-shot Dawn poll failed with HTTP {0}." -f $jobResponse.Status) }
            Start-Sleep -Seconds 3
            continue
        }
        $job = $jobResponse.Body.job
        if (-not $job) {
            if ($Once) { Write-Host 'No job queued; one-shot enrollment check complete.'; break }
            continue
        }

        Publish-SallyEvent 'activity' ("Job {0} received: {1} ({2})" -f $job.job_id, $job.target, $job.options.mode)
        Publish-SallyEvent 'stage' 'Validating' 15 ("Preparing target {0}" -f $job.target)

        $started = Get-UnixTimestamp
        $status = 'failed'
        $exitCode = -1
        $command = ''
        $findings = @()
        $raw = ''
        $stderr = ''
        $progress = New-Object 'System.Collections.Generic.List[string]'
        try {
            $targets = @(Get-ValidatedTargets ([string]$job.target))
            $mode = [string]$job.options.mode
            $nmapArgs = @(Get-ValidatedNmapArgs $mode @($job.options.options))
            $allArgs = @($nmapArgs) + @($targets)
            $command = 'nmap ' + ($allArgs -join ' ')
            $progress.Add('Targets validated; Nmap profile passed local validation.')

            if ($script:UseFallbackScanner) {
                $command = 'sally-fallback ' + $mode + ' ' + ($targets -join ' ')
                Publish-SallyEvent 'stage' 'Scanning' 30 ("Built-in scanner running against {0} (no Nmap)" -f $job.target)
                $progress.Add('Nmap unavailable; running the built-in scanner (no version detection or NSE scripts).')
                $fallback = Invoke-SallyFallbackScan -Targets $targets -Mode $mode -NmapArguments $nmapArgs
                $raw = $fallback.Xml
                $exitCode = 0
                $status = if ($script:StopEvent.WaitOne(0)) { 'failed' } else { 'completed' }
                if ($status -eq 'failed') { $stderr = 'Cancelled by operator.' }
                if ($DebugLog) { Publish-SallyEvent 'debug' ("Job {0} fallback: hosts={1} openPorts={2}" -f $job.job_id, $fallback.Hosts, $fallback.OpenPorts) }
                Publish-SallyEvent 'stage' 'Parsing' 78 ("Built-in scanner found {0} host(s) and {1} open port(s)" -f $fallback.Hosts, $fallback.OpenPorts)
                $progress.Add(('Built-in scanner probed {0} port(s) per host; {1} open.' -f $fallback.PortCount, $fallback.OpenPorts))
            }
            else {
            if ($DebugLog) { Publish-SallyEvent 'debug' ("Job {0} command: {1}" -f $job.job_id, $command) }
            Publish-SallyEvent 'stage' 'Scanning' 30 ("Nmap {0} scan running against {1}" -f $mode, $job.target)
            $scan = Invoke-Nmap $script:NmapPath $allArgs
            $exitCode = $scan.ExitCode
            $raw = $scan.Stdout
            $stderr = $scan.Stderr
            $status = if ($scan.Cancelled) { 'failed' } elseif ($scan.TimedOut) { 'timeout' } elseif ($exitCode -eq 0) { 'completed' } else { 'failed' }
            if ($scan.Cancelled) { $stderr = 'Cancelled by operator.' }
            Publish-SallyEvent 'stage' 'Parsing' 78 ("Nmap exited with code {0}" -f $exitCode)
            }

            if ($script:UseFallbackScanner) {
                # No truncation concept here, but honour the same size ceiling.
                if ($raw.Length -gt $script:MaxXmlChars) {
                    $status = 'failed'
                    $stderr = 'Built-in scanner output exceeded Sally parsing limit.'
                    $raw = ''
                }
                elseif ($status -eq 'completed') {
                    $findings = @(ConvertFrom-NmapXml $raw)
                    foreach ($finding in $findings) {
                        $summary = "{0} | {1} {2} | {3} | {4}" -f $finding.host, $finding.port, $finding.protocol, $finding.state, $finding.service
                        Publish-SallyEvent 'finding' $summary -Data $finding
                    }
                }
                $progress.Add(('Built-in scanner {0}; parsed {1} findings.' -f $status, $findings.Count))
                Publish-SallyEvent 'activity' ("Built-in scanner {0}; parsed {1} finding(s)." -f $status, $findings.Count)
            }
            elseif (-not $scan.TimedOut -and -not $scan.Truncated -and $exitCode -eq 0 -and $raw.Length -le $script:MaxXmlChars) {
                $findings = @(ConvertFrom-NmapXml $raw)
                foreach ($finding in $findings) {
                    $summary = "{0} | {1} {2} | {3} | {4}" -f $finding.host, $finding.port, $finding.protocol, $finding.state, $finding.service
                    Publish-SallyEvent 'finding' $summary -Data $finding
                }
            }
            elseif ($scan.Truncated -or $raw.Length -gt $script:MaxXmlChars) {
                $status = 'failed'
                $stderr = 'Nmap output exceeded Sally parsing limit.'
            }
            if ($scan.Truncated) { $raw = '' }
            $progress.Add(('Nmap {0}; parsed {1} findings.' -f $status,$findings.Count))
            Publish-SallyEvent 'activity' ("Nmap {0}; parsed {1} finding(s)." -f $status,$findings.Count)
        }
        catch {
            $stderr = 'Job rejected or failed safely.'
            $progress.Add('Target or scan profile failed local validation; Nmap was not launched.')
            Publish-SallyEvent 'error' ("Job {0} failed validation or execution: {1}" -f $job.job_id, $_.Exception.Message)
            if ($DebugLog) { Publish-SallyEvent 'debug' ($_ | Out-String) }
        }

        $finished = Get-UnixTimestamp
        $resultBody = @{ status=$status; command=$command; exit_code=$exitCode; findings=@($findings); raw_output=$raw; stderr=$stderr; started_at=$started; finished_at=$finished; progress=@($progress.ToArray()) }
        if ($status -eq 'timeout') { $resultBody.error = 'timeout' }
        elseif ($status -eq 'failed') { $resultBody.error = if ($stderr) { $stderr } else { 'Nmap execution failed.' } }
        $resultPath = '/api/agent/' + [Uri]::EscapeDataString($agentId) + '/jobs/' + [Uri]::EscapeDataString([string]$job.job_id)
        Publish-SallyEvent 'stage' 'Uploading' 92 'Sending findings to Dawn'
        $posted = $false
        for ($attempt = 1; $attempt -le 3 -and -not $posted; $attempt++) {
            try {
                $post = Invoke-DawnJson 'POST' $resultPath @{ 'X-Agent-Token'=$agentToken } $resultBody 60
                $posted = $post.Status -eq 200 -and $post.Body.ok
            }
            catch { $posted = $false }
            if (-not $posted -and $attempt -lt 3) { Start-Sleep -Seconds 3 }
        }
        if (-not $posted) {
            Publish-SallyEvent 'error' 'Could not submit result after three attempts; Dawn may time out this job.'
        }
        else {
            Publish-SallyEvent 'stage' 'Complete' 100 ("Job {0} submitted with {1} finding(s)" -f $job.job_id,$findings.Count)
        }
        if ($Once) { break }
        if ($script:StopEvent.WaitOne(0)) { break }
    }
    Publish-SallyEvent 'stage' 'Stopped' 0 'Sally has stopped polling.'
}

function Start-SallyGui {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    Add-Type -AssemblyName Microsoft.VisualBasic

    $script:GuiActive = $true
    $script:StopEvent.Reset()
    $script:UiEvents = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
    $script:UiFindingHosts = @{}
    $script:UiOpenPorts = 0
    $script:GuiArguments = @{ BaseUrl=$BaseUrl; PairingCode=$PairingCode; Name=$Name; Once=$false; DebugLog=[bool]$DebugLog }

    $background = [System.Drawing.Color]::FromArgb(8, 15, 25)
    $panel = [System.Drawing.Color]::FromArgb(13, 25, 38)
    $cyan = [System.Drawing.Color]::FromArgb(61, 220, 255)
    $green = [System.Drawing.Color]::FromArgb(95, 255, 178)
    $muted = [System.Drawing.Color]::FromArgb(139, 169, 187)
    $white = [System.Drawing.Color]::FromArgb(218, 239, 248)

    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'SALLY // FIELD OPERATIONS'
    $form.StartPosition = 'CenterScreen'
    $form.Size = New-Object System.Drawing.Size(1160, 780)
    $form.MinimumSize = New-Object System.Drawing.Size(900, 620)
    $form.BackColor = $background
    $form.ForeColor = $white
    $form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

    $layout = New-Object System.Windows.Forms.TableLayoutPanel
    $layout.Dock = 'Fill'
    $layout.ColumnCount = 1
    $layout.RowCount = 4
    $layout.Padding = New-Object System.Windows.Forms.Padding(18, 14, 18, 10)
    [void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 66)))
    [void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 88)))
    [void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 36)))

    $header = New-Object System.Windows.Forms.Panel
    $header.Dock = 'Fill'
    $title = New-Object System.Windows.Forms.Label
    $title.Text = 'S A L L Y  /  FIELD OPERATIONS'
    $title.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 20, [System.Drawing.FontStyle]::Bold)
    $title.ForeColor = $cyan
    $title.AutoSize = $true
    $title.Location = New-Object System.Drawing.Point(0, 0)
    $subtitle = New-Object System.Windows.Forms.Label
    $subtitle.Text = 'REMOTE AGENT  |  OPERATOR-MANAGED TARGETS  |  LIVE TELEMETRY'
    $subtitle.Font = New-Object System.Drawing.Font('Consolas', 8)
    $subtitle.ForeColor = $muted
    $subtitle.AutoSize = $true
    $subtitle.Location = New-Object System.Drawing.Point(2, 40)
    $header.Controls.AddRange(@($title, $subtitle))

    $statusPanel = New-Object System.Windows.Forms.Panel
    $statusPanel.Dock = 'Fill'
    $stageLabel = New-Object System.Windows.Forms.Label
    $stageLabel.Text = 'INITIALISING'
    $stageLabel.Font = New-Object System.Drawing.Font('Consolas', 10, [System.Drawing.FontStyle]::Bold)
    $stageLabel.ForeColor = $green
    $stageLabel.AutoSize = $true
    $stageLabel.Location = New-Object System.Drawing.Point(0, 2)
    $detailLabel = New-Object System.Windows.Forms.Label
    $detailLabel.Text = 'Opening secure agent channel...'
    $detailLabel.Font = New-Object System.Drawing.Font('Segoe UI', 9)
    $detailLabel.ForeColor = $muted
    $detailLabel.AutoSize = $true
    $detailLabel.Location = New-Object System.Drawing.Point(130, 3)
    $countsLabel = New-Object System.Windows.Forms.Label
    $countsLabel.Text = '0 hosts  /  0 open ports  /  0 findings'
    $countsLabel.Font = New-Object System.Drawing.Font('Consolas', 9)
    $countsLabel.ForeColor = $cyan
    $countsLabel.AutoSize = $true
    $countsLabel.Anchor = 'Top,Right'
    $countsLabel.Location = New-Object System.Drawing.Point(0, 31)
    $progressBar = New-Object System.Windows.Forms.ProgressBar
    $progressBar.Minimum = 0
    $progressBar.Maximum = 100
    $progressBar.Value = 5
    $progressBar.Dock = 'Bottom'
    $progressBar.Height = 18
    $progressBar.Style = 'Continuous'
    $stopButton = New-Object System.Windows.Forms.Button
    $stopButton.Text = 'STOP AGENT'
    $stopButton.Width = 112
    $stopButton.Height = 29
    $stopButton.Anchor = 'Top,Right'
    $stopButton.Location = New-Object System.Drawing.Point(970, 4)
    $stopButton.FlatStyle = 'Flat'
    $stopButton.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(255, 92, 112)
    $stopButton.ForeColor = [System.Drawing.Color]::FromArgb(255, 133, 146)
    $stopButton.BackColor = $panel
    $statusPanel.Controls.AddRange(@($stageLabel, $detailLabel, $countsLabel, $stopButton, $progressBar))

    $split = New-Object System.Windows.Forms.SplitContainer
    $split.Dock = 'Fill'
    $split.Orientation = 'Horizontal'
    $split.SplitterDistance = 185
    $split.BackColor = $background
    $split.Panel1.BackColor = $panel
    $split.Panel2.BackColor = $panel

    $activityHeader = New-Object System.Windows.Forms.Label
    $activityHeader.Text = 'ACTIVITY STREAM'
    $activityHeader.Dock = 'Top'
    $activityHeader.Height = 28
    $activityHeader.Padding = New-Object System.Windows.Forms.Padding(10, 7, 0, 0)
    $activityHeader.Font = New-Object System.Drawing.Font('Consolas', 9, [System.Drawing.FontStyle]::Bold)
    $activityHeader.ForeColor = $cyan
    $activityList = New-Object System.Windows.Forms.ListBox
    $activityList.Dock = 'Fill'
    $activityList.BackColor = $panel
    $activityList.ForeColor = $white
    $activityList.BorderStyle = 'None'
    $activityList.Font = New-Object System.Drawing.Font('Consolas', 9)
    $split.Panel1.Controls.Add($activityList)
    $split.Panel1.Controls.Add($activityHeader)

    $findingsHeader = New-Object System.Windows.Forms.Label
    $findingsHeader.Text = 'DISCOVERED HOSTS & SERVICES'
    $findingsHeader.Dock = 'Top'
    $findingsHeader.Height = 29
    $findingsHeader.Padding = New-Object System.Windows.Forms.Padding(10, 7, 0, 0)
    $findingsHeader.Font = New-Object System.Drawing.Font('Consolas', 9, [System.Drawing.FontStyle]::Bold)
    $findingsHeader.ForeColor = $green
    $grid = New-Object System.Windows.Forms.DataGridView
    $grid.Dock = 'Fill'
    $grid.BackgroundColor = $panel
    $grid.GridColor = [System.Drawing.Color]::FromArgb(35, 60, 78)
    $grid.ForeColor = $white
    $grid.BorderStyle = 'None'
    $grid.EnableHeadersVisualStyles = $false
    $grid.ColumnHeadersDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(17, 36, 52)
    $grid.ColumnHeadersDefaultCellStyle.ForeColor = $cyan
    $grid.DefaultCellStyle.BackColor = $panel
    $grid.DefaultCellStyle.ForeColor = $white
    $grid.DefaultCellStyle.SelectionBackColor = [System.Drawing.Color]::FromArgb(23, 67, 85)
    $grid.DefaultCellStyle.SelectionForeColor = $white
    $grid.RowHeadersVisible = $false
    $grid.AllowUserToAddRows = $false
    $grid.ReadOnly = $true
    $grid.AutoSizeColumnsMode = 'Fill'
    foreach ($column in @('Host','Host State','Port','Protocol','State','Service','Product','Version')) {
        [void]$grid.Columns.Add($column, $column)
    }
    $split.Panel2.Controls.Add($grid)
    $split.Panel2.Controls.Add($findingsHeader)

    $footer = New-Object System.Windows.Forms.Label
    $footer.Text = 'NMAP PROFILE VALIDATION ACTIVE   //   STOP cancels an active Nmap process'
    $footer.Dock = 'Fill'
    $footer.TextAlign = 'MiddleLeft'
    $footer.Font = New-Object System.Drawing.Font('Consolas', 8)
    $footer.ForeColor = $muted

    $layout.Controls.Add($header, 0, 0)
    $layout.Controls.Add($statusPanel, 0, 1)
    $layout.Controls.Add($split, 0, 2)
    $layout.Controls.Add($footer, 0, 3)
    $form.Controls.Add($layout)

    $workerRunspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $workerRunspace.ApartmentState = [System.Threading.ApartmentState]::MTA
    $workerRunspace.Open()
    $workerRunspace.SessionStateProxy.SetVariable('SallySharedUiEvents', $script:UiEvents)
    $workerRunspace.SessionStateProxy.SetVariable('SallySharedStopEvent', $script:StopEvent)
    $worker = [PowerShell]::Create()
    $worker.Runspace = $workerRunspace
    [void]$worker.AddScript('param($ScriptPath,$RunBaseUrl,$RunPairingCode,$RunName,$RunDebugLog); & $ScriptPath -BaseUrl $RunBaseUrl -PairingCode $RunPairingCode -Name $RunName -NoGui -DebugLog:$RunDebugLog -InternalGui')
    [void]$worker.AddArgument($PSCommandPath)
    [void]$worker.AddArgument($script:GuiArguments.BaseUrl)
    [void]$worker.AddArgument($script:GuiArguments.PairingCode)
    [void]$worker.AddArgument($script:GuiArguments.Name)
    [void]$worker.AddArgument($script:GuiArguments.DebugLog)
    $invocation = $worker.BeginInvoke()
    $script:GuiWorker = $worker
    $script:GuiWorkerRunspace = $workerRunspace
    $script:GuiInvocation = $invocation
    $script:GuiWorkerEnded = $false

    $stopButton.Add_Click({
        $stopButton.Enabled = $false
        $detailLabel.Text = 'Stop requested; waiting for the active request to finish...'
        $script:StopEvent.Set()
    })

    $form.Add_FormClosing({
        param($sender, $eventArgs)
        if ($script:GuiInvocation -and -not $script:GuiInvocation.IsCompleted) {
            $eventArgs.Cancel = $true
            $script:CloseWhenStopped = $true
            $stopButton.Enabled = $false
            $detailLabel.Text = 'Stopping before the window closes...'
            $script:StopEvent.Set()
        }
    })

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 150
    $timer.Add_Tick({
        $uiEvent = $null
        while ($script:UiEvents.TryDequeue([ref]$uiEvent)) {
            if ($uiEvent.Type -eq 'prompt') {
                if ($script:StopEvent.WaitOne(0)) {
                    $uiEvent.Result = ''
                    $uiEvent.Signal.Set()
                    continue
                }
                if ($uiEvent.Confirm) {
                    $answer = [System.Windows.Forms.MessageBox]::Show($form, $uiEvent.Text, 'Sally confirmation',
                        [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
                    $uiEvent.Result = if ($answer -eq [System.Windows.Forms.DialogResult]::Yes) { 'y' } else { 'n' }
                }
                else {
                    $uiEvent.Result = [Microsoft.VisualBasic.Interaction]::InputBox(
                        $uiEvent.Text, 'Sally input', $uiEvent.Default)
                }
                $uiEvent.Signal.Set()
                continue
            }
            if ($uiEvent.Type -eq 'stage') {
                $stageLabel.Text = $uiEvent.Text.ToUpperInvariant()
                $detailLabel.Text = [string]$uiEvent.Data
                if ($uiEvent.Percent -ge 0) {
                    $progressBar.Style = 'Continuous'
                    $progressBar.Value = [Math]::Max(0, [Math]::Min(100, $uiEvent.Percent))
                }
                if ($uiEvent.Text -eq 'Scanning') {
                    $progressBar.Style = 'Marquee'
                    $progressBar.MarqueeAnimationSpeed = 28
                }
                elseif ($progressBar.Style -eq 'Marquee') {
                    $progressBar.Style = 'Continuous'
                }
                continue
            }
            $timeText = $uiEvent.Timestamp.ToString('HH:mm:ss')
            if ($uiEvent.Type -eq 'finding') {
                $finding = $uiEvent.Data
                [void]$grid.Rows.Add($finding.host, $finding.host_state, $finding.port,
                    $finding.protocol, $finding.state, $finding.service, $finding.product, $finding.version)
                if ($finding.host) { $script:UiFindingHosts[[string]$finding.host] = $true }
                if ($finding.state -eq 'open') { $script:UiOpenPorts++ }
                $countsLabel.Text = ('{0} host(s)  /  {1} open port(s)  /  {2} rows' -f
                    $script:UiFindingHosts.Count, $script:UiOpenPorts, $grid.Rows.Count)
            }
            if ($uiEvent.Type -in @('activity', 'error', 'debug')) {
                $activityList.Items.Add(("[{0}] {1}" -f $timeText, $uiEvent.Text)) | Out-Null
                if ($activityList.Items.Count -gt 1000) { $activityList.Items.RemoveAt(0) }
                $activityList.TopIndex = $activityList.Items.Count - 1
            }
            if ($uiEvent.Type -eq 'error') { $detailLabel.ForeColor = [System.Drawing.Color]::FromArgb(255, 105, 120) }
        }
        if ($script:GuiInvocation -and $script:GuiInvocation.IsCompleted -and -not $script:GuiWorkerEnded) {
            $timer.Stop()
            $script:GuiActive = $false
            $stopButton.Enabled = $false
            try {
                [void]$script:GuiWorker.EndInvoke($script:GuiInvocation)
                if ($script:GuiWorker.HadErrors) {
                    $lastWorkerError = $script:GuiWorker.Streams.Error[$script:GuiWorker.Streams.Error.Count - 1]
                    throw $lastWorkerError.Exception
                }
                $stageLabel.Text = 'STOPPED'
                $detailLabel.Text = 'Agent is no longer polling Dawn.'
            }
            catch {
                $stageLabel.Text = 'ERROR'
                $stageLabel.ForeColor = [System.Drawing.Color]::FromArgb(255, 105, 120)
                $detailLabel.Text = $_.Exception.Message
            }
            finally {
                $script:GuiWorkerEnded = $true
                $script:GuiWorker.Dispose()
                $script:GuiWorkerRunspace.Dispose()
                $script:GuiWorker = $null
                $script:GuiWorkerRunspace = $null
                $script:GuiInvocation = $null
            }
            if ($script:CloseWhenStopped) { $form.Close() }
        }
    })

    [void]$timer.Start()
    [void]$form.ShowDialog()
    $timer.Stop()
    $timer.Dispose()
    if ($script:GuiWorker -and $script:GuiInvocation -and -not $script:GuiWorkerEnded) {
        if (-not $script:GuiInvocation.IsCompleted) {
            $script:StopEvent.Set()
            while (-not $script:GuiInvocation.IsCompleted) { Start-Sleep -Milliseconds 100 }
        }
        try { [void]$script:GuiWorker.EndInvoke($script:GuiInvocation) } catch { }
        $script:GuiWorkerEnded = $true
    }
    if ($script:GuiWorker) { $script:GuiWorker.Dispose(); $script:GuiWorker = $null }
    if ($script:GuiWorkerRunspace) { $script:GuiWorkerRunspace.Dispose(); $script:GuiWorkerRunspace = $null }
    $script:GuiInvocation = $null
    $script:GuiActive = $false
}

try {
    if ($SelfTest) { Invoke-TokenTest; return }
    if ($NoGui -or $Once) {
        Start-SallyCore -BaseUrl $BaseUrl -PairingCode $PairingCode -Name $Name `
            -Once:$Once -DebugLog:$DebugLog
    }
    else { Start-SallyGui }
}
catch {
    if ($InternalGui) { throw }
    Write-Error $_.Exception.Message
    exit 1
}
