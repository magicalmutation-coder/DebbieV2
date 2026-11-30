# repair-mojibake.ps1
#
# Repairs text files whose UTF-8 characters were re-encoded through Windows-1252
# (the classic "A-hat" mojibake where a triangle glyph becomes three junk chars).
#
# Detection uses code points, not literals, so this file stays pure ASCII and
# cannot be corrupted by the same problem it repairs:
#   U+00E2 (a-circumflex), U+00C3 (A-tilde), U+00C2 (A-circumflex) are the lead
#   characters of every double-encoded UTF-8 sequence, and do not occur in
#   normal English source text.
#
# Cause: a round trip of
#   $t = Get-Content -Raw file; Set-Content file $t -Encoding utf8
# in Windows PowerShell 5.1. That shell reads the file as ANSI, so the damage is
# done before the write. Use the file tools, or
# [System.IO.File]::ReadAllText / WriteAllText (UTF-8 by default).

param([switch]$Fix)

$root = $PSScriptRoot
$lead = [string][char]0x00E2 + [string][char]0x00C3 + [string][char]0x00C2
$marker = [regex]('[' + $lead + ']')
$utf8 = [System.Text.UTF8Encoding]::new($false)
$cp1252 = [System.Text.Encoding]::GetEncoding(1252)
$fffd = [string][char]0xFFFD

$files = Get-ChildItem -LiteralPath $root -Recurse -File -ErrorAction SilentlyContinue |
    Where-Object {
        $_.Extension -in @('.ps1', '.psm1', '.html', '.md', '.json', '.cmd', '.txt') -and
        $_.FullName -notmatch '\\(jobs|workspace|node_modules|\.trash|\.venv)\\' -and
        $_.FullName -notmatch '\\bridges\\copilot\\.venv\\'
    }

$found = 0
foreach ($f in $files) {
    $text = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8)
    $before = $marker.Matches($text).Count
    if ($before -eq 0) { continue }
    $found++

    # Turn the string back into the bytes it was made from, then decode as UTF-8.
    $repaired = ''
    try {
        $bytes = $cp1252.GetBytes($text)
        $repaired = $utf8.GetString($bytes)
    } catch { $repaired = $text }

    $after = $marker.Matches($repaired).Count
    $replacement = ([regex]::Matches($repaired, [regex]::Escape($fffd))).Count
    $ok = ($after -lt $before) -and ($replacement -eq 0)

    $label = $f.FullName.Replace($root + '\', '')
    $note = ''
    if (-not $ok) { $note = '   (NOT FIXED)' }
    Write-Host ("$label  markers $before -> $after$note")

    if ($ok -and $Fix) {
        [System.IO.File]::WriteAllText($f.FullName, $repaired, $utf8)
    }
}

if ($found -eq 0) { Write-Host 'no mojibake found' }
elseif (-not $Fix) {
    Write-Host ''
    Write-Host 'run again with -Fix to repair'
}
