# scripts\store-hash.ps1 - fill (or refresh) the package hash in a store's index.json
#
# Publish-StoreApp writes "sha256" and "hashAlgo" for every app it copies. This is
# for the store that existed before that: it walks the app folders, computes the
# same content hash and rewrites index.json, without touching a manifest or a
# version. Run it after pulling a store, or after editing a published folder by
# hand - the next install then verifies the package instead of accepting a
# mismatch.
#
#   pwsh -File .\store-hash.ps1                      # data\store\pas
#   pwsh -File .\store-hash.ps1 -Store <path> -WhatIf
#
# It prints one line per app whose hash changed, and writes nothing under -WhatIf.

param(
    [string]$Store = '',
    [switch]$WhatIf
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
. (Join-Path $root 'core\76-store.ps1')

if (-not $Store) { $Store = Join-Path $root (Join-Path 'data\store' 'pas') }
$Store = [System.IO.Path]::GetFullPath($Store)
if (-not (Test-Path -LiteralPath $Store)) { throw ("no store folder: {0}" -f $Store) }
$indexPath = Join-Path $Store 'index.json'
if (-not (Test-Path -LiteralPath $indexPath)) { throw ("no index.json in {0}" -f $Store) }

$doc = Get-Content -LiteralPath $indexPath -Raw | ConvertFrom-Json
if (-not $doc -or -not $doc.apps) { throw 'index.json has no apps' }

$changed = 0
$missing = 0
$apps = @()
foreach ($a in @($doc.apps)) {
    if (-not $a -or -not $a.name) { continue }
    $name = [string]$a.name
    $folder = Join-Path $Store $name
    if (-not (Test-Path -LiteralPath (Join-Path $folder 'module.json'))) {
        Write-Host ("  missing  {0} (index entry with no folder)" -f $name)
        $missing++
        $apps += $a
        continue
    }
    $m = Get-Content -LiteralPath (Join-Path $folder 'module.json') -Raw | ConvertFrom-Json
    $digest = Get-AppPackageDigest $folder
    $old = [string]$a.sha256
    $entry = [ordered]@{
        name         = $name
        label        = [string]$a.label
        description  = [string]$a.description
        category     = [string]$a.category
        version      = [string]$a.version
        author       = [string]$a.author
        certified    = [bool]$a.certified
        sha256       = $digest
        hashAlgo     = 'content-lf-sha256/1'
        permissions  = @($(if ($m.permissions) { @($m.permissions) } else { @() }))
        capabilities = @(Get-AppPackageCapabilities $folder $m)
    }
    if ($old -ne $digest) {
        $changed++
        $oldShort = '-'
        if ($old) { $oldShort = $(if ($old.Length -ge 8) { $old.Substring(0, 8) } else { $old }) }
        Write-Host ("  {0,-8} {1}  {2} -> {3}" -f ($(if ($old) { 'rehash' } else { 'hash' })), $name, $oldShort, $digest.Substring(0, 8))
    }
    $apps += [pscustomobject]$entry
}

Write-Host ("{0} app(s): {1} hashed, {2} missing a folder, store {3}" -f @($doc.apps).Count, $changed, $missing, $Store)
if ($WhatIf) {
    Write-Host '  -WhatIf: index.json not written'
    return
}
if (-not $changed) {
    Write-Host '  index.json already up to date'
    return
}
$out = [pscustomobject]@{ apps = [object[]]($apps | Sort-Object name) }
[System.IO.File]::WriteAllText($indexPath, ($out | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
Write-Host '  index.json written'
