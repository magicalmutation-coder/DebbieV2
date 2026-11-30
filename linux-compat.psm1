# linux-compat.psm1
#
# Substitutes for Windows-only cmdlets used by PowerAgent, so the source tree
# can stay close to the working Windows version. Import this BEFORE agent-core
# and the module loaders. A function of the same name wins over a cmdlet.

function Get-CimInstance {
    [CmdletBinding()]
    param(
        [Parameter(Position = 0, Mandatory)][string]$ClassName,
        [string]$Filter,
        [string[]]$Property
    )

    switch ($ClassName) {
        'Win32_OperatingSystem' {
            $mem = @{}
            foreach ($line in (Get-Content /proc/meminfo)) {
                if ($line -match '^(MemTotal|MemAvailable):\s+(\d+)\s+kB') {
                    $mem[$Matches[1]] = [int64]$Matches[2]
                }
            }
            $bootEpoch = $null
            foreach ($line in (Get-Content /proc/stat)) {
                if ($line -match '^btime\s+(\d+)') { $bootEpoch = [int64]$Matches[1]; break }
            }
            $boot = if ($bootEpoch) {
                [DateTimeOffset]::FromUnixTimeSeconds($bootEpoch).LocalDateTime
            } else { Get-Date }

            [pscustomobject]@{
                Caption                = 'Linux'
                Version                = [string](uname -r)
                TotalVisibleMemorySize = [int64]($mem['MemTotal'])
                FreePhysicalMemory     = [int64]($mem['MemAvailable'])
                LastBootUpTime         = $boot
            }
        }

        'Win32_PerfFormattedData_PerfOS_Processor' {
            function Read-CpuTicks {
                $line = (Get-Content /proc/stat | Select-String '^cpu\s').Line
                $v = $line -split '\s+' | Select-Object -Skip 1
                $total = ($v | Measure-Object -Sum).Sum
                $idle = [double]$v[3] + [double]$v[4]
                return ,@($total, $idle)
            }
            $a = Read-CpuTicks
            Start-Sleep -Milliseconds 250
            $b = Read-CpuTicks
            $dTotal = [double]($b[0] - $a[0])
            $dIdle  = [double]($b[1] - $a[1])
            $pct = if ($dTotal -gt 0) { [math]::Round(100 * ($dTotal - $dIdle) / $dTotal, 1) } else { 0 }
            [pscustomobject]@{
                Name                 = '_Total'
                PercentProcessorTime = $pct
            }
        }

        'Win32_LogicalDisk' {
            $out = @()
            foreach ($line in (& df -PB1 2>/dev/null | Select-Object -Skip 1)) {
                $f = $line -split '\s+'
                if ($f.Count -lt 6) { continue }
                $size = 0L; $free = 0L
                [void][int64]::TryParse($f[1], [ref]$size)
                [void][int64]::TryParse($f[3], [ref]$free)
                $out += [pscustomobject]@{
                    DeviceID   = $f[5]
                    VolumeName = $f[5]
                    DriveType  = 3
                    Size       = $size
                    FreeSpace  = $free
                }
            }
            $out
        }

        'Win32_Process' {
            $pidWanted = 0
            if ($Filter -match 'ProcessId\s*=\s*(\d+)') { $pidWanted = [int]$Matches[1] }
            if (-not $pidWanted) { return @() }
            $statPath = "/proc/$pidWanted/stat"
            if (-not (Test-Path -LiteralPath $statPath)) { return @() }
            $fields = (Get-Content -LiteralPath $statPath) -split '\s+'
            [pscustomobject]@{
                ProcessId      = $pidWanted
                ParentProcessId = [int]$fields[3]
                Name           = [string]$fields[1]
            }
        }

        default { throw "Get-CimInstance: class '$ClassName' is not shimmed on Linux" }
    }
}

function Get-WinEvent {
    [CmdletBinding()]
    param(
        [hashtable]$FilterHashtable,
        [int]$MaxEvents = 100,
        [string]$LogName,
        [string]$FilterXPath
    )
    Write-Verbose 'Get-WinEvent is not available on Linux; returning no events.'
    return @()
}

function Get-NetTCPConnection {
    [CmdletBinding()]
    param(
        [int]$LocalPort,
        [string]$State
    )
    $lines = & ss -H -ltnp 2>/dev/null
    foreach ($line in $lines) {
        if ($LocalPort -and $line -notmatch ":$LocalPort\s") { continue }
        $procId = 0
        if ($line -match 'pid=(\d+)') { $procId = [int]$Matches[1] }
        $path = ''
        if ($procId -and (Test-Path -LiteralPath "/proc/$procId/exe")) {
            $path = (readlink "/proc/$procId/exe" 2>/dev/null) -replace '\s\(deleted\)$', ''
        }
        [pscustomobject]@{
            LocalPort     = $LocalPort
            State         = 'Listen'
            OwningProcess = $procId
            Path          = $path
        }
    }
}

function Test-NetConnection {
    [CmdletBinding()]
    param(
        [string]$ComputerName = 'localhost',
        [int]$Port,
        [string]$InformationLevel = 'Standard',
        [int]$WarningActionPreference = 0
    )
    $ok = $false
    try {
        $client = [System.Net.Sockets.TcpClient]::new()
        $iar = $client.BeginConnect($ComputerName, $Port, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne(1500, $false)
        if ($ok) { $client.EndConnect($iar) }
        $client.Dispose()
    } catch { $ok = $false }

    if ($InformationLevel -eq 'Quiet') { return [bool]$ok }
    [pscustomobject]@{
        ComputerName      = $ComputerName
        RemotePort        = $Port
        TcpTestSucceeded  = [bool]$ok
    }
}

function Join-Path {
    # PowerAgent was written on Windows, where 'jobs\server.port' is a child
    # path. On Linux that is a literal filename containing a backslash. Normalize
    # separators here so the hundreds of existing Join-Path calls keep working.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][string[]]$Path,
        [Parameter(Mandatory, Position = 1)][string]$ChildPath,
        [Parameter(Position = 2)][string[]]$AdditionalChildPath,
        [switch]$Resolve
    )

    $p = @($Path | ForEach-Object { [string]$_ -replace '\\', '/' })
    $c = [string]$ChildPath -replace '\\', '/'
    $a = @()
    if ($AdditionalChildPath) {
        $a = @($AdditionalChildPath | ForEach-Object { [string]$_ -replace '\\', '/' })
    }

    if ($Resolve) {
        Microsoft.PowerShell.Management\Join-Path -Path $p -ChildPath $c -AdditionalChildPath $a -Resolve
    } else {
        Microsoft.PowerShell.Management\Join-Path -Path $p -ChildPath $c -AdditionalChildPath $a
    }
}

Export-ModuleMember -Function @(
    'Get-CimInstance', 'Get-WinEvent', 'Get-NetTCPConnection', 'Test-NetConnection', 'Join-Path'
)
