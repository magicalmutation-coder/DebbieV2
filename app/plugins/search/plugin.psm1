# plugins\search\plugin.psm1
# Example plugin. A plugin is a folder with plugin.json and plugin.psm1.
# The manifest names the function that lists its tools; each tool names the
# function that runs it. Handlers get ($A, $Job, $ArgsObj) and run inside the
# plugin's own module, so they cannot call agent-core helpers — this one does its
# own workspace check.

function Resolve-PluginPath {
    param($A, [string]$Path)

    $p = $Path
    if (-not $p) { $p = '.' }
    $p = $p -replace '/', '\'
    $full = if ([System.IO.Path]::IsPathRooted($p)) {
        [System.IO.Path]::GetFullPath($p)
    } else {
        [System.IO.Path]::GetFullPath((Join-Path $A.Workspace $p))
    }
    $root = [System.IO.Path]::GetFullPath($A.Root).TrimEnd('\')
    if (-not ($full.Equals($root, [StringComparison]::OrdinalIgnoreCase) -or
              $full.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase))) {
        throw "path is outside the poweragent folder: $Path"
    }
    return $full
}

function Get-SearchTools {
    @(
        [pscustomobject]@{
            name        = 'find_files'
            policy      = 'allow'
            description = 'Find files under the workspace (or a subfolder) by name pattern, e.g. *.ps1 or report*.md.'
            parameters  = @{
                type = 'object'
                properties = @{
                    pattern = @{ type = 'string'; description = 'Wildcard pattern, e.g. *.md' }
                    path    = @{ type = 'string'; description = 'Folder to search, default the workspace' }
                }
                required = @('pattern')
            }
            handler     = 'Invoke-SearchFind'
        }
        [pscustomobject]@{
            name        = 'grep'
            policy      = 'allow'
            description = 'Search file contents with a regular expression and return matching lines with file and line number.'
            parameters  = @{
                type = 'object'
                properties = @{
                    query   = @{ type = 'string'; description = 'Regular expression' }
                    path    = @{ type = 'string'; description = 'Folder to search, default the workspace' }
                    include = @{ type = 'string'; description = 'File filter, e.g. *.ps1 (optional)' }
                    max     = @{ type = 'integer'; description = 'Maximum matches, default 40' }
                }
                required = @('query')
            }
            handler     = 'Invoke-SearchGrep'
        }
    )
}

function Invoke-SearchFind {
    param($A, $Job, $ArgsObj)

    $pattern = [string]$ArgsObj.pattern
    if (-not $pattern) { return 'pattern is required' }

    $base = Resolve-PluginPath $A ([string]$ArgsObj.path)
    if (-not (Test-Path -LiteralPath $base)) { return "not found: $($ArgsObj.path)" }

    $hits = @(Get-ChildItem -LiteralPath $base -Recurse -File -Filter $pattern -ErrorAction SilentlyContinue |
        Select-Object -First 200)
    if (-not $hits) { return "no files match $pattern" }

    $rootLen = [System.IO.Path]::GetFullPath($A.Root).TrimEnd('\').Length
    $lines = foreach ($h in $hits) {
        $rel = $h.FullName.Substring($rootLen).TrimStart('\')
        "{0}  ({1} bytes)" -f $rel, $h.Length
    }
    return (Clip-Text ($lines -join "`n"))
}

function Invoke-SearchGrep {
    param($A, $Job, $ArgsObj)

    $query = [string]$ArgsObj.query
    if (-not $query) { return 'query is required' }

    $base = Resolve-PluginPath $A ([string]$ArgsObj.path)
    if (-not (Test-Path -LiteralPath $base)) { return "not found: $($ArgsObj.path)" }

    $include = [string]$ArgsObj.include
    if (-not $include) { $include = '*' }
    $max = 40
    if ($ArgsObj.max) { $max = [math]::Min(200, [math]::Max(1, [int]$ArgsObj.max)) }

    $files = @(Get-ChildItem -LiteralPath $base -Recurse -File -Filter $include -ErrorAction SilentlyContinue |
        Select-Object -First 400)
    if (-not $files) { return "no files match $include" }

    $rootLen = [System.IO.Path]::GetFullPath($A.Root).TrimEnd('\').Length
    $found = New-Object System.Collections.ArrayList

    foreach ($f in $files) {
        if ($found.Count -ge $max) { break }
        try { $bytes = [System.IO.File]::ReadAllBytes($f.FullName) } catch { continue }

        $binary = $false
        for ($i = 0; $i -lt [math]::Min(2048, $bytes.Length); $i++) {
            if ($bytes[$i] -eq 0) { $binary = $true; break }
        }
        if ($binary) { continue }

        $rel = $f.FullName.Substring($rootLen).TrimStart('\')
        $n = 0
        foreach ($line in [System.IO.File]::ReadAllLines($f.FullName)) {
            $n++
            if ($line -match $query) {
                $trimmed = if ($line.Length -gt 160) { $line.Substring(0, 160) + '...' } else { $line }
                [void]$found.Add(("{0}:{1}: {2}" -f $rel, $n, $trimmed.Trim()))
                if ($found.Count -ge $max) { break }
            }
        }
    }

    if ($found.Count -eq 0) { return "no matches for '$query'" }
    return (Clip-Text ($found -join "`n"))
}

Export-ModuleMember -Function @('Get-SearchTools', 'Invoke-SearchFind', 'Invoke-SearchGrep')
