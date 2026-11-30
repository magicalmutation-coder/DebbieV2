# plugins\git\plugin.psm1
# Read-only git helpers. Deliberately no commit/push: those change history and a
# small model should not do that without a human deciding.

# A plugin module is a sibling of the core, not a child of it: functions the core
# imported (Start-CappedProcess, Resolve-AgentPath…) are NOT visible here. Import
# what you need, two levels up.
$script:CoreSandbox = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'sandbox.psm1'
if (Test-Path -LiteralPath $script:CoreSandbox) {
    Import-Module $script:CoreSandbox -Force -DisableNameChecking -WarningAction SilentlyContinue
}

function Resolve-GitPath {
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

function Invoke-Git {
    param($A, [string]$Where, [string[]]$GitArgs, [int]$TimeoutSec = 60)

    $git = Get-Command git -ErrorAction SilentlyContinue
    if (-not $git) { return 'git is not installed on this machine' }

    $r = Start-CappedProcess -FilePath $git.Source -Arguments $GitArgs -WorkingDirectory $Where -TimeoutSec $TimeoutSec
    if ($r.timedOut) { return "git timed out: git $($GitArgs -join ' ')" }

    $text = ''
    if ($r.stdout) { $text += $r.stdout }
    if ($r.stderr) { $text += $(if ($text) { "`n" } else { '' }) + $r.stderr }
    $text = $text.Trim()
    if (-not $text) { $text = '(no output)' }
    return ("git $($GitArgs -join ' ')  [exit $($r.exit)]`n" + $text)
}

function Get-GitTools {
    @(
        [pscustomobject]@{
            name        = 'git_status'
            policy      = 'allow'
            description = 'Show which files are modified, staged or untracked in a git repository. Use it before editing so you know what was already dirty.'
            parameters  = @{
                type = 'object'
                properties = @{ path = @{ type = 'string'; description = 'Folder inside the repo, default the workspace' } }
                required = @()
            }
            handler     = 'Invoke-GitStatus'
        }
        [pscustomobject]@{
            name        = 'git_diff'
            policy      = 'allow'
            description = 'Show the unstaged changes as a diff. Pass a path to narrow it, and staged=true to see what is staged instead.'
            parameters  = @{
                type = 'object'
                properties = @{
                    path   = @{ type = 'string'; description = 'File or folder, optional' }
                    staged = @{ type = 'boolean'; description = 'Show staged changes instead of unstaged' }
                }
                required = @()
            }
            handler     = 'Invoke-GitDiff'
        }
        [pscustomobject]@{
            name        = 'git_log'
            policy      = 'allow'
            description = 'Show the last few commits, one line each, to see how the project has been changing.'
            parameters  = @{
                type = 'object'
                properties = @{
                    path  = @{ type = 'string'; description = 'Repository folder, default the workspace' }
                    count = @{ type = 'integer'; description = 'How many commits, default 10, max 50' }
                }
                required = @()
            }
            handler     = 'Invoke-GitLog'
        }
    )
}

function Invoke-GitStatus {
    param($A, $Job, $ArgsObj)
    $where = Resolve-GitPath $A ([string]$ArgsObj.path)
    if (-not (Test-Path -LiteralPath $where)) { return "not found: $($ArgsObj.path)" }
    return (Clip-Text (Invoke-Git $A $where @('status', '--short', '--branch')))
}

function Invoke-GitDiff {
    param($A, $Job, $ArgsObj)
    $where = Resolve-GitPath $A ([string]$ArgsObj.path)
    if (-not (Test-Path -LiteralPath $where)) { return "not found: $($ArgsObj.path)" }
    $gitArgs = if ($ArgsObj.staged) { @('diff', '--cached', '--stat', '--patch') } else { @('diff', '--stat', '--patch') }
    if ($ArgsObj.path -and $ArgsObj.path -ne '.') { $gitArgs += '--' }
    return (Clip-Text (Invoke-Git $A $where $gitArgs))
}

function Invoke-GitLog {
    param($A, $Job, $ArgsObj)
    $where = Resolve-GitPath $A ([string]$ArgsObj.path)
    if (-not (Test-Path -LiteralPath $where)) { return "not found: $($ArgsObj.path)" }
    $n = 10
    if ($ArgsObj.count) { $n = [math]::Min(50, [math]::Max(1, [int]$ArgsObj.count)) }
    return (Clip-Text (Invoke-Git $A $where @('log', "--max-count=$n", '--oneline', '--decorate')))
}

Export-ModuleMember -Function @(
    'Get-GitTools', 'Invoke-GitStatus', 'Invoke-GitDiff', 'Invoke-GitLog'
)
