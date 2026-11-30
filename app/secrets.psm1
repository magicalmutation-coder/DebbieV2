# secrets.psm1
#
# Protect small credentials at rest: the Graph refresh token, stored site
# passwords and TOTP secrets. Windows keeps the original DPAPI format so
# existing blobs still read. Linux has no DPAPI, so it uses AES-256-GCM with a
# key file beside the data.
#
# The key lives in data\secrets.key (which is /data/data/secrets.key in the
# container, so it travels with the volume). Losing it means the blobs are
# unreadable: sign in again rather than trying to recover them.

function Get-SecretKeyPath {
    if ($env:PA_SECRET_KEY_FILE) { return [string]$env:PA_SECRET_KEY_FILE }
    return (Join-Path $PSScriptRoot 'data\secrets.key')
}

function Get-SecretKey {
    $path = Get-SecretKeyPath
    if (Test-Path -LiteralPath $path) {
        $key = [System.IO.File]::ReadAllBytes($path)
        if ($key.Length -ge 16) { return $key }
    }
    $dir = Split-Path -Path $path -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $key = [byte[]]::new(32)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($key)
    [System.IO.File]::WriteAllBytes($path, $key)
    if (-not $IsWindows) {
        try { & chmod 600 $path 2>$null | Out-Null } catch { }
    }
    return $key
}

function Get-SecretBackend {
    if ($IsWindows) { return 'dpapi' }
    return 'aes-gcm'
}

function Protect-SecretText {
    param([string]$Text)
    if (-not $Text) { return '' }

    if ($IsWindows) {
        Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        $enc = [System.Security.Cryptography.ProtectedData]::Protect(
            $bytes, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
        return [Convert]::ToBase64String($enc)
    }

    $key = Get-SecretKey
    $plain = [System.Text.Encoding]::UTF8.GetBytes($Text)
    $nonce = [byte[]]::new(12)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($nonce)
    $tag = [byte[]]::new(16)
    $cipher = [byte[]]::new($plain.Length)
    $aes = [System.Security.Cryptography.AesGcm]::new($key, 16)
    try {
        $aes.Encrypt($nonce, $plain, $cipher, $tag)
    } finally {
        $aes.Dispose()
    }
    $blob = [byte[]]::new($nonce.Length + $tag.Length + $cipher.Length)
    [Array]::Copy($nonce, 0, $blob, 0, $nonce.Length)
    [Array]::Copy($tag, 0, $blob, $nonce.Length, $tag.Length)
    [Array]::Copy($cipher, 0, $blob, $nonce.Length + $tag.Length, $cipher.Length)
    return 'lin1:' + [Convert]::ToBase64String($blob)
}

function Unprotect-SecretText {
    param([string]$B64)
    if (-not $B64) { return '' }

    if ($B64.StartsWith('lin1:')) {
        $blob = [Convert]::FromBase64String($B64.Substring(5))
        if ($blob.Length -lt 29) { throw 'the secret blob is truncated' }
        $nonce = [byte[]]::new(12)
        $tag = [byte[]]::new(16)
        $cipher = [byte[]]::new($blob.Length - 28)
        [Array]::Copy($blob, 0, $nonce, 0, 12)
        [Array]::Copy($blob, 12, $tag, 0, 16)
        [Array]::Copy($blob, 28, $cipher, 0, $cipher.Length)
        $plain = [byte[]]::new($cipher.Length)
        $aes = [System.Security.Cryptography.AesGcm]::new((Get-SecretKey), 16)
        try {
            $aes.Decrypt($nonce, $cipher, $tag, $plain)
        } finally {
            $aes.Dispose()
        }
        return [System.Text.Encoding]::UTF8.GetString($plain)
    }

    if (-not $IsWindows) {
        throw 'this secret was protected with Windows DPAPI and cannot be read on Linux; set it again here'
    }

    Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
    $enc = [Convert]::FromBase64String($B64)
    $bytes = [System.Security.Cryptography.ProtectedData]::Unprotect(
        $enc, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
    return [System.Text.Encoding]::UTF8.GetString($bytes)
}

Export-ModuleMember -Function @(
    'Protect-SecretText', 'Unprotect-SecretText', 'Get-SecretBackend', 'Get-SecretKeyPath'
)
