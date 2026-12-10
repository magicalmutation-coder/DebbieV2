# core\40-hardware.ps1
#
# GPU and system sampling, and the log tail worker.
#
# Dot-sourced into poweragent.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

# --------------------------------------------------------------------------
# hardware sampling
# --------------------------------------------------------------------------

function Get-NvidiaSample {
    $query = '--query-gpu=' + ($script:GPU_FIELDS -join ',')
    $out = $null
    try {
        $out = & nvidia-smi $query '--format=csv,noheader,nounits' 2>$null
    } catch {
        return @()
    }
    if (-not $out) { return @() }

    $gpus = @()
    foreach ($line in @($out)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $parts = @($line -split ',' | ForEach-Object { $_.Trim() })
        if ($parts.Count -lt $script:GPU_FIELDS.Count) { continue }
        $gpus += [pscustomobject]@{
            name      = $parts[0]
            util      = (ConvertTo-IntOrNull $parts[1])
            mem_util  = (ConvertTo-IntOrNull $parts[2])
            mem_used  = (ConvertTo-IntOrNull $parts[3])
            mem_total = (ConvertTo-IntOrNull $parts[4])
            temp      = (ConvertTo-IntOrNull $parts[5])
            power     = (ConvertTo-IntOrNull $parts[6])
            clk_sm    = (ConvertTo-IntOrNull $parts[7])
            clk_mem   = (ConvertTo-IntOrNull $parts[8])
            fan       = (ConvertTo-IntOrNull $parts[9])
        }
    }
    return @($gpus)
}

function Get-SystemSample {
    param($S)

    $cpu = $null
    $ramPct = $null
    $ramUsed = $null
    $ramTotal = $null
    $procRss = $null
    $procCount = $null
    $procCpu = $null

    try {
        $p = Get-CimInstance -ClassName Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'" -ErrorAction Stop
        if ($p) { $cpu = [math]::Round([double]$p.PercentProcessorTime, 1) }
    } catch { }

    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        if ($os) {
            if ($null -eq $S.SysStatic.TotalRamKb) {
                $S.SysStatic.TotalRamKb = [double]$os.TotalVisibleMemorySize
            }
            $totalKb = [double]$S.SysStatic.TotalRamKb
            $freeKb = [double]$os.FreePhysicalMemory
            if ($totalKb -gt 0) {
                $ramTotal = [math]::Round($totalKb / 1MB, 0)
                $ramUsed = [math]::Round(($totalKb - $freeKb) / 1MB, 1)
                $ramPct = [math]::Round(100.0 * ($totalKb - $freeKb) / $totalKb, 1)
            }
        }
    } catch { }

    try {
        $procs = @(Get-Process -Name 'ollama*' -ErrorAction SilentlyContinue)
        if ($procs.Count -gt 0) {
            $rss = 0.0
            $cpuSec = 0.0
            foreach ($pr in $procs) {
                try { $rss += [double]$pr.WorkingSet64 } catch { }
                try { $cpuSec += [double]$pr.TotalProcessorTime.TotalSeconds } catch { }
            }
            $procRss = [math]::Round($rss / 1GB, 2)
            $procCount = $procs.Count
            $lastAt = [double]$S.ProcLastAt
            if ($lastAt -gt 0) {
                $dt = (Now-Sec) - $lastAt
                if ($dt -gt 0) {
                    $pct = [math]::Round([math]::Max(0.0, $cpuSec - [double]$S.ProcLastCpu) / $dt * 100.0, 1)
                    $procCpu = [math]::Min($pct, 100.0 * [math]::Max(1, $procs.Count))
                }
            }
            $S.ProcLastAt = Now-Sec
            $S.ProcLastCpu = $cpuSec
        }
    } catch { }

    return [pscustomobject]@{
        cpu          = $cpu
        ram_pct      = $ramPct
        ram_used_gb  = $ramUsed
        ram_total_gb = $ramTotal
        proc_rss_gb  = $procRss
        proc_count   = $procCount
        proc_cpu     = $procCpu
    }
}

function Step-Sample {
    param($S, [int]$Tick)

    $gpus = @(Get-NvidiaSample)
    $sys = Get-SystemSample $S

    Enter-StateLock $S
    try {
        $S.Gpus = $gpus
        $S.Sys = $sys
        $S.Proc = [pscustomobject]@{
            rss_gb = $sys.proc_rss_gb
            count  = $sys.proc_count
            cpu    = $sys.proc_cpu
        }

        $now = Now-Sec
        $activeSlots = @()
        foreach ($key in @($S.Slots.Keys)) {
            if ($now - $S.Slots[$key].seen -lt 3.0) { $activeSlots += $S.Slots[$key] }
        }
        $ts = 0.0
        foreach ($st in $activeSlots) { $ts += $st.tg3 }
        $busy = ($activeSlots.Count -gt 0) -or ($S.Inflight.Count -gt 0) -or (($now - $S.LastFinish) -lt 2.0)

        # With no Ollama log - a remote engine, or one we cannot read - there are no
        # slots and $ts stays 0, so every token chart is flat. The agent's own runs
        # still stream text, so estimate the rate from how fast that text grows.
        $estimated = $false
        if ($ts -le 0) {
            $liveChars = 0
            try {
                foreach ($j in (Snapshot $S.Agent.Jobs)) {
                    if ($j -and [string]$j.status -eq 'running' -and $j.live) { $liveChars += ([string]$j.live).Length }
                }
            } catch { }
            $prevChars = 0.0
            $prevAt = 0.0
            try { $prevChars = [double]$S.PulseChars; $prevAt = [double]$S.PulseAt } catch { }
            if ($prevAt -gt 0 -and $now -gt $prevAt -and $liveChars -ge $prevChars -and ($liveChars - $prevChars) -gt 0) {
                # ~3.5 characters per token, the same estimate the UI uses.
                $rate = ($liveChars - $prevChars) / 3.5 / ($now - $prevAt)
                if ($rate -gt 0) { $ts = [math]::Round($rate, 2); $estimated = $true }
            }
            $S.PulseChars = $liveChars
            $S.PulseAt = $now
            if ($estimated) { $busy = $true }
        }

        foreach ($task in @($S.Inflight.Keys)) {
            if ($now - $S.Inflight[$task] -gt 900) { $S.Inflight.Remove($task) }
        }
        if ($busy) { $S.Totals.busy_s += $script:SAMPLE_SECONDS }
        if ($ts -gt $S.Totals.peak_ts) { $S.Totals.peak_ts = [math]::Round($ts, 2) }

        $gpu = $null
        if ($gpus.Count -gt 0) { $gpu = $gpus[0] }

        $S.SeqSample++
        $vram = $null
        if ($gpu -and $gpu.mem_used) { $vram = [math]::Round([double]$gpu.mem_used / 1024.0, 2) }

        $S.History.Add([pscustomobject]@{
            i     = $S.SeqSample
            t     = [math]::Round($now, 2)
            ts    = [math]::Round($ts, 2)
            est   = $estimated
            gpu   = $(if ($gpu) { $gpu.util } else { $null })
            temp  = $(if ($gpu) { $gpu.temp } else { $null })
            power = $(if ($gpu) { $gpu.power } else { $null })
            vram  = $vram
            cpu   = $sys.cpu
            ram   = $sys.ram_pct
        })
        while ($S.History.Count -gt $script:HISTORY_LIMIT) { $S.History.RemoveAt(0) }
    } finally { Exit-StateLock $S }

    if ($Tick % 2 -eq 0) { Update-OllamaPs $S }
    if ($Tick % 5 -eq 0) {
        # A failure here used to be invisible: the dashboard showed every engine
        # as offline with no reason. Surface it as a runner event instead.
        try { Update-Engines $S -Force }
        catch { Add-MonitorEvent $S 'error' ("engines: " + $_.Exception.Message) }
    }
    if ($Tick % 10 -eq 0) {
        try { Invoke-AgentWatcher $S } catch { }
        try { Invoke-AgentScheduler $S } catch { }
    }
    # Not gated on a run and not gated on the scheduler: mail arrives between
    # routine ticks, and the poll's own interval (mailticker.minutes) is the only
    # cadence that should apply. No model call, so this stays cheap every 20 s.
    if ($Tick % 2 -eq 0) {
        try { Invoke-MailTicker $S } catch { }
    }
    if ($Tick % 10 -eq 0) { Update-OllamaVersion $S }
    if ($Tick % 30 -eq 1) { Update-OllamaTags $S }
    if ($Tick % 300 -eq 0) {
        Enter-StateLock $S
        try {
            foreach ($table in @($S.TaskGen, $S.TaskPrompt)) {
                while ($table.Count -gt 400) {
                    $first = @($table.Keys)[0]
                    $table.Remove($first)
                }
            }
        } finally { Exit-StateLock $S }
    }
}

function Start-SamplerLoop {
    param($S)
    $tick = 0
    while ($true) {
        $started = Now-Sec
        try {
            Step-Sample $S $tick
        } catch {
            Add-MonitorEvent $S 'error' "sampler: $($_.Exception.GetType().Name): $($_.Exception.Message)"
        }
        $tick++
        $spent = (Now-Sec) - $started
        $sleep = [int](($script:SAMPLE_SECONDS - $spent) * 1000)
        if ($sleep -lt 150) { $sleep = 150 }
        Start-Sleep -Milliseconds $sleep
    }
}

# --------------------------------------------------------------------------
# log tailing
# --------------------------------------------------------------------------

function Start-LogTailLoop {
    param($S)

    $path = $S.LogPath
    $stream = $null
    $seeded = $false
    $buffer = ''
    $missingWarned = $false
    $lastLength = 0

    while ($true) {
        # The path is a setting now (engine.ollamaLog), so follow it live instead
        # of pinning whatever the app started with.
        if ([string]$S.LogPath -ne $path) {
            $path = [string]$S.LogPath
            if ($stream) { try { $stream.Dispose() } catch { }; $stream = $null }
            $seeded = $false
            $buffer = ''
            $missingWarned = $false
            $lastLength = 0
        }
        if (-not (Test-Path -LiteralPath $path)) {
            Enter-StateLock $S
            try {
                $S.LogPresent = $false
                $warn = -not $missingWarned
                $missingWarned = $true
            } finally { Exit-StateLock $S }
            if ($warn) { Add-MonitorEvent $S 'error' "log file not found: $path" }
            if ($stream) { $stream.Dispose(); $stream = $null }
            Start-Sleep -Seconds 2
            continue
        }

        if (-not $stream) {
            try {
                $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open,
                        [System.IO.FileAccess]::Read,
                        [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
                $stream = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
                $size = $fs.Length
                # A log that stopped being written is not a live engine. This box
                # runs Ollama on the host and the container sees a copy: on 2026-12-10
                # it was serving lines from Dec 7, and the monitor seeded eight old
                # errors and no tokens from them. Skip the seed when the file is
                # stale and say so, instead of presenting history as activity.
                $ageMin = 9999.0
                try { $ageMin = ((Get-Date) - (Get-Item -LiteralPath $path).LastWriteTime).TotalMinutes } catch { }
                $stale = ($ageMin -gt 10)
                $skip = $size
                if (-not $stale) { $skip = [math]::Max(0, $size - $script:SEED_BYTES) }
                if ($skip -gt 0) {
                    $null = $fs.Seek($skip, [System.IO.SeekOrigin]::Begin)
                    $stream.DiscardBufferedData()
                }
                $seeded = $skip -gt 0
                $lastLength = $size
                Enter-StateLock $S
                try {
                    $S.LogPresent = -not $stale
                    $S.LogStale = $stale
                    $S.LogAgeMin = [math]::Round($ageMin, 1)
                } finally { Exit-StateLock $S }
                if ($stale) {
                    Add-MonitorEvent $S 'warn' ('engine log has not changed for ' + [math]::Round($ageMin) +
                        ' min (' + $path + ') - token stats come from this app''s own calls')
                }
            } catch {
                Start-Sleep -Seconds 1
                continue
            }
        }

        try {
            $info = Get-Item -LiteralPath $path -ErrorAction Stop
            if ($info.Length -lt $lastLength) {
                $stream.Dispose()
                $stream = $null
                $buffer = ''
                Add-MonitorEvent $S 'info' 'log rotated; re-opening'
                continue
            }
            $lastLength = $info.Length
        } catch { }

        $chunk = $null
        try { $chunk = $stream.ReadToEnd() } catch { $chunk = $null }
        if (-not $chunk) {
            Start-Sleep -Milliseconds 200
            continue
        }

        $buffer += $chunk
        $lines = $buffer -split "`n"
        $buffer = $lines[$lines.Count - 1]
        $count = $lines.Count - 1

        for ($i = 0; $i -lt $count; $i++) {
            $text = $lines[$i]
            if ($i -eq 0 -and $seeded) {
                # the first line may be a truncated tail of an older entry
                continue
            }
            Step-LogLine $S $text $seeded
        }
        $seeded = $false
    }
}

