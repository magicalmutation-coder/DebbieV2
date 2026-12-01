# modules\gameusers\gameusers.psm1
#
# The player directory: one identity per person who plays, stored in the same
# jobs\games.db the Game House uses ("one db for game ids"). Separate from the
# operator account in users.json: an operator may be linked later, but a player
# can never reach the agent, settings or jobs.
#
# This module owns:
#   * the people table (name, contact fields, status, notes, password, TOTP);
#   * the admin routes the Settings > Game users page uses;
#   * a public sign-in route and a signed, HttpOnly session cookie, so a game
#     can be told who is playing without ever seeing a password.
#
# The games still have their own logins today; wiring them to read this
# identity is the next phase (docs/IDENTITY.md).

$script:AppRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$script:HttpModule = Join-Path $script:AppRoot 'http.psm1'
if (Test-Path -LiteralPath $script:HttpModule) {
    Import-Module $script:HttpModule -Force -DisableNameChecking -WarningAction SilentlyContinue
}

$script:PeopleDbReady = $false

function Get-PeopleSqlite {
    $cmd = Get-Command 'sqlite3' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $exe = Join-Path (Join-Path $script:AppRoot 'vendor\sqlite') 'sqlite3.exe'
    if (Test-Path -LiteralPath $exe) { return $exe }
    throw 'sqlite3 is missing (not on PATH and no vendor binary)'
}

function Get-PeopleDbPath {
    return (Join-Path (Join-Path $script:AppRoot 'jobs') 'games.db')
}

function ConvertTo-PeopleSql {
    param($Value)
    if ($null -eq $Value) { return 'NULL' }
    return "'" + ([string]$Value).Replace("'", "''") + "'"
}

function Get-PeopleNow {
    return ((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))
}

function Invoke-PeopleQuery {
    param([string]$Sql)
    $out = & (Get-PeopleSqlite) -json (Get-PeopleDbPath) $Sql 2>&1
    if ($LASTEXITCODE -ne 0) { throw ('people db: ' + ($out | Out-String)) }
    if (-not $out) { return @() }
    try { return @(($out -join "`n") | ConvertFrom-Json) } catch { return @() }
}

function Invoke-PeopleExec {
    param([string]$Sql)
    $out = & (Get-PeopleSqlite) (Get-PeopleDbPath) $Sql 2>&1
    if ($LASTEXITCODE -ne 0) { throw ('people db: ' + ($out | Out-String)) }
    return $out
}

function Confirm-PeopleDb {
    if ($script:PeopleDbReady) { return }
    $sql = @'
CREATE TABLE IF NOT EXISTS people (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL COLLATE NOCASE UNIQUE,
    display TEXT,
    email TEXT,
    phone TEXT,
    country TEXT,
    status TEXT NOT NULL DEFAULT 'active',
    notes TEXT,
    salt TEXT,
    hash TEXT,
    iter INTEGER NOT NULL DEFAULT 120000,
    totp TEXT DEFAULT '',
    totp_on INTEGER NOT NULL DEFAULT 0,
    failed INTEGER NOT NULL DEFAULT 0,
    lock_until TEXT DEFAULT '',
    created TEXT NOT NULL,
    seen TEXT
);
CREATE TABLE IF NOT EXISTS people_meta (k TEXT PRIMARY KEY, v TEXT);
CREATE TABLE IF NOT EXISTS people_log (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    at TEXT NOT NULL,
    name TEXT,
    action TEXT NOT NULL,
    detail TEXT,
    ip TEXT
);
CREATE INDEX IF NOT EXISTS people_log_name ON people_log(name);
'@
    [void](Invoke-PeopleExec $sql)
    $script:PeopleDbReady = $true
}

# ---- credentials ------------------------------------------------------------

function New-PersonPasswordRecord {
    # PBKDF2-SHA256, same shape as the operator store: salt, hash, iterations.
    param([string]$Password)
    $salt = New-Object byte[] 16
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($salt)
    $iter = 120000
    $kdf = [System.Security.Cryptography.Rfc2898DeriveBytes]::new(
        $Password, $salt, $iter, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    $hash = $kdf.GetBytes(32)
    return [pscustomobject]@{
        salt = [Convert]::ToBase64String($salt)
        hash = [Convert]::ToBase64String($hash)
        iter = $iter
    }
}

function Test-PersonPassword {
    param([string]$Password, [string]$Salt, [string]$Hash, [int]$Iter)
    try {
        $saltBytes = [Convert]::FromBase64String($Salt)
        if ($Iter -le 0) { $Iter = 120000 }
        $kdf = [System.Security.Cryptography.Rfc2898DeriveBytes]::new(
            $Password, $saltBytes, $Iter, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
        $got = [Convert]::ToBase64String($kdf.GetBytes(32))
        if ($got.Length -ne $Hash.Length) { return $false }
        $r = 0
        for ($i = 0; $i -lt $got.Length; $i++) { $r = $r -bor ([int][char]$got[$i] -bxor [int][char]$Hash[$i]) }
        return ($r -eq 0)
    } catch { return $false }
}

function ConvertFrom-PersonBase32 {
    param([string]$Text)
    $alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'
    $bits = ''
    foreach ($ch in ([string]$Text).ToUpperInvariant().ToCharArray()) {
        $ix = $alphabet.IndexOf($ch)
        if ($ix -lt 0) { continue }
        $bits += [Convert]::ToString($ix, 2).PadLeft(5, '0')
    }
    $bytes = New-Object System.Collections.Generic.List[byte]
    for ($i = 0; $i + 8 -le $bits.Length; $i += 8) {
        $bytes.Add([Convert]::ToByte($bits.Substring($i, 8), 2))
    }
    return $bytes.ToArray()
}

function Get-PersonTotp {
    param([string]$Secret, [long]$Counter)
    $key = ConvertFrom-PersonBase32 $Secret
    if (-not $key -or $key.Length -eq 0) { return '' }
    $msg = New-Object byte[] 8
    $n = [long]$Counter
    for ($i = 7; $i -ge 0; $i--) { $msg[$i] = [byte]($n -band 0xff); $n = $n -shr 8 }
    $hmac = [System.Security.Cryptography.HMACSHA1]::new([byte[]]$key)
    try { $h = $hmac.ComputeHash($msg) } finally { $hmac.Dispose() }
    $off = $h[19] -band 0x0f
    $bin = (($h[$off] -band 0x7f) -shl 24) -bor ($h[$off + 1] -shl 16) -bor ($h[$off + 2] -shl 8) -bor $h[$off + 3]
    return ('{0:D6}' -f ($bin % 1000000))
}

function Test-PersonTotp {
    param([string]$Secret, [string]$Code)
    $code = ([string]$Code).Trim() -replace '\s', ''
    if ($code -notmatch '^\d{6}$') { return $false }
    $counter = [long][Math]::Floor([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() / 30)
    foreach ($w in @(-1, 0, 1)) {
        if ((Get-PersonTotp $Secret ($counter + $w)) -eq $code) { return $true }
    }
    return $false
}

# ---- session cookie ---------------------------------------------------------

function Get-PeopleCookieKey {
    $rows = @(Invoke-PeopleQuery "SELECT v FROM people_meta WHERE k='cookie-key'")
    if ($rows.Count -and $rows[0].v) { return [Convert]::FromBase64String([string]$rows[0].v) }
    $bytes = New-Object byte[] 32
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $b64 = [Convert]::ToBase64String($bytes)
    [void](Invoke-PeopleExec ("INSERT OR REPLACE INTO people_meta (k,v) VALUES ('cookie-key'," + (ConvertTo-PeopleSql $b64) + ')'))
    return $bytes
}

function Get-PersonSignature {
    param([string]$Payload, [byte[]]$Key)
    $hmac = [System.Security.Cryptography.HMACSHA256]::new($Key)
    try { $sig = $hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Payload)) } finally { $hmac.Dispose() }
    return [Convert]::ToBase64String($sig).Replace('+', '-').Replace('/', '_').TrimEnd('=')
}

function New-PersonCookie {
    param([int]$Id)
    $exp = [DateTimeOffset]::UtcNow.AddDays(7).ToUnixTimeSeconds()
    $payload = ('{0}.{1}' -f $Id, $exp)
    $sig = Get-PersonSignature -Payload $payload -Key (Get-PeopleCookieKey)
    return ('pa_person=' + $payload + '.' + $sig + '; Path=/; HttpOnly; SameSite=Lax; Max-Age=604800')
}

function Get-PersonFromRequest {
    param($Ctx)
    try { $raw = [string]$Ctx.Request.Cookies['pa_person'].Value } catch { return $null }
    if (-not $raw) { return $null }
    $parts = $raw.Split('.')
    if ($parts.Count -lt 3) { return $null }
    $sig = $parts[$parts.Count - 1]
    $exp = [long]$parts[$parts.Count - 2]
    $id = [int]$parts[0]
    $payload = ('{0}.{1}' -f $id, $exp)
    if ((Get-PersonSignature -Payload $payload -Key (Get-PeopleCookieKey)) -ne $sig) { return $null }
    if ($exp -lt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) { return $null }
    $rows = @(Invoke-PeopleQuery ('SELECT * FROM people WHERE id=' + $id + " AND status='active'"))
    if (-not $rows.Count) { return $null }
    return $rows[0]
}

function New-BridgeToken {
    # A short-lived hand-off to one game. Signed with the same service token the
    # game already holds, so the game can verify it without learning anything
    # else. It carries no password - only who is playing and for how long.
    param([int]$Id, [string]$Name, [string]$Game)

    $secret = [string]$env:PA_STARLANES_AGENT_TOKEN
    if (-not $secret) { throw 'no bridge secret configured (PA_STARLANES_AGENT_TOKEN)' }
    $payload = [pscustomobject]@{
        t = 'person'; id = $Id; name = $Name; game = $Game
        exp = [DateTimeOffset]::UtcNow.AddSeconds(90).ToUnixTimeSeconds()
    } | ConvertTo-Json -Compress
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($payload)).Replace('+', '-').Replace('/', '_').TrimEnd('=')
    $hmac = [System.Security.Cryptography.HMACSHA256]::new([System.Text.Encoding]::UTF8.GetBytes($secret))
    try { $sig = $hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($b64)) } finally { $hmac.Dispose() }
    $sigB64 = [Convert]::ToBase64String($sig).Replace('+', '-').Replace('/', '_').TrimEnd('=')
    return ($b64 + '.' + $sigB64)
}

function Get-BridgePort {
    param([string]$Game)
    if ($Game -eq 'starlanes') {
        $p = 0
        if ([int]::TryParse([string]$env:PA_STARLANES_PORT, [ref]$p) -and $p -gt 0) { return $p }
        return 3100
    }
    return 0
}

function Write-PeopleLog {
    param($Ctx, [string]$Name, [string]$Action, [string]$Detail)
    $ip = ''
    try { $ip = [string]$Ctx.Request.RemoteEndPoint.Address } catch { }
    $sql = 'INSERT INTO people_log (at,name,action,detail,ip) VALUES (' +
        (ConvertTo-PeopleSql (Get-PeopleNow)) + ',' + (ConvertTo-PeopleSql $Name) + ',' +
        (ConvertTo-PeopleSql $Action) + ',' + (ConvertTo-PeopleSql $Detail) + ',' + (ConvertTo-PeopleSql $ip) + ')'
    try { [void](Invoke-PeopleExec $sql) } catch { }
}

# ---- admin routes -----------------------------------------------------------

function Get-PeopleList {
    # The leading comma keeps an empty result an empty array, not $null: a route
    # that returns null makes the page say "could not read" on a fresh install.
    return ,@(Invoke-PeopleQuery 'SELECT id,name,display,email,phone,country,status,notes,totp_on,created,seen FROM people ORDER BY name COLLATE NOCASE')
}

function Find-PersonByName {
    param([string]$Name)
    $rows = @(Invoke-PeopleQuery ('SELECT * FROM people WHERE name=' + (ConvertTo-PeopleSql $Name)))
    if ($rows.Count) { return $rows[0] }
    return $null
}

function Add-Person {
    param([string]$Name, [string]$Display, [string]$Email, [string]$Phone, [string]$Country, [string]$Password, [string]$Notes)

    $name = ([string]$Name).Trim()
    if ($name -notmatch '^[A-Za-z0-9._-]{2,32}$') { throw 'a player name is 2-32 characters: letters, digits, dot, dash, underscore' }
    if (([string]$Password).Length -lt 10) { throw 'a password must be at least 10 characters' }
    if (Find-PersonByName $name) { throw ('there is already a player called ' + $name) }

    $pw = New-PersonPasswordRecord $Password
    $sql = 'INSERT INTO people (name,display,email,phone,country,status,notes,salt,hash,iter,created) VALUES (' +
        (ConvertTo-PeopleSql $name) + ',' + (ConvertTo-PeopleSql $(if ($Display) { $Display } else { $name })) + ',' +
        (ConvertTo-PeopleSql $Email) + ',' + (ConvertTo-PeopleSql $Phone) + ',' + (ConvertTo-PeopleSql $Country) + ',' +
        "'active'," + (ConvertTo-PeopleSql $Notes) + ',' + (ConvertTo-PeopleSql $pw.salt) + ',' +
        (ConvertTo-PeopleSql $pw.hash) + ',' + $pw.iter + ',' + (ConvertTo-PeopleSql (Get-PeopleNow)) + ')'
    [void](Invoke-PeopleExec $sql)
    $rows = @(Invoke-PeopleQuery ('SELECT id FROM people WHERE name=' + (ConvertTo-PeopleSql $name)))
    return $(if ($rows.Count) { [int]$rows[0].id } else { 0 })
}

function Set-PersonFields {
    param([int]$Id, $Fields)
    $sets = @()
    foreach ($k in @('display', 'email', 'phone', 'country', 'notes')) {
        if ($Fields.ContainsKey($k)) {
            $sets += ($k + '=' + (ConvertTo-PeopleSql ([string]$Fields[$k])))
        }
    }
    if (-not $sets.Count) { return }
    [void](Invoke-PeopleExec ('UPDATE people SET ' + ($sets -join ', ') + ' WHERE id=' + $Id))
}

function Set-PersonPassword {
    param([int]$Id, [string]$Password)
    if (([string]$Password).Length -lt 10) { throw 'a password must be at least 10 characters' }
    $pw = New-PersonPasswordRecord $Password
    [void](Invoke-PeopleExec ('UPDATE people SET salt=' + (ConvertTo-PeopleSql $pw.salt) +
        ', hash=' + (ConvertTo-PeopleSql $pw.hash) + ', iter=' + $pw.iter +
        ", failed=0, lock_until='' WHERE id=" + $Id))
}

function Get-PersonById {
    param([int]$Id)
    $rows = @(Invoke-PeopleQuery ('SELECT * FROM people WHERE id=' + $Id))
    if ($rows.Count) { return $rows[0] }
    return $null
}

function Invoke-PersonLogin {
    param($Ctx, [string]$Name, [string]$Password, [string]$Code)

    $name = ([string]$Name).Trim()
    $row = Find-PersonByName $name
    $fail = { param($why) Write-PeopleLog $Ctx $name 'login-fail' $why; [pscustomobject]@{ ok = $false; error = 'wrong name or password' } }

    if (-not $row) { return (& $fail 'no such player') }
    if ([string]$row.status -ne 'active') { return (& $fail ('status ' + $row.status)) }
    if ($row.lock_until -and ([string]$row.lock_until) -gt (Get-PeopleNow)) {
        return [pscustomobject]@{ ok = $false; error = 'too many attempts - try again later' }
    }
    if (-not (Test-PersonPassword $Password ([string]$row.salt) ([string]$row.hash) ([int]$row.iter))) {
        $failed = [int]$row.failed + 1
        $lock = ''
        if ($failed -ge 5) {
            $lock = (Get-Date).ToUniversalTime().AddMinutes(5).ToString('yyyy-MM-ddTHH:mm:ssZ')
        }
        [void](Invoke-PeopleExec ('UPDATE people SET failed=' + $failed + ', lock_until=' + (ConvertTo-PeopleSql $lock) + ' WHERE id=' + [int]$row.id))
        return (& $fail ('bad password (' + $failed + ')'))
    }
    if ([int]$row.totp_on -eq 1) {
        if (-not (Test-PersonTotp ([string]$row.totp) $Code)) {
            return (& $fail 'bad authenticator code')
        }
    }
    $now = Get-PeopleNow
    # Double quotes here: inside a single-quoted PowerShell string '' is an
    # escaped quote, so the SQL would lose the empty-string literal.
    [void](Invoke-PeopleExec ("UPDATE people SET failed=0, lock_until='', seen=" + (ConvertTo-PeopleSql $now) + ' WHERE id=' + [int]$row.id))
    Write-PeopleLog $Ctx ([string]$row.name) 'login' ''
    $Ctx.Response.Headers.Add('Set-Cookie', (New-PersonCookie ([int]$row.id)))
    return [pscustomobject]@{
        ok = $true
        person = [pscustomobject]@{ id = [int]$row.id; name = [string]$row.name; display = [string]$row.display }
    }
}

# ---- routes -----------------------------------------------------------------

function Send-PeopleJson {
    param($Ctx, $Value, [int]$Status = 200)
    Send-JsonResponse $Ctx $Value $Status
}

function Invoke-ModuleRoute {
    param($S, $Ctx, [string]$Path, [string]$Method, $Body = $null)

    if ($Path -notlike '/api/modules/gameusers/*') { return $false }
    Confirm-PeopleDb
    $action = $Path.Substring('/api/modules/gameusers/'.Length).Trim('/')

    try {
        # -- admin: the dashboard session gate has already run for these -------
        if ($Method -eq 'GET' -and $action -eq 'list') {
            Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $true; people = [object[]](Get-PeopleList) })
            return $true
        }
        if ($Method -eq 'POST' -and $action -eq 'add') {
            $id = Add-Person ([string]$Body.name) ([string]$Body.display) ([string]$Body.email) ([string]$Body.phone) ([string]$Body.country) ([string]$Body.password) ([string]$Body.notes)
            Write-PeopleLog $Ctx ([string]$Body.name) 'admin-add' ''
            Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $true; id = $id; people = [object[]](Get-PeopleList) })
            return $true
        }
        if ($Method -eq 'POST' -and $action -eq 'update') {
            $fields = @{}
            foreach ($k in @('display', 'email', 'phone', 'country', 'notes')) {
                if ($Body.PSObject.Properties.Name -contains $k) { $fields[$k] = [string]$Body.$k }
            }
            Set-PersonFields ([int]$Body.id) $fields
            Write-PeopleLog $Ctx ([string]$Body.id) 'admin-update' ''
            Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $true; people = [object[]](Get-PeopleList) })
            return $true
        }
        if ($Method -eq 'POST' -and $action -eq 'reset') {
            Set-PersonPassword ([int]$Body.id) ([string]$Body.password)
            Write-PeopleLog $Ctx ([string]$Body.id) 'admin-reset' ''
            Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $true; people = [object[]](Get-PeopleList) })
            return $true
        }
        if ($Method -eq 'POST' -and $action -eq 'block') {
            $status = $(if ([bool]$Body.blocked) { 'blocked' } else { 'active' })
            [void](Invoke-PeopleExec ("UPDATE people SET status='" + $status + "' WHERE id=" + [int]$Body.id))
            Write-PeopleLog $Ctx ([string]$Body.id) ('admin-' + $status) ''
            Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $true; people = [object[]](Get-PeopleList) })
            return $true
        }
        if ($Method -eq 'POST' -and $action -eq 'remove') {
            $row = Get-PersonById ([int]$Body.id)
            if ($row) { Write-PeopleLog $Ctx ([string]$row.name) 'admin-remove' '' }
            [void](Invoke-PeopleExec ('DELETE FROM people WHERE id=' + [int]$Body.id))
            Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $true; people = [object[]](Get-PeopleList) })
            return $true
        }

        # -- player session: public, checked by cookie --------------------------
        if ($Method -eq 'POST' -and $action -eq 'login') {
            $r = Invoke-PersonLogin $Ctx ([string]$Body.name) ([string]$Body.password) ([string]$Body.code)
            Send-PeopleJson $Ctx $r $(if ($r.ok) { 200 } else { 401 })
            return $true
        }
        if ($Method -eq 'GET' -and $action -eq 'me') {
            $p = Get-PersonFromRequest $Ctx
            if (-not $p) { Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $false; error = 'not signed in' }) 401; return $true }
            Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $true; person = [pscustomobject]@{ id = [int]$p.id; name = [string]$p.name; display = [string]$p.display; email = [string]$p.email } })
            return $true
        }
        if ($Method -eq 'GET' -and $action -eq 'bridge') {
            # Browser hand-off: the player is signed in here, and the game is on
            # its own port. Mint a 90-second token and redirect the browser there;
            # the game verifies it and sets its own cookie.
            $p = Get-PersonFromRequest $Ctx
            if (-not $p) {
                $Ctx.Response.StatusCode = 302
                $Ctx.Response.Headers.Add('Location', '/games/login')
                $Ctx.Response.Close()
                return $true
            }
            $game = [string]$Ctx.Request.QueryString['game']
            if (-not $game) { $game = 'starlanes' }
            $port = Get-BridgePort $game
            if (-not $port) { Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $false; error = ('no bridge for ' + $game) }) 404; return $true }
            $token = New-BridgeToken ([int]$p.id) ([string]$p.name) $game
            $hostName = [string]$Ctx.Request.Url.Host
            $target = 'http://' + $hostName + ':' + $port + '/auth/bridge?token=' + [uri]::EscapeDataString($token)
            Write-PeopleLog $Ctx ([string]$p.name) ('bridge-' + $game) ''
            $Ctx.Response.StatusCode = 302
            $Ctx.Response.Headers.Add('Location', $target)
            $Ctx.Response.Close()
            return $true
        }
        if ($Method -eq 'POST' -and $action -eq 'logout') {
            $Ctx.Response.Headers.Add('Set-Cookie', 'pa_person=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0')
            Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $true })
            return $true
        }

        Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $false; error = 'unknown gameusers action' }) 404
    } catch {
        Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
    }
    return $true
}

Export-ModuleMember -Function @('Invoke-ModuleRoute', 'Add-Person', 'Get-PeopleList', 'Invoke-PersonLogin', 'Get-PersonFromRequest')
