# Reverse a UTF-8-read-as-ANSI double encoding, in place.
#
# Used after a text file was round-tripped through Windows PowerShell 5.1's
# Get-Content/Set-Content, which reads UTF-8 as the ANSI code page: every
# non-ASCII character becomes two or three mojibake characters. Reading the file
# as UTF-8, encoding that string back to code page 1252 and decoding the bytes as
# UTF-8 undoes it exactly, provided every character was representable in 1252.
#
#   pwsh -File .\diag\unmojibake.ps1 -Path docs\REFERENCE.md
#
# It refuses to write when the result still contains a mojibake marker, so a
# failed repair cannot make the file worse.
param(
    [Parameter(Mandatory = $true)][string]$Path
)

$full = (Resolve-Path -LiteralPath $Path).Path
$text = [System.IO.File]::ReadAllText($full, [System.Text.Encoding]::UTF8)
$text = $text.TrimStart([char]0xFEFF)

$cp = [System.Text.Encoding]::GetEncoding(1252)
$bytes = $cp.GetBytes($text)
$fixed = [System.Text.Encoding]::UTF8.GetString($bytes)

# A real repair removes the 'a-hat' sequences; if any survive, stop.
$markers = ([regex]::Matches($fixed, "[\u00c2\u00c3][\u0080-\u00bf]")).Count
if ($markers -gt 0) {
    Write-Output ("refusing to write: " + $markers + " mojibake marker(s) remain in " + $Path)
    exit 1
}

[System.IO.File]::WriteAllText($full, $fixed, (New-Object System.Text.UTF8Encoding($false)))
Write-Output ("repaired " + $Path + " (" + $text.Length + " -> " + $fixed.Length + " chars, no BOM)")
