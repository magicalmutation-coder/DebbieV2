# plugins\hash\plugin.psm1
# A small, useful plugin: checksum a file. Handy for verifying a copy or a download.

function Resolve-HashPath {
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

function Get-HashTools {
    @(
        [pscustomobject]@{
            name        = 'hash_file'
            policy      = 'allow'
            description = 'Return the SHA256 (or MD5/SHA1) checksum of a file, with its size. Use it to prove a copy or a download matches.'
            parameters  = @{
                type = 'object'
                properties = @{
                    path      = @{ type = 'string'; description = 'File to hash' }
                    algorithm = @{ type = 'string'; description = 'SHA256 (default), SHA1 or MD5' }
                }
                required = @('path')
            }
            handler     = 'Invoke-HashFile'
        }
    )
}

function Invoke-HashFile {
    param($A, $Job, $ArgsObj)

    $full = Resolve-HashPath $A ([string]$ArgsObj.path)
    if (-not (Test-Path -LiteralPath $full)) { return "not found: $($ArgsObj.path)" }
    $item = Get-Item -LiteralPath $full
    if ($item.PSIsContainer) { return "that is a directory: $($ArgsObj.path)" }

    $algorithm = [string]$ArgsObj.algorithm
    if (-not $algorithm) { $algorithm = 'SHA256' }
    $algorithm = $algorithm.ToUpperInvariant()
    if ($algorithm -notin @('SHA256', 'SHA1', 'MD5')) { return "unsupported algorithm: $algorithm" }

    $hash = Get-FileHash -LiteralPath $full -Algorithm $algorithm
    return ("{0}  {1}`n  {2} bytes" -f $hash.Algorithm, $hash.Hash.ToLowerInvariant(), $item.Length)
}

Export-ModuleMember -Function @('Get-HashTools', 'Invoke-HashFile')
