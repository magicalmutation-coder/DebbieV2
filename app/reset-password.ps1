# reset-password.ps1 - local recovery for the sign-in account.
#
# Run it on the machine that runs poweragent. It does not need the server: the
# users live in users.json beside this file, and the running server reads that
# file on the next sign-in. The authenticator is untouched, so a password reset
# does not silently drop the second factor.
#
#   pwsh -File .\reset-password.ps1 -List
#   pwsh -File .\reset-password.ps1 -User owner
#
# The prompt is a SecureString; nothing is echoed. If the user does not exist it
# is created with the password and must then get an authenticator in
# Settings > Security before a remote sign-in is allowed.

param(
    [string]$User,
    [string]$Password,
    [switch]$List
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
. (Join-Path $root 'core\88-auth-users.ps1')

$S = [pscustomobject]@{ Agent = [pscustomobject]@{ Root = $root } }

if ($List) {
    $store = Read-AuthStore $S
    if (-not @($store.users).Count) {
        Write-Host 'No users yet. Create one with: pwsh -File .\reset-password.ps1 -User <name>'
        exit 0
    }
    $store.users | Select-Object user, name, @{ n = 'mfa'; e = { if ($_.totpOn) { 'on' } else { 'no' } } }, @{ n = 'locked'; e = { ([double]$_.lockUntil -gt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) } }, lastLogin | Format-Table -AutoSize
    exit 0
}

if (-not $User) { $User = (Read-Host 'User name').Trim() }
if (-not $User) { throw 'a user name is required' }

if (-not $Password) {
    $secure = Read-Host -AsSecureString ('New password for ' + $User + ' (10+ characters)')
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { $Password = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

$store = Read-AuthStore $S
$exists = [bool](Get-AuthUser $store $User)
if ($exists) {
    [void](Update-AuthUser $S $User '' $Password)
    Write-Host ('Password reset for ' + $User + '. The authenticator, if any, is unchanged.')
} else {
    [void](Set-AuthUserPassword $S $User $Password $User)
    Write-Host ('Created ' + $User + '. Set up its authenticator in Settings > Security before signing in from another device.')
}
