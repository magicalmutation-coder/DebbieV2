# agent\22-outcomes.ps1
#
# How an unattended run ended, written back to the routine that owns it.
#
# A routine is now one run that keeps going, so the run list shows a single row
# for it - which means the list cannot say "this has failed four times since
# breakfast". This is where that fact lives: status, a failure streak and the
# last error, on the routine's entry in routines-state.json (the same file the
# scheduler already reads for lastAt/jobId).

function Set-RoutineOutcome {
    param($A, $Job)

    $key = ''
    try { $key = ([string]$Job.schedule).Trim() } catch { }
    if (-not $key) { return }

    $root = ''
    try { $root = [string]$A.Root } catch { }
    if (-not $root) { return }
    $path = Join-Path $root 'routines-state.json'

    $doc = $null
    try {
        if (Test-Path -LiteralPath $path) {
            $raw = Get-Content -LiteralPath $path -Raw -ErrorAction Stop
            if ($raw -and $raw.Trim()) { $doc = $raw | ConvertFrom-Json }
        }
    } catch { $doc = $null }
    if (-not $doc) { $doc = [pscustomobject]@{} }

    $prev = $null
    try { if ($doc.PSObject.Properties[$key]) { $prev = $doc.PSObject.Properties[$key].Value } } catch { }

    $status = [string]$Job.status
    $ok = ($status -eq 'done')
    $streak = 0
    if (-not $ok) {
        try { $streak = [int]$prev.streak + 1 } catch { $streak = 1 }
    }
    $lastAt = 0.0
    try { if ($prev -and $prev.lastAt) { $lastAt = [double]$prev.lastAt } } catch { }
    if (-not $lastAt) { $lastAt = [double][DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }

    $entry = [pscustomobject]@{
        lastAt = $lastAt
        status = $status
        jobId  = [string]$Job.id
        ok     = $ok
        streak = $streak
        error  = ([string]$Job.error)
        ended  = [double]$Job.ended
    }

    try {
        $doc | Add-Member -NotePropertyName $key -NotePropertyValue $entry -Force
        $json = $doc | ConvertTo-Json -Depth 8
        $tmp = $path + '.tmp'
        [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $path -Force
    } catch {
        # A failure to record an outcome must never fail the run it describes.
    }
}
