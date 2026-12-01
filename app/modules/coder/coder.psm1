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

function Get-CodeDiagnostics {
    # Parse-level checks with what the image actually has (no language servers):
    # python compile, node --check, JSON parse, PowerShell parser, sh -n. Returns
    # one line per problem; empty means clean. Bounded to 200 files.
    param([string]$Root = '.', [string[]]$Only = @())

    if (-not $Root) { $Root = '.' }
    $files = @()
    if ($Only -and $Only.Count) {
        foreach ($rel in $Only) {
            $full = $(if ([System.IO.Path]::IsPathRooted($rel)) { $rel } else { Join-Path $Root $rel })
            if (Test-Path -LiteralPath $full -PathType Leaf) { $files += Get-Item -LiteralPath $full }
        }
    } else {
        $files = @(Get-ChildItem -LiteralPath $Root -Recurse -File -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -notmatch '[\\/](node_modules|\.git|__pycache__|\.venv)[\\/]' -and $_.Length -lt 512000 } |
            Select-Object -First 200)
    }

    $problems = @()
    foreach ($file in $files) {
        $ext = $file.Extension.ToLowerInvariant()
        switch ($ext) {
            '.py' {
                $o = & python3 -c "import sys; compile(open(sys.argv[1], encoding='utf-8', errors='replace').read(), sys.argv[1], 'exec')" $file.FullName 2>&1
                if ($LASTEXITCODE -ne 0) { $problems += ($file.FullName + ': ' + (($o | Out-String).Trim())) }
            }
            { $_ -in @('.js', '.mjs', '.cjs') } {
                $o = & node --check $file.FullName 2>&1
                if ($LASTEXITCODE -ne 0) { $problems += ($file.FullName + ': ' + (($o | Out-String).Trim())) }
            }
            '.json' {
                try { [void](Get-Content -LiteralPath $file.FullName -Raw -ErrorAction Stop | ConvertFrom-Json) }
                catch { $problems += ($file.FullName + ': ' + $_.Exception.Message) }
            }
            { $_ -in @('.ps1', '.psm1') } {
                $errs = $null
                $tokens = $null
                [void][System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errs)
                if ($errs -and $errs.Count -gt 0) {
                    foreach ($e in $errs) {
                        $problems += ('{0}:{1}: {2}' -f $file.FullName, $e.Extent.StartLineNumber, $e.Message)
                    }
                }
            }
            '.sh' {
                $o = & sh -n $file.FullName 2>&1
                if ($LASTEXITCODE -ne 0) { $problems += ($file.FullName + ': ' + (($o | Out-String).Trim())) }
            }
            default { }
        }
    }
    return $problems
}

function Invoke-DiagnosticsTool {
    param($A, $Job, $ArgsObj)

    $path = [string]$ArgsObj.path
    if (-not $path) { $path = '.' }
    $only = @()
    if ($ArgsObj.files) { $only = @($ArgsObj.files | ForEach-Object { [string]$_ }) }
    if (-not (Test-Path -LiteralPath $path)) { return ('diagnostics: not a path: ' + $path) }

    $problems = @(Get-CodeDiagnostics $path $only)
    if (-not $problems.Count) {
        return ('diagnostics: clean' + $(if ($only.Count) { ' (' + $only.Count + ' file(s))' } else { '' }))
    }
    return ($problems -join "`n")
}

function Invoke-ApplyPatchTool {
    param($A, $Job, $ArgsObj)

    $patch = [string]$ArgsObj.patch
    if (-not $patch) { return 'apply_patch needs a unified diff in patch.' }
    if ($patch.Length -gt 2MB) { return 'apply_patch refused: the patch is larger than 2 MB.' }

    $path = [string]$ArgsObj.path
    if (-not $path) { $path = '.' }
    $tmp = [System.IO.Path]::GetTempFileName()
    try {
        [System.IO.File]::WriteAllText($tmp, $patch, (New-Object System.Text.UTF8Encoding($false)))
        $argv = @('apply', '--patch', $tmp, '--cwd', $path)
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
        $out = $head + "`n" + ($lines -join "`n")
        if (-not $j.dry_run) {
            # Free check after every write: a patch that parses is not the same as
            # one that compiles. Only the files in this patch are checked.
            $changed = @($j.files | ForEach-Object { [string]$_.path })
            $problems = @(Get-CodeDiagnostics $path $changed)
            if ($problems.Count) {
                $out += "`n--- diagnostics ---`n" + ($problems -join "`n")
            } else {
                $out += "`n--- diagnostics: clean ---"
            }
        }
        return $out
    } finally {
        try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch { }
    }
}

function Get-TestCommand {
    # What to run when the caller does not say. First match wins; the tool says
    # which one it chose so the model can correct it.
    param([string]$Path)
    $p = $Path
    if (Test-Path -LiteralPath (Join-Path $p 'pyproject.toml')) { return 'python3 -m pytest -q' }
    if (Test-Path -LiteralPath (Join-Path $p 'pytest.ini')) { return 'python3 -m pytest -q' }
    if (Test-Path -LiteralPath (Join-Path $p 'tox.ini')) { return 'python3 -m pytest -q' }
    if (Test-Path -LiteralPath (Join-Path $p 'tests')) { return 'python3 -m pytest -q' }
    if (Test-Path -LiteralPath (Join-Path $p 'package.json')) {
        if (Get-Command 'npm' -ErrorAction SilentlyContinue) { return 'npm test --silent' }
        return 'node --test'
    }
    if (Test-Path -LiteralPath (Join-Path $p 'go.mod')) { return 'go test ./...' }
    if (Test-Path -LiteralPath (Join-Path $p 'Cargo.toml')) { return 'cargo test' }
    if (Test-Path -LiteralPath (Join-Path $p 'Makefile')) { return 'make test' }
    if (@(Get-ChildItem -LiteralPath $p -Filter '*.sln' -ErrorAction SilentlyContinue).Count) { return 'dotnet test' }
    if (@(Get-ChildItem -LiteralPath $p -Filter '*.csproj' -ErrorAction SilentlyContinue).Count) { return 'dotnet test' }
    return ''
}

function Invoke-RunTestsTool {
    param($A, $Job, $ArgsObj)

    $path = [string]$ArgsObj.path
    if (-not $path) { $path = '.' }
    $cmd = [string]$ArgsObj.command
    if (-not $cmd) {
        $cmd = Get-TestCommand $path
        if (-not $cmd) { return 'run_tests could not detect a test runner here; pass command (e.g. "python3 -m pytest -q").' }
    }
    $timeout = 0
    if ($ArgsObj.timeout) { $timeout = [int]$ArgsObj.timeout }
    if ($timeout -le 0) { $timeout = 300 }

    $argv = @('run', '--cmd', $cmd, '--cwd', $path, '--timeout', $timeout)
    $raw = Invoke-CodeHelper $argv
    try { $j = $raw | ConvertFrom-Json } catch { return ('run_tests returned no JSON: ' + $raw) }
    if (-not $j.ok) { return ('run_tests failed: ' + [string]$j.error) }

    $out = [string]$j.stdout
    $err = [string]$j.stderr
    $combined = ($out + "`n" + $err)
    $failLines = @($combined -split '\r?\n' | Where-Object {
        $_ -match '^\s*(FAILED|ERROR|FAIL|not ok|AssertionError|E\s+assert)' -or $_ -match '\bfailed\b'
    } | Select-Object -First 20)

    $head = 'ran: ' + $cmd + "`nexit " + [int]$j.exit + $(if ($j.timed_out) { ' (timed out)' } else { '' })
    $tail = ($combined.TrimEnd() -split '\r?\n' | Select-Object -Last 25) -join "`n"
    $parts = @($head)
    if ($failLines.Count) { $parts += ("--- failures ---`n" + ($failLines -join "`n")) }
    if ($tail) { $parts += ("--- output tail ---`n" + $tail) }
    return ($parts -join "`n")
}

function Invoke-GitTool {
    param([string]$Path, [string[]]$GitArgs)
    if (-not $Path) { $Path = '.' }
    if (-not (Test-Path -LiteralPath $Path)) { return [pscustomobject]@{ ok = $false; text = ('not a path: ' + $Path) } }
    try {
        $out = & git -C $Path @GitArgs 2>&1 | Out-String
        $ok = ($LASTEXITCODE -eq 0)
        return [pscustomobject]@{ ok = $ok; text = $out.Trim() }
    } catch {
        return [pscustomobject]@{ ok = $false; text = [string]$_.Exception.Message }
    }
}

function Invoke-GitStatusTool {
    param($A, $Job, $ArgsObj)
    $r = Invoke-GitTool ([string]$ArgsObj.path) @('status', '--short', '--branch')
    if (-not $r.ok) { return ('git status failed: ' + $r.text) }
    if (-not $r.text) { return 'clean and up to date (no output from git status).' }
    return $r.text
}

function Invoke-GitDiffTool {
    param($A, $Job, $ArgsObj)
    $args = @('diff', '--no-color')
    if ([bool]$ArgsObj.staged) { $args += '--cached' }
    if ($ArgsObj.file) { $args += @('--', [string]$ArgsObj.file) }
    $r = Invoke-GitTool ([string]$ArgsObj.path) $args
    if (-not $r.ok) { return ('git diff failed: ' + $r.text) }
    if (-not $r.text) { return 'no changes.' }
    if ($r.text.Length -gt 200000) { return ($r.text.Substring(0, 200000) + "`n… truncated") }
    return $r.text
}

function Invoke-GitLogTool {
    param($A, $Job, $ArgsObj)
    $n = 15
    if ($ArgsObj.limit) { $n = [int]$ArgsObj.limit }
    $r = Invoke-GitTool ([string]$ArgsObj.path) @('log', '--oneline', ('-' + $n))
    if (-not $r.ok) { return ('git log failed: ' + $r.text) }
    return $r.text
}

function Invoke-GitCommitTool {
    param($A, $Job, $ArgsObj)
    $message = [string]$ArgsObj.message
    if (-not $message.Trim()) { return 'git_commit needs a message.' }
    $path = [string]$ArgsObj.path
    if ([bool]$ArgsObj.add) {
        $a = Invoke-GitTool $path @('add', '-A')
        if (-not $a.ok) { return ('git add failed: ' + $a.text) }
    }
    $r = Invoke-GitTool $path @('commit', '-m', $message)
    if (-not $r.ok) { return ('git commit failed: ' + $r.text) }
    return $r.text
}

function Invoke-GitBranchTool {
    param($A, $Job, $ArgsObj)
    $path = [string]$ArgsObj.path
    $name = [string]$ArgsObj.name
    if (-not $name) {
        $r = Invoke-GitTool $path @('branch', '-a')
        if (-not $r.ok) { return ('git branch failed: ' + $r.text) }
        return $r.text
    }
    if ([bool]$ArgsObj.create) {
        $r = Invoke-GitTool $path @('checkout', '-b', $name)
    } else {
        $r = Invoke-GitTool $path @('checkout', $name)
    }
    if (-not $r.ok) { return ('git branch failed: ' + $r.text) }
    return $r.text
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
                    path   = @{ type = 'string'; description = 'Tree the diff applies to (default .)' }
                    dryRun = @{ type = 'boolean'; description = 'Check and report without writing' }
                }
                required   = @('patch')
            }
            handler     = 'Invoke-ApplyPatchTool'
        },
        [pscustomobject]@{
            name        = 'diagnostics'
            policy      = 'allow'
            description = 'Parse-check code without running it: Python compile, node --check, JSON parse, PowerShell parser, sh -n. Pass a path (up to 200 files) or explicit files. Returns one line per problem; clean means no parse errors. Read-only.'
            parameters  = @{
                type       = 'object'
                properties = @{
                    path  = @{ type = 'string'; description = 'Directory to check (default .)' }
                    files = @{ type = 'array'; items = @{ type = 'string' }; description = 'Only these relative paths' }
                }
                required   = @()
            }
            handler     = 'Invoke-DiagnosticsTool'
        },
        [pscustomobject]@{
            name        = 'run_tests'
            policy      = 'ask'
            description = 'Run the project''s tests and return the failures. Detects pytest, npm/node, go, cargo, make and dotnet; pass command to override. Bounded by a timeout, output is summarised to failing lines plus a tail.'
            parameters  = @{
                type       = 'object'
                properties = @{
                    path    = @{ type = 'string'; description = 'Project directory (default .)' }
                    command = @{ type = 'string'; description = 'Exact test command; omit to detect' }
                    timeout = @{ type = 'integer'; description = 'Seconds (default 300, max 600)' }
                }
                required   = @()
            }
            handler     = 'Invoke-RunTestsTool'
        },
        [pscustomobject]@{
            name        = 'git_status'
            policy      = 'allow'
            description = 'Show the working tree status (short, with branch) for a repository. Read-only.'
            parameters  = @{
                type       = 'object'
                properties = @{ path = @{ type = 'string'; description = 'Repository directory (default .)' } }
                required   = @()
            }
            handler     = 'Invoke-GitStatusTool'
        },
        [pscustomobject]@{
            name        = 'git_diff'
            policy      = 'allow'
            description = 'Show the unstaged (or staged) diff, optionally for one file. Read-only and bounded.'
            parameters  = @{
                type       = 'object'
                properties = @{
                    path   = @{ type = 'string'; description = 'Repository directory (default .)' }
                    staged = @{ type = 'boolean'; description = 'Show the staged diff instead' }
                    file   = @{ type = 'string'; description = 'Limit to one path' }
                }
                required   = @()
            }
            handler     = 'Invoke-GitDiffTool'
        },
        [pscustomobject]@{
            name        = 'git_log'
            policy      = 'allow'
            description = 'Show recent commits (one line each). Read-only.'
            parameters  = @{
                type       = 'object'
                properties = @{
                    path  = @{ type = 'string'; description = 'Repository directory (default .)' }
                    limit = @{ type = 'integer'; description = 'How many commits (default 15)' }
                }
                required   = @()
            }
            handler     = 'Invoke-GitLogTool'
        },
        [pscustomobject]@{
            name        = 'git_commit'
            policy      = 'ask'
            description = 'Commit the working tree with a message. add=true stages everything first (-A). Returns git''s output.'
            parameters  = @{
                type       = 'object'
                properties = @{
                    path    = @{ type = 'string'; description = 'Repository directory (default .)' }
                    message = @{ type = 'string'; description = 'Commit message' }
                    add     = @{ type = 'boolean'; description = 'Stage all changes first (default false)' }
                }
                required   = @('message')
            }
            handler     = 'Invoke-GitCommitTool'
        },
        [pscustomobject]@{
            name        = 'git_branch'
            policy      = 'ask'
            description = 'List branches, or check out a branch, or create and check one out. Returns git''s output.'
            parameters  = @{
                type       = 'object'
                properties = @{
                    path   = @{ type = 'string'; description = 'Repository directory (default .)' }
                    name   = @{ type = 'string'; description = 'Branch to check out; omit to list' }
                    create = @{ type = 'boolean'; description = 'Create the branch (-b)' }
                }
                required   = @()
            }
            handler     = 'Invoke-GitBranchTool'
        }
    )
}

Export-ModuleMember -Function @(
    'Get-CoderTools', 'Invoke-CodeSearchTool', 'Invoke-RepoMapTool', 'Invoke-ApplyPatchTool',
    'Invoke-DiagnosticsTool', 'Get-CodeDiagnostics',
    'Invoke-RunTestsTool', 'Invoke-GitStatusTool', 'Invoke-GitDiffTool', 'Invoke-GitLogTool',
    'Invoke-GitCommitTool', 'Invoke-GitBranchTool'
)
