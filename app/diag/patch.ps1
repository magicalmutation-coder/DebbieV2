# diag-patch.ps1 - exercises fs_patch without a server.
# Run after touching Invoke-FsPatch: the four rules and the CRLF case are what
# matter, and they are cheaper to check here than through a model.

$root = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'agent-core.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue

$ws = Join-Path $env:TEMP 'pa-patch-test'
Remove-Item $ws -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Path $ws -Force | Out-Null

$A = New-AgentState -Root $root -Workspace $ws
$Job = [pscustomobject]@{ id = 'patchtest'; lastBefore = '' }
$file = Join-Path $ws 'sample.txt'

function Write-Sample([string]$Text) {
    [System.IO.File]::WriteAllText($script:file, $Text, (New-Object System.Text.UTF8Encoding($false)))
}
function Try-Patch($obj) {
    try { return (Invoke-FsPatch $script:A $script:Job ([pscustomobject]$obj)) }
    catch { return "THREW: $($_.Exception.Message)" }
}

$results = @()

# 1. exact match, unique
Write-Sample "alpha`nbeta`ngamma`ndelta`n"
$r = Try-Patch @{ path = $file; search = "beta`ngamma"; replace = "BETA`nGAMMA`ninserted" }
$after = [System.IO.File]::ReadAllText($file)
$results += ('1 exact: ' + $r)
$results += ('  file: ' + ($after -replace "`n", ' / '))

# 2. no match at all -> hint with closest lines
$r = Try-Patch @{ path = $file; search = "nothing like this line"; replace = "x" }
$results += ('2 no match: ' + ($r -replace "`n", ' | '))

# 3. ambiguous -> refuse
Write-Sample "dup`nkeep`ndup`n"
$r = Try-Patch @{ path = $file; search = "dup"; replace = "once" }
$results += ('3 ambiguous: ' + $r)

# 4. whitespace-only difference -> names it (trailing spaces the model invented)
Write-Sample "line one`nline two`n"
$r = Try-Patch @{ path = $file; search = "line one  `nline two"; replace = "x" }
$results += ('4 whitespace: ' + $r)

# 5. CRLF preserved, LF search
[System.IO.File]::WriteAllText($file, "one`r`ntwo`r`nthree`r`n", (New-Object System.Text.UTF8Encoding($false)))
$r = Try-Patch @{ path = $file; search = "two"; replace = "TWO" }
$bytes = [System.IO.File]::ReadAllBytes($file)
$crlf = 0; for ($i = 0; $i -lt $bytes.Length - 1; $i++) { if ($bytes[$i] -eq 13 -and $bytes[$i + 1] -eq 10) { $crlf++ } }
$results += ("5 crlf: $r  (crlf pairs now: $crlf)")

# 6. multiple edits in one call
Write-Sample "a = 1`nb = 2`nc = 3`n"
$r = Try-Patch @{ path = $file; edits = @(
        @{ search = 'a = 1'; replace = 'a = 10' },
        @{ search = 'c = 3'; replace = 'c = 30' }
    ) }
$results += ('6 several: ' + $r)
$results += ('  file: ' + ([System.IO.File]::ReadAllText($file) -replace "`n", ' / '))

# 7. syntax check on a powershell file
$psFile = Join-Path $ws 'broken.ps1'
[System.IO.File]::WriteAllText($psFile, "function A {`n  'ok'`n}`n", (New-Object System.Text.UTF8Encoding($false)))
$r = Try-Patch @{ path = $psFile; search = "  'ok'"; replace = "  'ok'" }
$results += ('7 no-op: ' + $r)
$r = Try-Patch @{ path = $psFile; search = "function A {`n  'ok'`n}"; replace = "function A {`n  'ok'`n" }
$results += ('8 broken syntax: ' + ($r -replace "`n", ' | '))

# 9. missing file
$r = Try-Patch @{ path = (Join-Path $ws 'nope.txt'); search = 'x'; replace = 'y' }
$results += ('9 missing: ' + $r)

# 10. empty search
$r = Try-Patch @{ path = $psFile; search = '   '; replace = 'y' }
$results += ('10 empty search: ' + $r)

$results
Remove-Item $ws -Recurse -Force -ErrorAction SilentlyContinue
