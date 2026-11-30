# diag-rotate.ps1 - proves the rotation writer archives and prunes.
# Kept as a diagnostic: run it after touching logs.psm1.

Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'logs.psm1') -Force -DisableNameChecking

$dir = Join-Path $env:TEMP 'pa-rotate-test'
$p = Join-Path $dir 'audit.log'
Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Path $dir -Force | Out-Null

for ($i = 0; $i -lt 400; $i++) {
    Write-RotatingLog -Path $p -Text ('{"t":"x","line":' + $i + ',"pad":"' + ('a' * 200) + '"}') -MaxBytes 8192 -Keep 2
}

"live bytes: $((Get-Item $p).Length)"
"archive files:"
Get-ChildItem (Join-Path $dir 'archive') -ErrorAction SilentlyContinue |
    ForEach-Object { "  $($_.Name)  $([math]::Round($_.Length / 1KB, 1)) KB" }

"stats:"
Get-LogFileStats @($p) | ForEach-Object { "  $($_.name) live=$($_.bytes) archives=$($_.archives) archiveBytes=$($_.archiveBytes)" }

$one = Get-ChildItem (Join-Path $dir 'archive') -ErrorAction SilentlyContinue | Select-Object -First 1
if ($one) {
    $fs = [System.IO.File]::OpenRead($one.FullName)
    $gz = [System.IO.Compression.GZipStream]::new($fs, [System.IO.Compression.CompressionMode]::Decompress)
    $sr = [System.IO.StreamReader]::new($gz)
    $txt = $sr.ReadToEnd()
    $sr.Dispose(); $gz.Dispose(); $fs.Dispose()
    "decompressed first archive: $($txt.Length) chars; starts: " + $txt.Substring(0, [Math]::Min(60, $txt.Length))
}

Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
