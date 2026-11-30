# diag-chars.ps1 - list the non-ASCII characters in a file, with counts.
param([Parameter(Mandatory = $true)][string]$Path)

$text = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
$counts = @{}
foreach ($ch in $text.ToCharArray()) {
    if ([int][char]$ch -gt 127) {
        $k = [int][char]$ch
        if (-not $counts.ContainsKey($k)) { $counts[$k] = 0 }
        $counts[$k]++
    }
}
"non-ascii distinct: $($counts.Count)"
foreach ($k in ($counts.Keys | Sort-Object)) {
    "  U+{0:X4} x{1}  ({2})" -f $k, $counts[$k], [char]$k
}
