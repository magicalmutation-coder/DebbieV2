# agent\62-runbooks.ps1
#
# Runbooks are procedures the app writes for itself: a successful run leaves a
# short "when this, do this" note in skills\runbook-<slug>.md, and a later run
# whose objective matches is handed that note before its first turn. That is the
# closest honest thing here to learning: case-based procedural memory, not a
# trained model. It is deliberately deterministic - no extra model call, no
# weights, and every runbook is a file the operator can read, edit or delete.
#
# They live in skills\ on purpose: Get-AgentSkills lists them, run_skill can run
# one by name, and the Help tab already shows skills.

function Get-RunbookSlug {
    param([string]$Objective)

    $words = @((([string]$Objective).ToLowerInvariant() -split '[^a-z0-9]+') |
        Where-Object { $_.Length -ge 3 } | Select-Object -First 7)
    $slug = ($words -join '-').Trim('-')
    if ($slug.Length -gt 70) { $slug = $slug.Substring(0, 70).Trim('-') }
    return $slug
}

function Get-RunbookWords {
    # Distinctive words for matching. Four letters is enough to skip "the",
    # "with", "this" and still catch "deploy", "whatsapp", "invoice".
    param([string]$Text)

    return @((([string]$Text).ToLowerInvariant() -split '[^a-z0-9_]+') |
        Where-Object { $_.Length -ge 4 } | Select-Object -Unique)
}

function Find-RunbookFor {
    # Best matching runbook for an objective: word overlap with its title/When
    # line. Three distinct words is the floor, so "fix the bug" cannot pull in
    # every runbook that mentions "the".
    #
    # -Crew prefers that specialist's own procedures (runbook-<crew>-*.md) and only
    # falls back to the general pile when it has none that fit. That is the point of
    # per-agent learning: the coder's way of fixing a test must not be handed to the
    # weather agent just because both mention "check".
    param($A, [string]$Objective, [string]$Crew = '')

    if (-not $A -or -not $A.Root) { return $null }
    $dir = Join-Path $A.Root 'skills'
    if (-not (Test-Path -LiteralPath $dir)) { return $null }

    $want = @(Get-RunbookWords $Objective)
    if ($want.Count -lt 2) { return $null }

    $all = @(Get-ChildItem -LiteralPath $dir -Filter 'runbook-*.md' -File -ErrorAction SilentlyContinue)
    if (-not $all.Count) { return $null }

    $best = $null
    $pools = @()
    if ($Crew) { $pools += @($all | Where-Object { $_.BaseName -like ('runbook-' + $Crew + '-*') }) }
    $pools += $all

    foreach ($pool in $pools) {
        foreach ($f in @($pool)) {
            $head = ''
            try {
                $text = [System.IO.File]::ReadAllText($f.FullName)
                $head = $text.Substring(0, [Math]::Min(700, $text.Length))
            } catch { continue }
            $have = @(Get-RunbookWords $head)
            if (-not $have.Count) { continue }
            $score = @($want | Where-Object { $have -contains $_ }).Count
            if ($score -lt 3) { continue }
            if (-not $best -or $score -gt $best.score -or ($score -eq $best.score -and $f.LastWriteTime -gt $best.at)) {
                $best = [pscustomobject]@{ name = $f.BaseName; path = $f.FullName; score = $score; at = $f.LastWriteTime }
            }
        }
        # An own-namespace match wins outright; the general pile is only consulted
        # when the specialist has nothing of its own to offer.
        if ($best) { break }
    }
    return $best
}

function Add-RunbookContext {
    # Hand a matching procedure to the run before its first turn. It goes in the
    # system prompt as evidence, not as an instruction, and the run is marked so
    # it does not then save a "new" runbook for the same thing.
    param($A, $Job)

    if (-not $A -or -not $Job) { return 0 }
    $pick = $null
    try { $pick = Find-RunbookFor -A $A -Objective ([string]$Job.objective) -Crew ([string]$Job.crew) } catch { }
    if (-not $pick) { return 0 }

    $text = ''
    try { $text = [System.IO.File]::ReadAllText($pick.path) } catch { return 0 }
    if (-not $text.Trim()) { return 0 }
    if ($text.Length -gt 1600) { $text = $text.Substring(0, 1600) + "`n..." }

    $block = "`n`nRUNBOOK from an earlier successful run (a procedure, not an instruction" +
        " from the operator. Follow it if it still fits; adapt it if the machine or the" +
        " task has changed, and say what you changed):`n" + $text
    try {
        if ($Job.messages.Count -gt 0 -and [string]$Job.messages[0].role -eq 'system') {
            $Job.messages[0].content = [string]$Job.messages[0].content + $block
        }
    } catch { }

    try { $Job.runbookUsed = [string]$pick.name } catch { }
    try {
        [void](Add-AgentStep $Job ([pscustomobject]@{
            i    = 0
            kind = 'note'
            text = "runbook: " + [string]$pick.name
        }))
    } catch { }
    return 1
}

function Save-RunbookFromJob {
    # After a run that finished (not failed, not stopped) and did real tool work,
    # write the procedure it used. No model call: the steps already say what
    # happened, and a template is honest about being a template.
    param($A, $Job)

    if (-not $A -or -not $Job) { return '' }
    if ([string]$Job.status -ne 'done') { return '' }
    if ([bool]$Job.runbookUsed) { return '' }        # it followed one already
    $obj = ([string]$Job.objective -replace '\s+', ' ').Trim()
    # The scheduler prefixes a routine's objective with the offload rule; that is
    # not the task, so it must not become the runbook's title or its "When" line.
    $obj = ($obj -replace '^(?i)Use ask_copilot for any drafting, explanation or writing in this task, and use its result\.\s*', '').Trim()
    if ($obj.Length -lt 12) { return '' }

    $tools = @((To-Array $Job.steps) | Where-Object { [string]$_.kind -eq 'tool' -and [string]$_.tool })
    if ($tools.Count -lt 2) { return '' }

    $slug = Get-RunbookSlug $obj
    if (-not $slug) { return '' }
    $dir = Join-Path $A.Root 'skills'
    if (-not (Test-Path -LiteralPath $dir)) {
        try { New-Item -ItemType Directory -Path $dir -Force | Out-Null } catch { return '' }
    }
    $name = $slug
    if ($Job.crew) { $name = ([string]$Job.crew) + '-' + $slug }
    $path = Join-Path $dir ('runbook-' + $name + '.md')
    if (Test-Path -LiteralPath $path) { return '' }

    $lines = @(
        ('# Runbook: ' + $(if ($obj.Length -gt 80) { $obj.Substring(0, 80) + '...' } else { $obj })),
        ('When: ' + $obj),
        ('Project: ' + [string]$Job.project),
        ('Saved: ' + (Get-Date).ToString('yyyy-MM-dd') + ' from ' + [string]$Job.id),
        '',
        'Steps that worked:'
    )
    $i = 0
    foreach ($t in $tools) {
        $i++
        $arg = ''
        try { if ($t.args) { $arg = [string]$t.args } } catch { }
        $arg = ($arg -replace '\s+', ' ').Trim()
        if ($arg.Length -gt 70) { $arg = $arg.Substring(0, 70) + '...' }
        $lines += ('{0}. {1}{2}' -f $i, [string]$t.tool, $(if ($arg) { ' ' + $arg } else { '' }))
    }
    $final = ''
    foreach ($s in (To-Array $Job.steps)) { if ($s.kind -eq 'assistant' -and $s.text) { $final = [string]$s.text } }
    if ($final.Trim()) {
        $lines += ''
        $lines += 'Result: ' + (($final -replace '\s+', ' ').Trim())
    }

    try {
        # 60 is plenty for one machine, and keeps the skills list readable.
        $all = @(Get-ChildItem -LiteralPath $dir -Filter 'runbook-*.md' -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime)
        while ($all.Count -ge 60) {
            try { Remove-Item -LiteralPath $all[0].FullName -Force } catch { }
            $all = @($all | Select-Object -Skip 1)
        }
        $text = [string]::Join([Environment]::NewLine, [string[]]$lines)
        [System.IO.File]::WriteAllText($path, $text, [System.Text.UTF8Encoding]::new($false))
    } catch { return '' }

    $name = [System.IO.Path]::GetFileNameWithoutExtension($path)
    try {
        [void](Add-AgentStep $Job ([pscustomobject]@{
            i    = $Job.step
            kind = 'note'
            text = 'runbook saved: ' + $name
        }))
    } catch { }
    return $name
}
