# agent\62-remote.ps1
#
# File transfer and a raw TCP session.
#
#   scp  - the OpenSSH client Windows already has (scp_send / scp_fetch)
#   ftp  - the built-in ftp.exe, driven by a script file (plain FTP only)
#   mud  - a TcpClient, because "telnet" is an optional Windows feature that is
#          usually absent and a MUD does not need telnet negotiation to be played.
#
# Credentials are call parameters, never stored: a remembered password in a
# transcript is a password in a file you will copy somewhere.

function Invoke-ScpTool {
    # One file, one direction. Keys are paths; the host key is accepted on first
    # use (accept-new), which is what makes an unattended copy work without
    # turning StrictHostKeyChecking off entirely.
    param($A, $ArgsObj, [string]$Direction)

    $host_ = ''
    $user = ''
    $local = ''
    $remote = ''
    $key = ''
    $port = 0
    if ($ArgsObj) {
        if ($ArgsObj.host) { $host_ = [string]$ArgsObj.host }
        if ($ArgsObj.user) { $user = [string]$ArgsObj.user }
        if ($ArgsObj.local) { $local = [string]$ArgsObj.local }
        if ($ArgsObj.remote) { $remote = [string]$ArgsObj.remote }
        if ($ArgsObj.key) { $key = [string]$ArgsObj.key }
        if ($ArgsObj.port) { $port = [int]$ArgsObj.port }
    }
    if (-not $host_ -or -not $local -or -not $remote) { return 'scp needs host, local and remote' }

    $scp = (Get-Command scp.exe -ErrorAction SilentlyContinue)
    if (-not $scp) { $scp = (Get-Command scp -ErrorAction SilentlyContinue) }
    if (-not $scp) { return 'scp was not found; it ships with the Windows OpenSSH client (Settings > Optional features)' }

    $target = $(if ($user) { $user + '@' + $host_ } else { $host_ }) + ':' + $remote
    $args = @('-P', "$(if ($port -gt 0) { $port } else { 22 })", '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=accept-new')
    if ($key) { $args += @('-i', $key) }

    if ($Direction -eq 'send') {
        $args += @($local, $target)
    } else {
        $args += @($target, $local)
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $out = (& $scp.Source @args 2>&1 | Out-String).Trim()
    } catch {
        return ('scp failed: ' + $_.Exception.Message)
    }
    $sw.Stop()
    if ($LASTEXITCODE -ne 0) {
        return ('scp exited ' + $LASTEXITCODE + ': ' + $(if ($out) { $out } else { 'no output' }))
    }
    $verb = $(if ($Direction -eq 'send') { 'sent' } else { 'fetched' })
    Write-ConsoleLine ('scp  ' + $verb + ' ' + $local + ' <-> ' + $target + '  ' + [int]$sw.ElapsedMilliseconds + 'ms') -Kind info
    return ("$verb " + $local + ' (' + [int]$sw.ElapsedMilliseconds + ' ms)' + $(if ($out) { "`n" + $out } else { '' }))
}

function Get-FtpSetting {
    # Settings > FTP. Kept here so ftp_send/ftp_fetch can work with no credentials
    # in the tool call at all - a password in an argument would be recorded in the
    # transcript and the audit log.
    param($A, [string]$Key, $Default)

    try {
        $cfg = $A.Settings.Config
        if ($cfg -and $cfg.Contains($Key)) {
            $v = $cfg[$Key]
            if ($null -ne $v -and [string]$v -ne '') { return $v }
        }
    } catch { }
    return $Default
}

function Invoke-FtpTool {
    # FTP through .NET's FtpWebRequest, not ftp.exe.
    #
    # ftp.exe caused three real failures (2026-11-20):
    #   * it uses ACTIVE mode by default; a real server answered
    #     "425 Failed to establish connection" and the file never arrived;
    #   * an anonymous login eats the password line, so a configured password
    #     became an "Invalid command" and the login was anonymous regardless;
    #   * it exits 0 on failure, so the tool said "downloaded" with no file.
    # FtpWebRequest gives passive mode, a real status code and explicit TLS.
    #
    # `tls: true` is explicit FTPS (AUTH TLS). Implicit FTPS on port 990 is not
    # supported; SFTP is not FTP at all - use scp_send with the ssh key.
    param($A, $ArgsObj, [string]$Direction)

    $host_ = ''
    $user = 'anonymous'
    $pass = ''
    $local = ''
    $remote = ''
    $tls = $false
    if ($ArgsObj) {
        if ($ArgsObj.host) { $host_ = [string]$ArgsObj.host }
        if ($ArgsObj.user) { $user = [string]$ArgsObj.user }
        if ($ArgsObj.password) { $pass = [string]$ArgsObj.password }
        if ($ArgsObj.local) { $local = [string]$ArgsObj.local }
        if ($ArgsObj.remote) { $remote = [string]$ArgsObj.remote }
        if ($null -ne $ArgsObj.tls) { $tls = [bool]$ArgsObj.tls }
    }
    # Settings > FTP supplies whatever the call did not name, so the normal path
    # is ftp_send {local, remote} with no credentials in the arguments at all.
    if (-not $host_) { $host_ = [string](Get-FtpSetting $A 'ftp.host' '') }
    if (-not $user -or $user -eq 'anonymous') {
        $savedUser = [string](Get-FtpSetting $A 'ftp.user' '')
        if ($savedUser) { $user = $savedUser }
    }
    if (-not $pass) { $pass = [string](Get-FtpSetting $A 'ftp.password' '') }
    if (-not $tls -and (Get-FtpSetting $A 'ftp.tls' $false)) { $tls = $true }

    if (-not $host_ -or -not $local -or -not $remote) { return 'ftp needs host, local and remote (or host in Settings > FTP)' }

    # Relative paths start in the workspace, so the model does not have to know
    # where the app's process happens to be.
    $workspace = ''
    try { $workspace = [string]$A.Workspace } catch { }
    if (-not $workspace) { $workspace = (Get-Location).Path }
    $localPath = $local
    if (-not [System.IO.Path]::IsPathRooted($localPath)) {
        $localPath = Join-Path $workspace $localPath
    }
    if ($Direction -eq 'send' -and -not (Test-Path -LiteralPath $localPath)) {
        return ('ftp_send: the local file does not exist: ' + $localPath)
    }
    $parent = [System.IO.Path]::GetDirectoryName($localPath)
    if ($Direction -eq 'fetch' -and $parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }

    $url = 'ftp://' + $host_.Trim('/') + '/' + ($remote.TrimStart('/') -replace ' ', '%20')
    try {
        $req = [System.Net.FtpWebRequest]::Create([uri]$url)
        $req.Credentials = [System.Net.NetworkCredential]::new($user, $pass)
        $req.UseBinary = $true
        $req.UsePassive = $true
        $req.EnableSsl = $tls
        $req.KeepAlive = $false
        $req.Proxy = $null
        $req.Timeout = 30000
        $req.ReadWriteTimeout = 30000

        if ($Direction -eq 'send') {
            $req.Method = [System.Net.WebRequestMethods+Ftp]::UploadFile
            $up = $req.GetRequestStream()
            try {
                $src = [System.IO.File]::OpenRead($localPath)
                try { $src.CopyTo($up) } finally { $src.Dispose() }
            } finally { $up.Dispose() }
            $resp = $req.GetResponse()
            $code = [int]$resp.StatusCode
            $desc = [string]$resp.StatusDescription
            $resp.Dispose()
            if ($code -lt 200 -or $code -ge 300) {
                return ('ftp_send failed: ' + $code + ' ' + $desc)
            }
            Write-ConsoleLine ('ftp  uploaded ' + $localPath + ' -> ' + $host_ + ':' + $remote) -Kind info
            return ('uploaded ' + $local + ' (' + (Get-Item -LiteralPath $localPath).Length + ' bytes) to ' + $host_ + ':' + $remote + $(if ($tls) { ' over TLS' } else { '' }))
        }

        $req.Method = [System.Net.WebRequestMethods+Ftp]::DownloadFile
        $resp = $req.GetResponse()
        try {
            $in = $resp.GetResponseStream()
            $fs = [System.IO.File]::Create($localPath)
            try { $in.CopyTo($fs) } finally { $fs.Dispose(); $in.Dispose() }
        } finally { $resp.Dispose() }
        $size = (Get-Item -LiteralPath $localPath).Length
        Write-ConsoleLine ('ftp  downloaded ' + $host_ + ':' + $remote + ' -> ' + $localPath) -Kind info
        return ('downloaded ' + $remote + ' (' + $size + ' bytes) to ' + $local + $(if ($tls) { ' over TLS' } else { '' }))
    } catch {
        $e = $_.Exception
        $status = ''
        if ($e -is [System.Net.WebException] -and $e.Response) {
            try { $status = ' [' + [int]$e.Response.StatusCode + ' ' + [string]$e.Response.StatusDescription + ']' } catch { }
        }
        return ('ftp failed: ' + $e.Message + $status)
    }
}

# One session per agent runspace. A MUD is a conversation, so the connection has
# to outlive a single tool call; it lives here and is closed at the end of the run
# by mud_close (or by the runspace going away).
$script:Mud = @{ Client = $null; Stream = $null; Host = ''; Port = 0; Buffer = '' }

function Get-SharedTerminalFor {
    # Is a terminal session (the operator's, from modules\terminal) already open to
    # this host:port? Returns its id, or ''.
    # This file is agent-core, so it cannot call the module's functions - it asks
    # the same local HTTP API the terminal tools use.
    param($A, [string]$HostName, [int]$Port)

    $root = ''
    try { $root = [string]$A.Root } catch { }
    if (-not $root) { return '' }
    $portFile = Join-Path $root 'jobs\server.port'
    if (-not (Test-Path -LiteralPath $portFile)) { return '' }
    $apiPort = ''
    try { $apiPort = (Get-Content -LiteralPath $portFile -Raw).Trim() } catch { return '' }
    if ($apiPort -notmatch '^\d+$') { return '' }
    try {
        $r = Invoke-RestMethod ('http://127.0.0.1:' + $apiPort + '/api/modules/terminal/list') -TimeoutSec 5
        foreach ($s in @($r.sessions)) {
            if (-not $s) { continue }
            if ([string]$s.host -eq $HostName -and [int]$s.port -eq $Port) { return [string]$s.id }
        }
    } catch { }
    return ''
}

function Invoke-MudTool {
    param($A, $ArgsObj, [string]$Action)

    switch ($Action) {
        'open' {
            $host_ = ''
            $port = 23
            if ($ArgsObj) {
                if ($ArgsObj.host) { $host_ = [string]$ArgsObj.host }
                if ($ArgsObj.port) { $port = [int]$ArgsObj.port }
            }
            if (-not $host_) { return 'mud_open needs a host (and usually a port, e.g. 4000)' }

            # The terminal page and this tool can both hold a socket to the same
            # game. When the operator has one open, that is the one to type into:
            # it is what they are watching, and a MUD often refuses a second login.
            # Redirect rather than silently opening a rival session.
            $shared = Get-SharedTerminalFor $A $host_ $port
            if ($shared) {
                return ('a shared terminal session is already connected to ' + $host_ + ':' + $port +
                    ' as ' + $shared + '. Use term_read / term_send with that id so the operator can see the game,' +
                    ' or term_close it first if you really want your own connection.')
            }

            if ($script:Mud.Client) { try { $script:Mud.Client.Close() } catch { } }
            $client = New-Object System.Net.Sockets.TcpClient
            try {
                $client.Connect($host_, $port)
            } catch {
                return ('could not connect to ' + $host_ + ':' + $port + ' - ' + $_.Exception.Message)
            }
            $script:Mud.Client = $client
            $script:Mud.Stream = $client.GetStream()
            $script:Mud.Host = $host_
            $script:Mud.Port = $port
            $script:Mud.Buffer = ''
            Start-Sleep -Milliseconds 800
            $banner = Read-MudText 1200
            Write-ConsoleLine ('mud  connected to ' + $host_ + ':' + $port) -Kind info
            return ("connected to $host_`:$port`n" + $banner)
        }
        'send' {
            if (-not $script:Mud.Stream) { return 'not connected; call mud_open first' }
            $text = ''
            if ($ArgsObj -and $null -ne $ArgsObj.text) { $text = [string]$ArgsObj.text }
            $bytes = [System.Text.Encoding]::ASCII.GetBytes($text + "`r`n")
            try {
                $script:Mud.Stream.Write($bytes, 0, $bytes.Length)
                $script:Mud.Stream.Flush()
            } catch {
                return ('could not send: ' + $_.Exception.Message)
            }
            Start-Sleep -Milliseconds 400
            return (Read-MudText 1000)
        }
        'read' {
            if (-not $script:Mud.Stream) { return 'not connected; call mud_open first' }
            $ms = 1500
            if ($ArgsObj -and $ArgsObj.milliseconds) { $ms = [Math]::Min(8000, [Math]::Max(200, [int]$ArgsObj.milliseconds)) }
            return (Read-MudText $ms)
        }
        'close' {
            if ($script:Mud.Client) { try { $script:Mud.Client.Close() } catch { } }
            $script:Mud = @{ Client = $null; Stream = $null; Host = ''; Port = 0; Buffer = '' }
            return 'closed'
        }
        default { return 'unknown mud action' }
    }
}

function Read-MudText {
    # Collect whatever arrives in the window, stripping telnet IAC sequences so a
    # MUD's colour codes do not become noise in the transcript.
    param([int]$Milliseconds = 1200)

    if (-not $script:Mud.Stream) { return '' }

    $deadline = (Get-Date).AddMilliseconds($Milliseconds)
    $bytes = New-Object System.Collections.Generic.List[byte]
    while ((Get-Date) -lt $deadline) {
        try {
            if (-not $script:Mud.Stream.DataAvailable) { Start-Sleep -Milliseconds 80; continue }
            $buf = New-Object byte[] 4096
            $read = $script:Mud.Stream.Read($buf, 0, $buf.Length)
            if ($read -le 0) { break }
            for ($i = 0; $i -lt $read; $i++) { $bytes.Add($buf[$i]) }
        } catch {
            break
        }
    }
    $text = ''
    if ($bytes.Count -gt 0) {
        # Strip BEFORE decoding, exactly as modules\terminal does: ASCII/UTF8
        # decoding maps IAC (255) to '?' or U+FFFD, so a regex for [char]255 over
        # decoded text silently matches nothing and the negotiation reaches the
        # model as junk.
        $text = [System.Text.Encoding]::UTF8.GetString((ConvertFrom-TelnetBytes ($bytes.ToArray()) $bytes.Count))
    }
    $text = $text -replace "`r`n", "`n"
    if (-not $text.Trim()) { return '(nothing arrived in that window)' }
    if ($text.Length -gt 4000) { $text = $text.Substring($text.Length - 4000) }
    return $text.Trim()
}

function ConvertFrom-TelnetBytes {
    # IAC IAC is a literal 255; WILL/WONT/DO/DONT take one option byte; SB runs to
    # IAC SE; any other command is two bytes. Keep this in step with the copy in
    # modules\terminal\terminal.psm1 - a feature module cannot see this one.
    param([byte[]]$Bytes, [int]$Count)

    $out = New-Object System.Collections.Generic.List[byte]
    $i = 0
    while ($i -lt $Count) {
        $b = $Bytes[$i]
        if ($b -ne 255) { $out.Add($b); $i++; continue }
        if ($i + 1 -ge $Count) { break }
        $cmd = $Bytes[$i + 1]
        if ($cmd -eq 255) { $out.Add([byte]255); $i += 2; continue }
        if ($cmd -ge 251 -and $cmd -le 254) { $i += 3; continue }
        if ($cmd -eq 250) {
            $j = $i + 2
            while ($j + 1 -lt $Count) {
                if ($Bytes[$j] -eq 255 -and $Bytes[$j + 1] -eq 240) { $j += 2; break }
                $j++
            }
            $i = $j
            continue
        }
        $i += 2
    }
    return ,$out.ToArray()
}
