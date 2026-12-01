# modules\coder\coder.psm1
#
# The coding loop, in three tools. The heavy lifting lives in
# /usr/local/bin/code-tools.py (stdlib Python) so it is testable outside
# PowerShell and behaves the same on a NAS; this module is the tool surface.
#
#   code_search  read-only, allow
#   repo_map     read-only, allow
#   apply_patch  writes, ask, context-validated, all-or-nothing
#
# Every call is bounded by the helper (max hits/files, 2 MB file cap, 10 s
# subprocess timeouts). A failed patch writes nothing.

$script:AppRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$script:Helper = '/usr/local/bin/code-tools.py'

function Invoke-CodeHelper {
    # Run the helper and return its JSON. stderr is kept for the error text when
    # stdout is not valid JSON (a crash, not a normal "ok": false).
    param([string[]]$Arguments)
    if (-not (Test-Path -LiteralPath $script:Helper)) {
        return '{"ok":false,"error":"code-tools.py is missing from the image"}'
    }
    $errFile = [System.IO.Path]::GetTempFileName()
    try {
        $stdout = & python3 $script:Helper @Arguments 2>$errFile | Out-String
        $code = $LASTEXITCODE
        $err = ''
        try { $err = (Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue) } catch { }
        if (-not $stdout -and $err) {
            $safe = ($err.Trim() -replace '\\', '\\\\' -replace '"', '\"') -replace "`r?`n", ' '
            return ('{"ok":false,"error":"' + $safe + '"}')
        }
        return $stdout.Trim()
    } catch {
        $safe = ($_.Exception.Message -replace '\\', '\\\\' -replace '"', '\"')
        return ('{"ok":false,"error":"' + $safe + '"}')
    } finally {
        try { Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue } catch { }
    }
}

function Invoke-CodeSearchTool {
    param($A, $Job, $ArgsObj)

    $pattern = [string]$ArgsObj.pattern
    if (-not $pattern) { return 'code_search needs a pattern.' }
    $argv = @('search', '--pattern', $pattern)
    if ($ArgsObj.path) { $argv += @('--path', [string]$ArgsObj.path) }
    if ($ArgsObj.glob) { $argv += @('--glob', [string]$ArgsObj.glob) }
    if ($ArgsObj.max) { $argv += @('--max', [string]$ArgsObj.max) }
    if ([bool]$ArgsObj.fixed) { $argv += '--fixed' }

    $raw = Invoke-CodeHelper $argv
    try { $j = $raw | ConvertFrom-Json } catch { return ('code_search returned no JSON: ' + $raw) }
    if (-not $j.ok) { return ('code_search failed: ' + [string]$j.error) }
    $hits = @($j.matches)
    if (-not $hits.Count) { return 'No matches.' }

    $lines = $hits | ForEach-Object {
        '{0}:{1}: {2}' -f [string]$_.file, [int]$_.line, ([string]$_.text).TrimEnd()
    }
    $out = ($lines -join "`n")
    if ($j.truncated) { $out += "`n… more matches than the limit; narrow the pattern or raise max." }
    return $out
}

function Invoke-RepoMapTool {
    param($A, $Job, $ArgsObj)

    $argv = @('map')
    if ($ArgsObj.path) { $argv += @('--path', [string]$ArgsObj.path) }
    if ($ArgsObj.maxFiles) { $argv += @('--max-files', [string]$ArgsObj.maxFiles) }

    $raw = Invoke-CodeHelper $argv
    try { $j = $raw | ConvertFrom-Json } catch { return ('repo_map returned no JSON: ' + $raw) }
    if (-not $j.ok) { return ('repo_map failed: ' + [string]$j.error) }

    $files = @($j.files)
    if (-not $files.Count) { return 'No symbols found.' }
    $lines = foreach ($f in $files) {
        $syms = @($f.symbols) | ForEach-Object { '{0} {1}' -f [string]$_.name, [string]$_.kind }
        '{0}: {1}' -f [string]$f.file, ($syms -join ', ')
    }
    $out = ($lines -join "`n")
    if ($j.truncated) { $out += "`n… truncated at the symbol/file limit; narrow the path." }
    return $out
}

function Invoke-ApplyPatchTool {
    param($A, $Job, $ArgsObj)

    $patch = [string]$ArgsObj.patch
    if (-not $patch) { return 'apply_patch needs a unified diff in patch.' }
    if ($patch.Length -gt 2MB) { return 'apply_patch refused: the patch is larger than 2 MB.' }

    $tmp = [System.IO.Path]::GetTempFileName()
    try {
        [System.IO.File]::WriteAllText($tmp, $patch, (New-Object System.Text.UTF8Encoding($false)))
        $argv = @('apply', '--patch', $tmp)
        if ([bool]$ArgsObj.dryRun) { $argv += '--dry-run' }
        $raw = Invoke-CodeHelper $argv
        try { $j = $raw | ConvertFrom-Json } catch { return ('apply_patch returned no JSON: ' + $raw) }

        if (-not $j.ok) {
            return ('apply_patch refused (nothing was written): ' + [string]$j.error)
        }
        $lines = @($j.files) | ForEach-Object {
            '{0}: +{1} -{2}{3}' -f [string]$_.path, [int]$_.added, [int]$_.removed,
                $(if ($_.created) { ' (created)' } else { '' })
        }
        $head = $(if ($j.dry_run) { 'Dry run — nothing written.' } else { 'Applied.' })
        return ($head + "`n" + ($lines -join "`n"))
    } finally {
        try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch { }
    }
}

function Get-CoderTools {
    @(
        [pscustomobject]@{
            name        = 'code_search'
            policy      = 'allow'
            description = 'Search a file tree for text or a regular expression, with an optional path and glob, bounded by max hits. Uses ripgrep when installed and grep otherwise. Returns file:line:text. Read-only.'
            parameters  = @{
                type       = 'object'
                properties = @{
                    pattern = @{ type = 'string'; description = 'Text or regular expression to find' }
                    path    = @{ type = 'string'; description = 'Directory to search (default .)' }
                    glob    = @{ type = 'string'; description = 'Only files matching this glob, e.g. *.ps1' }
                    max     = @{ type = 'integer'; description = 'Maximum matches (default 200)' }
                    fixed   = @{ type = 'boolean'; description = 'Treat the pattern literally instead of as a regex' }
                }
                required   = @('pattern')
            }
            handler     = 'Invoke-CodeSearchTool'
        },
        [pscustomobject]@{
            name        = 'repo_map'
            policy      = 'allow'
            description = 'List the functions, classes, routes and tables per file without reading the files, bounded by file count and symbol count. Use it to decide what to open. Read-only.'
            parameters  = @{
                type       = 'object'
                properties = @{
                    path     = @{ type = 'string'; description = 'Directory to map (default .)' }
                    maxFiles = @{ type = 'integer'; description = 'Maximum files to visit (default 400)' }
                }
                required   = @()
            }
            handler     = 'Invoke-RepoMapTool'
        },
        [pscustomobject]@{
            name        = 'apply_patch'
            policy      = 'ask'
            description = 'Apply a standard unified diff to one or more files. Every hunk is checked against the file (with a nearby-line search) and nothing is written unless all files succeed. dryRun reports what would change. Use it instead of rewriting a whole file.'
            parameters  = @{
                type       = 'object'
                properties = @{
                    patch  = @{ type = 'string'; description = 'The unified diff (---/+++/@@ hunks)' }
                    dryRun = @{ type = 'boolean'; description = 'Check and report without writing' }
                }
                required   = @('patch')
            }
            handler     = 'Invoke-ApplyPatchTool'
        }
    )
}

Export-ModuleMember -Function @(
    'Get-CoderTools', 'Invoke-CodeSearchTool', 'Invoke-RepoMapTool', 'Invoke-ApplyPatchTool'
)
