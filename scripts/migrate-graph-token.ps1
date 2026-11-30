# migrate-graph-token.ps1
#
# Move a signed-in Microsoft 365 session from a Windows PowerAgent install into
# the container. Run this ON WINDOWS, with pwsh (needs .NET's AesGcm).
#
#   pwsh -File .\scripts\migrate-graph-token.ps1 `
#        -Source  D:\ocg\poweragent\jobs\graph-tokens.json `
#        -KeyFile Z:\secrets.key `
#        -Out     Z:\graph-import.json
#
# Get the key file out of the volume first (on the host):
#   docker run --rm -v debbiev2_debbiev2-state:/d alpine \
#     cat /d/data/secrets.key > /home/user/secrets.key
#
# Then load the result (and delete both temp files):
#   docker run --rm -v debbiev2_debbiev2-state:/d -v /home/user:/h alpine \
#     sh -c 'cp /h/graph-import.json /d/jobs/graph-tokens.json && chmod 600 /d/jobs/graph-tokens.json'
#
# The Windows blob is DPAPI (this user, this machine); the container blob is
# AES-256-GCM with the volume key. Nothing is written back to the Windows copy.

param(
    [Parameter(Mandatory)][string]$Source,
    [Parameter(Mandatory)][string]$KeyFile,
    [Parameter(Mandatory)][string]$Out
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Security

$j = Get-Content -Raw -LiteralPath $Source | ConvertFrom-Json
$key = [System.IO.File]::ReadAllBytes($KeyFile)
if ($key.Length -ne 32) { throw "unexpected key length $($key.Length)" }

function Unprotect-Dpapi([string]$b64) {
    $enc = [Convert]::FromBase64String($b64)
    $bytes = [System.Security.Cryptography.ProtectedData]::Unprotect(
        $enc, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
    [System.Text.Encoding]::UTF8.GetString($bytes)
}

function Protect-Aes([string]$text) {
    $plain = [System.Text.Encoding]::UTF8.GetBytes($text)
    $nonce = [byte[]]::new(12)
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($nonce)
    $rng.Dispose()
    $tag = [byte[]]::new(16)
    $cipher = [byte[]]::new($plain.Length)
    $aes = [System.Security.Cryptography.AesGcm]::new($key, 16)
    try { $aes.Encrypt($nonce, $plain, $cipher, $tag) } finally { $aes.Dispose() }
    $blob = [byte[]]::new(12 + 16 + $cipher.Length)
    [Array]::Copy($nonce, 0, $blob, 0, 12)
    [Array]::Copy($tag, 0, $blob, 12, 16)
    [Array]::Copy($cipher, 0, $blob, 28, $cipher.Length)
    'lin1:' + [Convert]::ToBase64String($blob)
}

$refresh = Unprotect-Dpapi ([string]$j.refresh)
$secret = Unprotect-Dpapi ([string]$j.secret)
if (-not $refresh) { throw 'the refresh token decrypted to nothing' }

$outDoc = [ordered]@{
    account   = [string]$j.account
    scope     = [string]$j.scope
    saved     = [string]$j.saved
    authority = [string]$j.authority
    clientId  = [string]$j.clientId
    tenant    = [string]$j.tenant
    refresh   = Protect-Aes $refresh
    secret    = Protect-Aes $secret
}
[System.IO.File]::WriteAllText($Out, ($outDoc | ConvertTo-Json -Depth 3),
    (New-Object System.Text.UTF8Encoding($false)))
Write-Host ("migrated " + $outDoc.account + " -> " + $Out)
