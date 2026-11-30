# logs.psm1
#
# Log files that do not grow without end.
#
# Everything this app writes for its own benefit goes through Write-RotatingLog:
#   jobs\audit.log     every tool call (append-only by policy)
#   jobs\feature.log   feature-module failures
#   <temp>\ollamamonitor.log  server-side handler errors
#
# When a file passes its size limit it is gzip-compressed into an `archive\`
# folder beside it and the live file starts again. The oldest archives beyond
# the keep count are deleted, so the disk cost is bounded by
# limit x (keep + 1) rather than by how long the app runs.
#
# Why gzip rather than renaming: an audit log is text with a lot of repetition,
# and it compresses to roughly a tenth. Rotating to audit.log.1 ... .5 would
# cost five times the space for the same retention.

function Get-LogArchiveDir {
    param([string]$Path)
    return (Join-Path (Split-Path $Path -Parent) 'archive')
}

function Get-LogArchivePattern {
    # audit.log + archive\ -> 'audit-*.log.gz'
    param([string]$Path)
    $name = [System.IO.Path]::GetFileNameWithoutExtension($Path)
    $ext = [System.IO.Path]::GetExtension($Path)
    if (-not $ext) { $ext = '.log' }
    return ($name + '-*' + $ext + '.gz')
}

function Compress-LogFile {
    # Move an oversized log into archive\ as <name>-<timestamp>.log.gz.
    # Returns the archive path, or '' when there was nothing to do.
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $dir = Get-LogArchiveDir $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    $name = [System.IO.Path]::GetFileNameWithoutExtension($Path)
    $ext = [System.IO.Path]::GetExtension($Path)
    if (-not $ext) { $ext = '.log' }
    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $target = Join-Path $dir ($name + '-' + $stamp + $ext + '.gz')

    $in = $null
    $out = $null
    $gzip = $null
    try {
        $in = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $out = [System.IO.File]::Create($target)
        $gzip = [System.IO.Compression.GZipStream]::new($out, [System.IO.Compression.CompressionLevel]::Optimal)
        $in.CopyTo($gzip)
    } catch {
        # A failed compression must not lose the log: leave the original alone.
        if ($target -and (Test-Path -LiteralPath $target)) { try { Remove-Item -LiteralPath $target -Force } catch { } }
        return ''
    } finally {
        if ($gzip) { try { $gzip.Dispose() } catch { } }
        if ($out) { try { $out.Dispose() } catch { } }
        if ($in) { try { $in.Dispose() } catch { } }
    }

    try { Remove-Item -LiteralPath $Path -Force -ErrorAction Stop } catch { return $target }
    return $target
}

function Remove-OldLogArchives {
    # Keep the newest $Keep archives of this log, delete the rest.
    param([string]$Path, [int]$Keep = 5)

    $dir = Get-LogArchiveDir $Path
    if (-not (Test-Path -LiteralPath $dir)) { return 0 }
    if ($Keep -lt 1) { $Keep = 1 }

    $pattern = Get-LogArchivePattern $Path
    $files = @(Get-ChildItem -LiteralPath $dir -Filter $pattern -File -ErrorAction SilentlyContinue |
        Sort-Object Name -Descending)
    if ($files.Count -le $Keep) { return 0 }

    $removed = 0
    foreach ($f in ($files | Select-Object -Skip $Keep)) {
        try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop; $removed++ } catch { }
    }
    return $removed
}

function Write-RotatingLog {
    # Append one line, rotating first if the file has passed its limit.
    #
    # Limits are passed in, not read from settings, because this is also used by
    # the entry script's own error log, which has no state object to consult.
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Text,
        [int]$MaxBytes = 5MB,
        [int]$Keep = 5
    )

    if ($MaxBytes -lt 4096) { $MaxBytes = 4096 }

    try {
        $dir = Split-Path $Path -Parent
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

        $size = 0
        if (Test-Path -LiteralPath $Path) {
            try { $size = (Get-Item -LiteralPath $Path -ErrorAction Stop).Length } catch { $size = 0 }
        }
        if ($size -ge $MaxBytes) {
            # Best effort: if compression fails the append still happens below.
            [void](Compress-LogFile $Path)
            [void](Remove-OldLogArchives $Path $Keep)
        }
    } catch { }

    try {
        [System.IO.File]::AppendAllText($Path, $Text + [Environment]::NewLine)
    } catch { }
}

function Get-LogFileStats {
    # For the Settings tab: what is on disk now, so "is it growing?" is visible
    # without opening Explorer.
    param([string[]]$Path)

    $out = @()
    foreach ($p in @($Path)) {
        if (-not $p) { continue }
        $bytes = 0
        $archives = 0
        $archiveBytes = 0
        if (Test-Path -LiteralPath $p) {
            try { $bytes = (Get-Item -LiteralPath $p).Length } catch { }
        }
        $dir = Get-LogArchiveDir $p
        if (Test-Path -LiteralPath $dir) {
            try {
                $files = @(Get-ChildItem -LiteralPath $dir -Filter (Get-LogArchivePattern $p) -File -ErrorAction SilentlyContinue)
                $archives = $files.Count
                foreach ($f in $files) { $archiveBytes += $f.Length }
            } catch { }
        }
        $out += [pscustomobject]@{
            name         = [System.IO.Path]::GetFileName($p)
            path         = $p
            bytes        = [int64]$bytes
            archives     = $archives
            archiveBytes = [int64]$archiveBytes
        }
    }
    return ,([object[]]$out)
}

# ---- console output --------------------------------------------------------
# The terminal is where an operator watches the app work, and most of the app
# runs in other runspaces where Write-Host goes nowhere. [Console]::WriteLine is
# the one call that reaches the window start-agent.cmd opened, from any runspace.
#
# The level lives in an environment variable because modules are imported into
# several runspaces, each with its own $script: scope: a level stored in a module
# variable would be set in one runspace and ignored in the rest.
#
#   0 quiet  - the banner and errors
#   1 info   - job start/finish, bridge and browser lifecycle (default)
#   2 debug  - every request, tool call and model turn
function Get-ConsoleLevel {
    $raw = $env:POWERAGENT_CONSOLE_LEVEL
    if (-not $raw) { return 1 }
    $n = 0
    if ([int]::TryParse($raw, [ref]$n)) { return $n }
    return 1
}

function Set-ConsoleLevel {
    param([string]$Level)

    $n = 1
    switch ($Level) {
        'quiet' { $n = 0 }
        'info' { $n = 1 }
        'debug' { $n = 2 }
        default {
            $parsed = 0
            if ([int]::TryParse($Level, [ref]$parsed)) { $n = $parsed }
        }
    }
    $env:POWERAGENT_CONSOLE_LEVEL = [string]$n
    return $n
}

function Write-ConsoleLine {
    # One line, timestamped, at the requested level. Never throws: a closed
    # console (a service, a detached process) must not break a request.
    param(
        [string]$Text,
        [ValidateSet('debug', 'info', 'warn', 'error')][string]$Kind = 'info'
    )

    $need = 1
    if ($Kind -eq 'debug') { $need = 2 }
    elseif ($Kind -eq 'error') { $need = 0 }
    if ((Get-ConsoleLevel) -lt $need) { return }

    try { [Console]::WriteLine(('{0}  {1}' -f (Get-Date).ToString('HH:mm:ss'), $Text)) } catch { }
}

Export-ModuleMember -Function @(
    'Write-RotatingLog', 'Compress-LogFile', 'Remove-OldLogArchives',
    'Get-LogArchiveDir', 'Get-LogArchivePattern', 'Get-LogFileStats',
    'Get-ConsoleLevel', 'Set-ConsoleLevel', 'Write-ConsoleLine'
)
