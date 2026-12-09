# agent\40-fs.ps1
#
# Path safety, trash, and the fs_* executors.
#
# Dot-sourced into agent-core.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

# --------------------------------------------------------------------------
# executors
# --------------------------------------------------------------------------

function Test-AgentWriteAllowed {
    # The agent may edit the app's own files (its source, docs, config) but must
    # not grow new ones outside the workspace. This exists because a run wrote
    # D:\ocg\poweragent\screenshots\FireworksApplet.java - allowed by the old
    # jail, which treats the whole app folder as writable, and wrong: output
    # belongs in workspace\ unless the operator opts in.
    #
    #   inside workspace        -> always allowed
    #   existing file elsewhere -> allowed (that is self-editing)
    #   new path elsewhere      -> only with agent.writeOutsideWorkspace
    # -Base is the run's own folder (the job workDir). A path inside it is as
    # legitimate as one inside the workspace: that is how a project pointed at a
    # folder elsewhere on disk can be written to.
    param($A, [string]$FullPath, [string]$Base = '')

    if (-not $A) { return $true }
    $sep = [System.IO.Path]::DirectorySeparatorChar
    $full = [System.IO.Path]::GetFullPath($FullPath).TrimEnd([char[]]@('\', '/'))
    $roots = @($A.Workspace)
    if ($Base) { $roots += $Base }
    foreach ($r in $roots) {
        if (-not $r) { continue }
        $ws = [System.IO.Path]::GetFullPath($r).TrimEnd([char[]]@('\', '/'))
        if ($full.Equals($ws, [StringComparison]::OrdinalIgnoreCase) -or
            $full.StartsWith($ws + $sep, [StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }

    $allow = $false
    try { $allow = [bool](Get-ConfigValue $A.Settings 'agent.writeOutsideWorkspace') } catch { }
    if ($allow) { return $true }

    # Editing something that is already there is the documented self-edit path.
    if (Test-Path -LiteralPath $full) { return $true }
    return $false
}

function New-AgentWriteRefusal {
    param($A, [string]$Path)

    $rel = $Path
    try { $rel = Get-AgentRelPath $A $Path } catch { }
    return ("refusing to create $rel outside the workspace. Put new files under workspace\ " +
            "(a relative path does that already). Editing the app's existing files is still allowed; " +
            "creating new ones there needs Settings > Agent defaults > Allow writes outside workspace.")
}

function New-AgentNotFound {
    # "not found" plus enough context for a small model to correct itself: the
    # path it actually resolved to, and what is in that folder. Without this the
    # reply was "relative paths start in workspace" even for an absolute path,
    # which tells the model nothing and lets it guess again.
    param($A, [string]$RawPath, [string]$Base = '')

    try {
        $rooted = [System.IO.Path]::IsPathRooted($RawPath)
        $baseDir = $(if ($Base) { $Base } else { $A.Workspace })
        $candidate = $(if ($rooted) { [System.IO.Path]::GetFullPath($RawPath) } else { [System.IO.Path]::GetFullPath((Join-Path $baseDir $RawPath)) })

        $hint = ''
        $parent = [System.IO.Path]::GetDirectoryName($candidate)
        if ($parent -and (Test-Path -LiteralPath $parent -PathType Container)) {
            $names = @(Get-ChildItem -LiteralPath $parent -Force -ErrorAction SilentlyContinue |
                Select-Object -First 8 | ForEach-Object { $_.Name })
            if ($names.Count) { $hint = " '$parent' contains: " + ($names -join ', ') }
            else { $hint = " '$parent' is empty" }
        } elseif ($parent) {
            $hint = " '$parent' does not exist either"
        }

        if ($rooted) {
            if ($hint -and -not $hint.EndsWith('.')) { $hint += '.' }
            return ("not found: $RawPath - that absolute path does not exist. " + $hint +
                    " Do not guess a path: read the folder with fs_list first, or write a new file under the workspace.")
        }
        return ("not found: $RawPath (resolved to $candidate)." + $hint +
                " Relative paths start in the workspace" + $(if ($Base) { " (this run: $Base)" } else { '' }) +
                "; use ..\ only for the app's own source.")
    } catch {
        return "not found: $RawPath"
    }
}

function Resolve-AgentPath {
    # Relative paths resolve against the workspace. An absolute path, or one
    # using ..\, may reach anywhere inside the poweragent folder or inside the
    # workspace folder - which is how the agent reads and edits its own source,
    # config and docs. Nothing else on the machine is reachable.
    #
    # Two roots because the workspace can be moved to another drive from the
    # Settings tab, while the app folder must always stay reachable: that is
    # where the agent's own code and settings live.
    #
    # -FallbackToRoot is for lookups of things that must already exist: after a
    # model lists '..' it naturally writes 'docs\REFERENCE.md', meaning the app
    # folder, not workspace. Destinations (writes, mkdir) never use it.
    # -Base is the folder relative paths resolve against. It is the job's own
    # working directory when the run has a project (workspace\<project>), and
    # the workspace root otherwise.
    param($A, [string]$Path, [switch]$FallbackToRoot, [string]$Base)

    $p = $Path
    if (-not $p) { $p = '.' }
    # Normalise to THIS platform's separator. This used to force '\', which on Linux
    # left a backslash inside the path; the root check then never matched and every
    # write was refused as "outside the app folder" even when it was plainly inside.
    $sep = [System.IO.Path]::DirectorySeparatorChar
    $p = $p.Replace('\', $sep).Replace('/', $sep)

    $baseDir = $A.Workspace
    if ($Base) { $baseDir = $Base }

    if ([System.IO.Path]::IsPathRooted($p)) {
        $full = [System.IO.Path]::GetFullPath($p)
    } else {
        $full = [System.IO.Path]::GetFullPath((Join-Path $baseDir $p))
        if ($FallbackToRoot -and -not (Test-Path -LiteralPath $full)) {
            $candidate = [System.IO.Path]::GetFullPath((Join-Path $A.Root $p))
            if (Test-Path -LiteralPath $candidate) { $full = $candidate }
        }
    }

    foreach ($rootPath in @($A.Root, $A.Workspace, $baseDir)) {
        if (-not $rootPath) { continue }
        $root = [System.IO.Path]::GetFullPath($rootPath).TrimEnd([char[]]@('\', '/'))
        if ($full.Equals($root, [StringComparison]::OrdinalIgnoreCase) -or
            $full.StartsWith($root + $sep, [StringComparison]::OrdinalIgnoreCase)) {
            return $full
        }
    }
    throw "path is outside the app folder and the workspace: $Path"
}

function Get-AgentRelPath {
    param($A, [string]$FullPath)

    $root = [System.IO.Path]::GetFullPath($A.Root).TrimEnd([char[]]@('\', '/')) + [System.IO.Path]::DirectorySeparatorChar
    $full = [System.IO.Path]::GetFullPath($FullPath)
    if ($full.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
        return $full.Substring($root.Length)
    }
    return [System.IO.Path]::GetFileName($full)
}

function Get-TrashRoot {
    param($A)
    Join-Path $A.Workspace '.trash'
}

function Save-ToTrash {
    # Deletes move here; overwrites copy here first. Same volume, so it is a
    # rename rather than a copy for deletes.
    #
    # How much is kept is a setting:
    #   all     - overwrites and deletes (the default; undo for everything)
    #   deletes - only deletes; an overwrite keeps nothing (saves space when the
    #             files are in git, where history is already kept)
    #   off     - nothing; a delete is permanent
    param($A, $Job, [string]$FullPath, [switch]$Move)

    $mode = 'all'
    try { $mode = [string](Get-ConfigValue $A.Settings 'agent.trashMode') } catch { }
    if ($mode -eq 'off') { return '' }
    if ($mode -eq 'deletes' -and -not $Move) { return '' }

    $rel = Get-AgentRelPath $A $FullPath
    $dest = Join-Path (Join-Path (Get-TrashRoot $A) $Job.id) $rel
    $parent = [System.IO.Path]::GetDirectoryName($dest)
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }

    $final = $dest
    $n = 1
    while (Test-Path -LiteralPath $final) {
        $final = "$dest.$n"
        $n++
    }

    if ($Move) { Move-Item -LiteralPath $FullPath -Destination $final -Force }
    else { Copy-Item -LiteralPath $FullPath -Destination $final -Force -Recurse }

    return $final
}

function Get-TrashEntries {
    # Structured view of the trash, for the API and the Library tab. The tool
    # (Invoke-TrashList) keeps its text form: a model reads lines, the UI reads
    # objects.
    param($A, [int]$Limit = 200)

    $root = Get-TrashRoot $A
    if (-not (Test-Path -LiteralPath $root)) { return ,([object[]]@()) }

    $items = @(Get-ChildItem -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue |
        Where-Object { [System.IO.Path]::GetDirectoryName($_.FullName) -ne $root } |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First $Limit)

    $out = @()
    foreach ($i in $items) {
        $out += [pscustomobject]@{
            rel   = $i.FullName.Substring($root.Length).TrimStart('\')
            bytes = $(if ($i.PSIsContainer) { 0 } else { [int64]$i.Length })
            dir   = [bool]$i.PSIsContainer
            at    = ([DateTimeOffset]$i.LastWriteTime).ToUnixTimeSeconds()
        }
    }
    return ,([object[]]$out)
}

function Invoke-TrashList {
    param($A, $ArgsObj)

    $root = Get-TrashRoot $A
    if (-not (Test-Path -LiteralPath $root)) { return 'trash is empty' }

    $items = @(Get-ChildItem -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue |
        Where-Object { [System.IO.Path]::GetDirectoryName($_.FullName) -ne $root } |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 50)

    if (-not $items) { return 'trash is empty' }

    $lines = @()
    foreach ($i in $items) {
        $rel = $i.FullName.Substring($root.Length).TrimStart('\')
        $size = if ($i.PSIsContainer) { '-' } else { "$([math]::Round($i.Length / 1KB, 1)) KB" }
        $lines += ("{0}  {1}  {2}" -f $i.LastWriteTime.ToString('MM-dd HH:mm'), $size, $rel)
    }
    $lines += ''
    $lines += 'restore with: path = the part after the job id, e.g. notes/draft.md'
    return (Clip-Text ($lines -join "`n"))
}

function Invoke-TrashRestore {
    param($A, $ArgsObj)

    $wanted = [string]$ArgsObj.path
    $newest = $false
    if ($null -ne $ArgsObj.newest) { $newest = [bool]$ArgsObj.newest }
    if (-not $wanted -and -not $newest) { return 'path is required - use trash_list to see what is recoverable' }
    $wantedRel = ($wanted -replace '/', '\').TrimStart('\')

    $root = Get-TrashRoot $A
    if (-not (Test-Path -LiteralPath $root)) { return 'trash is empty' }

    # Entries are .trash\<job>\<path relative to the install folder>[.n]; match on
    # the original path.
    $candidates = @()
    foreach ($jobDir in @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue)) {
        foreach ($item in @(Get-ChildItem -LiteralPath $jobDir.FullName -Recurse -Force -ErrorAction SilentlyContinue)) {
            $rel = $item.FullName.Substring($jobDir.FullName.Length).TrimStart('\')
            $base = $rel -replace '\.[0-9]+$', ''
            if ($newest -or $base -eq $wantedRel -or $rel -eq $wantedRel -or
                $base -eq ('workspace\' + $wantedRel)) {
                $candidates += [pscustomobject]@{ item = $item; job = $jobDir.Name; rel = $base; at = $item.LastWriteTime }
            }
        }
    }

    if (-not $candidates) { return "nothing in the trash matches '$wanted'" }

    $pick = $candidates | Sort-Object at -Descending | Select-Object -First 1

    # Trash paths are relative to the install folder, not to the workspace.
    $installRoot = [System.IO.Path]::GetFullPath($A.Root).TrimEnd('\')
    $dest = [System.IO.Path]::GetFullPath((Join-Path $installRoot $pick.rel))
    if (-not $dest.StartsWith($installRoot + '\', [StringComparison]::OrdinalIgnoreCase)) {
        return 'that trash entry resolves outside the poweragent folder'
    }
    if (Test-Path -LiteralPath $dest) { return "something already exists at $($pick.rel); move it away first" }

    $parent = [System.IO.Path]::GetDirectoryName($dest)
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }

    Move-Item -LiteralPath $pick.item.FullName -Destination $dest -Force
    return "restored $($pick.rel) from $($pick.job)"
}

function Invoke-FsList {
    param($A, $ArgsObj)
    $base = $(if ($Job -and $Job.workDir) { [string]$Job.workDir } else { '' })
    $path = Resolve-AgentPath $A ([string]$ArgsObj.path) -Base $base -FallbackToRoot
    if (-not (Test-Path -LiteralPath $path)) { return (New-AgentNotFound $A ([string]$ArgsObj.path) $base) }
    $items = Get-ChildItem -LiteralPath $path -Force -ErrorAction Stop | Sort-Object { -not $_.PSIsContainer }, Name
    if (-not $items) { return '(empty)' }
    $lines = @()
    foreach ($i in $items) {
        $size = ''
        if (-not $i.PSIsContainer) { $size = '  ' + $i.Length + ' B' }
        $kind = $(if ($i.PSIsContainer) { 'dir ' } else { 'file' })
        $lines += ('{0} {1}{2}' -f $kind, $i.Name, $size)
    }
    return (Clip-Text ($lines -join "`n"))
}

function Invoke-FsRead {
    param($A, $ArgsObj)
    $base = $(if ($Job -and $Job.workDir) { [string]$Job.workDir } else { '' })
    $path = Resolve-AgentPath $A ([string]$ArgsObj.path) -Base $base -FallbackToRoot
    if (-not (Test-Path -LiteralPath $path)) {
        return (New-AgentNotFound $A ([string]$ArgsObj.path) $base)
    }
    $item = Get-Item -LiteralPath $path
    if ($item.PSIsContainer) { return "that is a directory: $($ArgsObj.path)" }
    $cap = 65536
    if ($ArgsObj.max_bytes) { $cap = [math]::Min(262144, [math]::Max(256, [int]$ArgsObj.max_bytes)) }

    $bytes = [System.IO.File]::ReadAllBytes($path)
    $take = [math]::Min($cap, $bytes.Length)
    # cheap binary sniff: a NUL in the first 4 KB means this is not text
    $probe = [math]::Min(4096, $bytes.Length)
    for ($i = 0; $i -lt $probe; $i++) {
        if ($bytes[$i] -eq 0) { return "binary file ($($bytes.Length) bytes), not shown: $($ArgsObj.path)" }
    }
    $text = [System.Text.Encoding]::UTF8.GetString($bytes, 0, $take)
    if ($take -lt $bytes.Length) {
        $text += "`n... [truncated at $take of $($bytes.Length) bytes]"
    }
    return (Clip-Text $text)
}

function Invoke-FsWrite {
    param($A, $Job, $ArgsObj)
    $base = $(if ($Job -and $Job.workDir) { [string]$Job.workDir } else { '' })
    $path = Resolve-AgentPath $A ([string]$ArgsObj.path) -Base $base

    if ($path -eq [System.IO.Path]::GetFullPath((Join-Path $A.JobsDir 'audit.log'))) {
        return 'the audit log is append-only; write somewhere else'
    }
    if (-not (Test-AgentWriteAllowed $A $path $base)) { return (New-AgentWriteRefusal $A $path) }

    $dir = [System.IO.Path]::GetDirectoryName($path)
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $content = [string]$ArgsObj.content

    # Keep the previous version: overwriting is otherwise unrecoverable.
    $note = ''
    try { $Job.lastBefore = '' } catch { }
    if (Test-Path -LiteralPath $path) {
        $item = Get-Item -LiteralPath $path -Force
        if (-not $item.PSIsContainer) {
            try {
                $old = [System.IO.File]::ReadAllText($path)
                if ($old.Length -gt 4000) { $old = $old.Substring(0, 4000) }
                try { $Job.lastBefore = $old } catch { }
            } catch { }
            try {
                $saved = Save-ToTrash $A $Job $path
                $note = " (previous version kept in $((Get-AgentRelPath $A $saved)))"
            } catch { }
        }
    }

    [System.IO.File]::WriteAllText($path, $content, (New-Object System.Text.UTF8Encoding($false)))
    return "wrote $($content.Length) chars to $($ArgsObj.path)$note" + (Get-FileSyntaxNote $path)
}

function Get-FileSyntaxNote {
    # After writing a PowerShell file, parse it. A model that has just broken a
    # .psm1 should hear about it in the tool result, not at the next restart.
    param([string]$Path)

    if ($Path -notmatch '\.(ps1|psm1)$') { return '' }
    try {
        $errors = $null
        [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$errors) | Out-Null
        if (-not $errors -or $errors.Count -eq 0) { return ' - syntax ok' }
        $lines = @()
        foreach ($e in ($errors | Select-Object -First 6)) {
            $lines += ('{0,5}: {1}' -f $e.Extent.StartLineNumber, $e.Message)
        }
        return ("`nSYNTAX ERRORS in the file you just wrote - fix these before anything else:`n" + ($lines -join "`n"))
    } catch {
        return ''
    }
}

function Find-TextOccurrence {
    # Every start index of a literal needle. Ordinal: a patch is exact text, not
    # a culture-aware comparison.
    param([string]$Text, [string]$Needle)

    $hits = @()
    if (-not $Needle) { return ,([object[]]$hits) }
    $i = 0
    while ($i -lt $Text.Length) {
        $i = $Text.IndexOf($Needle, $i, [StringComparison]::Ordinal)
        if ($i -lt 0) { break }
        $hits += $i
        $i += $Needle.Length
    }
    return ,([object[]]$hits)
}

function Get-LineNumberAt {
    param([string]$Text, [int]$Index)

    if ($Index -le 0) { return 1 }
    $slice = $Text.Substring(0, [Math]::Min($Index, $Text.Length))
    return ($slice.Split("`n").Count)
}

function Get-PatchHint {
    # Why a SEARCH block did not match, said in a way the model can act on:
    # whitespace mismatch, or the nearest lines with line numbers.
    param([string]$Text, [string]$Search)

    $fileLines = @($Text -split "`n")
    $searchLines = @($Search -split "`n")

    # (a) matches if trailing whitespace is ignored: by far the commonest miss.
    $trimmedFile = (@($fileLines | ForEach-Object { $_.TrimEnd() }) -join "`n")
    $trimmedSearch = (@($searchLines | ForEach-Object { $_.TrimEnd() }) -join "`n")
    if ($trimmedSearch -and $trimmedFile.Contains($trimmedSearch)) {
        $at = $trimmedFile.IndexOf($trimmedSearch, [StringComparison]::Ordinal)
        $lineNo = Get-LineNumberAt $trimmedFile $at
        return "It does match at line $lineNo once trailing whitespace is ignored. Copy the file's exact text, including indentation."
    }

    # (b) show where the first distinctive line of the search block appears.
    $probe = ''
    foreach ($l in $searchLines) { if ($l.Trim()) { $probe = $l.Trim(); break } }
    if (-not $probe) { return 'The search block is only whitespace.' }

    $cands = @()
    for ($i = 0; $i -lt $fileLines.Count; $i++) {
        if ($fileLines[$i].Trim() -eq $probe) { $cands += $i; if ($cands.Count -ge 3) { break } }
    }
    if (-not $cands.Count) {
        for ($i = 0; $i -lt $fileLines.Count; $i++) {
            if ($fileLines[$i].IndexOf($probe, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $cands += $i; if ($cands.Count -ge 3) { break } }
        }
    }
    if (-not $cands.Count) {
        $short = $probe.Substring(0, [Math]::Min(90, $probe.Length))
        return "Nothing in the file resembles the first line of your search block ('$short'). Read the file again with fs_read; do not guess."
    }

    $sb = @()
    foreach ($c in $cands) {
        $from = [Math]::Max(0, $c - 2)
        $to = [Math]::Min($fileLines.Count - 1, $c + 3)
        $sb += "closest text, around line $($c + 1):"
        for ($j = $from; $j -le $to; $j++) {
            $sb += ('{0,5}| {1}' -f ($j + 1), $fileLines[$j])
        }
        $sb += ''
    }
    return ("The search block does not appear as written. " + ($sb -join "`n"))
}

function Invoke-FsPatch {
    # Edit by SEARCH/REPLACE instead of rewriting the whole file.
    #
    # Why this exists: a 12B model asked to rewrite a 400-line file loses lines,
    # forgets imports and reflows code it was not asked to touch. A patch has a
    # small blast radius and an honest failure: either the search block matches
    # exactly once, or nothing is written and the model is told why.
    #
    # The rules, and they are not negotiable:
    #   1. the search block must be non-empty
    #   2. it must appear exactly once - zero means "show me where", more than
    #      one means "give me more context"
    #   3. it must match the file's bytes (line endings normalised, whitespace
    #      not) - a near miss reports the closest lines
    #   4. the failure explains itself, because the model only gets one retry
    param($A, $Job, $ArgsObj)

    $base = $(if ($Job -and $Job.workDir) { [string]$Job.workDir } else { '' })
    $path = Resolve-AgentPath $A ([string]$ArgsObj.path) -Base $base -FallbackToRoot
    if (-not (Test-Path -LiteralPath $path)) {
        return "no such file: $($ArgsObj.path) - use fs_write to create it, fs_patch only edits what exists"
    }
    if (Test-Path -LiteralPath $path -PathType Container) { return "that is a folder: $($ArgsObj.path)" }

    $bytes = [System.IO.File]::ReadAllBytes($path)
    $probe = [Math]::Min(4096, $bytes.Length)
    for ($i = 0; $i -lt $probe; $i++) { if ($bytes[$i] -eq 0) { return "binary file, not patched: $($ArgsObj.path)" } }
    $original = [System.Text.Encoding]::UTF8.GetString($bytes)
    $usesCrlf = $original.Contains("`r`n")

    # Work in LF internally; a file's line endings are a property of the file,
    # not of the model's message, and mixing them breaks the next patch.
    $text = $original -replace "`r`n", "`n"

    $edits = @()
    if ($ArgsObj.edits) {
        foreach ($e in (To-Array $ArgsObj.edits)) { if ($e) { $edits += $e } }
    } elseif ($null -ne $ArgsObj.search) {
        $edits += [pscustomobject]@{ search = [string]$ArgsObj.search; replace = [string]$ArgsObj.replace }
    }
    if ($edits.Count -eq 0) { return 'nothing to patch: pass search and replace, or an edits array' }
    if ($edits.Count -gt 20) { return 'too many edits in one call (max 20) - split them so a failure is easier to see' }

    $applied = 0
    $n = 0
    foreach ($e in $edits) {
        $n++
        $search = ([string]$e.search) -replace "`r`n", "`n"
        $replace = ([string]$e.replace) -replace "`r`n", "`n"
        if (-not $search.Trim()) { return "edit #$n has an empty search block - name the lines to replace" }
        # -ceq, not -eq: PowerShell's -eq is case-insensitive, so "two" vs "TWO"
        # would look like a no-op and reject a legitimate edit.
        if ($search -ceq $replace) { return "edit #${n}: search and replace are identical" }

        $hits = Find-TextOccurrence $text $search
        if ($hits.Count -eq 0) { return ("edit #$n did not match. " + (Get-PatchHint $text $search)) }
        if ($hits.Count -gt 1) {
            $where = (@($hits | Select-Object -First 8 | ForEach-Object { 'line ' + (Get-LineNumberAt $text $_) }) -join ', ')
            return ("edit #$n matches $($hits.Count) places ($where). Include more surrounding lines so it is unique.")
        }
        $text = $text.Substring(0, $hits[0]) + $replace + $text.Substring($hits[0] + $search.Length)
        $applied++
    }

    if ($text -ceq ($original -replace "`r`n", "`n")) { return 'the patch changed nothing' }

    # Previous version to the trash first, same as fs_write: a patch is still a
    # destructive act on a file.
    try {
        $old = $original
        if ($old.Length -gt 4000) { $old = $old.Substring(0, 4000) }
        if ($Job) { try { $Job.lastBefore = $old } catch { } }
        $saved = Save-ToTrash $A $Job $path
    } catch { $saved = '' }

    $out = $text
    if ($usesCrlf) { $out = $text -replace "`n", "`r`n" }
    [System.IO.File]::WriteAllText($path, $out, (New-Object System.Text.UTF8Encoding($false)))

    $oldCount = @($original -split "`r?`n").Count
    $newCount = @($out -split "`r?`n").Count
    $delta = $newCount - $oldCount
    $deltaText = $(if ($delta -ge 0) { "+$delta" } else { "$delta" })
    $note = $(if ($saved) { ' (previous version kept in ' + (Get-AgentRelPath $A $saved) + ')' } else { '' })
    return ("patched {0}: {1} edit(s), {2} -> {3} lines ({4}){5}{6}" -f
        (Get-AgentRelPath $A $path), $applied, $oldCount, $newCount, $deltaText, $note, (Get-FileSyntaxNote $path))
}

function Invoke-FsMkdir {
    param($A, $ArgsObj)
    $base = $(if ($Job -and $Job.workDir) { [string]$Job.workDir } else { '' })
    $path = Resolve-AgentPath $A ([string]$ArgsObj.path) -Base $base
    if (-not (Test-AgentWriteAllowed $A $path $base)) { return (New-AgentWriteRefusal $A $path) }
    if (Test-Path -LiteralPath $path) {
        $existing = Get-Item -LiteralPath $path -Force
        if ($existing.PSIsContainer) { return "already exists: $($ArgsObj.path)" }
        return "a file already exists at $($ArgsObj.path)"
    }
    New-Item -ItemType Directory -Path $path -Force | Out-Null
    return "created directory $($ArgsObj.path)"
}

function Invoke-FsMove {
    param($A, $ArgsObj, $Job = $null)

    $base = $(if ($Job -and $Job.workDir) { [string]$Job.workDir } else { '' })
    $from = Resolve-AgentPath $A ([string]$ArgsObj.path) -FallbackToRoot -Base $base
    $to = Resolve-AgentPath $A ([string]$ArgsObj.to) -Base $base
    if (-not (Test-AgentWriteAllowed $A $to $base)) { return (New-AgentWriteRefusal $A $to) }
    $root = [System.IO.Path]::GetFullPath($A.Workspace).TrimEnd('\')

    if ($from.TrimEnd('\') -eq $root) { return 'refusing to move the workspace root' }
    if (-not (Test-Path -LiteralPath $from)) { return "not found: $($ArgsObj.path)" }
    if (Test-Path -LiteralPath $to) { return "destination already exists: $($ArgsObj.to)" }
    if ($to.StartsWith($from + '\', [StringComparison]::OrdinalIgnoreCase)) {
        return 'cannot move a directory inside itself'
    }

    $parent = [System.IO.Path]::GetDirectoryName($to)
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }

    Move-Item -LiteralPath $from -Destination $to -ErrorAction Stop
    return "moved $($ArgsObj.path) -> $($ArgsObj.to)"
}

function Invoke-FsDelete {
    param($A, $Job, $ArgsObj)

    $base = $(if ($Job -and $Job.workDir) { [string]$Job.workDir } else { '' })
    $path = Resolve-AgentPath $A ([string]$ArgsObj.path) -Base $base -FallbackToRoot
    $installRoot = [System.IO.Path]::GetFullPath($A.Root).TrimEnd('\')
    $wsRoot = [System.IO.Path]::GetFullPath($A.Workspace).TrimEnd('\')
    $trashRoot = [System.IO.Path]::GetFullPath((Get-TrashRoot $A)).TrimEnd('\')
    $auditLog = [System.IO.Path]::GetFullPath((Join-Path $A.JobsDir 'audit.log'))

    if ($path.TrimEnd('\') -eq $installRoot -or $path.TrimEnd('\') -eq $wsRoot) {
        return 'refusing to delete a root folder'
    }
    if ($path -eq $auditLog) { return 'the audit log is append-only; it cannot be deleted' }
    if ($path.TrimEnd('\') -eq $trashRoot -or
        $path.StartsWith($trashRoot + '\', [StringComparison]::OrdinalIgnoreCase)) {
        return 'the trash is managed by trash_list and trash_restore; it cannot be deleted directly'
    }
    if (-not (Test-Path -LiteralPath $path)) { return "not found: $($ArgsObj.path)" }

    $item = Get-Item -LiteralPath $path -Force
    $recursive = $false
    if ($null -ne $ArgsObj.recursive) { $recursive = [bool]$ArgsObj.recursive }

    if ($item.PSIsContainer) {
        $kids = @(Get-ChildItem -LiteralPath $path -Force -ErrorAction SilentlyContinue)
        if ($kids.Count -gt 0 -and -not $recursive) {
            return "directory is not empty ($($kids.Count) item(s)); pass recursive=true to delete it and its contents"
        }
        $saved = Save-ToTrash $A $Job $path -Move
        if (-not $saved) { return "deleted directory $($ArgsObj.path) ($($kids.Count) item(s)) permanently (trash is off in settings)" }
        return "moved directory $($ArgsObj.path) to $((Get-AgentRelPath $A $saved)) ($($kids.Count) item(s)) - recoverable with trash_restore"
    }

    $size = $item.Length
    $saved = Save-ToTrash $A $Job $path -Move
    if (-not $saved) { return "deleted file $($ArgsObj.path) permanently (trash is off in settings)" }
    return "moved file $($ArgsObj.path) to $((Get-AgentRelPath $A $saved)) ($size bytes) - recoverable with trash_restore"
}

