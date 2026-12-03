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

function ConvertTo-PeopleTime {
    # Compare stored timestamps as real times, never as text.
    #
    # PowerShell 7's ConvertFrom-Json turns a "2026-12-03T14:25:00Z" column into a
    # [datetime], so "[string]$row.verify_exp" is a LOCAL short date such as
    # "03/12/2026 14:25:00". Comparing that with the ISO text Get-PeopleNow returns
    # compares '0' with '2' and decides every future timestamp is in the past - the
    # confirmation link said "expired" the moment it was made, and the five-attempt
    # lockout never engaged. Convert both sides to UTC and compare those.
    param($Value)

    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) { return ([datetimeoffset]$Value).UtcDateTime }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime }
    $s = ([string]$Value).Trim()
    if (-not $s) { return $null }
    $dto = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParse($s, [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$dto)) {
        return $dto.UtcDateTime
    }
    return $null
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
    seen TEXT,
    is_operator INTEGER NOT NULL DEFAULT 0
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
    # An install that predates the operator marker gets the column added here:
    # CREATE TABLE IF NOT EXISTS will not alter an existing table. Run it and
    # ignore "duplicate column" - a pragma check first is more code, more to go
    # wrong, and it swallowed its own failure once already.
    try { [void](Invoke-PeopleExec 'ALTER TABLE people ADD COLUMN is_operator INTEGER NOT NULL DEFAULT 0') } catch { }
    # Sign-up: a person may create their own account, but it is inert until the
    # address they gave is proved. Added one at a time for the same reason as the
    # operator marker above - ALTER TABLE has no IF NOT EXISTS.
    foreach ($col in @(
            'email_verified INTEGER NOT NULL DEFAULT 0',
            'verify_token TEXT',
            'verify_exp TEXT',
            'verify_sent TEXT',
            'signup_ip TEXT')) {
        try { [void](Invoke-PeopleExec ('ALTER TABLE people ADD COLUMN ' + $col)) } catch { }
    }
    # The player hub catalogue: which games a signed-in player is offered. Rows
    # rather than code, because the set changes without the app changing.
    [void](Invoke-PeopleExec @'
CREATE TABLE IF NOT EXISTS hub_games (
    key TEXT PRIMARY KEY,
    label TEXT NOT NULL,
    description TEXT,
    url TEXT,
    enabled INTEGER NOT NULL DEFAULT 1,
    sort INTEGER NOT NULL DEFAULT 100,
    updated TEXT
);
CREATE TABLE IF NOT EXISTS signup_rate (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    at TEXT NOT NULL,
    ip TEXT,
    action TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS signup_rate_at ON signup_rate(at);
'@)
    # Seed once. The addresses are deliberately blank: they resolve from the
    # games domain at read time, so changing the domain does not leave a stale
    # URL sitting in the database.
    $count = @(Invoke-PeopleQuery 'SELECT COUNT(*) AS n FROM hub_games')
    if (-not $count.Count -or [int]$count[0].n -eq 0) {
        $now = Get-PeopleNow
        foreach ($s in @(
                @('starlanes', 'StarLanes', 'Deep-space trading: buy low, sell high, keep the captain alive.', '10'),
                @('taptap', 'Tap-Tap Adventure', 'The tapping adventure. It keeps its own login for now.', '20'))) {
            [void](Invoke-PeopleExec ('INSERT OR IGNORE INTO hub_games (key,label,description,url,enabled,sort,updated) VALUES (' +
                        (ConvertTo-PeopleSql $s[0]) + ',' + (ConvertTo-PeopleSql $s[1]) + ',' +
                        (ConvertTo-PeopleSql $s[2]) + ',' + (ConvertTo-PeopleSql '') + ',1,' + $s[3] + ',' +
                        (ConvertTo-PeopleSql $now) + ')'))
        }
    }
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
    # Explicit terms, each fully parenthesised: the one-line form parsed so the
    # middle bytes were dropped, which produced plausible-looking wrong codes.
    $off = [int]($h[19] -band 0x0f)
    $b0 = [int]($h[$off] -band 0x7f)
    $b1 = [int]($h[$off + 1] -band 0xff)
    $b2 = [int]($h[$off + 2] -band 0xff)
    $b3 = [int]($h[$off + 3] -band 0xff)
    $bin = (($b0 -shl 24) -bor ($b1 -shl 16) -bor ($b2 -shl 8) -bor $b3)
    return ('{0:D6}' -f ($bin % 1000000))
}

function ConvertTo-PersonBase32 {
    param([byte[]]$Bytes)
    $alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'
    $bits = ''
    foreach ($b in $Bytes) { $bits += [Convert]::ToString($b, 2).PadLeft(8, '0') }
    while (($bits.Length % 5) -ne 0) { $bits += '0' }
    $out = ''
    for ($i = 0; $i -lt $bits.Length; $i += 5) {
        $out += $alphabet[[Convert]::ToInt32($bits.Substring($i, 5), 2)]
    }
    return $out
}

function New-PersonTotpSecret {
    $bytes = New-Object byte[] 20
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    return (ConvertTo-PersonBase32 $bytes)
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
    #
    # -Operator adds "op": true for a person marked as the operator (Settings >
    # Game users > "admin in every game"). The game turns that into an admin
    # session. It is safe because the whole payload is HMAC-signed with the
    # service token: a player cannot mint one.
    param([int]$Id, [string]$Name, [string]$Game, [bool]$Operator = $false, [string]$Display = '')

    $secret = [string]$env:PA_STARLANES_AGENT_TOKEN
    if (-not $secret) { throw 'no bridge secret configured (PA_STARLANES_AGENT_TOKEN)' }
    $payload = [ordered]@{
        t = 'person'; id = $Id; name = $Name; game = $Game
        exp = [DateTimeOffset]::UtcNow.AddSeconds(90).ToUnixTimeSeconds()
    }
    if ($Display) { $payload['display'] = $Display }
    if ($Operator) { $payload['op'] = $true }
    $payload = ([pscustomobject]$payload) | ConvertTo-Json -Compress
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
    return ,@(Invoke-PeopleQuery 'SELECT id,name,display,email,phone,country,status,notes,totp_on,created,seen,is_operator FROM people ORDER BY name COLLATE NOCASE')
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
    # The operator marker: a person who is admin in every game they sign into.
    # Stored as 0/1 rather than a string, so a stale value cannot read as truthy.
    if ($Fields.ContainsKey('is_operator')) {
        $v = [string]$Fields['is_operator']
        $on = ($v -eq '1' -or $v -eq 'true' -or $v -eq 'True')
        $sets += ('is_operator=' + $(if ($on) { '1' } else { '0' }))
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
    $lock = ConvertTo-PeopleTime $row.lock_until
    if ($lock -and $lock -gt [datetime]::UtcNow) {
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
    # The password was right, so it is safe to say more than "wrong name or
    # password" - only the account holder gets this far. A pending row is one
    # that signed up but never opened the confirmation link.
    if ([string]$row.status -eq 'pending') {
        return [pscustomobject]@{ ok = $false; pending = $true; error = 'confirm your email address before signing in' }
    }
    if ([string]$row.status -ne 'active') {
        return [pscustomobject]@{ ok = $false; error = ('this account is ' + [string]$row.status) }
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

# ---- the player hub catalogue ------------------------------------------------

function Get-HubGameUrl {
    # A row may carry its own address; blank means "work it out from the key", so
    # a domain change does not need every row edited. An empty answer means the
    # game is not reachable at all and is left off the hub rather than offered as
    # a dead link.
    param($S, [string]$Key, [string]$Url)

    $u = ([string]$Url).Trim()
    if ($u) { return $u }
    $domain = ([string]$env:PA_GAMES_DOMAIN).Trim()
    switch ($Key) {
        'starlanes' {
            $set = ''
            try { $set = [string](Get-ConfigValue $S 'games.starlanesUrl') } catch { }
            if ($set) { return $set.Trim() }
            if ($domain) { return ('https://lanes.' + $domain) }
            return ''
        }
        'taptap' {
            $set = ''
            try { $set = [string](Get-ConfigValue $S 'games.taptapUrl') } catch { }
            if ($set) { return $set.Trim() }
            if ($domain) { return ('https://ttg.' + $domain) }
            return ''
        }
    }
    return ''
}

function Get-HubGames {
    # -All is the operator view: disabled rows and rows that cannot resolve are
    # included so Settings can show them and say why. The player view drops both.
    param($S, [switch]$All)

    Confirm-PeopleDb
    $rows = @(Invoke-PeopleQuery 'SELECT key,label,description,url,enabled,sort FROM hub_games ORDER BY sort, label COLLATE NOCASE')
    $out = @()
    foreach ($r in $rows) {
        $enabled = [int]$r.enabled
        $u = Get-HubGameUrl $S ([string]$r.key) ([string]$r.url)
        if (-not $All -and ($enabled -ne 1 -or -not $u)) { continue }
        $out += [pscustomobject]@{
            key         = [string]$r.key
            label       = [string]$r.label
            description = [string]$r.description
            url         = $u
            # What the card actually links to. A game with an identity bridge is
            # entered through it, so the player arrives already signed in; a game
            # without one is linked directly and keeps its own login. Get-BridgePort
            # is the same list the bridge route uses, so the two cannot disagree.
            play        = $(if (Get-BridgePort ([string]$r.key)) { '/api/modules/gameusers/bridge?game=' + [uri]::EscapeDataString([string]$r.key) } else { $u })
            bridge      = [bool](Get-BridgePort ([string]$r.key))
            # The stored value, so the editor can show "blank = work it out"
            # instead of a resolved address the operator never typed.
            stored      = [string]$r.url
            enabled     = $enabled
            sort        = [int]$r.sort
            # So the Settings page can explain a row that would not appear.
            reachable   = [bool]$u
        }
    }
    return ,@($out)
}

function Set-HubGames {
    # The Settings page always sends the whole list, so a row missing from the
    # payload is a row that was removed. Rows are upserted first and pruned
    # second, so a failure halfway through cannot leave the hub empty.
    param($S, $Rows)

    Confirm-PeopleDb
    $keep = @()
    foreach ($r in @($Rows)) {
        if ($null -eq $r) { continue }
        $key = ([string]$r.key).Trim().ToLowerInvariant()
        if ($key -notmatch '^[a-z0-9][a-z0-9._-]{0,31}$') {
            throw ('not a usable game key: ' + $key + ' (letters, digits, dot, dash; 1-32 characters)')
        }
        $label = ([string]$r.label).Trim()
        if (-not $label) { throw ('game ' + $key + ' has no name') }
        $url = ([string]$r.url).Trim()
        if ($url -and $url -notmatch '^(https?://|/)') {
            throw ('game ' + $key + ' needs an address starting with http://, https:// or /')
        }
        $enabled = 1
        if ($null -ne $r.enabled) { $enabled = $(if ([bool]$r.enabled) { 1 } else { 0 }) }
        $sort = 100
        try { $sort = [int]$r.sort } catch { $sort = 100 }
        $keep += $key
        [void](Invoke-PeopleExec ('INSERT OR REPLACE INTO hub_games (key,label,description,url,enabled,sort,updated) VALUES (' +
                    (ConvertTo-PeopleSql $key) + ',' + (ConvertTo-PeopleSql $label) + ',' +
                    (ConvertTo-PeopleSql ([string]$r.description)) + ',' + (ConvertTo-PeopleSql $url) + ',' +
                    $enabled + ',' + $sort + ',' + (ConvertTo-PeopleSql (Get-PeopleNow)) + ')'))
    }
    if ($keep.Count) {
        $quoted = ($keep | ForEach-Object { ConvertTo-PeopleSql $_ }) -join ','
        [void](Invoke-PeopleExec ('DELETE FROM hub_games WHERE key NOT IN (' + $quoted + ')'))
    } else {
        [void](Invoke-PeopleExec 'DELETE FROM hub_games')
    }
    return (Get-HubGames $S -All)
}

# ---- sign-up and email confirmation ------------------------------------------

function Test-PersonModule {
    # Is that module's route there at all? A disabled feature is the common case,
    # and "no email is set up" is a better sentence than a 404 from the host.
    param([string]$Path, $Headers)

    $port = 0
    try { $port = [int]((Get-Content (Join-Path $script:AppRoot 'jobs\server.port') -Raw) -replace '[^0-9]', '') } catch { }
    if (-not $port) { $port = 7795 }
    try {
        $null = Invoke-WebRequest ('http://127.0.0.1:' + $port + $Path) -Headers $Headers -UseBasicParsing -TimeoutSec 15
        return $true
    } catch {
        $code = 0
        try { $code = [int]$_.Exception.Response.StatusCode } catch { $code = 0 }
        return [bool]($code -and $code -ne 404)
    }
}

function Send-PersonMail {
    # One message to one address. SMTP through the agentmail bridge first, then
    # the signed-in Microsoft 365 account. Both are loopback calls: a feature
    # module may not call another module's functions, but both speak this API -
    # games.psm1 sends its guest codes the same way.
    param($S, [string]$To, [string]$Subject, [string]$Text)

    if (-not $To) { return [pscustomobject]@{ ok = $false; error = 'there is no address to send it to' } }
    $token = ''
    try { if ($S -and $S.Token) { $token = [string]$S.Token } } catch { }
    $port = 0
    try { $port = [int]((Get-Content (Join-Path $script:AppRoot 'jobs\server.port') -Raw) -replace '[^0-9]', '') } catch { }
    if (-not $port) { $port = 7795 }
    $h = @{}
    if ($token) { $h['Authorization'] = 'Bearer ' + $token }
    $errs = @()
    $html = '<p>' + ((($Text -replace '&', '&amp;') -replace '<', '&lt;') -replace "`n", '<br>') + '</p>'

    if (Test-PersonModule '/api/modules/agentmail/state' $h) {
        $body = @{ to = $To; subject = $Subject; text = $Text } | ConvertTo-Json -Compress
        try {
            $r = Invoke-RestMethod ('http://127.0.0.1:' + $port + '/api/modules/agentmail/send') -Method Post -Headers $h -ContentType 'application/json' -Body $body -TimeoutSec 60
            if ($r.ok) { return [pscustomobject]@{ ok = $true; via = 'smtp' } }
            if ($r.error) { $errs += [string]$r.error }
        } catch { $errs += 'agent comms: ' + $_.Exception.Message }
    }
    if (Test-PersonModule '/api/modules/graph/me' $h) {
        $body = @{ to = $To; subject = $Subject; body = $html } | ConvertTo-Json -Compress
        try {
            $g = Invoke-RestMethod ('http://127.0.0.1:' + $port + '/api/modules/graph/send') -Method Post -Headers $h -ContentType 'application/json' -Body $body -TimeoutSec 60
            if ($g.ok) { return [pscustomobject]@{ ok = $true; via = 'graph' } }
            if ($g.error) { $errs += [string]$g.error }
        } catch { $errs += 'Microsoft 365: ' + $_.Exception.Message }
    }
    if (-not $errs.Count) { $errs += 'no email is set up (Settings > Agent comms, or sign in to Microsoft 365)' }
    return [pscustomobject]@{ ok = $false; error = ($errs -join ' | ') }
}

function Get-HubBaseUrl {
    # The address a person outside this machine can actually open. An explicit
    # setting wins; otherwise it is the address the request arrived on, which is
    # right behind a proxy. 127.0.0.1 is deliberately not rewritten - a link to
    # it is a configuration mistake worth seeing.
    param($S, $Ctx)

    $u = ''
    try { $u = [string](Get-ConfigValue $S 'games.hubUrl') } catch { }
    if ($u) { return $u.TrimEnd('/') }
    $scheme = 'http'
    try { if ($Ctx.Request.IsSecureConnection) { $scheme = 'https' } } catch { }
    try {
        $xff = [string]$Ctx.Request.Headers['X-Forwarded-Proto']
        if ($xff) { $scheme = $xff.Split(',')[0].Trim() }
    } catch { }
    $hostName = ''
    try { $hostName = [string]$Ctx.Request.Url.Host } catch { }
    if (-not $hostName) { return '' }
    return ($scheme + '://' + $hostName)
}

function Get-PersonEmailProblem {
    param($S, [string]$Email)

    $e = ([string]$Email).Trim()
    if ($e.Length -gt 254) { return 'that email address is too long' }
    if ($e -notmatch '^[^@\s]{1,64}@[^@\s.]+(\.[^@\s.]+)+$') { return 'that does not look like an email address' }
    $domains = ''
    try { $domains = [string](Get-ConfigValue $S 'games.signupDomains') } catch { }
    if ($domains) {
        $at = $e.LastIndexOf('@')
        $d = $e.Substring($at + 1).ToLowerInvariant()
        $allowed = @($domains.Split(',') | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ })
        if ($allowed.Count -and ($allowed -notcontains $d)) { return ('this server only accepts ' + ($allowed -join ', ')) }
    }
    return ''
}

function Test-SignupRate {
    # A counter per caller, not per address: the thing being limited is one
    # browser hammering the door, and an address has no identity until it is
    # proved. Old rows are swept here because this is the only writer.
    param([string]$Action, [string]$Ip, [int]$PerHour)

    Confirm-PeopleDb
    if (-not $Ip) { $Ip = 'unknown' }
    try {
        [void](Invoke-PeopleExec ('DELETE FROM signup_rate WHERE at < ' +
                (ConvertTo-PeopleSql ((Get-Date).ToUniversalTime().AddDays(-2).ToString('yyyy-MM-ddTHH:mm:ssZ')))))
    } catch { }
    $since = (Get-Date).ToUniversalTime().AddHours(-1).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $rows = @(Invoke-PeopleQuery ('SELECT COUNT(*) AS n FROM signup_rate WHERE action=' + (ConvertTo-PeopleSql $Action) +
            ' AND ip=' + (ConvertTo-PeopleSql $Ip) + ' AND at > ' + (ConvertTo-PeopleSql $since)))
    $n = 0
    if ($rows.Count) { $n = [int]$rows[0].n }
    if ($n -ge $PerHour) { return $false }
    [void](Invoke-PeopleExec ('INSERT INTO signup_rate (at,ip,action) VALUES (' +
            (ConvertTo-PeopleSql (Get-PeopleNow)) + ',' + (ConvertTo-PeopleSql $Ip) + ',' + (ConvertTo-PeopleSql $Action) + ')'))
    return $true
}

function New-PersonVerifyToken {
    # 32 random bytes handed out once; only the SHA-256 is stored, so a copy of
    # jobs\games.db cannot be turned back into working confirmation links.
    $bytes = New-Object byte[] 32
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $raw = [Convert]::ToBase64String($bytes).Replace('+', '-').Replace('/', '_').TrimEnd('=')
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($raw)) } finally { $sha.Dispose() }
    return [pscustomobject]@{ raw = $raw; hash = [Convert]::ToBase64String($hash) }
}

function Send-PersonVerify {
    param($S, $Ctx, [int]$Id, [string]$Email, [string]$Name, [string]$Display)

    $t = New-PersonVerifyToken
    $hours = 24
    try { $hours = [int](Get-ConfigValue $S 'games.verifyHours'); if ($hours -lt 1 -or $hours -gt 168) { $hours = 24 } } catch { }
    $exp = (Get-Date).ToUniversalTime().AddHours($hours).ToString('yyyy-MM-ddTHH:mm:ssZ')
    [void](Invoke-PeopleExec ('UPDATE people SET verify_token=' + (ConvertTo-PeopleSql $t.hash) +
            ', verify_exp=' + (ConvertTo-PeopleSql $exp) +
            ', verify_sent=' + (ConvertTo-PeopleSql (Get-PeopleNow)) + ' WHERE id=' + $Id))

    $base = Get-HubBaseUrl $S $Ctx
    if (-not $base) {
        return [pscustomobject]@{ ok = $false; error = 'no games address is known, so the link cannot be built (Settings > Games > address used in welcome emails)' }
    }
    $link = $base + '/api/modules/gameusers/verify?t=' + [uri]::EscapeDataString($t.raw)
    $who = $(if ($Display) { $Display } else { $Name })
    $text = 'Hello ' + $who + ', ' + "`n`n" +
        'Someone asked for a player account called "' + $Name + '" at the game table.' + "`n`n" +
        'Open this link to finish it - it works once and expires in ' + $hours + ' hours:' + "`n`n" +
        $link + "`n`n" +
        'If this was not you, ignore this message: the account stays inactive and can be removed by the person who runs the server.'
    return (Send-PersonMail $S $Email 'Finish your game account' $text)
}

function Invoke-PersonSignup {
    param($S, $Ctx, [string]$Name, [string]$Email, [string]$Password, [string]$Display)

    $name = ([string]$Name).Trim()
    if ($name -notmatch '^[A-Za-z0-9._-]{2,32}$') { throw 'a player name is 2-32 characters: letters, digits, dot, dash, underscore' }
    if (([string]$Password).Length -lt 10) { throw 'a password must be at least 10 characters' }
    $problem = Get-PersonEmailProblem $S $Email
    if ($problem) { throw $problem }
    $email = ([string]$Email).Trim()
    if (Find-PersonByName $name) { throw ('there is already a player called ' + $name) }

    # An address already on file is not something the caller can act on, and
    # saying so would turn the form into a way to list who has an account. Answer
    # as if a message went out; the real owner already has a working account.
    $rows = @(Invoke-PeopleQuery ('SELECT id FROM people WHERE lower(email)=' + (ConvertTo-PeopleSql $email.ToLowerInvariant())))
    if ($rows.Count) { return [pscustomobject]@{ ok = $true; sent = $true } }

    $pw = New-PersonPasswordRecord $Password
    $ip = ''
    try { $ip = [string]$Ctx.Request.RemoteEndPoint.Address } catch { }
    [void](Invoke-PeopleExec ('INSERT INTO people (name,display,email,phone,country,status,notes,salt,hash,iter,created,email_verified,signup_ip) VALUES (' +
                (ConvertTo-PeopleSql $name) + ',' + (ConvertTo-PeopleSql $(if ($Display) { $Display } else { $name })) + ',' +
                (ConvertTo-PeopleSql $email) + ',' + (ConvertTo-PeopleSql '') + ',' + (ConvertTo-PeopleSql '') + ',' +
                "'pending'," + (ConvertTo-PeopleSql '') + ',' + (ConvertTo-PeopleSql $pw.salt) + ',' +
                (ConvertTo-PeopleSql $pw.hash) + ',' + $pw.iter + ',' + (ConvertTo-PeopleSql (Get-PeopleNow)) + ',0,' +
                (ConvertTo-PeopleSql $ip) + ')'))

    $rows = @(Invoke-PeopleQuery ('SELECT id FROM people WHERE name=' + (ConvertTo-PeopleSql $name)))
    if (-not $rows.Count) { throw 'the account could not be saved' }
    $mail = Send-PersonVerify $S $Ctx ([int]$rows[0].id) $email $name $Display
    Write-PeopleLog $Ctx $name 'signup' $(if ($mail.ok) { 'mail-' + $mail.via } else { 'mail-failed' })
    return [pscustomobject]@{
        ok    = $true
        sent  = [bool]$mail.ok
        error = $(if ($mail.ok) { '' } else { 'the account was created but the email could not be sent: ' + [string]$mail.error })
    }
}

function Invoke-PersonVerify {
    param($Ctx, [string]$Token)

    if (-not $Token) { return [pscustomobject]@{ ok = $false; error = 'that link has no token' } }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Token)) } finally { $sha.Dispose() }
    $h = [Convert]::ToBase64String($hash)
    $rows = @(Invoke-PeopleQuery ('SELECT id,name,status,email,verify_exp FROM people WHERE verify_token=' + (ConvertTo-PeopleSql $h)))
    if (-not $rows.Count) { return [pscustomobject]@{ ok = $false; error = 'that link is not valid any more' } }
    $r = $rows[0]
    $exp = ConvertTo-PeopleTime $r.verify_exp
    if ($exp -and $exp -lt [datetime]::UtcNow) {
        return [pscustomobject]@{ ok = $false; error = 'that link has expired' }
    }
    if ([string]$r.status -eq 'blocked') { return [pscustomobject]@{ ok = $false; error = 'this account has been blocked' } }
    [void](Invoke-PeopleExec ("UPDATE people SET status='active', email_verified=1, verify_token='', verify_exp='', seen=" +
            (ConvertTo-PeopleSql (Get-PeopleNow)) + ' WHERE id=' + [int]$r.id))
    Write-PeopleLog $Ctx ([string]$r.name) 'verified' ([string]$r.email)
    return [pscustomobject]@{ ok = $true; name = [string]$r.name }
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
            # "Admin in every game": the marker the hand-off carries to the game.
            if ($Body.PSObject.Properties.Name -contains 'operator') { $fields['is_operator'] = [string]$Body.operator }
            if ($Body.PSObject.Properties.Name -contains 'is_operator') { $fields['is_operator'] = [string]$Body.is_operator }
            Set-PersonFields ([int]$Body.id) $fields
            Write-PeopleLog $Ctx ([string]$Body.id) 'admin-update' ([string]$(if ($fields.ContainsKey('is_operator')) { 'operator=' + $fields['is_operator'] } else { '' }))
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
            $open = $false
            try { $open = [bool](Get-ConfigValue $S 'games.signup') } catch { $open = $false }
            if (-not $p) {
                # The sign-in page asks this before anyone is signed in, so the
                # answer carries whether it should offer "create an account".
                Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $false; error = 'not signed in'; signup = $open }) 401
                return $true
            }
            Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $true; signup = $open; person = [pscustomobject]@{ id = [int]$p.id; name = [string]$p.name; display = [string]$p.display; email = [string]$p.email; totp_on = [int]$p.totp_on } })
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
            $token = New-BridgeToken ([int]$p.id) ([string]$p.name) $game -Operator ([int]$p.is_operator -eq 1) -Display ([string]$p.display)
            Write-PeopleLog $Ctx ([string]$p.name) ('bridge-' + $game) $(if ([int]$p.is_operator -eq 1) { 'operator' } else { '' })
            $hostName = [string]$Ctx.Request.Url.Host
            $domain = [string]$env:PA_GAMES_DOMAIN
            # Where the game can be reached from THIS browser. An address set by
            # the operator wins: behind Funnel the game is not on the hub's host
            # at all, so neither the hub host nor the loopback port means anything
            # to a guest.
            $base = ''
            try { $base = [string](Get-ConfigValue $S ('games.' + $game + 'Url')) } catch { }
            $base = $base.Trim().TrimEnd('/')
            if ($base) {
                $target = $base + '/auth/bridge?token=' + [uri]::EscapeDataString($token)
            } elseif ($domain -and $hostName.EndsWith($domain, [StringComparison]::OrdinalIgnoreCase)) {
                # A named game vhost: the game is proxied on the same origin, so
                # keep the host and let Caddy route /auth/bridge to it. This also
                # keeps the player's cookie on the same host.
                # The named vhosts are HTTPS on 443; the game is proxied there.
                $target = 'https://' + $hostName + '/auth/bridge?token=' + [uri]::EscapeDataString($token)
            } else {
                $target = 'http://' + $hostName + ':' + $port + '/auth/bridge?token=' + [uri]::EscapeDataString($token)
            }
            Write-PeopleLog $Ctx ([string]$p.name) ('bridge-' + $game) $(if ([int]$p.is_operator -eq 1) { 'operator' } else { '' })
            $Ctx.Response.StatusCode = 302
            $Ctx.Response.Headers.Add('Location', $target)
            $Ctx.Response.Close()
            return $true
        }
        # -- two-factor for the signed-in player (public, cookie-checked) ------
        if ($Method -eq 'POST' -and $action -eq 'totp/start') {
            $p = Get-PersonFromRequest $Ctx
            if (-not $p) { Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $false; error = 'not signed in' }) 401; return $true }
            if ([int]$p.totp_on -eq 1 -and -not [bool]$Body.reset) {
                Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $false; error = 'two-factor is already on; pass reset to replace it' }) 400
                return $true
            }
            $secret = New-PersonTotpSecret
            # Stored but not enforced until a code proves the app has it.
            [void](Invoke-PeopleExec ("UPDATE people SET totp=" + (ConvertTo-PeopleSql $secret) + ', totp_on=0 WHERE id=' + [int]$p.id))
            $issuer = 'Games'
            $label = [uri]::EscapeDataString($issuer + ':' + [string]$p.name)
            $uri = 'otpauth://totp/' + $label + '?secret=' + $secret + '&issuer=' + $issuer + '&digits=6&period=30'
            Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $true; secret = $secret; uri = $uri })
            return $true
        }
        if ($Method -eq 'POST' -and $action -eq 'totp/confirm') {
            $p = Get-PersonFromRequest $Ctx
            if (-not $p) { Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $false; error = 'not signed in' }) 401; return $true }
            if (-not (Test-PersonTotp ([string]$p.totp) ([string]$Body.code))) {
                Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $false; error = 'that code was not accepted' }) 400
                return $true
            }
            [void](Invoke-PeopleExec ('UPDATE people SET totp_on=1 WHERE id=' + [int]$p.id))
            Write-PeopleLog $Ctx ([string]$p.name) 'totp-on' ''
            Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $true; totp_on = 1 })
            return $true
        }
        if ($Method -eq 'POST' -and $action -eq 'totp/off') {
            $p = Get-PersonFromRequest $Ctx
            if (-not $p) { Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $false; error = 'not signed in' }) 401; return $true }
            if ([int]$p.totp_on -eq 1 -and -not (Test-PersonTotp ([string]$p.totp) ([string]$Body.code))) {
                Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $false; error = 'enter a current code to turn two-factor off' }) 400
                return $true
            }
            [void](Invoke-PeopleExec ("UPDATE people SET totp_on=0, totp='' WHERE id=" + [int]$p.id))
            Write-PeopleLog $Ctx ([string]$p.name) 'totp-off' ''
            Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $true; totp_on = 0 })
            return $true
        }
        if ($Method -eq 'POST' -and $action -eq 'logout') {
            $Ctx.Response.Headers.Add('Set-Cookie', 'pa_person=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0')
            Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $true })
            return $true
        }

        # -- the player hub: what this signed-in person may launch -------------
        if ($Method -eq 'GET' -and $action -eq 'games') {
            $p = Get-PersonFromRequest $Ctx
            if (-not $p) { Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $false; error = 'not signed in' }) 401; return $true }
            Send-PeopleJson $Ctx ([pscustomobject]@{
                    ok     = $true
                    person = [pscustomobject]@{
                        id          = [int]$p.id
                        name        = [string]$p.name
                        display     = [string]$p.display
                        is_operator = [int]$p.is_operator
                    }
                    games  = [object[]](Get-HubGames $S)
                })
            return $true
        }

        # -- sign-up: public, but inert until the address is proved ------------
        if ($Method -eq 'POST' -and $action -eq 'signup') {
            $open = $false
            try { $open = [bool](Get-ConfigValue $S 'games.signup') } catch { $open = $false }
            if (-not $open) {
                Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $false; error = 'sign-up is closed on this server' }) 403
                return $true
            }
            $ip = ''
            try { $ip = [string]$Ctx.Request.RemoteEndPoint.Address } catch { }
            if (-not (Test-SignupRate 'signup' $ip 5)) {
                Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $false; error = 'too many accounts from here - try again later' }) 429
                return $true
            }
            $r = Invoke-PersonSignup $S $Ctx ([string]$Body.name) ([string]$Body.email) ([string]$Body.password) ([string]$Body.display)
            Send-PeopleJson $Ctx $r
            return $true
        }

        # The link in the welcome email. It is opened by a browser, so it answers
        # with a redirect to the sign-in page carrying the outcome, not with JSON.
        if ($Method -eq 'GET' -and $action -eq 'verify') {
            $t = ''
            try { $t = [string]$Ctx.Request.QueryString['t'] } catch { }
            $r = Invoke-PersonVerify $Ctx $t
            $target = $(if ($r.ok) { '/games/login?verified=1' } else { '/games/login?verifyfailed=1' })
            $Ctx.Response.StatusCode = 302
            $Ctx.Response.Headers.Add('Location', $target)
            $Ctx.Response.Close()
            return $true
        }

        if ($Method -eq 'POST' -and $action -eq 'verify/resend') {
            $ip = ''
            try { $ip = [string]$Ctx.Request.RemoteEndPoint.Address } catch { }
            if (-not (Test-SignupRate 'resend' $ip 5)) {
                Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $false; error = 'too many requests - try again later' }) 429
                return $true
            }
            $name = ([string]$Body.name).Trim()
            $row = $null
            if ($name) { $row = Find-PersonByName $name }
            # The same answer whether or not that account exists: the form must
            # not become a way to find out who has signed up.
            if ($row -and [string]$row.status -eq 'pending' -and [string]$row.email) {
                $m = Send-PersonVerify $S $Ctx ([int]$row.id) ([string]$row.email) ([string]$row.name) ([string]$row.display)
                Write-PeopleLog $Ctx ([string]$row.name) 'verify-resend' $(if ($m.ok) { 'mail-' + $m.via } else { 'mail-failed' })
            }
            Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $true; sent = $true })
            return $true
        }

        # -- operator: which games the hub offers ------------------------------
        if ($Method -eq 'GET' -and $action -eq 'catalog') {
            Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $true; games = [object[]](Get-HubGames $S -All) })
            return $true
        }
        if ($Method -eq 'POST' -and $action -eq 'catalog') {
            $list = Set-HubGames $S $Body.games
            Write-PeopleLog $Ctx 'catalog' 'admin-catalog' ([string](@($list).Count))
            Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $true; games = [object[]]$list })
            return $true
        }

        Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $false; error = 'unknown gameusers action' }) 404
    } catch {
        Send-PeopleJson $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
    }
    return $true
}

Export-ModuleMember -Function @('Invoke-ModuleRoute', 'Add-Person', 'Get-PeopleList', 'Invoke-PersonLogin', 'Get-PersonFromRequest')
