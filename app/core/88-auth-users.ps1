# core\88-auth-users.ps1
#
# Real sign-in: a user, a password, and a second factor.
#
# The app used to have one shared token, printed in the console, which is fine for a
# desktop on loopback and wrong the moment you bind it to a Tailscale address. This
# is the upgrade: named users with PBKDF2-SHA256 passwords, TOTP as a second factor,
# signed session cookies that expire, and a lockout after repeated failures.
#
# Storage is `users.json` beside the settings: { secret, users[] }. The `secret` is
# the HMAC key for session cookies and is generated once - delete the file and every
# session and user goes with it, which is the honest way to reset.
#
# Deliberately no dependency: base32, TOTP and PBKDF2 are implemented here so the
# app does not need a Python or npm package to check a six-digit code.

function Get-AuthStorePath {
    param($S)
    $root = ''
    if ($S -and $S.Agent -and $S.Agent.Root) { $root = [string]$S.Agent.Root }
    if (-not $root -and $S -and $S.Root) { $root = [string]$S.Root }
    if (-not $root) { $root = (Get-Location).Path }
    return (Join-Path $root 'users.json')
}

function Read-AuthStore {
    # Always returns a usable object. A corrupt file is treated as empty rather than
    # crashing sign-in for ever - the worst case is that you must recreate a user
    # from the local machine.
    param($S)

    $path = Get-AuthStorePath $S
    $store = [pscustomobject]@{
        secret = ''
        users  = @()
    }
    if (Test-Path -LiteralPath $path) {
        try {
            $raw = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json
            $secret = [string]$raw.secret
            $users = @()
            foreach ($u in @($raw.users)) {
                if (-not $u -or -not $u.user) { continue }
                $users += [pscustomobject]@{
                    user      = [string]$u.user
                    name      = [string]$u.name
                    salt      = [string]$u.salt
                    hash      = [string]$u.hash
                    iter      = [int]$u.iter
                    totp      = [string]$u.totp
                    totpOn    = [bool]$u.totpOn
                    failed    = [int]$u.failed
                    lockUntil = [double]$u.lockUntil
                    created   = [double]$u.created
                    lastLogin = [double]$u.lastLogin
                    lastClient = [string]$u.lastClient
                    blocked   = [bool]$u.blocked
                }
            }
            $store = [pscustomobject]@{ secret = $secret; users = @($users) }
        } catch { }
    }
    if (-not $store.secret) {
        $bytes = New-Object byte[] 32
        [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
        $store.secret = [Convert]::ToBase64String($bytes)
    }
    return $store
}

function Save-AuthStore {
    param($S, $Store)

    $path = Get-AuthStorePath $S
    $out = [ordered]@{
        secret = [string]$Store.secret
        users  = @($Store.users | ForEach-Object {
            [ordered]@{
                user      = [string]$_.user
                name      = [string]$_.name
                salt      = [string]$_.salt
                hash      = [string]$_.hash
                iter      = [int]$_.iter
                totp      = [string]$_.totp
                totpOn    = [bool]$_.totpOn
                failed    = [int]$_.failed
                lockUntil = [double]$_.lockUntil
                created   = [double]$_.created
                lastLogin = [double]$_.lastLogin
                lastClient = [string]$_.lastClient
                blocked   = [bool]$_.blocked
            }
        })
    }
    try {
        ConvertTo-Json -InputObject $out -Depth 6 | Set-Content -LiteralPath $path -Encoding UTF8
        try {
            # Windows: keep it readable only by the account running the app.
            $acl = Get-Acl -LiteralPath $path
            $acl.SetAccessRuleProtection($true, $false)
            $acl.Access | ForEach-Object { $acl.RemoveAccessRule($_) | Out-Null }
            $me = if ($IsWindows) { [System.Security.Principal.WindowsIdentity]::GetCurrent().Name } else { [string]$env:USER }
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($me, 'FullControl', 'Allow')))
            Set-Acl -LiteralPath $path -AclObject $acl
        } catch { }
        return $true
    } catch { return $false }
}

# ---- base32 and TOTP ------------------------------------------------------

function ConvertTo-Base32 {
    param([byte[]]$Bytes)
    $alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'
    $sb = New-Object System.Text.StringBuilder
    $bits = 0; $value = 0
    foreach ($b in $Bytes) {
        $value = (($value -shl 8) -bor $b)
        $bits += 8
        while ($bits -ge 5) {
            $bits -= 5
            [void]$sb.Append($alphabet[($value -shr $bits) -band 31])
        }
    }
    if ($bits -gt 0) { [void]$sb.Append($alphabet[($value -shl (5 - $bits)) -band 31]) }
    return $sb.ToString()
}

function ConvertFrom-Base32 {
    param([string]$Text)
    $alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'
    $clean = ([string]$Text).ToUpperInvariant() -replace '[^A-Z2-7]', ''
    $out = New-Object System.Collections.Generic.List[byte]
    $bits = 0; $value = 0
    foreach ($ch in $clean.ToCharArray()) {
        $i = $alphabet.IndexOf([string]$ch)
        if ($i -lt 0) { continue }
        $value = (($value -shl 5) -bor $i)
        $bits += 5
        if ($bits -ge 8) {
            $bits -= 8
            $out.Add([byte](($value -shr $bits) -band 0xFF))
        }
    }
    return ,($out.ToArray())
}

function New-TotpSecret {
    # 20 bytes is the RFC 4226 recommendation for HMAC-SHA1.
    $bytes = New-Object byte[] 20
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    return (ConvertTo-Base32 $bytes)
}

function Get-TotpCode {
    param([string]$Secret, [double]$AtUnix = 0)

    if (-not $AtUnix) { $AtUnix = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
    $key = ConvertFrom-Base32 $Secret
    if (-not $key -or $key.Length -eq 0) { return '' }
    [uint64]$step = [uint64][math]::Floor($AtUnix / 30)
    $msg = New-Object byte[] 8
    for ($i = 7; $i -ge 0; $i--) { $msg[$i] = [byte]($step -band 0xFF); $step = $step -shr 8 }
    $hmac = New-Object System.Security.Cryptography.HMACSHA1(,$key)
    $digest = $hmac.ComputeHash($msg)
    $hmac.Dispose()
    $offset = $digest[19] -band 0x0F
    $code = (([int]$digest[$offset] -band 0x7F) -shl 24) -bor
            ([int]$digest[$offset + 1] -shl 16) -bor
            ([int]$digest[$offset + 2] -shl 8) -bor
            [int]$digest[$offset + 3]
    return (([int]($code % 1000000))).ToString('000000')
}

function Test-TotpCode {
    # ±30s of slack: phone clocks drift, and a code that was right a moment ago
    # should not lock somebody out.
    param([string]$Secret, [string]$Code, [double]$AtUnix = 0)

    $c = ([string]$Code) -replace '\D', ''
    if ($c.Length -ne 6 -or -not $Secret) { return $false }
    if (-not $AtUnix) { $AtUnix = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
    foreach ($d in @(-30, 0, 30)) {
        if ((Get-TotpCode $Secret ($AtUnix + $d)) -eq $c) { return $true }
    }
    return $false
}

function Get-TotpUri {
    # For an authenticator app's "manual entry" field. No QR image: generating one
    # needs an encoder, and a secret plus a URI is enough to set up a phone.
    param([string]$Secret, [string]$User, [string]$Issuer = 'poweragent')
    $u = [System.Uri]::EscapeDataString($User)
    $i = [System.Uri]::EscapeDataString($Issuer)
    return ('otpauth://totp/' + $i + ':' + $u + '?secret=' + $Secret + '&issuer=' + $i + '&algorithm=SHA1&digits=6&period=30')
}

# ---- passwords ------------------------------------------------------------

function New-PasswordRecord {
    # PBKDF2-SHA256, 210k iterations (OWASP's current floor for this construction).
    param([string]$Password, [int]$Iterations = 210000)

    if (-not $Password) { throw 'a password is required' }
    $salt = New-Object byte[] 16
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($salt)
    $kdf = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($Password, $salt, $Iterations, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    $hash = $kdf.GetBytes(32)
    $kdf.Dispose()
    return [pscustomobject]@{
        salt = [Convert]::ToBase64String($salt)
        hash = [Convert]::ToBase64String($hash)
        iter = $Iterations
    }
}

function Test-PasswordRecord {
    param([string]$Password, [string]$Salt, [string]$Hash, [int]$Iterations)

    if (-not $Password -or -not $Salt -or -not $Hash) { return $false }
    try {
        $saltBytes = [Convert]::FromBase64String($Salt)
        $want = [Convert]::FromBase64String($Hash)
        $kdf = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($Password, $saltBytes, [int]$Iterations, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
        $got = $kdf.GetBytes($want.Length)
        $kdf.Dispose()
        # Constant-time compare: a length-or-early-exit compare leaks the prefix.
        $diff = 0
        for ($i = 0; $i -lt $want.Length; $i++) { $diff = $diff -bor ($want[$i] -bxor $got[$i]) }
        return ($diff -eq 0)
    } catch { return $false }
}

# ---- sessions -------------------------------------------------------------

function New-AuthCookie {
    # payload.signature, both base64url. The payload says who and until when; the
    # signature proves this app issued it. No server-side session table, so a
    # restart does not sign you out.
    param($Store, [string]$User, [int]$Hours = 12)

    $exp = [DateTimeOffset]::UtcNow.AddHours([math]::Max(1, $Hours)).ToUnixTimeSeconds()
    $nonce = [guid]::NewGuid().ToString('N').Substring(0, 12)
    $payload = ([string]$User + '|' + $exp + '|' + $nonce)
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($payload))
    $b64 = $b64.TrimEnd('=').Replace('+', '-').Replace('/', '_')
    $key = [Convert]::FromBase64String([string]$Store.secret)
    $hmac = New-Object System.Security.Cryptography.HMACSHA256(,$key)
    $sig = [Convert]::ToBase64String($hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($b64)))
    $hmac.Dispose()
    $sig = $sig.TrimEnd('=').Replace('+', '-').Replace('/', '_')
    return ($b64 + '.' + $sig)
}

function Test-AuthCookie {
    # Returns the user name, or ''. Expiry is inside the signed payload, so a
    # tampered cookie cannot extend its own life.
    param($Store, [string]$Value)

    $v = [string]$Value
    if (-not $v -or $v.IndexOf('.') -lt 1) { return '' }
    $parts = $v.Split('.')
    if ($parts.Count -ne 2) { return '' }
    $b64 = $parts[0]; $sig = $parts[1]
    try {
        $key = [Convert]::FromBase64String([string]$Store.secret)
        $hmac = New-Object System.Security.Cryptography.HMACSHA256(,$key)
        $want = [Convert]::ToBase64String($hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($b64)))
        $hmac.Dispose()
        $want = $want.TrimEnd('=').Replace('+', '-').Replace('/', '_')
        if ($want -ne $sig) { return '' }
        $raw = $b64.Replace('-', '+').Replace('_', '/')
        switch ($raw.Length % 4) { 2 { $raw += '==' } 3 { $raw += '=' } }
        $payload = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($raw))
        $bits = $payload.Split('|')
        if ($bits.Count -lt 2) { return '' }
        $exp = [double]$bits[1]
        if ($exp -lt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) { return '' }
        return [string]$bits[0]
    } catch { return '' }
}

# ---- users ----------------------------------------------------------------

function Get-AuthUser {
    param($Store, [string]$User)
    foreach ($u in @($Store.users)) {
        if ($u.user -eq $User) { return $u }
    }
    return $null
}

function Test-AuthLocked {
    param($UserRecord)
    if (-not $UserRecord) { return $false }
    return ([double]$UserRecord.lockUntil -gt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
}

function Set-AuthUserPassword {
    # Creates the user if needed. The first user is the operator's; there is no role
    # system yet, so every user is an administrator - which is why the page says so.
    param($S, [string]$User, [string]$Password, [string]$Name = '')

    $u = ([string]$User).Trim()
    if ($u -notmatch '^[A-Za-z0-9._-]{2,32}$') { throw 'a user name is 2-32 characters: letters, digits, dot, dash, underscore' }
    if (([string]$Password).Length -lt 10) { throw 'a password must be at least 10 characters' }

    $store = Read-AuthStore $S
    $rec = Get-AuthUser $store $u
    $pw = New-PasswordRecord $Password
    if ($rec) {
        $rec.salt = $pw.salt; $rec.hash = $pw.hash; $rec.iter = $pw.iter
        if ($Name) { $rec.name = $Name }
    } else {
        $store.users = @($store.users) + @([pscustomobject]@{
            user = $u; name = $(if ($Name) { $Name } else { $u })
            salt = $pw.salt; hash = $pw.hash; iter = $pw.iter
            totp = ''; totpOn = $false; failed = 0; lockUntil = 0
            created = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); lastLogin = 0
            lastClient = ''; blocked = $false
        })
    }
    [void](Save-AuthStore $S $store)
    return $true
}

function Remove-AuthUser {
    param($S, [string]$User)
    $store = Read-AuthStore $S
    $store.users = @($store.users | Where-Object { $_.user -ne $User })
    [void](Save-AuthStore $S $store)
    return $true
}

function Update-AuthUser {
    # Change the display name and/or the password without touching the
    # authenticator. A password change applies to the next sign-in; an existing
    # signed cookie lasts until its expiry, so "sign out all devices" is the
    # button that ends those sessions.
    param($S, [string]$User, [string]$Name = '', [string]$Password = '')

    $store = Read-AuthStore $S
    $rec = Get-AuthUser $store $User
    if (-not $rec) { throw 'no such user' }
    if ($Name) { $rec.name = [string]$Name }
    if ($Password) {
        if (([string]$Password).Length -lt 10) { throw 'a password must be at least 10 characters' }
        $pw = New-PasswordRecord $Password
        $rec.salt = $pw.salt; $rec.hash = $pw.hash; $rec.iter = $pw.iter
    }
    [void](Save-AuthStore $S $store)
    return $true
}

function Rename-AuthUser {
    # Change the *sign-in* name, keeping the password, the authenticator and the
    # lockout state. The signed cookie carries the old name, so that account has
    # to sign in again afterwards; the caller is told when it renamed itself.
    param($S, [string]$Old, [string]$New)

    $oldU = ([string]$Old).Trim()
    $newU = ([string]$New).Trim()
    if ($newU -notmatch '^[A-Za-z0-9._-]{2,32}$') { throw 'a user name is 2-32 characters: letters, digits, dot, dash, underscore' }
    if ($newU -eq $oldU) { return $true }

    $store = Read-AuthStore $S
    $rec = Get-AuthUser $store $oldU
    if (-not $rec) { throw 'no such user' }
    if (Get-AuthUser $store $newU) { throw ('there is already an account called ' + $newU) }
    if ([string]$rec.name -eq $oldU -or -not $rec.name) { $rec.name = $newU }
    $rec.user = $newU
    [void](Save-AuthStore $S $store)
    return $true
}

function Unlock-AuthUser {
    param($S, [string]$User)
    $store = Read-AuthStore $S
    $rec = Get-AuthUser $store $User
    if (-not $rec) { throw 'no such user' }
    $rec.failed = 0
    $rec.lockUntil = 0
    [void](Save-AuthStore $S $store)
    return $true
}

function Set-AuthUserBlocked {
    # Blocking is a deliberate operator action, separate from the five-strike
    # lockout. A blocked account cannot sign in and its existing signed cookies
    # stop working on the next request (Test-RequestAuth checks the flag).
    param($S, [string]$User, [bool]$Blocked)
    $store = Read-AuthStore $S
    $rec = Get-AuthUser $store $User
    if (-not $rec) { throw 'no such user' }
    $rec.blocked = [bool]$Blocked
    [void](Save-AuthStore $S $store)
    return $true
}

function Clear-AuthSessions {
    # The signed cookies carry no server-side table, so the only way to revoke
    # every one is to change the signing key. Every user has to sign in again.
    param($S)
    $store = Read-AuthStore $S
    $bytes = New-Object byte[] 32
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $store.secret = [Convert]::ToBase64String($bytes)
    [void](Save-AuthStore $S $store)
    return $true
}

function Get-AuthJobsDir {
    param($S)
    $dir = ''
    if ($S -and $S.Agent -and $S.Agent.JobsDir) { $dir = [string]$S.Agent.JobsDir }
    elseif ($S -and $S.Agent -and $S.Agent.Root) { $dir = Join-Path ([string]$S.Agent.Root) 'jobs' }
    elseif ($S -and $S.Root) { $dir = Join-Path ([string]$S.Root) 'jobs' }
    else { $dir = Join-Path (Split-Path $PSScriptRoot -Parent) 'jobs' }
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return $dir
}

function Test-IpInCidr {
    # IPv4 and IPv6, so the tailnet list and a local /24 use the same code.
    param([string]$Ip, [string]$Cidr)
    $ipObj = $null
    if (-not [System.Net.IPAddress]::TryParse($Ip, [ref]$ipObj)) { return $false }
    $parts = ([string]$Cidr).Split('/')
    $netObj = $null
    if (-not [System.Net.IPAddress]::TryParse($parts[0], [ref]$netObj)) { return $false }
    if ($ipObj.AddressFamily -ne $netObj.AddressFamily) { return $false }
    $bits = $(if ($parts.Count -gt 1) { [int]$parts[1] } elseif ($ipObj.AddressFamily -eq 'InterNetwork') { 32 } else { 128 })
    if ($bits -lt 0) { $bits = 0 }
    $ipBytes = $ipObj.GetAddressBytes()
    $netBytes = $netObj.GetAddressBytes()
    $full = [int][math]::Floor($bits / 8)
    $rem = $bits % 8
    for ($i = 0; $i -lt $full; $i++) {
        if ($ipBytes[$i] -ne $netBytes[$i]) { return $false }
    }
    if ($rem -gt 0) {
        $mask = [byte](([math]::Pow(2, $rem) - 1) * [math]::Pow(2, 8 - $rem))
        if (($ipBytes[$full] -band $mask) -ne ($netBytes[$full] -band $mask)) { return $false }
    }
    return $true
}

function Test-AuthAccess {
    # Reachability, before the login page. Loopback is always allowed, so a bad
    # CIDR cannot lock the desktop out; deny wins over allow for everyone else.
    param($S, $Origin)

    if ([bool]$Origin.loopback) { return [pscustomobject]@{ allowed = $true; reason = 'this machine' } }
    $client = [string]$Origin.client
    if (-not $client.Trim()) { return [pscustomobject]@{ allowed = $true; reason = 'no client address' } }

    $deny = @(([string](Get-ConfigValue $S 'auth.denyCidrs')) -split '[,;\s]+' | Where-Object { $_.Trim() })
    foreach ($cidr in $deny) {
        if (Test-IpInCidr $client $cidr.Trim()) {
            return [pscustomobject]@{ allowed = $false; reason = ('client ' + $client + ' is in the blocked list (' + $cidr.Trim() + ')') }
        }
    }
    $allow = @(([string](Get-ConfigValue $S 'auth.allowCidrs')) -split '[,;\s]+' | Where-Object { $_.Trim() })
    if ($allow.Count) {
        foreach ($cidr in $allow) {
            if (Test-IpInCidr $client $cidr.Trim()) {
                return [pscustomobject]@{ allowed = $true; reason = ('client ' + $client + ' is allowed by ' + $cidr.Trim()) }
            }
        }
        return [pscustomobject]@{ allowed = $false; reason = ('client ' + $client + ' is not in auth.allowCidrs') }
    }
    return [pscustomobject]@{ allowed = $true; reason = 'no allow list' }
}

function Write-AuthEvent {
    # One JSON line per attempt or denial. Rotating, so a brute-force attempt
    # cannot fill the disk; the Security panel and jobs\auth.log read the same.
    param($S, [string]$Result, [string]$User = '', [string]$Client = '', [bool]$Tls = $false, [string]$Reason = '')

    try {
        $dir = Get-AuthJobsDir $S
        if (-not (Get-Command Write-RotatingLog -CommandType Function -ErrorAction SilentlyContinue)) {
            try { Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'logs.psm1') -DisableNameChecking -WarningAction SilentlyContinue } catch { }
        }
        $entry = [pscustomobject]@{
            ts     = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            iso    = (Get-Date).ToString('s')
            user   = [string]$User
            client = [string]$Client
            tls    = [bool]$Tls
            result = [string]$Result
            reason = [string]$Reason
        }
        Write-RotatingLog -Path (Join-Path $dir 'auth.log') -Text ($entry | ConvertTo-Json -Compress) -MaxBytes 2MB -Keep 5
    } catch { }
}

function Get-AuthLog {
    param($S, [int]$Limit = 100)
    $path = Join-Path (Get-AuthJobsDir $S) 'auth.log'
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    $lines = @(Get-Content -LiteralPath $path -Tail ([Math]::Max(1, [Math]::Min(1000, $Limit))) -ErrorAction SilentlyContinue)
    $out = @()
    foreach ($line in $lines) {
        try { $out += ($line | ConvertFrom-Json) } catch { }
    }
    return @($out)
}

function Send-AuthAlert {
    # Best-effort, and never allowed to break a sign-in. One alert per ten
    # minutes, written to jobs\auth-alerts.log first so a delivery failure is
    # still visible. WhatsApp goes straight to the bridge; email uses the Graph
    # module if it is loaded (no token, no email - the log is the fallback).
    param($S, [string]$Subject, [string]$Text = '', [string]$Client = '')

    if ($script:AuthAlertAt -and ((Get-Date) - $script:AuthAlertAt).TotalMinutes -lt 10) { return }
    $script:AuthAlertAt = Get-Date

    $dir = Get-AuthJobsDir $S
    $line = ('{0}  {1}  {2}' -f (Get-Date).ToString('s'), $Subject, $Text)
    try {
        if (-not (Get-Command Write-RotatingLog -CommandType Function -ErrorAction SilentlyContinue)) {
            try { Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'logs.psm1') -DisableNameChecking -WarningAction SilentlyContinue } catch { }
        }
        Write-RotatingLog -Path (Join-Path $dir 'auth-alerts.log') -Text $line -MaxBytes 1MB -Keep 3
    } catch { }

    $wa = ''
    try { $wa = [string](Get-ConfigValue $S 'auth.alertWhatsApp') } catch { }
    if ($wa.Trim()) {
        try {
            Invoke-RestMethod -Uri 'http://127.0.0.1:8120/send' -Method POST -ContentType 'application/json' `
                -Body (@{ to = $wa.Trim(); text = ($Subject + "`n" + $Text) } | ConvertTo-Json -Compress) -TimeoutSec 8 | Out-Null
        } catch { }
    }

    $mail = ''
    try { $mail = [string](Get-ConfigValue $S 'auth.alertEmail') } catch { }
    if ($mail.Trim()) {
        try {
            $mod = Get-Module -Name graph -ErrorAction SilentlyContinue | Select-Object -Last 1
            if (-not $mod) {
                try {
                    Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'modules\graph\graph.psm1') -DisableNameChecking -WarningAction SilentlyContinue
                    $mod = Get-Module -Name graph -ErrorAction SilentlyContinue | Select-Object -Last 1
                } catch { }
            }
            if ($mod) {
                $agent = $S.Agent
                $payload = [pscustomobject]@{ to = $mail.Trim(); subject = $Subject; body = $Text }
                & $mod {
                    param($a, $o)
                    if (Get-Command Invoke-MailSendTool -ErrorAction SilentlyContinue) {
                        Invoke-MailSendTool -A $a -Job $null -ArgsObj $o
                    }
                } $agent $payload | Out-Null
            }
        } catch { }
    }
}

function Get-AuthState {
    # What the Security panel shows: who is signed in, which users exist, and
    # whether this install is reachable from anywhere but this machine.
    param($S, [string]$CurrentUser = '')

    $store = Read-AuthStore $S
    return [pscustomobject]@{
        ok        = $true
        user      = [string]$CurrentUser
        # Read from the config, not from a $S property: the POST responses embed
        # this object too, and the GET route used to be the only caller that
        # patched localOpen back in - so the panel showed "off" right after
        # adding a user, while the desktop was still open.
        localOpen = [bool](Get-ConfigValue $S 'auth.localOpen')
        authOn    = [bool]$S.AuthRequired
        bind      = [string]$S.BindAddress
        count     = @($store.users).Count
        users     = @($store.users | ForEach-Object {
            [pscustomobject]@{
                user      = $_.user
                name      = $_.name
                mfa       = [bool]$_.totpOn
                locked    = ([double]$_.lockUntil -gt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
                blocked   = [bool]$_.blocked
                lastLogin = [double]$_.lastLogin
                lastClient = [string]$_.lastClient
                created   = [double]$_.created
            }
        })
    }
}

# Dot-sourced into poweragent.psm1: the functions live in the same scope as the
# routes that use them, so there is nothing to export. (An Export-ModuleMember here
# would fight the loader's own list in poweragent.psm1.)
