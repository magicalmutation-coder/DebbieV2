# agent\47-checkpoints.ps1
#
# Per-step checkpoints, and the rewind that uses them.
#
# The trash already keeps every overwritten file, but it is a pile, not a
# timeline: "put the workspace back to how it was before step 7" is not
# answerable from it. So before any tool call that mutates files, the files it
# is about to touch are copied into
#
#     jobs\checkpoints\<job>\s<step>\<rel>
#
# with a manifest that also records which of them did not exist (a file the run
# created has to be removed on rewind, not restored).
#
# Rewind is deliberately a tool and not a magic undo: the agent can fix its own
# mess, and the operator can ask for it.

function Get-CheckpointRoot {
    param($A, [string]$JobId)

    $safe = ([string]$JobId -replace '[^A-Za-z0-9._-]', '')
    if (-not $safe) { $safe = 'unknown' }
    return (Join-Path (Join-Path $A.JobsDir 'checkpoints') $safe)
}

function Get-CheckpointTargets {
    # Which paths this tool call is about to change. Only the mutating tools;
    # reads do not need a checkpoint.
    param($ArgsObj, [string]$Tool)

    $paths = @()
    switch ($Tool) {
        'fs_write'  { $paths += [string]$ArgsObj.path }
        'fs_patch'  { $paths += [string]$ArgsObj.path }
        'fs_delete' { $paths += [string]$ArgsObj.path }
        'fs_mkdir'  { $paths += [string]$ArgsObj.path }
        'fs_move'   {
            $paths += [string]$ArgsObj.path
            $paths += [string]$ArgsObj.to
        }
    }
    return ,([object[]]($paths | Where-Object { $_ }))
}

function Save-Checkpoint {
    # Best effort by design: a checkpoint that cannot be written must never
    # stop the tool the operator asked for.
    param($A, $Job, [string]$Tool, $ArgsObj)

    if (-not $A -or -not $Job) { return }
    $targets = Get-CheckpointTargets $ArgsObj $Tool
    if (-not $targets -or $targets.Count -eq 0) { return }

    $step = [int]$Job.step
    if ($step -lt 1) { $step = 1 }
    $dir = Join-Path (Get-CheckpointRoot $A $Job.id) ('s' + $step)

    $entries = @()
    $written = $false
    foreach ($raw in $targets) {
        $full = $null
        try { $full = Resolve-AgentPath $A $raw -FallbackToRoot } catch { $full = $null }
        if (-not $full) { continue }

        $rel = Get-AgentRelPath $A $full
        $exists = Test-Path -LiteralPath $full
        $isDir = $false
        if ($exists) {
            try { $isDir = [bool](Get-Item -LiteralPath $full -Force).PSIsContainer } catch { }
        }

        $entries += [pscustomobject]@{ path = $full; rel = $rel; existed = $exists; dir = $isDir }

        # Only files are copied. A directory can be huge, and restoring one is
        # a different operation; the manifest still records that it existed.
        if ($exists -and -not $isDir) {
            try {
                $dest = Join-Path $dir $rel
                $parent = [System.IO.Path]::GetDirectoryName($dest)
                if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
                Copy-Item -LiteralPath $full -Destination $dest -Force -ErrorAction Stop
                $written = $true
            } catch { }
        }
    }

    if (-not $entries.Count) { return }
    try {
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $manifest = [pscustomobject]@{
            job   = [string]$Job.id
            step  = $step
            tool  = $Tool
            at    = (Get-Date).ToString('s')
            files = [object[]]$entries
        }
        ConvertTo-Json -InputObject $manifest -Depth 6 |
            Set-Content -LiteralPath (Join-Path $dir 'manifest.json') -Encoding utf8 -ErrorAction Stop
    } catch { }
}

function Get-Checkpoints {
    param($A, [string]$JobId)

    $root = Get-CheckpointRoot $A $JobId
    if (-not (Test-Path -LiteralPath $root)) { return @() }

    $out = @()
    foreach ($d in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
        $manifest = Join-Path $d.FullName 'manifest.json'
        if (-not (Test-Path -LiteralPath $manifest)) { continue }
        try {
            $m = Get-Content -LiteralPath $manifest -Raw -ErrorAction Stop | ConvertFrom-Json
            $out += [pscustomobject]@{
                step  = [int]$m.step
                tool  = [string]$m.tool
                at    = [string]$m.at
                files = @($m.files).Count
                dir   = $d.FullName
                manifest = $m
            }
        } catch { }
    }
    return ,([object[]]($out | Sort-Object step))
}

function Add-BridgeActivity {
    # One append-only record of every call that went to a second model or to the
    # bridge itself. The Settings card reads it, so "is it being used" is a list
    # of timestamped events rather than a claim.
    param(
        [string]$Kind,
        [string]$Model = '',
        [bool]$Ok = $true,
        [int]$Ms = 0,
        [string]$Verdict = '',
        [string]$Detail = '',
        [string]$Job = '',
        [int]$TokensIn = 0,
        [int]$TokensOut = 0
    )

    try {
        $dir = Join-Path $script:AppRoot 'jobs'
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $path = Join-Path $dir 'bridge-activity.json'

        $list = @()
        if (Test-Path -LiteralPath $path) {
            try { $list = @(Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json) } catch { $list = @() }
        }
        $list += [pscustomobject]@{
            at        = (Now-Unix)
            kind      = $Kind
            model     = $Model
            ok        = $Ok
            ms        = $Ms
            verdict   = $Verdict
            detail    = $Detail
            job       = $Job
            # Estimates (the bridge reports usage as zeros), so the monitor can
            # still say "this much text crossed the wire". Labelled est in the UI.
            tokensIn  = $TokensIn
            tokensOut = $TokensOut
        }
        if ($list.Count -gt 100) { $list = @($list | Select-Object -Last 100) }
        ConvertTo-Json -InputObject ([object[]]$list) -Depth 4 |
            Set-Content -LiteralPath $path -Encoding utf8 -ErrorAction Stop
    } catch { }
}

function Add-UiNotice {
    # A notification the page can toast. Kept in a small file rather than in
    # memory because the agent runs in another runspace and the stream reads from
    # yet another one; the file is the only thing they share.
    param(
        [string]$Title,
        [string]$Body = '',
        [string]$Kind = 'info',
        [switch]$Urgent
    )

    if (-not $Title -or -not $Title.Trim()) { return $false }
    try {
        $dir = Join-Path $script:AppRoot 'jobs'
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $path = Join-Path $dir 'notices.json'

        $list = @()
        if (Test-Path -LiteralPath $path) {
            try { $list = @(Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json) } catch { $list = @() }
        }
        $list += [pscustomobject]@{
            # Milliseconds, so two notices in the same second cannot share an id
            # and get deduplicated away by the page.
            id     = [double][DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
            at     = (Now-Unix)
            title  = [string]$Title
            body   = [string]$Body
            kind   = [string]$Kind
            # An urgent notice does not slide away after eight seconds and the
            # page raises a system notification even in a focused window.
            urgent = [bool]$Urgent
        }
        if ($list.Count -gt 50) { $list = @($list | Select-Object -Last 50) }
        ConvertTo-Json -InputObject ([object[]]$list) -Depth 4 |
            Set-Content -LiteralPath $path -Encoding utf8 -ErrorAction Stop
        return $true
    } catch {
        return $false
    }
}

function Invoke-UiNotify {
    # The agent's notification, not the page's. It writes the same file the
    # stream reads, so a run in the background can reach the operator.
    param($A, $Job, $ArgsObj)

    $title = ''
    if ($ArgsObj -and $ArgsObj.title) { $title = ([string]$ArgsObj.title).Trim() }
    if (-not $title) { return 'notify needs a title, e.g. {"title":"Tests passed","message":"22/22"}' }
    $body = ''
    if ($ArgsObj -and $ArgsObj.message) { $body = [string]$ArgsObj.message }
    $kind = 'info'
    if ($ArgsObj -and $ArgsObj.kind) { $kind = [string]$ArgsObj.kind }
    $urgent = $false
    if ($ArgsObj -and $null -ne $ArgsObj.urgent) { $urgent = [bool]$ArgsObj.urgent }

    # Quiet hours hold an unattended run's notification, but urgent is the
    # deliberate override - that is what the flag is for. A run the operator
    # started has no schedule name and is never held.
    if (-not $urgent) {
        try {
            if ($Job -and [string]$Job.schedule) {
                $hold = $true
                $v = Get-ConfigValue $A.Settings 'quiet.holdMessages'
                if ($null -ne $v) { $hold = [bool]$v }
                if ($hold -and (Test-CrewQuietHours $A.Settings)) {
                    return 'quiet hours - notification held; use urgent only for something that cannot wait until morning'
                }
            }
        } catch { }
    }

    $ok = Add-UiNotice -Title $title -Body $body -Kind $kind -Urgent:$urgent
    # A notify is also a line in the header ticker, so the operator sees it
    # without having the Chat tab open.
    try { if (Get-Command Add-MatrixItem -ErrorAction SilentlyContinue) { $null = Add-MatrixItem $A ($title + $(if ($body) { ': ' + $body } else { '' })) $kind -App 'agent' } } catch { }
    Write-ConsoleLine ('notice  ' + $(if ($urgent) { 'URGENT ' } else { '' }) + $title + $(if ($body) { '  -  ' + $body } else { '' }))

    # An urgent notice is the one that has to be heard. It speaks here rather
    # than through /api/speak because that endpoint is where quiet hours are
    # enforced; reaching Invoke-Speech directly *is* the bypass, and it is
    # deliberate. A normal notify stays silent - a toast is not worth talking
    # over an operator who asked for quiet.
    $spoke = ''
    if ($urgent) {
        try {
            $S = $null
            if ($A) { $S = $A.Settings }
            if (-not $S) {
                $spoke = 'speech is not wired to settings in this run'
            } elseif ($A.Speak -and -not $A.Speak.Enabled) {
                # Speech off is a deliberate choice, so an emergency does not
                # override it - but the agent must be told, or it will believe
                # the house was woken when it was not.
                $spoke = 'speech is off in settings (Voice tab)'
            } else {
                $said = 'Emergency. ' + $title.TrimEnd('.') + '.'
                if ($body) { $said += ' ' + $body }
                $spoke = [string](Invoke-Speech -S $S -Text $said)
            }
        } catch { $spoke = '' }
    }

    if ($ok) {
        $out = 'notification sent: ' + $title
        if ($urgent) {
            $out += ' (urgent)'
            $out += $(if ($spoke) { ' - spoken: ' + $spoke } else { ' - it could not be spoken; the toast still stands' })
        }
        return $out
    }
    return 'the notification could not be written to jobs\notices.json'
}

function Get-BridgeActivity {
    param([int]$Limit = 30)

    try {
        $path = Join-Path (Join-Path $script:AppRoot 'jobs') 'bridge-activity.json'
        if (-not (Test-Path -LiteralPath $path)) { return @() }
        $list = @(Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json)
        return @($list | Sort-Object { [double]$_.at } -Descending | Select-Object -First $Limit)
    } catch { return @() }
}

function Invoke-Rewind {
    # rewind {job?, step?} - restore the files to how they were *before* that
    # step. No step lists what is available; the newest checkpoint is the
    # default, which is what "undo that last edit" means.
    param($A, $Job, $ArgsObj)

    $jobId = [string]$ArgsObj.job
    if (-not $jobId -and $Job) { $jobId = [string]$Job.id }
    if (-not $jobId) { return 'job is required when there is no current run' }

    $list = Get-Checkpoints $A $jobId
    if (-not $list -or $list.Count -eq 0) {
        return "no checkpoints for $jobId - they are written before fs_write/fs_patch/fs_move/fs_delete, so a run with no file changes has none"
    }

    $stepArg = 0
    if ($ArgsObj -and $null -ne $ArgsObj.step) { $stepArg = [int]$ArgsObj.step }
    if ($stepArg -le 0) {
        $lines = foreach ($c in $list) { "  step $($c.step): $($c.tool) - $($c.files) file(s) at $($c.at)" }
        return ("checkpoints for ${jobId}:`n" + ($lines -join "`n") + "`n`npass step=<n> to restore the files as they were before that step")
    }

    $pick = @($list | Where-Object { $_.step -le $stepArg }) | Select-Object -Last 1
    if (-not $pick) { return "no checkpoint at or before step $stepArg for $jobId" }

    $restored = 0
    $removed = 0
    $failed = @()
    $fakeJob = [pscustomobject]@{ id = 'rewind' }

    foreach ($f in @($pick.manifest.files)) {
        $full = [string]$f.path
        if (-not $full) { continue }
        try {
            if (-not $f.existed) {
                # The run created this file; before the step it did not exist.
                if (Test-Path -LiteralPath $full) {
                    [void](Save-ToTrash $A $fakeJob $full -Move)
                    $removed++
                }
                continue
            }
            if ($f.dir) { continue }
            $snapshot = Join-Path (Join-Path (Get-CheckpointRoot $A $jobId) ('s' + $pick.step)) ([string]$f.rel)
            if (-not (Test-Path -LiteralPath $snapshot)) { continue }
            if (Test-Path -LiteralPath $full) { [void](Save-ToTrash $A $fakeJob $full) }
            $parent = [System.IO.Path]::GetDirectoryName($full)
            if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
            Copy-Item -LiteralPath $snapshot -Destination $full -Force -ErrorAction Stop
            $restored++
        } catch {
            $failed += ("{0}: {1}" -f ([string]$f.rel), $_.Exception.Message)
        }
    }

    $msg = "rewound ${jobId} to before step $($pick.step) ($($pick.tool)): $restored file(s) restored, $removed created file(s) removed"
    if ($failed.Count) { $msg += "; failed: " + ($failed -join '; ') }
    return $msg
}
