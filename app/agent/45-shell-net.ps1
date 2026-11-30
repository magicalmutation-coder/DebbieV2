# agent\45-shell-net.ps1
#
# shell, http_request, net_*, ssh_exec, web_fetch.
#
# Dot-sourced into agent-core.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

function Invoke-ShellTool {
    param($A, $ArgsObj)

    $timeoutSec = 60
    if ($ArgsObj.timeout_s) { $timeoutSec = [math]::Min(300, [math]::Max(5, [int]$ArgsObj.timeout_s)) }

    # Resource isolation happens in the sandbox module: a job object caps memory
    # and process count and kills descendants when the command ends. It is not
    # filesystem isolation - see sandbox.psm1.
    $r = Start-SandboxedProcess -Command ([string]$ArgsObj.command) `
        -WorkingDirectory $(if ($Job -and $Job.workDir) { [string]$Job.workDir } else { $A.Workspace }) -TimeoutSec $timeoutSec `
        -MemoryMB 2048 -MaxProcesses 32

    if ($r.timedOut) {
        return ("TIMEOUT after ${timeoutSec}s - process killed.`nPartial output:`n" + (Clip-Text $r.stdout))
    }

    $text = ''
    if ($r.stdout) { $text += $r.stdout }
    if ($r.stderr) { $text += $(if ($text) { "`n--- stderr ---`n" } else { '' }) + $r.stderr }
    if (-not $text) { $text = '(no output)' }
    $text += "`n[exit $($r.exit)]"
    return (Clip-Text $text)
}

function Get-SandboxShellSetting {
    # A setting with a default that works before Settings has ever been saved.
    # Config is a hashtable (see agent\59-memory.ps1 for the same pattern).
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

function Test-DockerEngine {
    # The engine, not the CLI: a stopped Docker Desktop still has docker.exe on
    # PATH and answers the pipe with an error. {{.Server.Version}} is empty
    # until the daemon is actually up.
    param([string]$Exe, [int]$TimeoutMs = 8000)

    if (-not $Exe) { return $false }
    try {
        $probe = [System.Diagnostics.ProcessStartInfo]::new()
        $probe.FileName = $Exe
        $probe.ArgumentList.Add('version')
        $probe.ArgumentList.Add('--format')
        $probe.ArgumentList.Add('{{.Server.Version}}')
        $probe.RedirectStandardOutput = $true
        $probe.RedirectStandardError = $true
        $probe.UseShellExecute = $false
        $probe.CreateNoWindow = $true
        $p0 = [System.Diagnostics.Process]::Start($probe)
        $v = $p0.StandardOutput.ReadToEnd()
        $null = $p0.StandardError.ReadToEnd()
        [void]$p0.WaitForExit($TimeoutMs)
        return [bool]($v -and $v.Trim())
    } catch {
        return $false
    }
}

function Start-DockerEngine {
    # Launch Docker Desktop and wait for the daemon. Returns true when the engine
    # answers; false when Desktop is not installed or it did not come up in time.
    param([string]$Exe, [int]$WaitSec = 90)

    $desktop = @(
        (Join-Path $env:ProgramFiles 'Docker\Docker\Docker Desktop.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Docker\Docker\Docker Desktop.exe')
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
    if (-not $desktop) { return $false }

    try { Start-Process -FilePath $desktop -ErrorAction Stop | Out-Null } catch { return $false }

    # Docker Desktop takes 30-60 s from cold on this machine. Poll rather than
    # sleeping the whole time: a warm start is ready in a few seconds.
    $deadline = (Get-Date).AddSeconds([math]::Max(10, $WaitSec))
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 3
        if (Test-DockerEngine -Exe $Exe -TimeoutMs 4000) { return $true }
    }
    return $false
}

function Invoke-SandboxShellTool {
    # shell, but inside a throwaway Linux container: the workspace is the only
    # thing mounted, the network is off unless asked for, capabilities are
    # dropped, and memory/CPU/pids are capped. This is the real boundary the job
    # object cannot give - but it is POSIX sh, so it is a separate tool rather
    # than a mode of `shell` that would silently change the language.
    param($A, $ArgsObj)

    $command = ''
    if ($ArgsObj -and $ArgsObj.command) { $command = [string]$ArgsObj.command }
    if (-not $command.Trim()) { return 'shell_sandbox needs a command (POSIX sh, e.g. "ls -la; df -h")' }

    $timeoutSec = 60
    if ($ArgsObj -and $ArgsObj.timeout_s) { $timeoutSec = [math]::Min(300, [math]::Max(5, [int]$ArgsObj.timeout_s)) }

    $docker = Get-Command 'docker.exe' -ErrorAction SilentlyContinue
    if (-not $docker) { $docker = Get-Command 'docker' -ErrorAction SilentlyContinue }
    if (-not $docker) {
        return 'shell_sandbox needs Docker (docker.exe is not on PATH). Install Docker Desktop and start it, or use shell for a local PowerShell command.'
    }

    # Is the engine actually up? A stopped Docker Desktop answers the CLI with a
    # pipe error, which is worth naming instead of returning it as the command's.
    $engineUp = Test-DockerEngine -Exe $docker.Source
    if (-not $engineUp) {
        # Optional self-heal: start Desktop and wait. A cold start is 30-60 s on
        # this machine, so the setting exists to turn it off on a shared box.
        $auto = [bool](Get-SandboxShellSetting $A 'shell.dockerAutostart' $true)
        if ($auto) { $engineUp = Start-DockerEngine -Exe $docker.Source -WaitSec 90 }
    }
    if (-not $engineUp) {
        return 'shell_sandbox: the Docker engine is not answering. Start Docker Desktop, wait for "Engine running", and try again (the local shell is still available with shell).'
    }

    $image = [string](Get-SandboxShellSetting $A 'shell.sandboxImage' 'alpine:3.20')
    if ($image -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*(:[A-Za-z0-9._-]+)?$') {
        return ('shell_sandbox: "' + $image + '" does not look like a Docker image reference')
    }
    $memMb = 2048
    try { $memMb = [int](Get-SandboxShellSetting $A 'shell.sandboxMemoryMb' 2048) } catch { }
    $memMb = [math]::Min(8192, [math]::Max(256, $memMb))
    $allowNet = $false
    try { $allowNet = [bool](Get-SandboxShellSetting $A 'shell.sandboxNetwork' $false) } catch { }
    if ($ArgsObj -and $null -ne $ArgsObj.network) { $allowNet = [bool]$ArgsObj.network }

    $ws = [string]$A.Workspace
    if (-not $ws -or -not (Test-Path -LiteralPath $ws)) { return 'shell_sandbox: the workspace folder does not exist' }

    $name = 'poweragent-sbx-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $dockerArgs = @(
        'run', '--rm',
        '--name', $name,
        '--network', $(if ($allowNet) { 'bridge' } else { 'none' }),
        '--memory', ($memMb.ToString() + 'm'),
        '--cpus', '2',
        '--pids-limit', '256',
        '--cap-drop', 'ALL',
        '--security-opt', 'no-new-privileges',
        '-v', ($ws + ':/work'),
        '-w', '/work',
        $image,
        'sh', '-lc', $command
    )

    $out = ''
    $err = ''
    $exit = -1
    $timedOut = $false
    try {
        $psi = [System.Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = $docker.Source
        foreach ($a in $dockerArgs) { $psi.ArgumentList.Add([string]$a) }
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($timeoutSec * 1000)) {
            $timedOut = $true
            # Kill the container by name, not just the CLI: an interrupted
            # `docker run` can leave the container alive behind a dead client.
            try {
                $kill = [System.Diagnostics.ProcessStartInfo]::new()
                $kill.FileName = $docker.Source
                $kill.ArgumentList.Add('rm')
                $kill.ArgumentList.Add('-f')
                $kill.ArgumentList.Add($name)
                $kill.UseShellExecute = $false
                $kill.CreateNoWindow = $true
                $kill.RedirectStandardOutput = $true
                $kill.RedirectStandardError = $true
                $k = [System.Diagnostics.Process]::Start($kill)
                [void]$k.WaitForExit(5000)
            } catch { }
            try { $proc.Kill($true) } catch { }
        } else {
            $exit = $proc.ExitCode
        }
        try { $out = $outTask.Result } catch { }
        try { $err = $errTask.Result } catch { }
    } catch {
        return ('shell_sandbox: ' + $_.Exception.Message)
    }

    if ($timedOut) {
        return ("TIMEOUT after ${timeoutSec}s - container killed.`nPartial output:`n" + (Clip-Text $out))
    }

    $text = ''
    if ($out) { $text += $out }
    if ($err) {
        # Docker's own progress chatter (image pull) is not the command's output;
        # keep it, but label it so a model does not read a pull as an error.
        $text += $(if ($text) { "`n--- stderr ---`n" } else { '' }) + $err
    }
    if (-not $text) { $text = '(no output)' }
    $text += "`n[exit $exit] [container $image, workspace mounted at /work, network $(if ($allowNet) { 'bridge' } else { 'none' }), ${memMb} MB, 2 cpus, caps dropped]"
    return (Clip-Text $text)
}

function Get-WinboxControlFolder {
    param($A, [string]$Id)

    $root = Join-Path (Join-Path ([string]$A.Root) 'jobs') 'winbox'
    $dir = Join-Path $root $Id
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    return $dir
}

function Invoke-WinboxShellTool {
    # shell, but inside Windows Sandbox: a disposable VM with the workspace mapped
    # at C:\work, its own Windows, and no host filesystem beyond that mapping.
    # This is the Windows-native boundary (the Docker one is shell_sandbox).
    #
    # It is slow - the sandbox boots in 15-40 s - so it is a separate tool, never
    # a mode of `shell`. Output comes back through a file the guest writes into a
    # control folder that is also mapped in; the done file is the completion
    # signal, because the sandbox has no CLI to wait on.
    param($A, $ArgsObj)

    $command = ''
    if ($ArgsObj -and $ArgsObj.command) { $command = [string]$ArgsObj.command }
    if (-not $command.Trim()) { return 'shell_winbox needs a PowerShell command, e.g. {"command":"Get-Date; Get-Location"}' }

    $timeoutSec = 180
    if ($ArgsObj -and $ArgsObj.timeout_s) { $timeoutSec = [math]::Min(600, [math]::Max(30, [int]$ArgsObj.timeout_s)) }

    $exe = 'C:\Windows\System32\WindowsSandbox.exe'
    if (-not (Test-Path -LiteralPath $exe)) {
        return 'shell_winbox needs the Windows Sandbox feature (WindowsSandbox.exe is missing). Enable "Windows Sandbox" in Windows Features and reboot, or use shell for a local command.'
    }
    # On this build (Win11 26300) the sandbox processes are WindowsSandbox (the
    # launcher), WindowsSandboxRemoteSession and WindowsSandboxServer - there is
    # no WindowsSandboxClient process at all. Checking only that name made the
    # tool report "did not start" while the VM was booting. vmmemWindowsSandbox
    # is the VM itself and appears last.
    $sandboxProcessNames = @('WindowsSandbox', 'WindowsSandboxClient', 'WindowsSandboxRemoteSession', 'WindowsSandboxServer')
    $sessionNames = @('WindowsSandboxClient', 'WindowsSandboxRemoteSession', 'WindowsSandboxServer')
    if (@(Get-Process -ErrorAction SilentlyContinue | Where-Object { $sessionNames -contains $_.ProcessName }).Count -gt 0) {
        return 'a Windows Sandbox is already open - only one can run at a time. Close it (or wait for it to finish) and try again.'
    }
    # A vmmem with no session is an orphan from a run whose window was killed.
    # It cannot be stopped from an unelevated process, and a new sandbox will
    # boot a VM that never reaches the guest - so say so instead of hanging.
    $orphans = @(Get-Process 'vmmemWindowsSandbox' -ErrorAction SilentlyContinue)
    if ($orphans.Count -gt 0) {
        return ('shell_winbox: ' + $orphans.Count + ' stuck Windows Sandbox VM(s) are still resident (vmmemWindowsSandbox) from an earlier run. They cannot be stopped from this process; reboot to clear them. Future runs schedule the guest''s own shutdown, so this should not recur.')
    }

    $ws = [string]$A.Workspace
    if (-not $ws -or -not (Test-Path -LiteralPath $ws)) { return 'shell_winbox: the workspace folder does not exist' }

    $memMb = 2048
    try { $memMb = [int](Get-SandboxShellSetting $A 'shell.winboxMemoryMb' 2048) } catch { }
    $memMb = [math]::Min(8192, [math]::Max(512, $memMb))
    $allowNet = $false
    try { $allowNet = [bool](Get-SandboxShellSetting $A 'shell.winboxNetwork' $false) } catch { }
    if ($ArgsObj -and $null -ne $ArgsObj.network) { $allowNet = [bool]$ArgsObj.network }

    $id = 'wb-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $dir = Get-WinboxControlFolder $A $id
    $guestControl = 'C:\Users\WDAGUtilityAccount\Desktop\work'
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    # Declared before the try: the finally block must not touch a sandbox it did
    # not start, and must not remove a folder it did not finish writing.
    $before = @(Get-Process -ErrorAction SilentlyContinue |
            Where-Object { $sandboxProcessNames -contains $_.ProcessName } |
            ForEach-Object { [int]$_.Id })
    $beforeVmmem = @(Get-Process 'vmmemWindowsSandbox' -ErrorAction SilentlyContinue | ForEach-Object { [int]$_.Id })
    $done = Join-Path $dir 'done.txt'

    try {
        [System.IO.File]::WriteAllText((Join-Path $dir 'command.txt'), $command, $utf8)

        # The guest script: run the command with the workspace as CWD, write the
        # output and a done marker into the mapped control folder. PowerShell 5.1
        # is what Windows Sandbox has, so nothing here may need 7.
        $runner = @'
$ErrorActionPreference = 'Continue'
$base = 'C:\Users\WDAGUtilityAccount\Desktop\work'

# Scheduled shutdown as a watchdog: whatever the command does, the guest powers
# itself off at the deadline, which is what actually releases the VM (the host
# cannot kill vmmemWindowsSandbox - it is an access-denied VM worker).
$deadline = [datetime]::MaxValue
try {
    $raw = (Get-Content -LiteralPath (Join-Path $base 'deadline.txt') -Raw).Trim()
    $deadline = [datetime]::Parse($raw, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
} catch { }
$remain = 60
if ($deadline -ne [datetime]::MaxValue) {
    $remain = [int][Math]::Max(10, [Math]::Ceiling(($deadline.ToUniversalTime() - [datetime]::UtcNow).TotalSeconds))
}
Start-Process -FilePath 'shutdown.exe' -ArgumentList @('/s', '/t', "$remain", '/f') -WindowStyle Hidden | Out-Null

# Networking is opt-in, and when it is on the guest needs a resolver: the
# sandbox's own DNS proxy times out on this machine (raw IP traffic works, names
# do not). The host writes the addresses it wants used.
$netOn = ''
try { $netOn = (Get-Content -LiteralPath (Join-Path $base 'network.txt') -Raw).Trim() } catch { }
if ($netOn -eq '1') {
    $dns = ''
    try { $dns = (Get-Content -LiteralPath (Join-Path $base 'dns.txt') -Raw).Trim() } catch { }
    if ($dns) {
        try {
            $iface = (Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway } | Select-Object -First 1).InterfaceAlias
            if ($iface) { Set-DnsClientServerAddress -InterfaceAlias $iface -ServerAddresses ($dns -split ',') -ErrorAction Stop }
        } catch { }
    }
}

Set-Location -LiteralPath 'C:\work' -ErrorAction SilentlyContinue
$cmd = Get-Content -LiteralPath (Join-Path $base 'command.txt') -Raw
$outPath = Join-Path $base 'out.txt'
$enc = New-Object System.Text.UTF8Encoding($false)
# Stream each line as it arrives: a command that never finishes still leaves the
# lines it did print, so the host can show partial output on a timeout.
try { [System.IO.File]::WriteAllText($outPath, '', $enc) } catch { }
$code = 0
try {
    & ([scriptblock]::Create($cmd)) 2>&1 | Out-String -Stream | ForEach-Object {
        [System.IO.File]::AppendAllText($outPath, ([string]$_) + "`r`n", $enc)
    }
    if ($null -ne $LASTEXITCODE) { $code = $LASTEXITCODE }
} catch {
    [System.IO.File]::AppendAllText($outPath, ('ERROR: ' + $_.Exception.Message + "`r`n"), $enc)
    $code = 1
}
[System.IO.File]::AppendAllText($outPath, ("[exit $code]`r`n"), $enc)
[System.IO.File]::WriteAllText((Join-Path $base 'done.txt'), 'done', $enc)

# Done: cancel the scheduled shutdown and leave immediately, so the VM does not
# sit open for the rest of the deadline.
Start-Sleep -Seconds 1
Start-Process -FilePath 'shutdown.exe' -ArgumentList @('/a') -WindowStyle Hidden -Wait | Out-Null
Start-Process -FilePath 'shutdown.exe' -ArgumentList @('/s', '/t', '2', '/f') -WindowStyle Hidden | Out-Null
'@
        [System.IO.File]::WriteAllText((Join-Path $dir 'run.ps1'), $runner, $utf8)

        # XML-escape the two host paths: a path with & or < would otherwise make
        # the .wsb unreadable and the sandbox would never start.
        $escDir = [System.Security.SecurityElement]::Escape($dir)
        $escWs = [System.Security.SecurityElement]::Escape($ws)
        $net = $(if ($allowNet) { 'Enable' } else { 'Disable' })
        $wsb = @"
<Configuration>
  <Networking>$net</Networking>
  <MemoryInMB>$memMb</MemoryInMB>
  <MappedFolders>
    <MappedFolder>
      <HostFolder>$escDir</HostFolder>
      <SandboxFolder>$guestControl</SandboxFolder>
      <ReadOnly>false</ReadOnly>
    </MappedFolder>
    <MappedFolder>
      <HostFolder>$escWs</HostFolder>
      <SandboxFolder>C:\work</SandboxFolder>
      <ReadOnly>false</ReadOnly>
    </MappedFolder>
  </MappedFolders>
  <LogonCommand>
    <Command>powershell.exe -NoProfile -ExecutionPolicy Bypass -File $guestControl\run.ps1</Command>
  </LogonCommand>
</Configuration>
"@
        $wsbPath = Join-Path $dir 'run.wsb'
        [System.IO.File]::WriteAllText($wsbPath, $wsb, $utf8)

        $deadline = (Get-Date).AddSeconds($timeoutSec)
        # The guest reads this and schedules its own shutdown for the deadline, so
        # a hung command still ends the VM (the host cannot kill vmmem).
        [System.IO.File]::WriteAllText((Join-Path $dir 'deadline.txt'),
            $deadline.ToUniversalTime().ToString('o'), $utf8)
        # Networking is opt-in. When it is on, the guest also needs working DNS:
        # the sandbox's own resolver (the ICS proxy) times out on this machine, so
        # an HTTP request fails with "remote name could not be resolved" while raw
        # IP traffic works. Public DNS inside the guest fixes it (verified).
        [System.IO.File]::WriteAllText((Join-Path $dir 'network.txt'), $(if ($allowNet) { '1' } else { '0' }), $utf8)
        $dns = [string](Get-SandboxShellSetting $A 'shell.winboxDns' '1.1.1.1,8.8.8.8')
        [System.IO.File]::WriteAllText((Join-Path $dir 'dns.txt'), $dns, $utf8)
        Start-Process -FilePath $exe -ArgumentList ('"' + $wsbPath + '"') | Out-Null

        # Wait for the sandbox session to appear. The VM boots in 15-40 s on this
        # machine; if nothing appears by the deadline the launch was refused and
        # polling for output would only turn that into a slow timeout.
        $spawned = $false
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 500
            $new = @(Get-Process -ErrorAction SilentlyContinue |
                    Where-Object { $sandboxProcessNames -contains $_.ProcessName -and $before -notcontains [int]$_.Id })
            if (@($new | Where-Object { $sessionNames -contains $_.ProcessName }).Count -gt 0) { $spawned = $true; break }
        }
        if (-not $spawned) {
            return ('shell_winbox: the sandbox did not start within ' + $timeoutSec + 's (no WindowsSandbox session process appeared). Is the Windows Sandbox feature on and the machine rebooted since enabling it?')
        }

        $outFile = Join-Path $dir 'out.txt'
        while ((Get-Date) -lt $deadline -and -not (Test-Path -LiteralPath $done)) {
            Start-Sleep -Milliseconds 500
        }
        $completed = Test-Path -LiteralPath $done

        $text = ''
        if (Test-Path -LiteralPath $outFile) {
            try { $text = [System.IO.File]::ReadAllText($outFile) } catch { }
        }

        # The guest powers itself off (2 s after done, or at the deadline). Wait
        # for OUR VM to go: that is what actually frees the RAM, and the host
        # cannot stop vmmemWindowsSandbox (access denied, even for an admin
        # token - it is a VM worker, not an image).
        $vmGone = $false
        for ($i = 0; $i -lt 60; $i++) {
            $ours = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
                    ($sandboxProcessNames -contains $_.ProcessName -or $_.ProcessName -eq 'vmmemWindowsSandbox') -and
                    $before -notcontains [int]$_.Id -and
                    $beforeVmmem -notcontains [int]$_.Id
                })
            if (-not $ours.Count) { $vmGone = $true; break }
            Start-Sleep -Milliseconds 500
        }

        if (-not $completed) {
            # Keep the folder: out.txt may hold part of the answer, and the .wsb
            # is the only record of what was asked.
            return ("TIMEOUT after ${timeoutSec}s - the sandbox was closed" +
                $(if ($vmGone) { '.' } else { ', but its VM is still shutting down.' }) +
                "`nPartial output:`n" + (Clip-Text $text) +
                "`n(control folder kept: " + $dir + ")")
        }

        if (-not $text) { $text = '(the guest wrote no output)' }
        $text += "`n[winbox: Windows Sandbox, workspace at C:\work, network $($net.ToLowerInvariant()), ${memMb} MB" +
            $(if ($vmGone) { ', VM closed' } else { ', VM still shutting down' }) + ']'
        return (Clip-Text $text)
    } catch {
        return ('shell_winbox: ' + $_.Exception.Message)
    } finally {
        # Close our sandbox and only ours: a process that existed before this
        # call is somebody else's window and is left alone. This is the fallback
        # for the timeout path - the guest's scheduled shutdown is what releases
        # the VM, since vmmemWindowsSandbox cannot be stopped from here.
        try {
            Get-Process -ErrorAction SilentlyContinue |
                Where-Object { $sandboxProcessNames -contains $_.ProcessName -and $before -notcontains [int]$_.Id } |
                ForEach-Object { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue }
        } catch { }
        # The control files are the answer; out.txt is copied into the returned
        # text, so the folder is only kept when a run timed out (handled above).
        try {
            if (Test-Path -LiteralPath $done) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
        } catch { }
    }
}

function Invoke-HttpTool {
    # Named -Tool, not Invoke-HttpRequest: that name already belongs to the
    # server router in poweragent.psm1.
    param($A, $ArgsObj)

    $url = [string]$ArgsObj.url
    if ($url -notmatch '^https?://') { return 'only http(s) URLs are allowed' }

    $method = 'GET'
    if ($ArgsObj.method) { $method = ([string]$ArgsObj.method).ToUpperInvariant() }
    if ($method -notin @('GET', 'POST', 'PUT', 'PATCH', 'DELETE', 'HEAD')) {
        return "unsupported method: $method"
    }

    $client = [System.Net.Http.HttpClient]::new()
    $client.Timeout = [TimeSpan]::FromSeconds(30)
    try {
        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($method), $url)

        if ($ArgsObj.headers) {
            foreach ($p in $ArgsObj.headers.PSObject.Properties) {
                try { [void]$req.Headers.TryAddWithoutValidation($p.Name, [string]$p.Value) } catch { }
            }
        }

        $body = [string]$ArgsObj.body
        if ($body -and $method -in @('POST', 'PUT', 'PATCH', 'DELETE')) {
            if ($body.Length -gt 102400) { return 'request body too large (max 100 KB)' }
            $ctype = 'application/json'
            if ($ArgsObj.content_type) { $ctype = [string]$ArgsObj.content_type }
            $req.Content = [System.Net.Http.StringContent]::new($body, [System.Text.Encoding]::UTF8, $ctype)
        }

        $resp = $client.SendAsync($req).GetAwaiter().GetResult()
        $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $out = "HTTP $([int]$resp.StatusCode) $($resp.ReasonPhrase)  ($($text.Length) chars)`n" + $text
        try { $resp.Dispose() } catch { }
        return (Clip-Text $out)
    } catch {
        return ('request failed: ' + $_.Exception.Message)
    } finally {
        try { $client.Dispose() } catch { }
    }
}

function Invoke-NetInfo {
    param($A, $ArgsObj)

    $lines = @()

    try {
        $conf = Get-NetIPConfiguration -ErrorAction Stop | Where-Object { $_.NetAdapter.Status -eq 'Up' }
        foreach ($c in $conf) {
            $ips = ($c.IPv4Address | ForEach-Object { $_.IPAddress }) -join ', '
            if (-not $ips) { continue }
            $gw = ($c.IPv4DefaultGateway | ForEach-Object { $_.NextHop }) -join ', '
            $lines += ("iface  : {0}  ip={1}  gateway={2}" -f $c.InterfaceAlias, $ips, $gw)
        }
    } catch { }

    try {
        $dns = Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction Stop |
            Where-Object { $_.ServerAddresses } |
            Select-Object -First 3 |
            ForEach-Object { "$($_.InterfaceAlias)=$($_.ServerAddresses -join '/')" }
        if ($dns) { $lines += "dns    : " + ($dns -join '  ') }
    } catch { }

    # The ARP cache is free: it shows neighbours that have spoken recently.
    try {
        $n = Get-NetNeighbor -AddressFamily IPv4 -ErrorAction Stop |
            Where-Object {
                $_.State -in @('Reachable', 'Stale', 'Delay', 'Probe') -and
                $_.IPAddress -notmatch '^(224|239|255)\.' -and
                $_.LinkLayerAddress -match '\w'
            } |
            ForEach-Object { $_.IPAddress } |
            Sort-Object -Unique |
            Select-Object -First 40
        if ($n) { $lines += "neighbours: " + ($n -join ', ') }
    } catch { }

    try {
        $s = Get-SmbShare -ErrorAction Stop |
            Where-Object { $_.Name -notlike '*$' } |
            ForEach-Object { "$($_.Name) -> $($_.Path)" }
        if ($s) { $lines += "shares : " + ($s -join '  |  ') }
    } catch { }

    try {
        $m = Get-SmbMapping -ErrorAction Stop |
            ForEach-Object { "$($_.LocalPath) -> $($_.RemotePath)" }
        if ($m) { $lines += "mapped : " + ($m -join '  |  ') }
    } catch { }

    $wantPublic = $true
    if ($null -ne $ArgsObj.public) { $wantPublic = [bool]$ArgsObj.public }
    if ($wantPublic) {
        try {
        # Automatic decompression: a gzipped body would arrive as binary and strip to nothing.
        $handler = [System.Net.Http.HttpClientHandler]::new()
        $handler.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
        $client = [System.Net.Http.HttpClient]::new($handler)
            $client.Timeout = [TimeSpan]::FromSeconds(4)
            $pub = $client.GetStringAsync('https://api.ipify.org').GetAwaiter().GetResult()
            try { $client.Dispose() } catch { }
            if ($pub) { $lines += "public : $pub" }
        } catch {
            $lines += "public : unreachable"
        }
    }

    if (-not $lines) { return 'no network information available' }
    return (Clip-Text ($lines -join "`n"))
}

function Invoke-NetScan {
    param($A, $ArgsObj)

    $subnet = ''
    if ($ArgsObj.subnet) { $subnet = [string]$ArgsObj.subnet }
    if (-not $subnet) {
        try {
            # Prefer the interface that actually has a default gateway: that is
            # the LAN, not the WSL/Hyper-V vEthernet or a Tailscale tunnel.
            $ip = Get-NetIPConfiguration -ErrorAction Stop |
                Where-Object { $_.IPv4Address -and $_.NetAdapter.Status -eq 'Up' -and $_.IPv4DefaultGateway } |
                Select-Object -First 1 |
                ForEach-Object { $_.IPv4Address[0].IPAddress }
            if (-not $ip) {
                $ip = Get-NetIPConfiguration -ErrorAction Stop |
                    Where-Object { $_.IPv4Address -and $_.NetAdapter.Status -eq 'Up' } |
                    Select-Object -First 1 |
                    ForEach-Object { $_.IPv4Address[0].IPAddress }
            }
            if ($ip) { $subnet = (($ip -split '\.')[0..2] -join '.') }
        } catch { }
    }
    if ($subnet -notmatch '^\d{1,3}\.\d{1,3}\.\d{1,3}$') {
        return 'pass a /24 prefix like 192.168.1, or nothing to use the primary interface'
    }

    $targets = 1..254 | ForEach-Object { "$subnet.$_" }
    $alive = New-Object System.Collections.ArrayList

    # Bounded concurrency: 64 pings at a time, ~1.2 s per batch.
    for ($i = 0; $i -lt $targets.Count; $i += 64) {
        $slice = $targets[$i..([Math]::Min($i + 63, $targets.Count - 1))]
        $probes = @()
        foreach ($t in $slice) {
            $ping = New-Object System.Net.NetworkInformation.Ping
            $probes += [pscustomobject]@{ ip = $t; task = $ping.SendPingAsync($t, 700); ping = $ping }
        }
        $taskArray = [System.Threading.Tasks.Task[]]($probes | ForEach-Object { $_.task })
        try { [void][System.Threading.Tasks.Task]::WaitAll($taskArray, 1500) } catch { }
        foreach ($p in $probes) {
            try {
                if ($p.task.IsCompleted -and -not $p.task.IsFaulted -and
                    $p.task.Result.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
                    [void]$alive.Add(("{0} ({1} ms)" -f $p.ip, $p.task.Result.RoundtripTime))
                }
            } catch { }
        }
    }

    if ($alive.Count -eq 0) { return "scanned $subnet.0/24 - no hosts responded to ping" }
    return (Clip-Text ("scanned $subnet.0/24 - $($alive.Count) host(s) responded:`n  " + ($alive -join "`n  ")))
}

function Invoke-NetProbe {
    param($A, $ArgsObj)

    $lines = @()

    $name = [string]$ArgsObj.dns
    if ($name) {
        try {
            $rec = Resolve-DnsName -Name $name -ErrorAction Stop | Select-Object -First 12
            foreach ($r in $rec) {
                $val = if ($r.IPAddress) { $r.IPAddress } elseif ($r.NameHost) { $r.NameHost } else { $r.Name }
                if ($val) { $lines += ("dns    : {0}  {1}" -f $r.Type, $val) }
            }
        } catch {
            $lines += "dns    : could not resolve $name ($($_.Exception.Message))"
        }
    }

    $hostName = [string]$ArgsObj.host
    if ($hostName) {
        $ports = @(443, 80)
        if ($ArgsObj.ports) {
            $ports = @()
            foreach ($p in (To-Array $ArgsObj.ports)) { if ($p) { $ports += [int]$p } }
        }
        if ($ports.Count -gt 12) { $ports = $ports[0..11] }

        foreach ($port in $ports) {
            $client = [System.Net.Sockets.TcpClient]::new()
            $watch = [Diagnostics.Stopwatch]::StartNew()
            try {
                $connect = $client.ConnectAsync($hostName, $port)
                if ($connect.Wait(2500) -and $client.Connected) {
                    $lines += ("port   : {0}:{1} open ({2} ms)" -f $hostName, $port, $watch.ElapsedMilliseconds)
                } else {
                    $lines += ("port   : {0}:{1} closed or filtered" -f $hostName, $port)
                }
            } catch {
                $msg = $_.Exception.Message
                if ($_.Exception.InnerException) { $msg = $_.Exception.InnerException.Message }
                if ($msg -match 'actively refused') { $msg = 'refused' }
                elseif ($msg -match 'timed out|Timeout') { $msg = 'timed out' }
                $lines += ("port   : {0}:{1} closed ({2})" -f $hostName, $port, $msg)
            } finally {
                try { $client.Dispose() } catch { }
            }
        }
    }

    if (-not $lines) { return 'pass dns=<name> and/or host=<name or ip> with optional ports=[80,443]' }
    return (Clip-Text ($lines -join "`n"))
}

function Invoke-SshExec {
    # BatchMode matters: without it, an unkeyed host blocks on a password
    # prompt and looks exactly like a hung tool for the whole timeout.
    param($A, $ArgsObj)

    $hostName = [string]$ArgsObj.host
    if (-not $hostName) { return 'host is required - an ssh config alias or a hostname' }
    if ($hostName -notmatch '^[A-Za-z0-9_.:@-]+$') { return 'host must be a plain hostname or ssh alias' }

    $command = [string]$ArgsObj.command
    if (-not $command) { return 'command is required' }

    $timeout = 60
    if ($ArgsObj.timeout_s) { $timeout = [math]::Min(300, [math]::Max(5, [int]$ArgsObj.timeout_s)) }

    $ssh = 'ssh'
    $found = Get-Command ssh -ErrorAction SilentlyContinue
    if ($found) { $ssh = $found.Source }
    if (-not $found) { return 'no ssh client on PATH' }

    $sargs = @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=8', '-o', 'StrictHostKeyChecking=accept-new')
    if ($ArgsObj.port) { $sargs += @('-p', [string][int]$ArgsObj.port) }
    if ($ArgsObj.key) { $sargs += @('-i', [string]$ArgsObj.key) }
    if ($ArgsObj.user) { $sargs += @('-l', [string]$ArgsObj.user) }
    $sargs += @($hostName, $command)

    $r = Start-CappedProcess -FilePath $ssh -Arguments $sargs `
        -WorkingDirectory $A.Workspace -TimeoutSec $timeout -ScrubEnvironment

    if ($r.timedOut) { return "TIMEOUT after ${timeout}s on $hostName" }

    $text = ''
    if ($r.stdout) { $text += $r.stdout }
    if ($r.stderr) { $text += $(if ($text) { "`n--- stderr ---`n" } else { '' }) + $r.stderr }
    if (-not $text) { $text = '(no output)' }
    $text += "`n[exit $($r.exit)]"
    return (Clip-Text $text)
}

function Invoke-WebFetch {
    # http_request returns the raw body, which for a web page is mostly markup
    # and costs a lot of context. This strips it down to readable text.
    param($A, $ArgsObj)

    $url = [string]$ArgsObj.url
    if ($url -notmatch '^https?://') { return 'only http(s) URLs are allowed' }

    # A site that only speaks http (or only https) should not cost two model
    # steps to discover: try the given address, then the other scheme once.
    $candidates = @($url)
    if ($url -match '^https://') { $candidates += ('http://' + $url.Substring(8)) }
    else { $candidates += ('https://' + $url.Substring(7)) }

    $attempts = @()
    foreach ($candidate in $candidates) {
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromSeconds(20)
        try { $client.DefaultRequestHeaders.UserAgent.ParseAdd('Mozilla/5.0 (poweragent)') } catch { }

        try {
            $resp = $client.GetAsync($candidate).GetAwaiter().GetResult()
            $code = [int]$resp.StatusCode
            $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            try { $resp.Dispose() } catch { }

            $text = $body
            $text = [regex]::Replace($text, '(?is)<(script|style|noscript|svg)[^>]*>.*?</\1>', ' ')
            $text = [regex]::Replace($text, '(?is)<br\s*/?>', "`n")
            $text = [regex]::Replace($text, '(?is)</(p|div|li|tr|h[1-6]|section|article)>', "`n")
            $text = [regex]::Replace($text, '(?s)<[^>]+>', ' ')
            $text = [System.Net.WebUtility]::HtmlDecode($text)
            $text = [regex]::Replace($text, '[ \t\u00a0]+', ' ')
            $text = [regex]::Replace($text, '(\r?\n\s*){2,}', "`n")
            $text = $text.Trim()

            $head = "HTTP $code  $candidate  (" + $body.Length + ' bytes raw, ' + $text.Length + ' chars text)'
            return (Clip-Text ($head + "`n`n" + $text))
        } catch {
            $reason = $_.Exception.Message
            $inner = $_.Exception.InnerException
            if ($inner -and $inner.Message) { $reason = $inner.Message }
            $kind = 'connection failed'
            if ($reason -match '(?i)timed out|timeout|did not properly respond') { $kind = 'timed out' }
            elseif ($reason -match '(?i)name or service|no such host|nodename') { $kind = 'DNS lookup failed' }
            elseif ($reason -match '(?i)certificate|SSL|TLS') { $kind = 'TLS/certificate error' }
            $attempts += ("{0}: {1}" -f $candidate, $kind)
        } finally {
            try { $client.Dispose() } catch { }
        }
    }

    # Say what actually happened and what to do, rather than a raw exception.
    return ("could not reach $url.`n" +
            ($attempts -join "`n") + "`n`n" +
            "The site may be down, blocking this network, or not serving that port. " +
            "Do not retry the same address: say it is unreachable and ask the operator for the page content, " +
            "a screenshot, or an alternative URL.")
}

