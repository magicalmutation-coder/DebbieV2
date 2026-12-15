# core\90-auth.ps1
#
# Auth, the login page, and the request entry point.
#
# Dot-sourced into poweragent.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

function Get-RequestOrigin {
    # Where a request really came from, and whether it arrived over TLS.
    #
    # A reverse proxy on this machine - tailscale serve is the one we document -
    # connects to us over loopback and names the real client in X-Forwarded-For.
    # That header is trusted ONLY when the socket peer is loopback: a direct
    # connection from another machine could otherwise claim to be local by
    # sending it, which would turn "the desktop skips sign-in" into a bypass.
    #
    # This is not theoretical. With `tailscale serve --bg 7795` in front and no
    # users defined, every tailnet visitor arrived as 127.0.0.1 and was handed
    # the operator identity by the loopback rule below. /api/auth/state said
    # `"user":"local"` from the public tailnet name.
    param($Ctx)

    $peer = ''
    try { $peer = [string]$Ctx.Request.RemoteEndPoint.Address } catch { }
    $peerLoopback = ($peer -eq '127.0.0.1' -or $peer -eq '::1' -or $peer -eq '::ffff:127.0.0.1')

    $via = ''
    $proto = ''
    if ($peerLoopback) {
        try { $via = [string]$Ctx.Request.Headers['X-Forwarded-For'] } catch { }
        try { $proto = [string]$Ctx.Request.Headers['X-Forwarded-Proto'] } catch { }
    }
    if ($via) { $via = [string](($via -split ',')[0]).Trim() }

    $client = $peer
    if ($peerLoopback -and $via) { $client = $via }
    $clientLoopback = ($client -eq '127.0.0.1' -or $client -eq '::1' -or $client -eq '::ffff:127.0.0.1')

    $tls = ($proto -eq 'https')
    if (-not $tls) {
        try { $tls = ([string]$Ctx.Request.Url.Scheme -eq 'https') } catch { }
    }

    return [pscustomobject]@{
        peer     = [string]$peer
        via      = [string]$via
        client   = [string]$client
        loopback = [bool]$clientLoopback
        proxied  = [bool]($peerLoopback -and $via)
        tls      = [bool]$tls
    }
}

function Test-RequestAuth {
    # Sign-in, in order: loopback stays open (the desktop should not have to log in
    # to its own machine), then a signed session cookie with a named user, then the
    # legacy shared token for scripts and the bridges.
    #
    # Returning the user name (rather than $true) is what lets the routes say who
    # is asking; an empty string is "no".
    param($Ctx, $S)

    $origin = Get-RequestOrigin $Ctx
    $isLoopback = [bool]$origin.loopback

    # A local desktop is the operator unless they have said otherwise. Remote never
    # is, even if AuthRequired was never set - binding to a Tailscale address must
    # not silently expose the machine.
    #
    # Bootstrap guard: with no users defined, loopback is always open. Turning off
    # "this machine skips sign-in" before creating a user would otherwise lock the
    # only entrance - and the call that would undo it is refused too. That happened
    # while testing this, so it is now impossible: no users means local access.
    $localOpen = $true
    try { $localOpen = [bool](Get-ConfigValue $S 'auth.localOpen') } catch { }
    $hasUsers = $false
    try { $hasUsers = (@((Read-AuthStore $S).users).Count -gt 0) } catch { }
    if ($isLoopback -and (-not $hasUsers -or $localOpen)) { return 'local' }

    try {
        $cookie = $Ctx.Request.Cookies['pa_session']
        if ($cookie -and $cookie.Value) {
            $store = Read-AuthStore $S
            $who = Test-AuthCookie $store ([string]$cookie.Value)
            if ($who) {
                $rec = Get-AuthUser $store $who
                if ($rec -and [bool]$rec.blocked) { return '' }
                return $who
            }
        }
    } catch { }

    try {
        $cookie = $Ctx.Request.Cookies['pa']
        if ($cookie -and $cookie.Value -eq $S.Token -and $S.Token) { return 'token' }
    } catch { }

    try {
        $header = $Ctx.Request.Headers['Authorization']
        if ($header -and $S.Token -and $header -eq ('Bearer ' + $S.Token)) { return 'token' }
    } catch { }

    return ''
}

function Get-LoginPage {
    param([string]$Message = '')

    # Name, password, and (when it is switched on) a six-digit code. The token field
    # is not on the page: it is a key for scripts and the bridges, not a person.
    $msg = if ($Message) { '<p class="bad">' + [System.Net.WebUtility]::HtmlEncode($Message) + '</p>' } else { '' }
    @"
<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>poweragent - sign in</title>
<style>
 body{margin:0;min-height:100vh;display:grid;place-items:center;background:#070a11;color:#e9eefb;
      font-family:"Segoe UI",system-ui,sans-serif}
 form{background:rgba(255,255,255,.05);border:1px solid rgba(255,255,255,.09);border-radius:14px;
      padding:26px 28px;width:min(380px,92vw)}
 h1{font-size:15px;letter-spacing:.14em;text-transform:uppercase;color:#22d3ee;margin:0 0 4px}
 p{margin:0 0 8px;font-size:12px;color:#93a0bb}
 .bad{color:#f87171}
 label{display:block;font-size:10.5px;text-transform:uppercase;letter-spacing:.08em;color:#5f6b80;margin:10px 0 4px}
 input{width:100%;box-sizing:border-box;padding:10px 12px;border-radius:9px;border:1px solid rgba(255,255,255,.12);
       background:rgba(0,0,0,.4);color:#e9eefb;font-family:ui-monospace,Consolas,monospace;font-size:12px;outline:none}
 input:focus{border-color:rgba(34,211,238,.5)}
 button{margin-top:16px;width:100%;padding:10px;border-radius:9px;border:1px solid rgba(34,211,238,.4);
        background:rgba(34,211,238,.16);color:#a5f3fc;font-size:12px;letter-spacing:.06em;cursor:pointer}
</style></head><body>
<form method="post" action="/login">
  <h1>poweragent</h1>
  <p>Sign in. The authenticator code is needed only if you set one up.</p>
  $msg
  <label for="u">user</label>
  <input id="u" name="user" type="text" autofocus autocomplete="username" placeholder="user name">
  <label for="p">password</label>
  <input id="p" name="password" type="password" autocomplete="current-password" placeholder="password">
  <label for="t">authenticator code (if set up)</label>
  <input id="t" name="totp" type="text" inputmode="numeric" autocomplete="one-time-code" maxlength="7" placeholder="123 456">
  <button type="submit">Sign in</button>
</form>
</body></html>
"@
}

function Get-LogPaths {
    # The log files this app owns. The monitor's own error log lives in %TEMP%
    # because that is where it can be written even if the app folder is
    # read-only; it rotates the same way.
    param($S)

    $out = @()
    if ($S -and $S.Agent -and $S.Agent.JobsDir) {
        $out += (Join-Path $S.Agent.JobsDir 'audit.log')
        $out += (Join-Path $S.Agent.JobsDir 'feature.log')
    }
    $out += (Join-Path $env:TEMP 'ollamamonitor.log')
    return ,([object[]]$out)
}

function Get-EditorPath {
    # One place that turns a browser-supplied path into a real one, with the
    # same jail as the agent. Callers get a clean error message back to the UI.
    param($A, [string]$Path, [switch]$MustExist, [switch]$FallbackToRoot)

    if (-not $Path) { throw 'path is required' }
    $full = Resolve-AgentPath $A $Path -FallbackToRoot:$FallbackToRoot
    if ($MustExist -and -not (Test-Path -LiteralPath $full)) { throw 'no such file or folder: ' + $Path }
    return $full
}

function Test-EditorProtectedPath {
    # Things the file manager must not move or delete: the two roots
    # themselves, and the append-only audit log.
    param($A, [string]$FullPath)

    $full = [System.IO.Path]::GetFullPath($FullPath).TrimEnd('\')
    foreach ($root in @($A.Root, $A.Workspace)) {
        if (-not $root) { continue }
        if ($full.Equals([System.IO.Path]::GetFullPath($root).TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    if ($A.JobsDir) {
        $audit = [System.IO.Path]::GetFullPath((Join-Path $A.JobsDir 'audit.log'))
        if ($full.Equals($audit, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Invoke-HttpRequest {
    # The dispatcher in poweragent.ps1 invokes this with -Context and -State.
    # Parameter names are matched by prefix, and "Ctx" is not a prefix of
    # "Context", so declaring $Ctx here made every call fail parameter binding:
    # the request was accepted, the handler died, and the client waited forever.
    param($Context, $State)

    $Ctx = $Context
    $S = $State

    try {
        $path = $Ctx.Request.Url.AbsolutePath
        $method = $Ctx.Request.HttpMethod

        # Who is really asking, and did it arrive over TLS? A proxy in front of us
        # (tailscale serve) terminates the certificate, so the browser is on https
        # even though our own socket is plain loopback http. Both lines below are
        # no-ops on the direct loopback dashboard.
        $origin = Get-RequestOrigin $Ctx
        if ($origin.tls) {
            try { $Ctx.Response.Headers.Add('Strict-Transport-Security', 'max-age=15552000') } catch { }
        }

        # Reachability before identity: an allow/deny policy can refuse a client
        # before it ever sees the login form. Loopback is exempt so the desktop
        # cannot lock itself out; deny wins over allow for everyone else.
        $access = Test-AuthAccess $S $origin
        if (-not $access.allowed) {
            Write-AuthEvent $S 'access_deny' '' ([string]$origin.client) ([bool]$origin.tls) ([string]$access.reason)
            if ($path -like '/api/*' -or $path -eq '/events') {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = ('access denied: ' + [string]$access.reason) }) 403
            } else {
                Send-TextResponse $Ctx 403 'text/plain; charset=utf-8' ('access denied: ' + [string]$access.reason)
            }
            return
        }

        # -- authentication gate ------------------------------------------
        if ($path -eq '/login') {
            if ($method -eq 'POST') {
                # Read the body exactly once: Read-JsonBody would consume the
                # stream and a second read returns nothing.
                $raw = ''
                try {
                    $ms = New-Object System.IO.MemoryStream
                    $Ctx.Request.InputStream.CopyTo($ms)
                    $raw = [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
                    $ms.Dispose()
                } catch { }

                $user = ''; $pass = ''; $code = ''; $given = ''
                if ($raw) {
                    if ($raw.TrimStart().StartsWith('{')) {
                        try {
                            $parsed = $raw | ConvertFrom-Json
                            if ($parsed) {
                                if ($parsed.user) { $user = [string]$parsed.user }
                                if ($parsed.password) { $pass = [string]$parsed.password }
                                if ($parsed.totp) { $code = [string]$parsed.totp }
                                if ($parsed.token) { $given = [string]$parsed.token }
                            }
                        } catch { }
                    } else {
                        foreach ($pair in @(@('user', 'user'), @('password', 'pass'), @('totp', 'code'), @('token', 'given'))) {
                            if ($raw -match ('(?:^|&)' + $pair[0] + '=([^&]*)')) {
                                $v = [System.Uri]::UnescapeDataString(($Matches[1] -replace '\+', ' '))
                                switch ($pair[1]) {
                                    'user' { $user = $v } 'pass' { $pass = $v }
                                    'code' { $code = $v } 'given' { $given = $v }
                                }
                            }
                        }
                    }
                }

                $who = ''
                $why = ''
                $newIp = $false
                $client = [string]$origin.client
                $tls = [bool]$origin.tls
                $alertAt = 5
                try { $alertAt = [int](Get-ConfigValue $S 'auth.alertFailures') } catch { }
                if ($user -and $pass) {
                    $store = Read-AuthStore $S
                    $rec = Get-AuthUser $store $user
                    if (-not $rec) {
                        # Same message for a wrong name and a wrong password: naming
                        # which one is a free account-enumeration oracle.
                        $why = 'that user name and password do not match'
                        Write-AuthEvent $S 'fail' $user $client $tls 'unknown user or wrong password'
                        Send-AuthAlert $S 'Failed sign-in' ($user + ' from ' + $client + ($(if ($tls) { ' over https' } else { '' }))) $client
                    } elseif (Test-AuthLocked $rec) {
                        $mins = [math]::Ceiling((([double]$rec.lockUntil - [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) / 60))
                        $why = 'too many attempts - try again in ' + [math]::Max(1, [int]$mins) + ' minute(s)'
                        Write-AuthEvent $S 'locked' $user $client $tls $why
                    } elseif ([bool]$rec.blocked) {
                        $why = 'this account is blocked by the operator'
                        Write-AuthEvent $S 'blocked' $user $client $tls $why
                    } elseif (-not (Test-PasswordRecord $pass $rec.salt $rec.hash $rec.iter)) {
                        $rec.failed = [int]$rec.failed + 1
                        if ([int]$rec.failed -ge 5) { $rec.lockUntil = [DateTimeOffset]::UtcNow.AddMinutes(5).ToUnixTimeSeconds(); $rec.failed = 0 }
                        [void](Save-AuthStore $S $store)
                        $why = 'that user name and password do not match'
                        Write-AuthEvent $S 'fail' $user $client $tls $why
                        if ([int]$rec.failed -ge $alertAt -or [int]$rec.failed -eq 0) {
                            Send-AuthAlert $S 'Failed sign-in' ($why + ' for ' + $user + ' from ' + $client) $client
                        }
                    } elseif (-not [bool]$rec.totpOn -and -not [bool]$origin.loopback -and [bool](Get-ConfigValue $S 'auth.requireTotp')) {
                        $why = 'this account needs an authenticator before it can sign in remotely - set one up on the machine'
                        Write-AuthEvent $S 'fail' $user $client $tls 'account has no authenticator'
                        Send-AuthAlert $S 'Remote sign-in refused (no MFA)' ($user + ' from ' + $client + ' has no authenticator set up') $client
                    } elseif ([bool]$rec.totpOn -and -not (Test-TotpCode $rec.totp $code)) {
                        $why = 'that authenticator code is not right'
                        Write-AuthEvent $S 'fail' $user $client $tls 'bad authenticator code'
                        Send-AuthAlert $S 'Failed sign-in (second factor)' ($user + ' from ' + $client + ' gave a wrong authenticator code') $client
                    } else {
                        $rec.failed = 0; $rec.lockUntil = 0
                        # A successful password from an address this user has never
                        # used is worth a line, even when the second factor held.
                        try {
                            $prevClient = [string]$rec.lastClient
                            if ($prevClient -and $prevClient -ne $client -and [bool](Get-ConfigValue $S 'auth.alertOnNewIp')) { $newIp = $true }
                            $rec.lastClient = $client
                        } catch { }
                        $rec.lastLogin = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                        [void](Save-AuthStore $S $store)
                        $who = [string]$rec.user
                        Write-AuthEvent $S 'success' $who $client $tls ''
                    }
                } elseif ($given -and $S.Token -and $given -eq $S.Token) {
                    $who = 'token'
                    Write-AuthEvent $S 'success' 'token' $client $tls 'shared token'
                } else {
                    $why = 'sign in with your user name and password'
                    Write-AuthEvent $S 'bad_request' '' $client $tls $why
                }

                if ($who -and $newIp) {
                    Send-AuthAlert $S 'Sign-in from a new address' ($who + ' signed in from ' + $client + ' for the first time') $client
                }

                if ($who) {
                    $hours = 12
                    try { $hours = [int](Get-ConfigValue $S 'auth.sessionHours') } catch { }
                    if ($hours -le 0) { $hours = 12 }
                    # Secure only when the browser is actually on https (a TLS
                    # proxy), because a Secure cookie set over plain http is
                    # silently dropped - which would look like "the login did
                    # nothing" on the local dashboard.
                    $secure = $(if ($origin.tls) { '; Secure' } else { '' })
                    if ($who -eq 'token') {
                        $Ctx.Response.Headers.Add('Set-Cookie', 'pa=' + $S.Token + '; Path=/; HttpOnly; SameSite=Strict' + $secure)
                    } else {
                        $store = Read-AuthStore $S
                        $cookie = New-AuthCookie $store $who $hours
                        $Ctx.Response.Headers.Add('Set-Cookie', 'pa_session=' + $cookie + '; Path=/; HttpOnly; SameSite=Strict; Max-Age=' + ($hours * 3600) + $secure)
                    }
                    $Ctx.Response.StatusCode = 302
                    $Ctx.Response.Headers.Add('Location', '/')
                    $Ctx.Response.Close()
                } else {
                    Send-TextResponse $Ctx 401 'text/html; charset=utf-8' (Get-LoginPage $why)
                }
                return
            }
            # The page is shown to anyone who still needs to sign in: a remote
            # browser through a TLS proxy is never "already in", even when the
            # desktop skips sign-in. Redirecting it to / would bounce straight
            # back here for ever (the gate at the end of this function sends an
            # unauthenticated / to /login).
            if ($S.AuthRequired -or -not $origin.loopback) {
                Send-TextResponse $Ctx 200 'text/html; charset=utf-8' (Get-LoginPage '')
            } else {
                $Ctx.Response.StatusCode = 302
                $Ctx.Response.Headers.Add('Location', '/')
                $Ctx.Response.Close()
            }
            return
        }

        if ($path -eq '/logout') {
            # Expire both cookies. There is no server-side session to revoke, which is
            # the trade for sessions surviving a restart; rotating users.json's secret
            # is the nuclear option and is documented in Settings > Security.
            $Ctx.Response.Headers.Add('Set-Cookie', 'pa_session=; Path=/; HttpOnly; Max-Age=0')
            $Ctx.Response.Headers.Add('Set-Cookie', 'pa=; Path=/; HttpOnly; Max-Age=0')
            $Ctx.Response.StatusCode = 302
            $Ctx.Response.Headers.Add('Location', '/login')
            $Ctx.Response.Close()
            return
        }

        # ---- the guest Game House client -------------------------------------
        # A seat is proved by an invite key, never an account. /play, its PWA files,
        # the shared theme and the card art are public; the three table endpoints
        # are let through the session gate and decide for themselves whether the
        # caller is the host or the seat the key belongs to. Everything else - the
        # table list, invite keys, settings, jobs - still needs the host.
        if ($method -eq 'GET' -and $path -eq '/play') {
            # The client lives at /play/ so its service worker (served from
            # /play/sw.js) may claim that directory; /play redirects with its query.
            $qs = ''
            try { $qs = [string]$Ctx.Request.Url.Query } catch { }
            $Ctx.Response.StatusCode = 302
            $Ctx.Response.Headers.Add('Location', ('/play/' + $qs))
            $Ctx.Response.Close()
            return
        }
        if ($method -eq 'GET' -and $path -eq '/play/') {
            Send-StaticFile $Ctx (Join-Path (Join-Path (Join-Path $script:AppRoot 'modules') 'games') 'games.html') 'text/html; charset=utf-8'
            return
        }
        # The player sign-in page. Public by design: it is how someone without a
        # dashboard session reaches the games. It only talks to the three public
        # gameusers routes; everything else still needs a session.
        if ($method -eq 'GET' -and $path -eq '/games/login') {
            Send-StaticFile $Ctx (Join-Path (Join-Path (Join-Path $script:AppRoot 'modules') 'gameusers') 'login.html') 'text/html; charset=utf-8'
            return
        }
        # The player hub. A signed-in player gets it; the operator's dashboard
        # session still gets the Game House lobby, which is what /games has always
        # meant inside the dashboard. So this answers only the unauthenticated
        # case and lets an authenticated one fall through to the module page
        # route further down. Behind Caddy the real client arrives in
        # X-Forwarded-For, so a public visitor is never mistaken for loopback.
        if ($method -eq 'GET' -and ($path -eq '/games' -or $path -eq '/games/')) {
            $isOperator = $false
            try { $isOperator = [bool](Test-RequestAuth $Ctx $S) } catch { $isOperator = $false }
            if (-not $isOperator) {
                $hub = Join-Path (Join-Path (Join-Path $script:AppRoot 'modules') 'gameusers') 'hub.html'
                if (Test-Path -LiteralPath $hub -PathType Leaf) {
                    Send-StaticFile $Ctx $hub 'text/html; charset=utf-8'
                } else {
                    Send-TextResponse $Ctx 500 'text/plain; charset=utf-8' 'hub.html is missing from modules\gameusers'
                }
                return
            }
        }

        if ($method -eq 'GET' -and $path -like '/play/*') {
            $rel = $path.Substring('/play/'.Length)
            $playTypes = @{
                '.js' = 'text/javascript; charset=utf-8'; '.css' = 'text/css; charset=utf-8'
                '.webmanifest' = 'application/manifest+json'; '.json' = 'application/json'
                '.png' = 'image/png'; '.svg' = 'image/svg+xml'; '.ico' = 'image/x-icon'
            }
            $playExt = [System.IO.Path]::GetExtension($rel).ToLowerInvariant()
            $playFile = Join-Path (Join-Path (Join-Path (Join-Path $script:AppRoot 'modules') 'games') 'client') $rel
            if ($rel -match '^[A-Za-z0-9._-]{1,80}$' -and $playTypes.ContainsKey($playExt) -and (Test-Path -LiteralPath $playFile -PathType Leaf)) {
                Send-StaticFile $Ctx $playFile $playTypes[$playExt]
                return
            }
            Send-TextResponse $Ctx 404 'text/plain; charset=utf-8' 'no such client file'
            return
        }
        if ($method -eq 'GET' -and ($path -eq '/assets/theme.css' -or $path -eq '/assets/embed.js' -or $path -eq '/assets/qrcode.js' -or $path -match '^/assets/nonsense/[A-Za-z0-9._-]+\.svg$')) {
            $guestAsset = Join-Path (Join-Path $script:AppRoot 'assets') $path.Substring('/assets/'.Length)
            $guestType = $(if ($path -like '*.css') { 'text/css; charset=utf-8' } elseif ($path -like '*.js') { 'text/javascript; charset=utf-8' } else { 'image/svg+xml' })
            if (Test-Path -LiteralPath $guestAsset -PathType Leaf) {
                Send-StaticFile $Ctx $guestAsset $guestType
                return
            }
            Send-TextResponse $Ctx 404 'text/plain; charset=utf-8' 'no such asset'
            return
        }

        # Every games route decides for itself: the module checks the host (local,
        # token, or the games-only pa_games cookie) or a seat key. Letting the whole
        # prefix through is what makes a cookie-hosted tablet able to call /links or
        # create a table without a dashboard session; a stranger still gets 403 from
        # the module.
        $guestApi = ($path -like '/api/modules/games*')
        # Player sign-in is public by design - it is how someone without a
        # dashboard account gets one. Only these three paths: the management
        # routes under /api/modules/gameusers stay behind the session gate.
        $publicPlayer = ($path -eq '/api/modules/gameusers/login' -or
                         $path -eq '/api/modules/gameusers/me' -or
                         $path -eq '/api/modules/gameusers/logout' -or
                         $path -eq '/api/modules/gameusers/bridge' -or
                         $path -eq '/api/modules/gameusers/games' -or
                         $path -eq '/api/modules/gameusers/signup' -or
                         $path -eq '/api/modules/gameusers/verify' -or
                         $path -eq '/api/modules/gameusers/verify/resend' -or
                         $path -eq '/api/modules/gameusers/totp/start' -or
                         $path -eq '/api/modules/gameusers/totp/confirm' -or
                         $path -eq '/api/modules/gameusers/totp/off' -or
                         # The mutant arcade. Each is a self-contained page whose only
                         # "server" is localStorage, so making them public adds no API
                         # surface - and they are listed by name, not by a pattern,
                         # so no other module page comes with them.
                         ($path -in @('/invaders', '/pong', '/snake', '/breakout', '/whack',
                                      '/asteroids', '/missile', '/defender', '/galaga',
                                      '/memory', '/stacker')))
        # AgentLink peer routes: another agent POSTing a signed message, a
        # signed discovery announcement, or a pairing offer/confirm has no
        # dashboard session, so these three exact POST routes are let
        # through and the module does its own verification (HMAC + identity
        # signature + trust + replay + rate limits for inbox; signed
        # announcement for discover, which grants no trust; pairing offers
        # stay pending until the operator approves with a one-time code).
        # Every other agentlink route (pane data, send, config, find,
        # pair/start, pair/accept) stays behind the session gate.
        $agentLinkInbox = ($method -eq 'POST' -and $path -in @(
            '/api/modules/agentlink/inbox',
            '/api/modules/agentlink/discover',
            '/api/modules/agentlink/pair'))
        # MCP server: remote client has no dashboard session; PA_MCP_TOKEN
        # bearer check in the handler is fail-closed (503 unset, 401 wrong).
        $mcpServer = ($method -eq 'POST' -and $path -eq '/mcp')
        if (-not $guestApi -and -not $publicPlayer -and -not $agentLinkInbox -and -not $mcpServer -and -not (Test-RequestAuth $Ctx $S)) {
            if ($path -like '/api/*' -or $path -eq '/events') {
                Send-JsonResponse $Ctx ([pscustomobject]@{ error = 'unauthorised - sign in at /login' }) 401
            } else {
                $Ctx.Response.StatusCode = 302
                $Ctx.Response.Headers.Add('Location', '/login')
                $Ctx.Response.Close()
            }
            return
        }

        # Shared static files for the app's pages: assets\theme.css is the one
        # copy of the colour tokens and base rules, so a feature page in its own
        # folder links it instead of carrying a duplicate block. The name is a
        # whitelist of safe characters and an extension map, so nothing outside
        # assets\ can be reached.
        if ($method -eq 'GET' -and $path -match '^/assets/(.+)$') {
            $assetName = $Matches[1]
            # allow one level of subfolder (e.g. avatars/elf.svg); block traversal
            if ($assetName -match '\.\.' -or $assetName -match '^/' -or $assetName -notmatch '^[A-Za-z0-9._/-]{1,120}$') {
                Send-TextResponse $Ctx 404 'text/plain; charset=utf-8' 'no such asset'
                return
            }
            $asset = Join-Path (Join-Path $script:AppRoot 'assets') $assetName
            $assetTypes = @{
                '.css' = 'text/css; charset=utf-8'; '.js' = 'text/javascript; charset=utf-8'
                '.svg' = 'image/svg+xml'; '.png' = 'image/png'; '.jpg' = 'image/jpeg'
                '.woff2' = 'font/woff2'; '.woff' = 'font/woff'; '.ico' = 'image/x-icon'
                '.md' = 'text/markdown; charset=utf-8'
            }
            $assetType = $assetTypes[[System.IO.Path]::GetExtension($assetName).ToLowerInvariant()]
            if ($assetType -and (Test-Path -LiteralPath $asset -PathType Leaf)) {
                Send-StaticFile $Ctx $asset $assetType
            } else {
                Send-TextResponse $Ctx 404 'text/plain; charset=utf-8' 'no such asset'
            }
            return
        }

        if ($method -eq 'GET' -and ($path -eq '/' -or $path -eq '/index.html')) {
            $file = Join-Path $script:AppRoot 'ui.html'
            if (Test-Path -LiteralPath $file) {
                Send-StaticFile $Ctx $file 'text/html; charset=utf-8'
            } else {
                Send-TextResponse $Ctx 500 'text/plain; charset=utf-8' 'ui.html is missing next to poweragent.ps1'
            }
            return
        }

        # The pop-out editor is its own page, so it can live in its own window
        # on a second monitor while the dashboard stays where it is.
        if ($method -eq 'GET' -and $path -eq '/terminal') {
            $file = Join-Path $script:AppRoot 'terminal.html'
            if (Test-Path -LiteralPath $file) {
                Send-StaticFile $Ctx $file 'text/html; charset=utf-8'
            } else {
                Send-TextResponse $Ctx 500 'text/plain; charset=utf-8' 'terminal.html is missing next to poweragent.ps1'
            }
            return
        }

        # The world map is its own page: 515 rooms do not fit in a side panel.
        if ($method -eq 'GET' -and $path -eq '/atlas') {
            $file = Join-Path $script:AppRoot 'atlas.html'
            if (Test-Path -LiteralPath $file) {
                Send-StaticFile $Ctx $file 'text/html; charset=utf-8'
            } else {
                Send-TextResponse $Ctx 500 'text/plain; charset=utf-8' 'atlas.html is missing next to poweragent.ps1'
            }
            return
        }

        if ($method -eq 'GET' -and $path -eq '/editor') {
            $file = Join-Path $script:AppRoot 'editor.html'
            if (Test-Path -LiteralPath $file) {
                Send-StaticFile $Ctx $file 'text/html; charset=utf-8'
            } else {
                Send-TextResponse $Ctx 500 'text/plain; charset=utf-8' 'editor.html is missing next to poweragent.ps1'
            }
            return
        }

        # A feature module may ship a page: modules\<name>\<name>.html or
        # <appRoot>\<name>.html is served at /<name>. This keeps a new feature a
        # folder instead of another block here (AGENTS.md 2b). The name is
        # restricted to safe characters, so the path cannot climb out, and the
        # module's toggle applies: an off module has no page either.
        if ($method -eq 'GET' -and $path -match '^/([A-Za-z0-9_-]{1,40})/?$') {
            $name = $Matches[1].ToLowerInvariant()
            $manifest = $null
            try { $manifest = @(Get-FeatureManifests) | Where-Object { $_.name -eq $name } | Select-Object -First 1 } catch { }
            if ($manifest) {
                $candidate = ''
                foreach ($try in @(
                        (Join-Path (Join-Path (Join-Path $script:AppRoot 'modules') $name) ($name + '.html')),
                        (Join-Path $script:AppRoot ($name + '.html')))) {
                    if (Test-Path -LiteralPath $try -PathType Leaf) { $candidate = $try; break }
                }
                $enabled = $true
                try { $enabled = [bool](Get-FeatureEnabled $S $manifest) } catch { }
                if ($enabled -and $candidate) {
                    Send-StaticFile $Ctx $candidate 'text/html; charset=utf-8'
                    return
                }
            }
        }

        if ($path -eq '/events') { Invoke-EventStream $Ctx $S; return }

        # Folder picker for settings that name a folder. core\95-browse.ps1:
        # read-only listings of any local folder or share, not jailed to the app.
        if ($path -eq '/api/browse' -and $method -eq 'GET') { Invoke-BrowseRoute $Ctx $S; return }

        # Feature modules own their own subtrees; the first to answer wins.
        if ($path -like '/api/modules/*') {
            $body = $null
            if ($method -eq 'POST') { $body = Read-JsonBody $Ctx }
            # A python app answers at the same URL it did as a PowerShell module
            # (papy\docs\CONTRACT.md), so a ported app keeps every caller it had.
            if (Get-Command Invoke-PyAppModuleRoute -ErrorAction SilentlyContinue) {
                if (Invoke-PyAppModuleRoute $S $Ctx $path $method $body) { return }
            }
            if (Invoke-FeatureRoutes $S $Ctx $path $method $body) { return }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'no module handled that route' }) 404
            return
        }

        # A python app lives behind this origin, not beside it: the child binds
        # loopback and knows nothing about sessions, so /api/py/<name>/... is
        # forwarded after the auth gate above. This is what lets an app written
        # for a laptop keep working over Tailscale and HTTPS unchanged.
        if ($path -like '/api/py/*') {
            $pyBody = $null
            if ($method -eq 'POST' -or $method -eq 'PUT' -or $method -eq 'PATCH') {
                try { $pyBody = Read-JsonBody $Ctx } catch { }
            }
            if (Invoke-PyAppProxy $S $Ctx $path $method $pyBody) { return }
        }

        # ---- one-button update (app code only; see core\85-update.ps1) ----
        if ($path -like '/api/update*') {
            if (Invoke-UpdateApi $Ctx $S) { return }
        }

        # ---- settings, voice, session library ----------------------------
        if ($path -eq '/api/settings') {
            if ($method -eq 'GET') {
                $view = Get-ConfigView $S

                # Every installed model, with the engine that lists it, so Settings
                # can render Models by task as a list instead of a text box the
                # operator has to spell right. Engines off the machine simply do
                # not appear; a saved name that is missing is kept by the page.
                $modelList = @()
                try {
                    foreach ($k in @($S.Engines.Keys)) {
                        $e = $S.Engines[$k]
                        $label = [string]$e.label
                        if (-not $label) { $label = [string]$k }
                        foreach ($m in (Snapshot $e.installed)) {
                            $name = [string]$m.name
                            if (-not $name) { continue }
                            $modelList += [pscustomobject]@{
                                name        = $name
                                engine      = [string]$k
                                engineLabel = $label
                            }
                        }
                    }
                } catch { }

                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok       = $true
                    sections = [object[]]$view.sections
                    values   = $view.values
                    models   = [object[]]$modelList
                    voices   = [object[]](Get-SapiVoices)
                    piper    = [pscustomobject]@{
                        ready      = [bool](Test-PiperReady)
                        python     = [string](Get-PiperPython)
                        voicesDir  = [string](Get-PiperPaths).VoicesDir
                        voices     = [object[]](Get-PiperVoices)
                        agentVoice = [pscustomobject](Get-AgentVoiceMap)
                    }
                    crew     = [object[]](Get-Crew -A $S.Agent)
                    themes   = [object[]]@(Get-CrewThemes | ForEach-Object {
                                    [pscustomobject]@{ id = $_.id; label = $_.label }
                                })
                    features = [object[]](Get-FeatureView $S)
                    # Settings > App output: every app plus the two built-in
                    # speakers, each with its ticker/terminal switches.
                    appOutput = [object[]](Get-AppOutputView $S)
                })
                return
            }
            if ($method -eq 'POST') {
                $body = Read-JsonBody $Ctx
                $bag = @{}
                if ($body -and $body.values) {
                    foreach ($p in $body.values.PSObject.Properties) { $bag[$p.Name] = $p.Value }
                }
                $result = Set-ConfigValues $S $bag

                # Feature toggles are their own bag: booleans keyed by module.
                if ($body -and $body.features) {
                    foreach ($p in $body.features.PSObject.Properties) {
                        try { [void](Set-FeatureEnabled $S ([string]$p.Name) ([bool]$p.Value)) } catch { }
                    }
                }
                # App output switches: { games: { ticker: false, terminal: true } }.
                # Separate from `features` because it is not "is the app on" but
                # "may it talk", and the two change for different reasons.
                if ($body -and $body.output) {
                    foreach ($p in $body.output.PSObject.Properties) {
                        $t = $null
                        $c = $null
                        try { if ($null -ne $p.Value.ticker) { $t = [bool]$p.Value.ticker } } catch { }
                        try { if ($null -ne $p.Value.terminal) { $c = [bool]$p.Value.terminal } } catch { }
                        try { [void](Set-AppOutput $S ([string]$p.Name) $t $c) } catch { }
                    }
                }

                Save-MonitorSettings $S
                # Apply, don't just store: workspace, voice, observe cap and the
                # log limits all live on the agent state and are read per run.
                try { [void](Apply-AgentConfig $S) } catch { }
                try { [void](Apply-EngineConfig $S) } catch { }
                try { [void](Apply-CopilotConfig $S) } catch { }
                # A cadence or a limit changed here must reach the thing it
                # controls now, not at the next restart: an app with a
                # "syncFunction" rewrites its own routine from the new values.
                try { [void](Invoke-FeatureSync $S) } catch { }
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok       = ($result.errors.Count -eq 0)
                    applied  = [object[]]$result.applied
                    errors   = [object[]]$result.errors
                    view     = (Get-ConfigView $S)
                    features = [object[]](Get-FeatureView $S)
                    appOutput = [object[]](Get-AppOutputView $S)
                })
                return
            }
        }

        if ($path -eq '/api/vision' -and $method -eq 'POST') {
            # "What is in this picture?" for anything on the machine's own tree - the
            # WhatsApp module asks it so an image message arrives with a description
            # instead of only a file path. Same seat as look_at (Settings > Models by
            # task > Looking at images), so there is one answer to "which model sees".
            $body = Read-JsonBody $Ctx
            $vpath = ''
            if ($body -and $body.path) { $vpath = [string]$body.path }
            $vq = ''
            if ($body -and $body.question) { $vq = [string]$body.question }
            if (-not $vpath.Trim()) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'path is required' }) 400
                return $true
            }
            $vr = Invoke-VisionFile -S $S -Path $vpath -Question $vq
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = [bool]$vr.ok; text = [string]$vr.text; model = [string]$vr.model; error = [string]$vr.error })
            return $true
        }

        if ($path -eq '/api/logs') {
            # What is on disk, so "are the logs growing?" is answerable from the
            # Settings tab instead of Explorer.
            if ($method -eq 'GET' -or $method -eq 'POST') {
                $body = $null
                if ($method -eq 'POST') { $body = Read-JsonBody $Ctx }
                if ($method -eq 'POST' -and $body -and $body.rotate) {
                    foreach ($one in (Get-LogPaths $S)) {
                        [void](Compress-LogFile $one)
                        [void](Remove-OldLogArchives $one ([int]$S.Agent.LogKeep))
                    }
                }
                $jobsBytes = 0
                $jobsCount = 0
                if ($S.Agent -and (Test-Path -LiteralPath $S.Agent.JobsDir)) {
                    foreach ($f in @(Get-ChildItem -LiteralPath $S.Agent.JobsDir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
                        $jobsCount++
                        $jobsBytes += $f.Length
                    }
                }
                $archived = 0
                $archiveBytes = 0
                $archiveDir = $(if ($S.Agent) { Join-Path $S.Agent.JobsDir 'archive' } else { '' })
                if ($archiveDir -and (Test-Path -LiteralPath $archiveDir)) {
                    foreach ($f in @(Get-ChildItem -LiteralPath $archiveDir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
                        $archived++
                        $archiveBytes += $f.Length
                    }
                }
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok      = $true
                    files   = [object[]](Get-LogFileStats (Get-LogPaths $S))
                    jobs    = [pscustomobject]@{ count = $jobsCount; bytes = [int64]$jobsBytes; limit = $(if ($S.Agent) { [int]$S.Agent.HistoryLimit } else { 0 }) }
                    archive = [pscustomobject]@{ count = $archived; bytes = [int64]$archiveBytes }
                })
                return
            }
        }

        # ---- editor: read and write files inside the two allowed roots -----
        # The same jail the agent uses (app folder + workspace), so the editor
        # cannot reach anywhere the agent cannot, and a workspace moved to
        # another drive is still editable.
        if ($path -eq '/api/files' -and $method -eq 'GET') {
            if (-not $S.Agent) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
                return
            }
            $want = ''
            try { $want = [string]$Ctx.Request.QueryString['path'] } catch { }
            $dir = $null
            try {
                $dir = Resolve-AgentPath $S.Agent $want -FallbackToRoot
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 403
                return
            }
            if (-not (Test-Path -LiteralPath $dir) -or -not (Test-Path -LiteralPath $dir -PathType Container)) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'not a folder' }) 404
                return
            }

            $entries = @()
            foreach ($item in @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue)) {
                # Skip the folders that are noise in a file browser but still
                # let them be opened by typing the path.
                $entries += [pscustomobject]@{
                    name  = $item.Name
                    path  = [System.IO.Path]::GetFullPath($item.FullName)
                    dir   = [bool]$item.PSIsContainer
                    bytes = $(if ($item.PSIsContainer) { 0 } else { [int64]$item.Length })
                    mtime = ([DateTimeOffset]$item.LastWriteTime).ToUnixTimeSeconds()
                }
            }
            $entries = @($entries | Sort-Object @{ e = { -not $_.dir } }, name)

            $roots = @()
            foreach ($r in @($S.Agent.Root, $S.Agent.Workspace)) {
                if (-not $r) { continue }
                $roots += [pscustomobject]@{ label = $(if ($r -eq $S.Agent.Root) { 'app' } else { 'workspace' }); path = [System.IO.Path]::GetFullPath($r) }
            }
            $parent = ''
            $full = [System.IO.Path]::GetFullPath($dir).TrimEnd('\')
            foreach ($r in $roots) {
                $rp = $r.path.TrimEnd('\')
                if (-not $full.Equals($rp, [StringComparison]::OrdinalIgnoreCase)) {
                    $pd = [System.IO.Path]::GetDirectoryName($full)
                    if ($pd -and ($pd.Equals($rp, [StringComparison]::OrdinalIgnoreCase) -or $pd.StartsWith($rp + '\', [StringComparison]::OrdinalIgnoreCase))) {
                        $parent = $pd
                        break
                    }
                }
            }

            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok      = $true
                path    = $full
                rel     = (Get-AgentRelPath $S.Agent $full)
                parent  = $parent
                roots   = [object[]]$roots
                entries = [object[]]$entries
            })
            return
        }

        if ($path -eq '/api/file/raw' -and $method -eq 'GET') {
            # Binary files for the transcript: a screenshot or an image the agent
            # attached. Images only, plus PDF - serving HTML from this origin would
            # let a model's output run script with the dashboard's session.
            if (-not $S.Agent) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
                return
            }
            $want = ''
            try { $want = [string]$Ctx.Request.QueryString['path'] } catch { }
            try { $file = Resolve-AgentPath $S.Agent $want -FallbackToRoot }
            catch { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 403; return }
            if (-not (Test-Path -LiteralPath $file) -or (Test-Path -LiteralPath $file -PathType Container)) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'not a file' }) 404
                return
            }
            $ext = [System.IO.Path]::GetExtension($file).ToLowerInvariant()
            $type = @{
                '.png' = 'image/png'; '.jpg' = 'image/jpeg'; '.jpeg' = 'image/jpeg'
                '.gif' = 'image/gif'; '.webp' = 'image/webp'; '.bmp' = 'image/bmp'
                '.svg' = 'image/svg+xml'; '.pdf' = 'application/pdf'
            }[$ext]
            if (-not $type) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = ('not an image: ' + $ext) }) 415
                return
            }
            if ((Get-Item -LiteralPath $file).Length -gt 12MB) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'file is larger than 12 MB' }) 413
                return
            }
            Send-StaticFile $Ctx $file $type
            return
        }

        if ($path -eq '/api/file') {
            if (-not $S.Agent) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
                return
            }
            if ($method -eq 'GET') {
                $want = ''
                try { $want = [string]$Ctx.Request.QueryString['path'] } catch { }
                try { $file = Resolve-AgentPath $S.Agent $want -FallbackToRoot }
                catch { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 403; return }

                if (-not (Test-Path -LiteralPath $file) -or (Test-Path -LiteralPath $file -PathType Container)) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'not a file' }) 404
                    return
                }
                $info = Get-Item -LiteralPath $file
                if ($info.Length -gt 2MB) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'file is larger than 2 MB; open it somewhere else' }) 413
                    return
                }
                $bytes = [System.IO.File]::ReadAllBytes($file)
                $isBinary = $false
                foreach ($b in $bytes) { if ($b -eq 0) { $isBinary = $true; break } }
                if ($isBinary) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'binary file; the editor only shows text' }) 415
                    return
                }
                $text = [System.Text.Encoding]::UTF8.GetString($bytes)
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok     = $true
                    path   = [System.IO.Path]::GetFullPath($file)
                    rel    = (Get-AgentRelPath $S.Agent ([System.IO.Path]::GetFullPath($file)))
                    text   = $text
                    bytes  = [int64]$info.Length
                    mtime  = ([DateTimeOffset]$info.LastWriteTime).ToUnixTimeSeconds()
                    ext    = $info.Extension
                })
                return
            }
            if ($method -eq 'PUT' -or $method -eq 'POST') {
                $body = Read-JsonBody $Ctx
                if (-not $body -or $null -eq $body.path) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'path is required' }) 400
                    return
                }
                try { $file = Resolve-AgentPath $S.Agent ([string]$body.path) }
                catch { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 403; return }

                if ($file -eq [System.IO.Path]::GetFullPath((Join-Path $S.Agent.JobsDir 'audit.log'))) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'the audit log is append-only' }) 403
                    return
                }

                $text = ''
                if ($null -ne $body.text) { $text = [string]$body.text }
                $dir = [System.IO.Path]::GetDirectoryName($file)
                if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

                $kept = ''
                if ((Test-Path -LiteralPath $file) -and -not (Test-Path -LiteralPath $file -PathType Container)) {
                    try {
                        $saved = Save-ToTrash $S.Agent ([pscustomobject]@{ id = 'editor' }) $file
                        $kept = Get-AgentRelPath $S.Agent $saved
                    } catch { }
                }
                [System.IO.File]::WriteAllText($file, $text, (New-Object System.Text.UTF8Encoding($false)))
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok      = $true
                    path    = $file
                    rel     = (Get-AgentRelPath $S.Agent $file)
                    bytes   = $text.Length
                    kept    = $kept
                })
                return
            }
        }

        # ---- file manager: the verbs Explorer needs -----------------------
        # Copy/cut/paste is one pair of primitives (copy, move); paste is the
        # client's job, it just calls whichever it saved. Delete moves to the
        # trash the agent already uses, so nothing here is unrecoverable.
        if ($path -like '/api/files/*') {
            if (-not $S.Agent) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
                return
            }
            $action = $path.Substring('/api/files/'.Length).Trim('/').ToLowerInvariant()
            $body = $null
            if ($method -eq 'POST' -or $method -eq 'PUT') { $body = Read-JsonBody $Ctx }
            $fakeJob = [pscustomobject]@{ id = 'editor' }

            if ($action -eq 'download' -and $method -eq 'GET') {
                $want = ''
                try { $want = [string]$Ctx.Request.QueryString['path'] } catch { }
                try { $file = Get-EditorPath $S.Agent $want -MustExist -FallbackToRoot }
                catch { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 403; return }
                if (Test-Path -LiteralPath $file -PathType Container) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'folders cannot be downloaded one file at a time' }) 400
                    return
                }
                $info = Get-Item -LiteralPath $file
                if ($info.Length -gt 64MB) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'file is larger than 64 MB' }) 413
                    return
                }
                $map = @{
                    '.txt' = 'text/plain'; '.md' = 'text/markdown'; '.json' = 'application/json'
                    '.ps1' = 'text/plain'; '.psm1' = 'text/plain'; '.html' = 'text/html'
                    '.css' = 'text/css'; '.js' = 'text/javascript'; '.png' = 'image/png'
                    '.jpg' = 'image/jpeg'; '.jpeg' = 'image/jpeg'; '.gif' = 'image/gif'
                    '.svg' = 'image/svg+xml'; '.pdf' = 'application/pdf'; '.zip' = 'application/zip'
                    '.log' = 'text/plain'; '.csv' = 'text/csv'; '.md.gz' = 'application/gzip'
                }
                $type = $map[[string]$info.Extension.ToLowerInvariant()]
                if (-not $type) { $type = 'application/octet-stream' }
                Send-BytesResponse $Ctx ([System.IO.File]::ReadAllBytes($file)) $type $info.Name
                return
            }

            if ($action -eq 'mkdir' -and ($method -eq 'POST' -or $method -eq 'PUT')) {
                if (-not $body -or -not $body.path) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'path is required' }) 400
                    return
                }
                try { $dir = Get-EditorPath $S.Agent ([string]$body.path) }
                catch { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 403; return }
                if (Test-Path -LiteralPath $dir -PathType Leaf) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'a file with that name already exists' }) 409
                    return
                }
                try {
                    New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null
                    Send-JsonResponse $Ctx ([pscustomobject]@{
                        ok   = $true
                        path = $dir
                        rel  = (Get-AgentRelPath $S.Agent $dir)
                    })
                } catch {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 500
                }
                return
            }

            if (($action -eq 'copy' -or $action -eq 'move' -or $action -eq 'rename') -and ($method -eq 'POST' -or $method -eq 'PUT')) {
                $fromRaw = ''
                $toRaw = ''
                if ($body -and $null -ne $body.from) { $fromRaw = [string]$body.from }
                if ($body -and $null -ne $body.to) { $toRaw = [string]$body.to }
                if (-not $fromRaw -or -not $toRaw) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'from and to are required' }) 400
                    return
                }
                try {
                    $from = Get-EditorPath $S.Agent $fromRaw -MustExist -FallbackToRoot
                    $to = Get-EditorPath $S.Agent $toRaw
                } catch {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 403
                    return
                }
                if (Test-EditorProtectedPath $S.Agent $from) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'that is a root folder or the audit log; it cannot be copied or moved' }) 403
                    return
                }
                $fromFull = [System.IO.Path]::GetFullPath($from).TrimEnd('\')
                $toFull = [System.IO.Path]::GetFullPath($to).TrimEnd('\')
                if ($toFull.Equals($fromFull, [StringComparison]::OrdinalIgnoreCase)) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'source and destination are the same' }) 400
                    return
                }
                if ($toFull.StartsWith($fromFull + '\', [StringComparison]::OrdinalIgnoreCase)) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'cannot put a folder inside itself' }) 400
                    return
                }

                $parent = [System.IO.Path]::GetDirectoryName($toFull)
                if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }

                # Overwriting is allowed because it is undoable: whatever was at
                # the destination goes to the trash first.
                $kept = ''
                if (Test-Path -LiteralPath $toFull) {
                    try {
                        $saved = Save-ToTrash $S.Agent $fakeJob $toFull -Move
                        $kept = Get-AgentRelPath $S.Agent $saved
                    } catch {
                        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'could not move the existing destination aside: ' + $_.Exception.Message }) 500
                        return
                    }
                }

                try {
                    if ($action -eq 'copy') { Copy-Item -LiteralPath $fromFull -Destination $toFull -Recurse -Force -ErrorAction Stop }
                    else { Move-Item -LiteralPath $fromFull -Destination $toFull -Force -ErrorAction Stop }
                    Send-JsonResponse $Ctx ([pscustomobject]@{
                        ok    = $true
                        action = $action
                        path  = $toFull
                        rel   = (Get-AgentRelPath $S.Agent $toFull)
                        from  = $fromFull
                        kept  = $kept
                    })
                } catch {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 500
                }
                return
            }

            if ($action -eq 'delete' -and ($method -eq 'POST' -or $method -eq 'PUT')) {
                if (-not $body -or -not $body.path) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'path is required' }) 400
                    return
                }
                try { $target = Get-EditorPath $S.Agent ([string]$body.path) -MustExist -FallbackToRoot }
                catch { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 403; return }
                if (Test-EditorProtectedPath $S.Agent $target) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'that is a root folder or the audit log; it cannot be deleted' }) 403
                    return
                }
                try {
                    $saved = Save-ToTrash $S.Agent $fakeJob $target -Move
                    Send-JsonResponse $Ctx ([pscustomobject]@{
                        ok      = $true
                        trashed = (Get-AgentRelPath $S.Agent $saved)
                    })
                } catch {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 500
                }
                return
            }

            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'unknown file action: ' + $action }) 404
            return
        }

        if ($path -eq '/api/voice/speaker' -and $method -eq 'POST') {
            # One tab speaks, however many are open. Every dashboard tab polls the
            # run list and every one of them used to announce a finished run, so two
            # open tabs sounded like two voices. The first tab to claim keeps the
            # speaker while its heartbeat is fresh; a closed tab goes quiet by
            # itself after the timeout, so no release handshake is needed.
            $body = Read-JsonBody $Ctx
            $id = ''
            if ($body -and $body.id) { $id = [string]$body.id }
            $now = [double](Get-Date -UFormat %s)
            if (-not $S.Speaker) { $S.Speaker = [pscustomobject]@{ id = ''; at = 0 } }
            $stale = ([double]$S.Speaker.at) -le 0 -or ($now - [double]$S.Speaker.at) -gt 15
            $mine = $false
            if ($id -and (($stale) -or ([string]$S.Speaker.id -eq $id))) {
                $S.Speaker.id = $id
                $S.Speaker.at = $now
                $mine = $true
            }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; speaker = $mine; id = [string]$S.Speaker.id })
            return
        }

        if ($path -eq '/api/speak' -and $method -eq 'POST') {
            $body = Read-JsonBody $Ctx
            $text = ''
            if ($body -and $null -ne $body.text) { $text = [string]$body.text }
            # Voice/rate/volume overrides are for the Settings preview buttons:
            # hear a voice before saving it.
            $voice = ''
            if ($body -and $null -ne $body.voice) { $voice = [string]$body.voice }
            $rate = $null
            if ($body -and $null -ne $body.rate) { $rate = [int]$body.rate }
            $volume = $null
            if ($body -and $null -ne $body.volume) { $volume = [int]$body.volume }
            $speed = $null
            if ($body -and $null -ne $body.speed) { $speed = [int]$body.speed }
            # Quiet hours: nothing speaks unless the caller flags it. [urgent] is the
            # flag - one word at the start, so a notification can still wake you.
            $urgent = $false
            if ($text.TrimStart().StartsWith('[urgent]')) { $urgent = $true; $text = ($text -replace '^\s*\[urgent\]\s*', '') }
            if (-not $urgent) {
                $quiet = $false
                try { $quiet = Test-CrewQuietHours $S } catch { }
                if ($quiet) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; note = 'quiet hours - speech is suppressed until the window ends (flag the text [urgent] to override)' })
                    return
                }
            }
            $note = Invoke-Speech -S $S -Text $text -Voice $voice -Rate $rate -Volume $volume -Speed $speed
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = ($note -notmatch 'failed|off'); note = $note })
            return
        }

        # ---- Piper voices -------------------------------------------------
        # The Settings > Voice panel is the only caller. Everything here reports
        # an error it can explain rather than throwing, because a half-installed
        # voice must not take the dashboard with it.
        # ---- auth: users, MFA, sessions ------------------------------------
        # Anything that creates or changes a credential is allowed only to a local
        # request or an already-signed-in user. There is no role system: every user
        # is an administrator, and the panel says so.
        if ($path -eq '/api/auth/state' -and $method -eq 'GET') {
            $who = ''
            try { $who = [string](Test-RequestAuth $Ctx $S) } catch { }
            $st = Get-AuthState $S $who
            $st.localOpen = [bool](Get-ConfigValue $S 'auth.localOpen')
            # Where this request came from, as resolved by Get-RequestOrigin: the
            # Security panel shows it so "why is my phone already signed in?" has
            # an answer instead of a guess.
            $st | Add-Member -NotePropertyName client -NotePropertyValue ([string]$origin.client) -Force
            $st | Add-Member -NotePropertyName proxied -NotePropertyValue ([bool]$origin.proxied) -Force
            $st | Add-Member -NotePropertyName tls -NotePropertyValue ([bool]$origin.tls) -Force
            Send-JsonResponse $Ctx $st
            return
        }

        if ($path -eq '/api/auth/log' -and $method -eq 'GET') {
            $limit = 100
            try { $limit = [int]$Ctx.Request.QueryString['limit'] } catch { }
            if ($limit -le 0) { $limit = 100 }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; entries = [object[]](Get-AuthLog $S $limit) })
            return
        }

        if ($path -eq '/api/auth/user' -and $method -eq 'POST') {
            $who = ''
            try { $who = [string](Test-RequestAuth $Ctx $S) } catch { }
            $body = Read-JsonBody $Ctx
            $user = ''
            $pass = ''
            $name = ''
            if ($body) {
                if ($body.user) { $user = [string]$body.user }
                if ($body.password) { $pass = [string]$body.password }
                if ($body.name) { $name = [string]$body.name }
            }
            if (-not $who) { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'sign in first' }) 401; return }
            try {
                [void](Set-AuthUserPassword $S $user $pass $name)
                Write-AuthEvent $S 'user_save' $user ([string]$origin.client) ([bool]$origin.tls) ('by ' + $who)
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; state = (Get-AuthState $S $who) })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message })
            }
            return
        }

        if ($path -eq '/api/auth/user/remove' -and $method -eq 'POST') {
            $who = ''
            try { $who = [string](Test-RequestAuth $Ctx $S) } catch { }
            if (-not $who) { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'sign in first' }) 401; return }
            $body = Read-JsonBody $Ctx
            $user = ''
            if ($body -and $body.user) { $user = [string]$body.user }
            if ($user -eq $who) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'you cannot remove the account you are signed in as' })
                return
            }
            [void](Remove-AuthUser $S $user)
            Write-AuthEvent $S 'user_remove' $user ([string]$origin.client) ([bool]$origin.tls) ('by ' + $who)
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; state = (Get-AuthState $S $who) })
            return
        }

        if ($path -eq '/api/auth/user/update' -and $method -eq 'POST') {
            $who = ''
            try { $who = [string](Test-RequestAuth $Ctx $S) } catch { }
            if (-not $who) { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'sign in first' }) 401; return }
            $body = Read-JsonBody $Ctx
            $user = ''
            $name = ''
            $password = ''
            if ($body) {
                if ($body.user) { $user = [string]$body.user }
                if ($null -ne $body.name) { $name = [string]$body.name }
                if ($null -ne $body.password) { $password = [string]$body.password }
            }
            if (-not $user) { $user = $who }
            try {
                [void](Update-AuthUser $S $user $name $password)
                Write-AuthEvent $S 'user_update' $user ([string]$origin.client) ([bool]$origin.tls) ('by ' + $who)
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; state = (Get-AuthState $S $who) })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message })
            }
            return
        }

        if ($path -eq '/api/auth/user/rename' -and $method -eq 'POST') {
            # The sign-in name, not the display name (that is user/update). The
            # password and authenticator are untouched; the renamed account has to
            # sign in again because its cookie carries the old name.
            $who = ''
            try { $who = [string](Test-RequestAuth $Ctx $S) } catch { }
            if (-not $who) { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'sign in first' }) 401; return }
            $body = Read-JsonBody $Ctx
            $user = ''
            $newUser = ''
            if ($body) {
                if ($body.user) { $user = [string]$body.user }
                if ($body.newUser) { $newUser = [string]$body.newUser }
            }
            if (-not $user) { $user = $who }
            try {
                [void](Rename-AuthUser $S $user $newUser)
                Write-AuthEvent $S 'user_rename' $newUser ([string]$origin.client) ([bool]$origin.tls) ('from ' + $user + ' by ' + $who)
                if ($user -eq $who) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; user = $newUser; signedOut = $true })
                } else {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; state = (Get-AuthState $S $who) })
                }
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message })
            }
            return
        }

        if ($path -eq '/api/auth/user/unlock' -and $method -eq 'POST') {
            $who = ''
            try { $who = [string](Test-RequestAuth $Ctx $S) } catch { }
            if (-not $who) { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'sign in first' }) 401; return }
            $body = Read-JsonBody $Ctx
            $user = ''
            if ($body -and $body.user) { $user = [string]$body.user }
            try {
                [void](Unlock-AuthUser $S $user)
                Write-AuthEvent $S 'user_unlock' $user ([string]$origin.client) ([bool]$origin.tls) ('by ' + $who)
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; state = (Get-AuthState $S $who) })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message })
            }
            return
        }

        if ($path -eq '/api/auth/user/block' -and $method -eq 'POST') {
            $who = ''
            try { $who = [string](Test-RequestAuth $Ctx $S) } catch { }
            if (-not $who) { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'sign in first' }) 401; return }
            $body = Read-JsonBody $Ctx
            $user = ''
            $blocked = $false
            if ($body) {
                if ($body.user) { $user = [string]$body.user }
                if ($null -ne $body.blocked) { $blocked = [bool]$body.blocked }
            }
            if ($user -eq $who) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'you cannot block the account you are signed in as' })
                return
            }
            try {
                [void](Set-AuthUserBlocked $S $user $blocked)
                Write-AuthEvent $S $(if ($blocked) { 'user_block' } else { 'user_unblock' }) $user ([string]$origin.client) ([bool]$origin.tls) ('by ' + $who)
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; state = (Get-AuthState $S $who) })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message })
            }
            return
        }

        if ($path -eq '/api/auth/signout-all' -and $method -eq 'POST') {
            $who = ''
            try { $who = [string](Test-RequestAuth $Ctx $S) } catch { }
            if (-not $who) { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'sign in first' }) 401; return }
            try {
                [void](Clear-AuthSessions $S)
                Write-AuthEvent $S 'signout_all' '' ([string]$origin.client) ([bool]$origin.tls) ('by ' + $who)
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; state = (Get-AuthState $S $who) })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message })
            }
            return
        }

        if ($path -eq '/api/auth/totp/start' -and $method -eq 'POST') {
            $who = ''
            try { $who = [string](Test-RequestAuth $Ctx $S) } catch { }
            if (-not $who) { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'sign in first' }) 401; return }
            $body = Read-JsonBody $Ctx
            $user = ''
            if ($body -and $body.user) { $user = [string]$body.user }
            if (-not $user) { $user = $who }
            $store = Read-AuthStore $S
            $rec = Get-AuthUser $store $user
            if (-not $rec) { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'no such user' }); return }
            # A pending setup (secret stored, not confirmed) is returned again, so a
            # page reload does not invalidate the QR already in the authenticator.
            # "reset" is what asks for a new secret.
            $reset = [bool]($body -and $body.reset -eq $true)
            $secret = ''
            if ($rec.totp -and -not $reset) {
                $secret = [string]$rec.totp
            } else {
                $secret = New-TotpSecret
                $rec.totp = $secret
                $rec.totpOn = $false
                [void](Save-AuthStore $S $store)
            }
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok     = $true
                user   = $user
                secret = $secret
                uri    = (Get-TotpUri -Secret $secret -User $user)
                note   = 'add this to your authenticator app, then press confirm with a code to switch it on'
            })
            return
        }

        if ($path -eq '/api/auth/totp/confirm' -and $method -eq 'POST') {
            $who = ''
            try { $who = [string](Test-RequestAuth $Ctx $S) } catch { }
            if (-not $who) { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'sign in first' }) 401; return }
            $body = Read-JsonBody $Ctx
            $user = ''
            $code = ''
            if ($body) {
                if ($body.user) { $user = [string]$body.user }
                if ($body.code) { $code = [string]$body.code }
            }
            if (-not $user) { $user = $who }
            $store = Read-AuthStore $S
            $rec = Get-AuthUser $store $user
            if (-not $rec -or -not $rec.totp) { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'start the setup first' }); return }
            if (-not (Test-TotpCode $rec.totp $code)) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'that code is not right - check the phone clock, then try the next one' })
                return
            }
            $rec.totpOn = $true
            [void](Save-AuthStore $S $store)
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; state = (Get-AuthState $S $who) })
            return
        }

        if ($path -eq '/api/auth/totp/off' -and $method -eq 'POST') {
            $who = ''
            try { $who = [string](Test-RequestAuth $Ctx $S) } catch { }
            if (-not $who) { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'sign in first' }) 401; return }
            $body = Read-JsonBody $Ctx
            $user = ''
            if ($body -and $body.user) { $user = [string]$body.user }
            if (-not $user) { $user = $who }
            $store = Read-AuthStore $S
            $rec = Get-AuthUser $store $user
            if ($rec) { $rec.totpOn = $false; [void](Save-AuthStore $S $store) }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; state = (Get-AuthState $S $who) })
            return
        }

        # ---- dependencies ---------------------------------------------------
        # The same list deps.ps1 prints, so a missing component can be seen and
        # fixed from Settings instead of being discovered by a tool failing later.
        if ($path -eq '/api/deps' -and $method -eq 'GET') {
            $root = $(if ($S.Agent -and $S.Agent.Root) { [string]$S.Agent.Root } else { $PSScriptRoot })
            if (-not (Get-Command Get-DependencyReport -ErrorAction SilentlyContinue)) {
                $mod = Join-Path $root 'deps.psm1'
                if (Test-Path -LiteralPath $mod) { Import-Module $mod -Force -DisableNameChecking -WarningAction SilentlyContinue }
            }
            $report = @()
            $depErr = ''
            try { $report = @(Get-DependencyReport -Root $root) }
            catch {
                # Say why: an empty list and a broken check look identical otherwise,
                # and "no dependencies" is the one answer that is never true.
                $depErr = $_.Exception.Message
            }

            # Is an install running? The route starts it detached, so the request
            # returns at once and this is how the panel learns it is still going.
            $state = $null
            $stateFile = Join-Path (Join-Path $root 'jobs') 'deps-install.json'
            if (Test-Path -LiteralPath $stateFile) {
                try {
                    $s = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json
                    $alive = $false
                    if ($s.pid) { $alive = [bool](Get-Process -Id ([int]$s.pid) -ErrorAction SilentlyContinue) }
                    $tail = ''
                    $log = Join-Path (Join-Path $root 'jobs') 'deps-install.log'
                    if (Test-Path -LiteralPath $log) {
                        $tail = (Get-Content -LiteralPath $log -Tail 6 -ErrorAction SilentlyContinue) -join "`n"
                    }
                    $state = [pscustomobject]@{ name = [string]$s.name; label = [string]$s.label; running = $alive; started = $s.started; log = $tail }
                } catch { }
            }

            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok       = $true
                root     = $root
                deps     = [object[]]$report
                missing  = [object[]]@($report | Where-Object { -not $_.present -and $_.required })
                optional = [object[]]@($report | Where-Object { -not $_.present -and -not $_.required })
                install  = $state
                error    = $depErr
            })
            return
        }

        if ($path -eq '/api/deps/install' -and $method -eq 'POST') {
            $body = Read-JsonBody $Ctx
            $name = ''
            if ($body -and $null -ne $body.name) { $name = [string]$body.name }
            $root = $(if ($S.Agent -and $S.Agent.Root) { [string]$S.Agent.Root } else { $PSScriptRoot })
            if (-not (Get-Command Get-DependencyInstallPlan -ErrorAction SilentlyContinue)) {
                $mod = Join-Path $root 'deps.psm1'
                if (Test-Path -LiteralPath $mod) { Import-Module $mod -Force -DisableNameChecking -WarningAction SilentlyContinue }
            }
            # The name comes from a browser, so it is only ever a *key*: the plan
            # decides the executable and arguments. Nothing here concatenates a
            # command line out of the request.
            $plan = $null
            $already = $false
            try {
                $plan = Get-DependencyInstallPlan -Root $root -Name $name
                $item = @(Get-DependencyReport -Root $root | Where-Object { $_.name -eq $name }) | Select-Object -First 1
                if ($item -and $item.present) { $already = $true }
            } catch { }
            if ($already) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = ($name + ' is already installed') })
                return
            }
            if (-not $plan) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = ('no automatic install for "' + $name + '"') })
                return
            }

            $jobsDir = Join-Path $root 'jobs'
            if (-not (Test-Path -LiteralPath $jobsDir)) { New-Item -ItemType Directory -Path $jobsDir -Force | Out-Null }
            $log = Join-Path $jobsDir 'deps-install.log'
            $errLog = Join-Path $jobsDir 'deps-install.err.log'
            $stateFile = Join-Path $jobsDir 'deps-install.json'
            try {
                Remove-Item -LiteralPath $log, $errLog -Force -ErrorAction SilentlyContinue
                $proc = Start-Process -FilePath $plan.file -ArgumentList $plan.args -PassThru `
                    -RedirectStandardOutput $log -RedirectStandardError $errLog
                [pscustomobject]@{
                    name = $name; label = $plan.label; pid = $proc.Id; started = [double][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                } | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $stateFile -Encoding UTF8
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok = $true; started = $true; name = $name; label = $plan.label
                    note = ('installing ' + $plan.label + ' - this can take a few minutes; press check again when it stops')
                })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message })
            }
            return
        }

        if ($path -eq '/api/crew/route' -and $method -eq 'GET') {
            # "Who would handle this?" - the router with its reasons, so the keywords
            # can be argued with instead of trusted. No model call, so it is instant.
            $q = ''
            try { $q = [string]$Ctx.Request.QueryString['q'] } catch { }
            $ranked = @()
            try { $ranked = @(Get-CrewRoute -A $S.Agent -Objective $q -Top 5) } catch { }
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok        = $true
                objective = $q
                ranked    = [object[]]$ranked
                line      = $(try { [string](Get-CrewRouteLine -A $S.Agent -Objective $q) } catch { '' })
                autonomy  = $(try { [string](Get-CrewAutonomy $S) } catch { 'advise' })
                quiet     = $(try { [bool](Test-CrewQuietHours $S) } catch { $false })
            })
            return
        }

        # ---- crew: routes, health, brief, dry run ---------------------------
        # The four queries that make the crew inspectable rather than mysterious.
        if ($path -eq '/api/crew/routes' -and $method -eq 'GET') {
            $days = 7
            try { if ($Ctx.Request.QueryString['days']) { $days = [Math]::Min(30, [Math]::Max(1, [int]$Ctx.Request.QueryString['days'])) } } catch { }
            $log = [pscustomobject]@{ rows = @(); byBot = @(); disagreements = 0 }
            try { $log = Get-CrewRouteLog -A $S.Agent -Days $days } catch { }
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok            = $true
                days          = $days
                rows          = [object[]]$log.rows
                byBot         = [object[]]$log.byBot
                disagreements = [int]$log.disagreements
            })
            return
        }

        if ($path -eq '/api/crew/findings' -and $method -eq 'GET') {
            # What the route monitor sees, for the app page and the agent. No model.
            $days = 7
            try { if ($Ctx.Request.QueryString['days']) { $days = [Math]::Min(30, [Math]::Max(1, [int]$Ctx.Request.QueryString['days'])) } } catch { }
            $f = @()
            try { $f = @(Get-RouteFindings -A $S.Agent -Days $days) } catch { }
            $text = ''
            try { $text = [string](Get-RouteFindingsText -A $S.Agent -Days $days) } catch { }
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok       = $true
                days     = $days
                findings = [object[]]$f
                text     = $text
                count    = $f.Count
            })
            return
        }

        if ($path -eq '/api/crew/health' -and $method -eq 'GET') {
            $health = @()
            try { $health = @(Get-CrewHealth -A $S.Agent) } catch { }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; bots = [object[]]$health })
            return
        }

        if ($path -eq '/api/crew/brief' -and $method -eq 'GET') {
            $hours = 12
            try { if ($Ctx.Request.QueryString['hours']) { $hours = [Math]::Min(168, [Math]::Max(1, [int]$Ctx.Request.QueryString['hours'])) } } catch { }
            $brief = $null
            try { $brief = Get-OperatorBrief -A $S.Agent -Hours $hours } catch { }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; brief = $brief })
            return
        }

        if ($path -eq '/api/crew/dryrun' -and $method -eq 'GET') {
            # What the foreman would be told, without spending a token: the bot, the
            # cues, what to hand it (its brief), and the routing line itself.
            $q = ''
            try { $q = [string]$Ctx.Request.QueryString['q'] } catch { }
            $ranked = @()
            $line = ''
            try { $ranked = @(Get-CrewRoute -A $S.Agent -Objective $q -Top 3); $line = [string](Get-CrewRouteLine -A $S.Agent -Objective $q) } catch { }
            $top = $null
            if ($ranked.Count) { $top = $ranked[0] }
            $brief = ''
            if ($top) {
                try { $brief = [string](Get-CrewMemberBySlug $S.Agent ([string]$top.slug)).brief } catch { }
            }
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok       = $true
                objective = $q
                ranked   = [object[]]$ranked
                line     = $line
                brief    = $brief
                autonomy = $(try { [string](Get-CrewAutonomy $S) } catch { 'advise' })
                wouldAsk = $(if ($top -and $top.confident) { [string]$top.slug } else { '' })
            })
            return
        }

        # ---- crew map -----------------------------------------------------
        # ---- crew map -----------------------------------------------------
        # The Crew Map page draws this: the cast, who is working, and the workers
        # in orbit. Live runs only - the map is about what is happening now, not a
        # history lesson.
        if ($path -eq '/api/crew/map' -and $method -eq 'GET') {
            $crew = @(Get-Crew -A $S.Agent)
            $live = @()
            try {
                foreach ($j in @($S.Agent.Jobs)) {
                    if (-not $j) { continue }
                    if (-not ($j.status -in @('running', 'waiting_approval', 'queued'))) { continue }
                    if (-not $j.crew) { continue }
                    $live += [pscustomobject]@{
                        id     = [string]$j.id
                        crew   = [string]$j.crew
                        name   = $(if ($j.crewName) { [string]$j.crewName } else { [string]$j.crew })
                        parent = [string]$j.parent
                        depth  = [int]$j.depth
                        status = [string]$j.status
                        step   = [int]$j.step
                        objective = ([string]$j.objective -replace '\s+', ' ').Substring(0, [Math]::Min(90, (([string]$j.objective -replace '\s+', ' ')).Length))
                    }
                }
            } catch { }
            $channels = @()
            try { $channels = @(Get-TeamChannels -A $S.Agent -Minutes 1440) } catch { }
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok       = $true
                crew     = [object[]]$crew
                live     = [object[]]$live
                channels = [object[]]$channels
                at       = [double][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            })
            return
        }

        # ---- crew ---------------------------------------------------------
        # The roster is a list, so it does not fit the flat settings store: it is
        # crew.json beside it. GET always answers with a usable roster (the defaults
        # are seeded on first read), POST replaces the whole list, and reset puts the
        # starting crew back - three verbs, no partial-edit API to get wrong.
        if ($path -eq '/api/crew' -and $method -eq 'GET') {
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok   = $true
                crew = [object[]](Get-Crew -A $S.Agent)
                path = [string](Join-Path $S.Agent.Root 'crew.json')
            })
            return
        }

        if ($path -eq '/api/crew' -and $method -eq 'POST') {
            $body = Read-JsonBody $Ctx
            if ($body -and $body.rename -eq $true) {
                # Fresh human names, keeping slugs, roles, personas and voices.
                $crew = @(Rename-Crew -A $S.Agent)
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; crew = [object[]]$crew })
                return
            }
            if ($body -and $body.reset -eq $true) {
                [void](Save-Crew -A $S.Agent -Crew @(New-DefaultCrew))
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; crew = [object[]](Get-Crew -A $S.Agent) })
                return
            }
            $list = @()
            # What is on disk now. The soul fields fall back to this when the request
            # does not carry them at all: a page loaded before the fields existed
            # posts a member without them, and "absent" must not mean "clear it" -
            # that would wipe a bot's learned lessons by pressing save on an old tab.
            $before = @{}
            try { foreach ($m in @(Get-Crew -A $S.Agent)) { $before[[string]$m.slug] = $m } } catch { }
            if ($body -and $body.crew) {
                foreach ($e in @($body.crew)) {
                    if (-not $e) { continue }
                    $slug = ([string]$e.slug).Trim().ToLowerInvariant()
                    if (-not $slug -and $e.name) {
                        # A new member may arrive with only a name; make a slug from it.
                        $slug = (([string]$e.name).ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
                    }
                    if (-not $slug) { continue }
                    $prev = $before[$slug]
                    $keepSoul = {
                        param($given, $was)
                        if ($null -ne $given) { return [string]$given }
                        if ($prev) { return [string]$was }
                        return ''
                    }
                    $list += [pscustomobject]@{
                        slug    = $slug
                        name    = [string]$e.name
                        role    = [string]$e.role
                        voice   = [string]$e.voice
                        model   = [string]$e.model
                        # Absent means keep what is on disk (an older tab
                        # must not wipe a pin/grant); empty means clear it.
                        engine     = $(if ($null -ne $e.engine) { [string]$e.engine } elseif ($prev) { [string]$prev.engine } else { '' })
                        toolScope  = $(if ($null -ne $e.toolScope) { [string]$e.toolScope } elseif ($prev) { [string]$prev.toolScope } else { '' })
                        toolGroups = $(if ($null -ne $e.toolGroups) { [string]$e.toolGroups } elseif ($prev) { [string]$prev.toolGroups } else { '' })
                        blurb   = [string]$e.blurb
                        handles = [string]$e.handles
                        brief   = [string]$e.brief
                        theme   = [string]$e.theme
                        # Owner marker: written by the app sync, never edited in
                        # the UI, so an absent field keeps what is on disk.
                        from    = (& $keepSoul $e.from $(if ($prev) { $prev.from } else { '' }))
                        # An avatar is a choice, not a derived field: absent means
                        # "keep the one already chosen", empty means clear it.
                        avatar  = $(if ($null -ne $e.avatar) { [string]$e.avatar } elseif ($prev) { [string]$prev.avatar } else { '' })
                        maxSteps = $(if ($null -ne $e.maxSteps) { [int]$e.maxSteps } else { 0 })
                        persona = [string]$e.persona
                        values  = (& $keepSoul $e.values $prev.values)
                        style   = (& $keepSoul $e.style $prev.style)
                        limits  = (& $keepSoul $e.limits $prev.limits)
                        learned = (& $keepSoul $e.learned $prev.learned)
                        enabled = $(if ($null -ne $e.enabled) { [bool]$e.enabled } else { $true })
                    }
                }
            }
            if (-not $list.Count) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'a crew needs at least one member with a name'; crew = [object[]](Get-Crew -A $S.Agent) })
                return
            }
            $saved = Save-Crew -A $S.Agent -Crew $list
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok   = [bool]$saved
                crew = [object[]](Get-Crew -A $S.Agent)
            })
            return
        }

        if ($path -eq '/api/crew/refresh-app' -and $method -eq 'POST') {
            Send-JsonResponse $Ctx (Refresh-ModuleCrewBots -A $S.Agent)
            return
        }

        if ($path -eq '/api/voice/status' -and $method -eq 'GET') {
            $rt = Test-PiperRuntime
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok         = $true
                ready      = [bool](Test-PiperReady)
                runtime    = $rt
                python     = [string](Get-PiperPython)
                voicesDir  = [string](Get-PiperPaths).VoicesDir
                voices     = [object[]](Get-PiperVoices)
                agentVoice = [pscustomobject](Get-AgentVoiceMap)
            })
            return
        }

        if ($path -eq '/api/voice/catalog' -and $method -eq 'GET') {
            $refresh = $false
            try { $refresh = ([string]$Ctx.Request.QueryString['refresh'] -eq '1') } catch { }
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok    = $true
                voices = [object[]](Get-PiperCatalog -Refresh:$refresh)
            })
            return
        }

        if ($path -eq '/api/voice/install' -and $method -eq 'POST') {
            $body = Read-JsonBody $Ctx
            $id = ''; $url = ''; $repo = ''
            if ($body) {
                if ($null -ne $body.id) { $id = [string]$body.id }
                if ($null -ne $body.url) { $url = [string]$body.url }
                if ($null -ne $body.repo) { $repo = [string]$body.repo }
            }
            if (-not $id -and $url) {
                # A direct url still needs a filename to store it under.
                $id = [System.IO.Path]::GetFileName($url) -replace '\.onnx$', ''
            }
            $r = Install-PiperVoice -Id $id -RepoPath $repo -Url $url
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok    = [bool]$r.ok
                id    = $id
                error = [string]$r.error
                voices = [object[]](Get-PiperVoices)
            })
            return
        }

        if ($path -eq '/api/voice/upload' -and $method -eq 'POST') {
            # Raw bytes, not JSON: a Piper voice is 60-110 MB and base64 inside a
            # JSON object is both slower and a parse risk. The filename rides in
            # the query string; the body is the file.
            $name = ''
            try { $name = [string]$Ctx.Request.QueryString['name'] } catch { }
            $name = ([System.IO.Path]::GetFileName($name) -replace '[^A-Za-z0-9._-]', '')
            # Piper pairs a voice as <name>.onnx + <name>.onnx.json. A config
            # someone uploads as plain <name>.json is stored under the name the
            # reader actually looks for, instead of becoming an orphan file.
            if ($name -match '\.json$' -and $name -notmatch '\.onnx\.json$') {
                $name = ($name -replace '\.json$', '') + '.onnx.json'
            }
            $allowed = $name -match '\.onnx$' -or $name -match '\.json$'
            if (-not $name -or -not $allowed) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'the file must be the voice .onnx or its .json' }) 400
                return
            }

            $bytes = $null
            try {
                $ms = New-Object System.IO.MemoryStream
                $Ctx.Request.InputStream.CopyTo($ms)
                $bytes = $ms.ToArray()
                $ms.Dispose()
            } catch { $bytes = $null }
            if (-not $bytes -or $bytes.Length -lt 1) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'no file data arrived' }) 400
                return
            }
            if ($bytes.Length -gt 300MB) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'that file is larger than 300 MB' }) 413
                return
            }

            $dir = ''
            try { $dir = [string](Get-PiperPaths).VoicesDir } catch { }
            if (-not $dir) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'could not find the voices folder' }) 500
                return
            }
            try {
                if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
                $dest = Join-Path $dir $name
                [System.IO.File]::WriteAllBytes($dest, $bytes)
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok    = $true
                    name  = $name
                    bytes = [int64]$bytes.Length
                    dir   = $dir
                })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 500
            }
            return
        }

        if ($path -eq '/api/voice/delete' -and $method -eq 'POST') {
            $body = Read-JsonBody $Ctx
            $id = ''
            if ($body -and $null -ne $body.id) { $id = [string]$body.id }
            $removed = @(Remove-PiperVoice -Id $id)
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok      = ($removed.Count -gt 0)
                id      = $id
                removed = $removed
                voices  = [object[]](Get-PiperVoices)
            })
            return
        }

        if ($path -eq '/api/voice/agents' -and $method -eq 'POST') {
            # Assign a voice to a named agent, or clear one by sending an empty
            # voice. Names come from the dashboard (teamName derives them from the
            # run id), so the map is stored by name, not by run.
            $body = Read-JsonBody $Ctx
            $map = Get-AgentVoiceMap
            if ($body -and $body.map) {
                foreach ($p in $body.map.PSObject.Properties) {
                    $map[[string]$p.Name] = [string]$p.Value
                }
            }
            if ($body -and $body.clear -eq $true) { $map = @{} }
            if ($body -and $body.keep) {
                # Prune: every name the caller did not list is a run that is no
                # longer on the crew bar. Without this the map grows for ever with
                # one-off runs, which is exactly what it looked like.
                $keep = @{}
                foreach ($k in @($body.keep)) { $keep[[string]$k] = $true }
                $pruned = @{}
                foreach ($k in @($map.Keys)) { if ($keep.ContainsKey([string]$k)) { $pruned[[string]$k] = $map[$k] } }
                $map = $pruned
            }
            [void](Set-AgentVoiceMap $map)
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; agentVoice = [pscustomobject]$map })
            return
        }

        if ($path -eq '/api/voice/dataset' -and $method -eq 'POST') {
            $body = Read-JsonBody $Ctx
            $dir = ''
            if ($body -and $null -ne $body.path) { $dir = [string]$body.path }
            $check = Test-PiperDataset -Path $dir
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok       = [bool]$check.ok
                clips    = [int]$check.clips
                sampleRate = [int]$check.sampleRate
                issues   = [object[]]$check.issues
                command  = [string](Get-PiperTrainCommand -Dataset $dir -SampleRate $(if ($check.sampleRate -gt 0) { $check.sampleRate } else { 22050 }))
            })
            return
        }

        if ($path -like '/api/voice/audio/*' -and $method -eq 'GET') {
            # Preview playback for the browser: the WAV Piper just wrote.
            $name = [string]($path -replace '^/api/voice/audio/', '')
            $name = [System.IO.Path]::GetFileName($name)
            if ($name -notmatch '^[A-Za-z0-9_.-]+\.wav$') {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'not a wav name' }) 400
                return
            }
            $file = Join-Path (Get-PiperPaths).OutDir $name
            if (-not (Test-Path -LiteralPath $file)) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'no such clip' }) 404
                return
            }
            try {
                $bytes = [System.IO.File]::ReadAllBytes($file)
                $Ctx.Response.ContentType = 'audio/wav'
                $Ctx.Response.AddHeader('Cache-Control', 'no-store')
                $Ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
                $Ctx.Response.OutputStream.Close()
                # Delivered once, so it is done: the clip exists for exactly one
                # read. A replay re-synthesises, which is cheaper than keeping a
                # WAV of every sentence the app has ever spoken - and with the
                # tmpfs mount, cheaper in RAM. Only synthesised clips are removed;
                # a training sample in the same folder is not ours to delete.
                if ($name -like 'piper-*') {
                    try { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue } catch { }
                }
            } catch { }
            return
        }

        if ($path -eq '/api/voice/tone' -and $method -eq 'POST') {
            # One beep, generated by us, played by the same code as a Piper voice.
            # It is the only way to tell "the app cannot make sound" from "Piper
            # cannot": if the beep is silent too, the answer is the machine.
            $note = Invoke-TestSound
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok   = ($note -like 'played*')
                note = $note
            })
            return
        }

        if ($path -eq '/api/voice/note' -and $method -eq 'POST') {
            # Synthesise a voice NOTE - OGG/Opus, which is what a phone will play
            # as a push-to-talk message. It produces the file and stops there:
            # picking the contact to send it to is the operator's call, not a
            # side effect of opening Settings.
            $body = Read-JsonBody $Ctx
            $text = ''
            $voice = ''
            $speed = 100
            if ($body) {
                if ($null -ne $body.text) { $text = [string]$body.text }
                if ($null -ne $body.voice) { $voice = [string]$body.voice }
                if ($null -ne $body.speed) { $speed = [int]$body.speed }
            }
            if (-not $text.Trim()) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'nothing to say' })
                return
            }
            $r = New-PiperVoiceNote -Text $text -VoiceId $voice -LengthScale ([math]::Round(100.0 / [double]$speed, 2))
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok    = [bool]$r.ok
                file  = [string]$r.path
                voice = [string]$r.voice
                bytes = [int64]$r.bytes
                error = [string]$r.error
            })
            return
        }

        if ($path -eq '/api/voice/clip' -and $method -eq 'POST') {
            # Synthesise without playing, and hand the browser a url. Used by the
            # Settings preview so the sound comes out of the browser tab the user
            # is looking at, and by anything that wants the WAV itself.
            $body = Read-JsonBody $Ctx
            $text = 'This is how I sound.'
            $voice = ''; $speed = $null
            if ($body) {
                if ($null -ne $body.text) { $text = [string]$body.text }
                if ($null -ne $body.voice) { $voice = [string]$body.voice }
                if ($null -ne $body.speed) { $speed = [int]$body.speed }
            }
            if (-not $voice) { $voice = [string](Get-ConfigValue $S 'voice.piperVoice') }
            # The same quiet-hours gate as /api/speak: this is the path the dashboard
            # and the WhatsApp page use for announcements.
            $urgent = $false
            if ($text.TrimStart().StartsWith('[urgent]')) { $urgent = $true; $text = ($text -replace '^\s*\[urgent\]\s*', '') }
            if (-not $urgent) {
                $quiet = $false
                try { $quiet = Test-CrewQuietHours $S } catch { }
                if ($quiet) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; url = ''; error = 'quiet hours' })
                    return
                }
            }
            if ($null -eq $speed -or [int]$speed -le 0) { $speed = [int](Get-ConfigValue $S 'voice.piperSpeed') }
            if (-not $speed -or [int]$speed -le 0) { $speed = 100 }
            $r = New-PiperWav -Text $text -VoiceId $voice -LengthScale ([math]::Round(100.0 / [double]$speed, 2)) -DefaultVoice ([string](Get-ConfigValue $S 'voice.piperVoice'))
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok        = [bool]$r.ok
                url       = $(if ($r.ok) { '/api/voice/audio/' + [System.IO.Path]::GetFileName($r.path) } else { '' })
                voice     = [string]$r.voice
                requested = [string]$r.requested
                fallback  = [bool]$r.fallback
                seconds   = $r.seconds
                error     = [string]$r.error
            })
            return
        }

        if ($path -eq '/api/help' -and $method -eq 'GET') {
            # The Help page is generated from the live app where it can be: the
            # tool list is the tool list, not documentation that drifts from it.
            $tools = @()
            try {
                $profile = 'full'
                if ($S.Agent -and $S.Agent.Profile) { $profile = [string]$S.Agent.Profile }
                foreach ($t in (Get-AgentTools -A $S.Agent -Profile $profile)) {
                    $props = @()
                    try {
                        $propsObj = $t.parameters.properties
                        if ($propsObj -is [System.Collections.IDictionary]) {
                            # The tool schemas are hashtables: iterate keys, not
                            # PSObject properties (that lists Keys/Count/...).
                            foreach ($k in @($propsObj.Keys)) {
                                $v = $propsObj[$k]
                                $props += [pscustomobject]@{
                                    name        = [string]$k
                                    description = [string]$v.description
                                    type        = [string]$v.type
                                }
                            }
                        } elseif ($propsObj) {
                            foreach ($p in $propsObj.PSObject.Properties) {
                                $props += [pscustomobject]@{ name = $p.Name; description = [string]$p.Value.description; type = [string]$p.Value.type }
                            }
                        }
                    } catch { }
                    $tools += [pscustomobject]@{
                        name        = [string]$t.name
                        policy      = [string]$t.policy
                        description = [string]$t.description
                        parameters  = [object[]]$props
                        module      = [string]$t.module
                        plugin      = [string]$t.plugin
                    }
                }
            } catch { }

            $sections = @()
            try {
                $view = Get-ConfigView $S
                foreach ($sec in $view.sections) {
                    $fields = @()
                    foreach ($f in $sec.fields) {
                        $fields += [pscustomobject]@{ key = $f.key; label = $f.label; type = $f.type; help = [string]$f.help }
                    }
                    $sections += [pscustomobject]@{ name = $sec.name; fields = [object[]]$fields }
                }
            } catch { }

            # Help an app owns. It is read from the module's own manifest, so a help
            # entry cannot outlive the app: disable or remove the folder and it is gone
            # from this list in the same breath as the tab.
            $moduleHelp = @()
            try {
                foreach ($m in (Get-FeatureManifests)) {
                    if (-not $m.help) { continue }
                    if (-not (Get-FeatureEnabled $S $m)) { continue }
                    $moduleHelp += [pscustomobject]@{
                        app       = [string]$m.name
                        label     = [string]$m.label
                        steps     = [object[]]@($m.help.steps)
                        fixes     = [object[]]@($m.help.fixes)
                        shortcuts = [object[]]@($m.help.shortcuts)
                        slash     = [object[]]@($m.help.slash)
                    }
                }
            } catch { }

            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok       = $true
                version  = '1.0'
                tools    = [object[]]($tools | Sort-Object name)
                apps     = [object[]](Get-AppRegistry $S)
                sections = [object[]]$sections
                moduleHelp = [object[]]$moduleHelp
                bridge   = (Get-CopilotBridgeState $S)
                paths    = [pscustomobject]@{
                    app       = $PSScriptRoot
                    workspace = $(if ($S.Agent) { [string]$S.Agent.Workspace } else { '' })
                    jobs      = $(if ($S.Agent) { [string]$S.Agent.JobsDir } else { '' })
                    settings  = (Get-SettingsPath)
                }
                counts   = [pscustomobject]@{
                    tools   = $tools.Count
                    modules = @($S.Modules.Keys).Count
                    jobs    = $(if ($S.Agent) { @($S.Agent.Jobs).Count } else { 0 })
                }
            })
            return
        }

        if ($path -eq '/api/apps/remove' -and $method -eq 'POST') {
            # App removal from the creator page (and anything else with a
            # session): the folder goes to the trash, never deleted in place.
            # appstore.psm1 owns the rules so the agent tool cannot drift.
            $body = Read-JsonBody $Ctx
            $name = ''
            if ($body -and $body.name) { $name = [string]$body.name }
            try {
                $gone = Remove-FeatureApp -Root $script:AppRoot -Name $name -State $S
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok = $true; name = $gone.name; trash = $gone.trash; hook = $gone.hook
                })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
            }
            return
        }

        if ($path -eq '/api/apps/scaffold' -and $method -eq 'POST') {
            # Write a starter app package under workspace\apps-build\<name> so it
            # can be edited (by the agent or by hand) and then imported.
            $body = Read-JsonBody $Ctx
            $name = ''
            if ($body -and $body.name) { $name = [string]$body.name }
            $label = ''
            if ($body -and $body.label) { $label = [string]$body.label }
            $desc = ''
            if ($body -and $body.description) { $desc = [string]$body.description }
            $pane = $true
            if ($body -and ($body.PSObject.Properties.Name -contains 'pane')) { $pane = [bool]$body.pane }
            try {
                $app = New-FeatureAppScaffold -Root $script:AppRoot -Name $name -Label $label -Description $desc -Pane $pane
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; scaffold = $app })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
            }
            return
        }

        if ($path -eq '/api/apps/import' -and $method -eq 'POST') {
            # Install an app from a folder or a .zip the operator points at. The
            # package is the module folder: module.json, <name>.html and any code.
            $body = Read-JsonBody $Ctx
            $src = ''
            if ($body -and $body.path) { $src = [string]$body.path }
            $force = [bool]$(if ($body -and $null -ne $body.force) { $body.force } else { $false })
            try {
                $app = Import-FeatureAppPackage -Root $script:AppRoot -Path $src -Force:$force
                # Same as the store install: load the code now, so the app's tools
                # and the routine it owns exist without a restart.
                try { [void](Activate-FeatureApp $S) } catch { }
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; app = $app })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
            }
            return
        }

        if ($path -eq '/api/apps/export' -and $method -eq 'POST') {
            # Strip an installed app out as a zip package to carry elsewhere.
            $body = Read-JsonBody $Ctx
            $name = ''
            if ($body -and $body.name) { $name = [string]$body.name }
            $out = ''
            if ($body -and $body.outDir) { $out = [string]$body.outDir }
            try {
                $pkg = Export-FeatureAppPackage -Root $script:AppRoot -Name $name -OutDir $out
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; package = $pkg })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
            }
            return
        }

        if ($path -eq '/api/apps/category' -and $method -eq 'POST') {
            # Tidy-up category for an app, stored in its manifest so it travels
            # with the package. Empty removes it (the app falls back to its kind).
            $body = Read-JsonBody $Ctx
            $name = ''
            if ($body -and $body.name) { $name = [string]$body.name }
            $cat = ''
            if ($body -and $null -ne $body.category) { $cat = [string]$body.category }
            try {
                $res = Set-FeatureAppCategory -Root $script:AppRoot -Name $name -Category $cat
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; name = $res.name; category = $res.category })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
            }
            return
        }

        if ($path -eq '/api/apps/python' -and ($method -eq 'GET' -or $method -eq 'POST')) {
            # The lifecycle of a python app: list, start, stop, restart, install.
            # A POST answers with the state after the action, so the page never
            # has to guess whether it worked.
            if ($method -eq 'GET') {
                $list = @()
                foreach ($m in (Get-PyAppManifest)) { $list += Get-PyAppState $S $m }
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; apps = [object[]]$list })
                return
            }
            $body = Read-JsonBody $Ctx
            $name = ''
            if ($body -and $body.name) { $name = [string]$body.name }
            $action = 'start'
            if ($body -and $body.action) { $action = [string]$body.action }
            $m = @(Get-PyAppManifest $name)
            if (-not $m.Count) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = ('no python app named ' + $name) }) 404
                return
            }
            $m = $m[0]
            $result = $null
            switch ($action) {
                'install' { $result = Install-PyAppRequirements $m }
                'stop' { $result = Stop-PyApp $m }
                'restart' { [void](Stop-PyApp $m); Start-Sleep -Milliseconds 400; $result = Start-PyApp $S $m }
                default { $result = Start-PyApp $S $m }
            }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = [bool]$result.ok; action = $action; result = $result; state = (Get-PyAppState $S $m) })
            return
        }

    if ($path -eq '/api/app-output') {
        # What each app may say (core\76-app-output.ps1). GET lists every app for
        # Settings > App output; POST stores one app's two switches.
        if ($method -eq 'GET') {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; apps = [object[]](Get-AppOutputView $S) })
            return $true
        }
        $body = Read-JsonBody $Ctx
        $name = ''
        if ($body -and $body.name) { $name = [string]$body.name }
        if (-not $name.Trim()) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'name is required' }) 400
            return $true
        }
        $t = $null
        $c = $null
        if ($body -and $null -ne $body.ticker) { $t = [bool]$body.ticker }
        if ($body -and $null -ne $body.terminal) { $c = [bool]$body.terminal }
        $ok = Set-AppOutput $S $name $t $c
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $ok; app = $name; ticker = $(if ($null -ne $t) { $t } else { $null }); terminal = $(if ($null -ne $c) { $c } else { $null }) })
        return $true
    }

    if ($path -eq '/api/app-update' -and $method -eq 'POST') {
        # One call for "this app has something to say", so a python app (which has
        # no Add-MatrixItem) has the same two channels as a PowerShell module and
        # obeys the same switches. Body: { app, text, channel? } where channel is
        # ticker (default), terminal, or both. Answer says which took it.
        $body = Read-JsonBody $Ctx
        $app = ''
        if ($body -and $body.app) { $app = [string]$body.app }
        $text = ''
        if ($body -and $body.text) { $text = [string]$body.text }
        $channel = 'ticker'
        if ($body -and $body.channel) { $channel = [string]$body.channel }
        if (-not $app.Trim() -or -not $text.Trim()) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'app and text are required' }) 400
            return $true
        }
        $posted = @(Add-AppUpdate $S $app $text $channel)
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; app = $app; posted = [object[]]$posted; muted = ($posted.Count -eq 0) })
        return $true
    }

        if ($path -eq '/api/apps/menu' -and $method -eq 'POST') {
            # Put a feature app in the menu bar, take it out, or move it under
            # the Apps/Comms menu. This edits the app's own manifest, so the
            # folder stays the only source of truth and the next settings read
            # (and the next page load) sees the change. appstore.psm1 validates
            # the name and refuses anything that is not a module folder.
            $body = Read-JsonBody $Ctx
            $name = ''
            if ($body -and $body.name) { $name = [string]$body.name }
            $pane = $true
            if ($body -and ($body.PSObject.Properties.Name -contains 'pane')) { $pane = [bool]$body.pane }
            $group = ''
            if ($body -and ($null -ne $body.group)) { $group = [string]$body.group }
            try {
                $res = Set-FeatureAppMenu -Root $script:AppRoot -Name $name -Pane $pane -Group $group
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok = $true; name = $res.name; pane = $res.pane; group = $res.group; manifest = $res.manifest
                })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
            }
            return
        }

        if ($path -eq '/api/update') {
            # Settings > Updates. Code only - the script pulls on a clean tree and
            # writes jobs/update-pending.json; the restart is the watcher's job so a
            # press can never kill a turn in flight. GET reports, POST pulls.
            # Join twice: a literal 'scripts\update-agent.ps1' is a Windows path,
            # and in the Linux container it resolves to /app/scripts\update-agent.ps1
            # - so the panel permanently said the script was missing.
            $updScript = Join-Path (Join-Path $script:AppRoot 'scripts') 'update-agent.ps1'
            if (-not (Test-Path -LiteralPath $updScript)) {
                # A container is updated by rebuilding its image, not by pulling code
                # into a running process. Saying so is better than a 400 the browser
                # logs as a console error on every page load.
                $note = 'this install updates by rebuilding the image (scripts/update-agent.ps1 is not part of it)'
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok = ($method -ne 'POST'); mode = 'image'; checked = $false; note = $note; error = $note
                }) $(if ($method -eq 'POST') { 400 } else { 200 })
                return
            }
            $args2 = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $updScript)
            if ($method -ne 'POST') { $args2 += '-Check' }
            $out = ''
            try { $out = (& (Get-Command pwsh -ErrorAction Stop).Source @args2 2>&1 | Out-String).Trim() } catch { $out = $_.Exception.Message }
            $pending = Join-Path (Join-Path $script:AppRoot 'jobs') 'update-pending.json'

            # What the panel shows: where this checkout is, and the tail of the log
            # so "did it update?" never depends on watching a console.
            # A container built from an image has no .git, and a command that
            # prints nothing casts to $null - not ''. Calling .Trim() on that
            # threw and made GET /api/update answer 500 on every container
            # install. Join first, then trim, so "no git here" is an empty string.
            $commit = ''
            $branch = ''
            try { $commit = ((@(& git -C $script:AppRoot rev-parse --short HEAD 2>$null) -join '')).Trim() } catch { $commit = '' }
            try { $branch = ((@(& git -C $script:AppRoot rev-parse --abbrev-ref HEAD 2>$null) -join '')).Trim() } catch { $branch = '' }

            # The same build, mirrored into a store checkout, is how a machine that
            # was installed from a zip (no .git) gets a newer version: it fetches the
            # store and unpacks poweragent-latest.zip over the programme files.
            # Report the newest release found there so the panel can say what is there.
            $storeRel = $null
            try {
                $storeRoot = Join-Path $script:AppRoot 'data\store'
                foreach ($d in @(Get-ChildItem -LiteralPath $storeRoot -Directory -ErrorAction SilentlyContinue)) {
                    $relFile = Join-Path (Join-Path $d.FullName 'poweragent') 'release.json'
                    if (-not (Test-Path -LiteralPath $relFile)) { continue }
                    $r = Get-Content -LiteralPath $relFile -Raw | ConvertFrom-Json
                    if (-not $r.version) { continue }
                    if (-not $storeRel -or [string]$r.built -gt [string]$storeRel.built) {
                        $storeRel = [pscustomobject]@{
                            store   = [string]$d.Name
                            version = [string]$r.version
                            commit  = [string]$r.commit
                            built   = [string]$r.built
                            sha256  = [string]$r.sha256
                            file    = (Join-Path (Join-Path $d.FullName 'poweragent') 'poweragent-latest.zip')
                        }
                    }
                }
            } catch { }

            $logTail = ''
            $logFile = Join-Path $script:AppRoot 'jobs\update.log'
            if (Test-Path -LiteralPath $logFile) {
                try { $logTail = ((Get-Content -LiteralPath $logFile -Tail 12 -ErrorAction Stop) -join "`n") } catch { }
            }

            Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok      = $true
                    mode    = $(if ($method -eq 'POST') { 'update' } else { 'check' })
                    output  = $out
                    pending = (Test-Path -LiteralPath $pending)
                    commit  = $commit
                    branch  = $branch
                    store   = $storeRel
                    log     = $logTail
                })
            return
        }

        if ($path -eq '/api/apps') {
            if ($method -eq 'GET') {
                # ?light=1 answers only what the tab bar needs. The Apps panel
                # asks for the full list; the tab bar must not wait for a bridge
                # probe and a health check per python app, which measured 2-4 s
                # and is why module tabs looked like they never appeared.
                $light = $false
                try { $light = ([string]$Ctx.Request.QueryString['light'] -in @('1', 'true', 'yes')) } catch { }
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; apps = [object[]](Get-AppRegistry $S -Light:$light) })
                return
            }
            if ($method -eq 'POST') {
                $body = Read-JsonBody $Ctx
                $name = ''
                if ($body -and $body.name) { $name = [string]$body.name }
                if ($name -eq 'external:bench') {
                    # Launch the LLmTest script in its own window. It is a
                    # WinForms app: it does not need to be a service, and it
                    # must not block this process.
                    $bench = ''
                    try { $bench = [string](Get-ConfigValue $S 'apps.benchStudioPath') } catch { }
                    if (-not $bench) { $bench = 'D:\ocg\LLmTest\Bench-Studio.ps1' }
                    if (-not (Test-Path -LiteralPath $bench)) {
                        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = "Bench Studio is not at $bench - set apps.benchStudioPath in Settings" }) 404
                        return
                    }
                    $exe = (Get-Process -Id $PID).Path
                    if (-not $exe) { $exe = 'pwsh' }
                    try {
                        Start-Process -FilePath $exe -ArgumentList @('-NoProfile', '-File', $bench) -WorkingDirectory (Split-Path $bench -Parent) | Out-Null
                        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; launched = $bench })
                    } catch {
                        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 500
                    }
                    return
                }
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = "nothing to launch for '$name'" }) 400
                return
            }
        }

        if ($path -eq '/api/menus') {
            # The operator's own menus on the tab bar. Stored in data\menus.json
            # rather than the settings schema: it is UI state, not a secret and not
            # a per-run fact. An item names an existing pane, so this is not a
            # second app registry - a stale id falls back to Chat in showTab().
            $menuPath = Join-Path (Join-Path $script:AppRoot 'data') 'menus.json'
            if ($method -eq 'GET') {
                $stored = @()
                try {
                    $raw = @((Get-Content -LiteralPath $menuPath -Raw -ErrorAction Stop | ConvertFrom-Json))
                    # An older writer used -AsArray on an array and produced [[...]];
                    # accept that shape rather than handing the page a menu-of-menus.
                    if ($raw.Count -eq 1 -and $raw[0] -is [System.Array]) { $stored = @($raw[0]) }
                    else { $stored = @($raw) }
                } catch { $stored = @() }

                # One menu per group, filled from the app registry, so installing
                # an app puts it on its menu with no list to edit. data\menus.json
                # is now curation only: a label, an icon, a hand-made submenu, or
                # a menu of the operator's own that is not one of the groups.
                $storedById = @{}
                foreach ($m in $stored) {
                    if ($m -and $m.id) { $storedById[([string]$m.id).ToLowerInvariant()] = $m }
                }

                # Get-AppRegistry returns its list as a single object (the
                # function ends with `,([object[]]$apps)` to stop the pipeline
                # unrolling it), so @() around it would collect one item - an
                # array - and every group would look empty. Flatten both shapes.
                $apps = @()
                try {
                    foreach ($r in (Get-AppRegistry $S -Light)) {
                        if ($r -is [System.Array]) { $apps += @($r) } else { $apps += $r }
                    }
                } catch { $apps = @() }

                $menus = @()
                foreach ($g in $script:AppGroupDefs) {
                    $curated = $storedById[$g.id]
                    $label = $g.label
                    $icon = $g.icon
                    if ($curated) {
                        if ([string]$curated.label) { $label = [string]$curated.label }
                        if ([string]$curated.icon) { $icon = [string]$curated.icon }
                    }

                    # Curated entries first, and a curated submenu claims its
                    # children so they are not also listed flat beside it.
                    $items = @()
                    $have = @{}
                    $claimed = @{}
                    foreach ($it in @($curated.items)) {
                        if (-not $it) { continue }
                        if ([string]$it.kind -eq 'menu') {
                            foreach ($c in @($it.items)) {
                                if ($c -and $c.id) { $claimed[([string]$c.id).ToLowerInvariant()] = $true }
                            }
                            $items += $it
                            continue
                        }
                        if ($it.id) { $have[([string]$it.id).ToLowerInvariant()] = $true }
                        $items += $it
                    }

                    # Then every app filed under this group that is not there yet.
                    foreach ($a in $apps) {
                        if ([string]$a.group -ne $g.id) { continue }
                        # A pane tab is named module-<name>; a page-only module
                        # (terminal) has no pane but does have a URL, and clients
                        # resolve module-<name> to that page themselves.
                        #
                        # Any app with a tab is openable, whatever its kind: the
                        # pane modules are kind 'module', and requiring kind 'tab'
                        # here dropped every one of them - a Games menu with 13
                        # apps came out with 5.
                        $id = ''
                        if ($a.tab) { $id = [string]$a.tab }
                        elseif ([string]$a.name -like 'module:*' -and $a.url) {
                            $id = 'module-' + ([string]$a.name).Substring(7)
                        }
                        if (-not $id) { continue }
                        $key = $id.ToLowerInvariant()
                        if ($have.ContainsKey($key) -or $claimed.ContainsKey($key)) { continue }
                        $have[$key] = $true
                        $items += [pscustomobject]@{ kind = 'tab'; id = $id; label = [string]$a.label }
                    }

                    if ($items.Count) {
                        $menus += [pscustomobject]@{ id = $g.id; label = $label; icon = $icon; generated = $true; items = [object[]]$items }
                    }
                }

                # Anything the operator made that is not a group menu.
                foreach ($m in $stored) {
                    if (-not $m -or -not $m.id) { continue }
                    if (Get-AppGroupDef ([string]$m.id)) { continue }
                    $menus += $m
                }

                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; menus = [object[]]$menus })
                return
            }
            if ($method -eq 'POST') {
                $body = Read-JsonBody $Ctx
                $rawList = @()
                if ($body -and $body.menus) { $rawList = @($body.menus) }
                $clean = @()
                $seen = @{}
                # The glyph names the dashboard actually defines (#wiz-*). An
                # unknown one falls back to apps so a bad payload cannot draw a
                # blank button.
                $iconNames = @('agent', 'apps', 'editor', 'help', 'lab', 'library', 'links', 'mail', 'monitor', 'settings')
                foreach ($m in $rawList) {
                    if (-not $m) { continue }
                    $id = ([string]$m.id).ToLowerInvariant() -replace '[^a-z0-9-]', ''
                    if (-not $id) { $id = 'menu-' + [guid]::NewGuid().ToString('n').Substring(0, 6) }
                    if ($seen.ContainsKey($id)) { continue }
                    $seen[$id] = $true
                    $label = ([string]$m.label).Trim()
                    if (-not $label) { $label = 'Menu' }
                    if ($label.Length -gt 40) { $label = $label.Substring(0, 40) }
                    $icon = ([string]$m.icon).ToLowerInvariant() -replace '[^a-z-]', ''
                    if ($iconNames -notcontains $icon) { $icon = 'apps' }
                    $items = @()
                    foreach ($it in @($m.items)) {
                        if (-not $it) { continue }
                        if ([string]$it.kind -eq 'menu') {
                            $subLabel = ([string]$it.label).Trim()
                            if (-not $subLabel) { $subLabel = 'Submenu' }
                            if ($subLabel.Length -gt 40) { $subLabel = $subLabel.Substring(0, 40) }
                            $sub = @()
                            foreach ($c in @($it.items)) {
                                if (-not $c) { continue }
                                $cid = ([string]$c.id) -replace '[^A-Za-z0-9_.:-]', ''
                                if (-not $cid) { continue }
                                $clabel = ([string]$c.label).Trim()
                                if (-not $clabel) { $clabel = $cid }
                                if ($clabel.Length -gt 40) { $clabel = $clabel.Substring(0, 40) }
                                $sub += [pscustomobject]@{ kind = 'tab'; id = $cid; label = $clabel }
                            }
                            if ($sub.Count) { $items += [pscustomobject]@{ kind = 'menu'; label = $subLabel; items = [object[]]$sub } }
                            continue
                        }
                        $tid = ([string]$it.id) -replace '[^A-Za-z0-9_.:-]', ''
                        if (-not $tid) { continue }
                        $tlabel = ([string]$it.label).Trim()
                        if (-not $tlabel) { $tlabel = $tid }
                        if ($tlabel.Length -gt 40) { $tlabel = $tlabel.Substring(0, 40) }
                        $items += [pscustomobject]@{ kind = 'tab'; id = $tid; label = $tlabel }
                    }
                    $clean += [pscustomobject]@{ id = $id; label = $label; icon = $icon; items = [object[]]$items }
                }
                try {
                    $dir = Split-Path -Parent $menuPath
                    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
                    [System.IO.File]::WriteAllText($menuPath, (ConvertTo-Json -InputObject ([object[]]$clean) -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; menus = [object[]]$clean })
                } catch {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 500
                }
                return
            }
        }

        if ($path -eq '/api/copilot') {
            if ($method -eq 'GET') {
                $calls = $null
                try {
                    $callsPath = Join-Path $script:AppRoot 'jobs\second-opinion-calls.json'
                    if (Test-Path -LiteralPath $callsPath) {
                        $calls = Get-Content -LiteralPath $callsPath -Raw | ConvertFrom-Json
                    }
                } catch { }
                # The log the bridge writes itself (its own uvicorn access log):
                # proof from the other side, not from our bookkeeping.
                $bridgeLog = ''
                try {
                    $logPath = Join-Path $script:AppRoot 'jobs\copilot-bridge.log'
                    if (Test-Path -LiteralPath $logPath) {
                        $bridgeLog = (@(Get-Content -LiteralPath $logPath -Tail 15 -ErrorAction Stop) -join "`n")
                    }
                } catch { }
                $activity = @()
                try { $activity = @(Get-BridgeActivity 20) } catch { }

                # The last sign-in attempt and what it printed. A sign-in that
                # fails must leave a reason behind, or the only symptom is a
                # window that closed too fast to read.
                $signin = $null
                try { $signin = Read-BridgeSigninState } catch { }
                $signinLog = ''
                try {
                    $sp = Join-Path (Get-CopilotBridgeRoot) 'session\signin.log'
                    if (Test-Path -LiteralPath $sp) {
                        $signinLog = (@(Get-Content -LiteralPath $sp -Tail 30 -ErrorAction Stop) -join "`n")
                    }
                } catch { }

                # A small monitor: how many calls, how many in the last hour,
                # average latency, and the last thing it said. The original TUI
                # had counters and latency; this is the same information where
                # the bridge is configured.
                $nowSec = [double]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) / 1000.0
                $hour = @($activity | Where-Object { $nowSec - [double]$_.at -lt 3600 })
                $timed = @($activity | Where-Object { [int]$_.ms -gt 0 })
                $avgMs = 0
                if ($timed.Count) { $avgMs = [int](($timed | Measure-Object -Property ms -Average).Average) }
                $last = $null
                if ($activity.Count) { $last = $activity[0] }
                $metrics = [pscustomobject]@{
                    total    = $activity.Count
                    lastHour = $hour.Count
                    avgMs    = $avgMs
                    lastAt   = $(if ($last) { $last.at } else { 0 })
                    lastKind = $(if ($last) { [string]$last.kind } else { '' })
                    lastText = $(if ($last) { [string]$last.detail } else { '' })
                    lastJob  = $(if ($last) { [string]$last.job } else { '' })
                    # Estimates: the bridge reports usage as zeros, so the monitor
                    # labels these as estimated rather than pretending.
                    tokensIn  = [int](($activity | Where-Object { $_.tokensIn } | Measure-Object -Property tokensIn -Sum).Sum)
                    tokensOut = [int](($activity | Where-Object { $_.tokensOut } | Measure-Object -Property tokensOut -Sum).Sum)
                    okCalls   = @($activity | Where-Object { $_.ok }).Count
                    failCalls = @($activity | Where-Object { -not $_.ok }).Count
                }
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok       = $true
                    bridge   = (Get-CopilotBridgeState $S)
                    calls    = $calls
                    activity = [object[]]$activity
                    metrics  = $metrics
                    log      = $bridgeLog
                    signin   = $signin
                    signinLog = $signinLog
                })
                return
            }
            if ($method -eq 'POST') {
                $body = Read-JsonBody $Ctx
                $action = ''
                if ($body -and $body.action) { $action = ([string]$body.action).ToLowerInvariant() }
                if ($action -eq 'start') {
                    # Starting by hand overrides "autoStart off" for this run.
                    if (-not $S.Copilot) { $S.Copilot = @{} }
                    $S.Copilot.Enabled = $true
                    [void](Start-CopilotBridge $S)
                    [void](Register-CopilotEngine $S)
                } elseif ($action -eq 'stop') {
                    [void](Stop-CopilotBridge $S)
                } elseif ($action -eq 'signout') {
                    # Forget the account entirely: token, cookies, browser profile.
                    # The profile is machine-bound, so this is also the repair for a
                    # session folder copied from another computer.
                    $removed = @()
                    try { $removed = @(Clear-CopilotSession) } catch { }
                    Send-JsonResponse $Ctx ([pscustomobject]@{
                        ok      = $true
                        removed = [object[]]$removed
                        bridge  = (Get-CopilotBridgeState $S)
                    })
                    return
                } elseif ($action -eq 'signin') {
                    # The session is a Microsoft browser sign-in, not an API key.
                    #
                    # This used to run `python -m copilot login` in a bare console
                    # whose output was discarded. Every failure - no venv, wrong
                    # python, no browser to drive - exited in under a second and
                    # the window took the reason with it. signin.ps1 prints the
                    # steps, logs them, and records the outcome where this page
                    # can read it back.
                    $bridgeRoot = Get-CopilotBridgeRoot
                    $signinScript = Join-Path $bridgeRoot 'signin.ps1'
                    if (-not (Test-Path -LiteralPath $signinScript)) {
                        Send-JsonResponse $Ctx ([pscustomobject]@{
                            ok    = $false
                            error = 'bridges\copilot\signin.ps1 is missing - the package is incomplete'
                        }) 500
                        return
                    }
                    $already = $null
                    try { $already = Read-BridgeSigninState } catch { }
                    if ($already -and $already.running) {
                        Send-JsonResponse $Ctx ([pscustomobject]@{
                            ok      = $true
                            started = $true
                            already = $true
                            note    = 'a sign-in window is already open'
                            signin  = $already
                        })
                        return
                    }
                    # "Switch account": start from nothing. Anything less and
                    # copilot.com resumes the previous user from its cookies, which
                    # reads as "it will not let me sign in as someone else". The
                    # profile is also machine-bound, so this repairs a session folder
                    # copied from another computer.
                    $cleared = @()
                    try {
                        if ($Body -and $Body.fresh) { $cleared = @(Clear-CopilotSession) }
                    } catch { }
                    $python = Resolve-BridgePython $S
                    if (-not $python) {
                        Send-JsonResponse $Ctx ([pscustomobject]@{
                            ok    = $false
                            error = 'no python found for the bridge. Run install.ps1 -Deps -Bridge, or set the python path in Settings > Copilot.'
                        }) 400
                        return
                    }
                    # V2 (Linux): the sign-in needs a display, so start it here
                    # rather than making the operator know about VNC. A watcher
                    # stops it when the sign-in finishes.
                    $vncUrl = ''
                    if (-not $IsWindows) {
                        $vncUp = '/usr/local/bin/vnc-up.sh'
                        if (Test-Path -LiteralPath $vncUp) {
                            try { & $vncUp 2>&1 | Out-Null } catch { }
                        }
                        try {
                            $hdr = [string]$Ctx.Request.Headers['Host']
                            if ($hdr) { $vncUrl = 'http://' + (($hdr -split ':')[0]) + ':6080/vnc.html' }
                        } catch { }
                    }
                    $shell = if ($IsWindows) { Join-Path $PSHOME 'pwsh.exe' } else { Join-Path $PSHOME 'pwsh' }
                    if (-not (Test-Path -LiteralPath $shell)) { $shell = 'pwsh' }
                    try {
                        Start-Process -FilePath $shell `
                            -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $signinScript + '"'),
                                            '-Python', ('"' + $python + '"')) `
                            -WorkingDirectory $bridgeRoot | Out-Null
                        $info = $null
                        try { $info = Get-BridgeBrowserInfo } catch { }
                        Write-BridgeLog (Get-CopilotBridgeRoot) ("sign-in launched with $python")
                        Send-JsonResponse $Ctx ([pscustomobject]@{
                            ok      = $true
                            started = $true
                            python  = $python
                            browser = $(if ($info) { $info.channel } else { '' })
                            cleared = [object[]]$cleared
                            vncUrl  = $vncUrl
                            note    = $(if ($vncUrl) {
                                'open ' + $vncUrl + ' in a browser, then sign in there. The display closes itself when the sign-in finishes.'
                            } else {
                                'a browser window should open. Sign in there; this page shows the result when it finishes.'
                            })
                        })
                    } catch {
                        Send-JsonResponse $Ctx ([pscustomobject]@{
                            ok    = $false
                            error = 'could not start the sign-in: ' + $_.Exception.Message + '. Run it by hand: pwsh -File ' + $signinScript
                        }) 500
                    }
                    return
                } elseif ($action -eq 'test') {
                    # A real request to the bridge, so "it is running" and "it is
                    # answering" stop being the same claim.
                    $port = 8099
                    try { if ($S.Copilot -and $S.Copilot.Port) { $port = [int]$S.Copilot.Port } } catch { }
                    $url = "http://127.0.0.1:$port/v1/chat/completions"
                    $payload = @{
                        model      = 'copilot'
                        messages   = @(@{ role = 'user'; content = 'Reply with exactly: bridge answering' })
                        stream     = $false
                        max_tokens = 40
                    } | ConvertTo-Json -Depth 5 -Compress
                    $sw = [System.Diagnostics.Stopwatch]::StartNew()
                    try {
                        $r = Invoke-RestMethod -Uri $url -Method Post -Body $payload -ContentType 'application/json' -TimeoutSec 90
                        $sw.Stop()
                        $answer = ''
                        if ($r.choices -and $r.choices.Count -gt 0) { $answer = [string]$r.choices[0].message.content }
                        if (-not $answer -and $r.choices -and $r.choices[0].message.thinking) { $answer = [string]$r.choices[0].message.thinking }
                        Send-JsonResponse $Ctx ([pscustomobject]@{
                            ok      = [bool]$answer
                            answer  = $answer
                            ms      = [int]$sw.ElapsedMilliseconds
                            model   = [string]$r.model
                            error   = $(if ($answer) { '' } else { 'the bridge answered with no text' })
                        })
                        try {
                            Add-BridgeActivity -Kind 'test' -Model ([string]$r.model) -Ok ([bool]$answer) `
                                -Ms ([int]$sw.ElapsedMilliseconds) -Detail ([string]$answer) -Job ''
                            $tu = Get-ModelUsageFields $r
                            [void](Write-TokenUsage -Model $(if ($r.model) { [string]$r.model } else { 'copilot' }) `
                                -Provider 'copilot' -Source 'copilot-test' `
                                -PromptTokens $tu.prompt_tokens -CompletionTokens $tu.completion_tokens -CachedTokens $tu.cached_tokens `
                                -PromptChars 40 -CompletionChars $answer.Length `
                                -DurationMs $sw.ElapsedMilliseconds -Ok ([bool]$answer))
                        } catch { }
                    } catch {
                        $sw.Stop()
                        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; ms = [int]$sw.ElapsedMilliseconds; error = $_.Exception.Message }) 500
                    }
                    return
                } else {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'action must be start, stop, signin or test' }) 400
                    return
                }
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; bridge = (Get-CopilotBridgeState $S) })
                return
            }
        }

        if ($path -eq '/api/memories' -and $method -eq 'GET') {
            # The Library's memories panel. List and search are the same query with
            # an empty or non-empty q; the tools use the same functions.
            $q = ''
            $proj = ''
            $limit = 50
            $dupes = $false
            try { $q = [string]$Ctx.Request.QueryString['q'] } catch { }
            try { $proj = [string]$Ctx.Request.QueryString['project'] } catch { }
            try { $dupes = ([string]$Ctx.Request.QueryString['dupes']) -in @('1', 'true', 'yes') } catch { }
            try {
                if ($Ctx.Request.QueryString['limit']) { $limit = [Math]::Min(500, [Math]::Max(1, [int]$Ctx.Request.QueryString['limit'])) }
            } catch { }

            # ?dupes=1 is the hygiene view: groups of memories that say the same
            # thing, newest first inside a group, with the id to keep.
            if ($dupes) {
                $clusters = @()
                $dupeError = ''
                try {
                    if ($S.Agent) { $clusters = @(Get-MemoryDuplicates $S.Agent) }
                } catch {
                    # Never swallow this one: an empty "no duplicates" and a
                    # failed scan look identical to the operator otherwise.
                    $dupeError = $_.Exception.Message
                }
                Send-JsonResponse $Ctx ([pscustomobject]@{
                        ok       = $true
                        count    = $clusters.Count
                        clusters = [object[]]$clusters
                        error    = $dupeError
                        total    = $(try { if ($S.Agent) { Get-MemoryCount $S.Agent } else { 0 } } catch { 0 })
                    })
                return
            }

            $rows = @()
            if ($S.Agent) {
                try {
                    if ($q.Trim()) { $rows = @(Find-AgentMemory $S.Agent -Query $q -Project $proj -Limit $limit) }
                    else { $rows = @(List-AgentMemory $S.Agent -Limit $limit -Project $proj) }
                } catch { }
            }
            $total = 0
            try { if ($S.Agent) { $total = Get-MemoryCount $S.Agent } } catch { }
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok       = $true
                count    = $rows.Count
                total    = $total
                memories = [object[]]$rows
            })
            return
        }

        if ($path -eq '/api/memories/merge' -and $method -eq 'POST') {
            # Hygiene: one keeper, the rest folded in and deleted. The same
            # function backs the memory_merge tool, so the panel and the agent
            # cannot disagree about what merging means.
            $body = Read-JsonBody $Ctx
            $keep = 0
            $drop = @()
            if ($body) {
                if ($null -ne $body.keep) { $keep = [int]$body.keep }
                if ($null -ne $body.drop) { $drop = @(@($body.drop) | ForEach-Object { [int]$_ }) }
            }
            $result = $null
            try { if ($S.Agent) { $result = Merge-AgentMemories $S.Agent $keep $drop } } catch { $result = $null }
            if (-not $result) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'the memory store is not available' }) 500
                return
            }
            Send-JsonResponse $Ctx $result
            return
        }

        if ($path -eq '/api/memories/delete' -and $method -eq 'POST') {
            $body = Read-JsonBody $Ctx
            $id = 0
            if ($body -and $null -ne $body.id) { $id = [int]$body.id }
            $done = $false
            try { if ($S.Agent) { $done = Remove-AgentMemory $S.Agent $id } } catch { }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $done; id = $id })
            return
        }

        if ($path -eq '/api/sandbox/test' -and $method -eq 'POST') {
            # Settings > Sandbox's test buttons. One command per tool, the same
            # handler the agent calls, so "the environment works" means the same
            # thing here as it does in a run. Windows Sandbox boots a VM: ~45 s.
            $body = Read-JsonBody $Ctx
            $kind = 'docker'
            if ($body -and $body.kind) { $kind = ([string]$body.kind).ToLowerInvariant() }
            if (-not $S.Agent) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'the agent is not configured' }) 500
                return
            }
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $output = ''
            $label = ''
            switch ($kind) {
                'docker' {
                    $label = 'Docker'
                    $output = [string](Invoke-SandboxShellTool $S.Agent @{ command = 'echo sandbox-ok; uname -s'; timeout_s = 60 })
                }
                'winbox' {
                    $label = 'Windows Sandbox'
                    $output = [string](Invoke-WinboxShellTool $S.Agent @{
                            command   = 'Write-Output "sandbox-ok"; $PSVersionTable.PSVersion.ToString()'
                            timeout_s = 180
                        })
                }
                default {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = "unknown sandbox '" + $kind + "' (docker or winbox)" }) 400
                    return
                }
            }
            $sw.Stop()
            $ok = ($output -match 'sandbox-ok')
            $short = $output
            if ($short.Length -gt 4000) { $short = $short.Substring(0, 4000) + '...' }
            Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok     = $ok
                    kind   = $kind
                    label  = $label
                    ms     = [int]$sw.ElapsedMilliseconds
                    output = $short
                })
            return
        }

        if ($path -eq '/api/audit' -and $method -eq 'GET') {
            # The audit log is the record of everything the agent did. Reading
            # it back is the difference between "it says it ran the tests" and
            # "here is the shell call and its exit code".
            if (-not $S.Agent) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
                return
            }
            $limit = 200
            $wantTool = ''
            $q = ''
            try {
                if ($Ctx.Request.QueryString['limit']) { $limit = [Math]::Min(1000, [Math]::Max(1, [int]$Ctx.Request.QueryString['limit'])) }
                if ($Ctx.Request.QueryString['tool']) { $wantTool = [string]$Ctx.Request.QueryString['tool'] }
                if ($Ctx.Request.QueryString['q']) { $q = [string]$Ctx.Request.QueryString['q'] }
            } catch { }

            $file = $S.Agent.AuditPath
            if (-not (Test-Path -LiteralPath $file)) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; entries = [object[]]@(); path = $file })
                return
            }

            # Read the tail, not the file: this log is rotated at megabytes.
            $lines = @()
            try {
                $stream = [System.IO.File]::Open($file, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                $reader = [System.IO.StreamReader]::new($stream)
                $all = $reader.ReadToEnd()
                $reader.Dispose(); $stream.Dispose()
                $lines = @($all -split "`r?`n" | Where-Object { $_.Trim() })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 500
                return
            }

            $rows = @()
            for ($i = $lines.Count - 1; $i -ge 0 -and $rows.Count -lt $limit; $i--) {
                $o = $null
                try { $o = $lines[$i] | ConvertFrom-Json } catch { continue }
                if (-not $o) { continue }
                if ($wantTool -and [string]$o.tool -ne $wantTool) { continue }
                if ($q) {
                    $hay = ('{0} {1} {2} {3}' -f $o.tool, $o.args, $o.result, $o.decision)
                    if ($hay.IndexOf($q, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
                }
                $rows += [pscustomobject]@{
                    t        = [string]$o.t
                    job      = [string]$o.job
                    tool     = [string]$o.tool
                    args     = [string]$o.args
                    decision = [string]$o.decision
                    exit     = [int]$o.exit
                    result   = [string]$o.result
                }
            }

            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok      = $true
                path    = $file
                total   = $lines.Count
                entries = [object[]]$rows
            })
            return
        }

        if ($path -eq '/api/agent/trash/empty' -and $method -eq 'POST') {
            # The one destructive action: everything in workspace\.trash goes for
            # real. Reported with a count so the operator sees what happened.
            if (-not $S.Agent) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
                return
            }
            $r = Clear-AgentTrash $S.Agent
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok    = [bool]$r.ok
                files = [int]$r.files
                bytes = [int64]$r.bytes
                error = [string]$r.error
            })
            return
        }

        if ($path -eq '/api/agent/jobs/delete' -and $method -eq 'POST') {
            # Bulk delete from the Library. Transcripts go to the trash, never
            # away. A live run is stopped first (below), then removed like any other.
            if (-not $S.Agent) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
                return
            }
            $body = Read-JsonBody $Ctx
            $ids = @()
            if ($body -and $body.ids) { $ids = (Snapshot $body.ids) }
            if (-not $ids.Count -and $body -and $body.job) { $ids = @([string]$body.job) }
            if (-not $ids.Count) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'ids is required' }) 400
                return
            }
            # Remember each run's working folder before the delete, so a chat that
            # owns its own folder can take that folder with it.
            $folders = @()
            try {
                $sum = Get-AgentSummary $S.Agent -Limit 0
                foreach ($j in @($sum.jobs)) {
                    if (($ids -contains [string]$j.id) -and $j.workDir) { $folders += [string]$j.workDir }
                }
            } catch { }
            # Delete means stop first. A live run used to be refused ("still running"),
            # which reads as "delete is broken" to anyone looking at a run they just
            # started. Cancel it, mark it deleted so its loop cannot write the
            # transcript back, and release the pid so the remove below proceeds.
            foreach ($id in @($ids)) {
                $live = $null
                foreach ($j in @($S.Agent.Jobs)) { if ([string]$j.id -eq [string]$id) { $live = $j; break } }
                if (-not $live) { continue }
                try { $live.cancelled = $true } catch { }
                try { $live.status = 'cancelled' } catch { }
                try { $live.finishWhy = 'deleted by the operator' } catch { }
                try { $live.deleted = $true } catch { }
                try { $live.livePid = 0 } catch { }
            }
            $result = Remove-AgentJobs $S.Agent $ids ([string]$(if ($body -and $body.mode) { $body.mode } else { 'trash' }))
            # Delete a folder only when no remaining run still works in it, and
            # only inside the workspace (a project pointed at a real repo keeps it).
            $ws = [string]$S.Agent.Workspace
            $left = @((Get-AgentSummary $S.Agent -Limit 0).jobs)
            foreach ($f in @($folders | Select-Object -Unique)) {
                if (-not $f) { continue }
                if (-not $ws) { continue }
                if (-not $f.StartsWith($ws, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
                if ($f.TrimEnd('\') -eq $ws.TrimEnd('\')) { continue }
                $still = @($left | Where-Object { [string]$_.workDir -eq $f })
                if ($still.Count) { continue }
                if (Test-Path -LiteralPath $f) {
                    Remove-Item -LiteralPath $f -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok      = $true
                removed = [object[]]$result.removed
                refused = [object[]]$result.refused
                mode    = [string]$result.mode
                jobs    = [object[]](Get-AgentSummary $S.Agent).jobs
                projects = [object[]](Get-JobProjects $S.Agent)
            })
            return
        }

        if ($path -eq '/api/agent/crew/feed' -and $method -eq 'GET') {
            # The crew feed page: one call for the room, the sidebar and the
            # roster, so a sidebar row can never describe a board the feed does
            # not have.
            if (-not $S.Agent) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
                return
            }
            $channel = 'main'
            try { if ($Ctx.Request.QueryString['channel']) { $channel = [string]$Ctx.Request.QueryString['channel'] } } catch { }
            $after = 0
            try { if ($Ctx.Request.QueryString['after']) { $after = [int]$Ctx.Request.QueryString['after'] } } catch { }
            $limit = 120
            try { if ($Ctx.Request.QueryString['limit']) { $limit = [Math]::Min(300, [Math]::Max(1, [int]$Ctx.Request.QueryString['limit'])) } } catch { }
            try {
                Send-JsonResponse $Ctx (Get-CrewFeedState -A $S.Agent -Channel $channel -After $after -Limit $limit -S $S)
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 500
            }
            return
        }

        if ($path -eq '/api/agent/crew/send' -and $method -eq 'POST') {
            # One line into the room, with the addressing grammar deciding what
            # else happens: !kudos, @bot (pinned run), @team/@all (routed run),
            # a trailing ? (routed run), anything else (just a line).
            if (-not $S.Agent) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
                return
            }
            $body = Read-JsonBody $Ctx
            $channel = 'main'
            if ($body -and $body.channel) { $channel = [string]$body.channel }
            $text = ''
            if ($body -and $null -ne $body.text) { $text = [string]$body.text }
            $model = ''
            if ($body -and $body.model) { $model = [string]$body.model }
            $engine = 'ollama'
            if ($body -and $body.engine) { $engine = [string]$body.engine }
            try {
                $res = Send-CrewFeedLine -A $S.Agent -S $S -Channel $channel -Text $text -Model $model -Engine $engine
                Send-JsonResponse $Ctx $res
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
            }
            return
        }

        if ($path -eq '/api/agent/crew/board' -and $method -eq 'POST') {
            $body = Read-JsonBody $Ctx
            $name = ''
            if ($body -and $body.name) { $name = [string]$body.name }
            try {
                $b = New-TeamBoard -A $S.Agent -Name $name
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; board = $b })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
            }
            return
        }

        if ($path -eq '/api/agent/crew/kudos' -and $method -eq 'POST') {
            $body = Read-JsonBody $Ctx
            $bot = ''
            if ($body -and $body.bot) { $bot = [string]$body.bot }
            $reason = ''
            if ($body -and $body.reason) { $reason = [string]$body.reason }
            try {
                $k = Add-TeamKudos -A $S.Agent -Bot $bot -Reason $reason
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; kudos = $k })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
            }
            return
        }

        if ($path -eq '/api/agent/proposals' -and $method -eq 'GET') {
            # The operator's queue. `status` empty returns every status so the
            # page can show what was decided as well as what is waiting.
            if (-not $S.Agent) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
                return
            }
            $status = 'open'
            try { if ($null -ne $Ctx.Request.QueryString['status']) { $status = [string]$Ctx.Request.QueryString['status'] } } catch { }
            $list = @(Get-Proposals -A $S.Agent -Status $status -Limit 60)
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok        = $true
                status    = $status
                proposals = [object[]]$list
                open      = (Get-ProposalCount -A $S.Agent -Status 'open')
            })
            return
        }

        if ($path -eq '/api/agent/proposals' -and $method -eq 'POST') {
            # The operator's own idea. Same queue, same row, `bot: you` - because
            # "I noticed X" should land where the bots' ideas land, not in a note
            # somewhere else.
            if (-not $S.Agent) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
                return
            }
            $body = Read-JsonBody $Ctx
            $title = ''
            if ($body -and $body.title) { $title = [string]$body.title }
            $text = ''
            if ($body -and $body.body) { $text = [string]$body.body }
            $kind = 'improvement'
            if ($body -and $body.kind) { $kind = [string]$body.kind }
            $target = ''
            if ($body -and $body.target) { $target = [string]$body.target }
            if (-not $title.Trim()) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'a proposal needs a one-line title' }) 400
                return
            }
            try {
                $r = Save-Proposal -A $S.Agent -Job $null -Kind $kind -Title $title -Body $text -Target $target -Bot 'you'
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; id = $r.id; duplicate = $r.duplicate; title = $r.title })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
            }
            return
        }

        if ($path -eq '/api/agent/proposals/update' -and $method -eq 'POST') {
            # Editing is how an idea gets shaped before it becomes work - "hold a
            # meeting" -> "hold one every day". Only an open proposal can change.
            if (-not $S.Agent) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
                return
            }
            $body = Read-JsonBody $Ctx
            $id = 0
            if ($body -and $null -ne $body.id) { $id = [int]$body.id }
            try {
                $r = Update-Proposal -A $S.Agent -Id $id `
                    -Title $(if ($body -and $null -ne $body.title) { [string]$body.title } else { '' }) `
                    -Body $(if ($body -and $null -ne $body.body) { [string]$body.body } else { $null }) `
                    -Kind $(if ($body -and $null -ne $body.kind) { [string]$body.kind } else { '' }) `
                    -Target $(if ($body -and $null -ne $body.target) { [string]$body.target } else { $null })
                Send-JsonResponse $Ctx $r
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
            }
            return
        }

        if ($path -eq '/api/agent/proposals/scan' -and $method -eq 'POST') {
            # Mine the recent transcripts for suggestions the bots already made
            # before `propose` existed. Finds and stores; approves nothing.
            if (-not $S.Agent) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
                return
            }
            $body = Read-JsonBody $Ctx
            $max = 12
            if ($body -and $body.max) { $max = [Math]::Min(30, [Math]::Max(1, [int]$body.max)) }
            try {
                $r = Import-ProposalCandidates -A $S.Agent -Max $max
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; candidates = $r.candidates; created = $r.created; skipped = $r.skipped; retitled = $r.retitled; reason = $r.reason; open = (Get-ProposalCount -A $S.Agent -Status 'open') })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
            }
            return
        }

        if ($path -eq '/api/agent/proposals/approve' -and $method -eq 'POST') {
            # Approval is the whole safety property, so it is a button: this is
            # the only path from a bot's idea to a run that changes files.
            if (-not $S.Agent) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
                return
            }
            $body = Read-JsonBody $Ctx
            $id = 0
            if ($body -and $null -ne $body.id) { $id = [int]$body.id }
            if ($id -le 0) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'which proposal?' }) 400
                return
            }
            $p = @(Get-Proposals -A $S.Agent -Status '' -Limit 500 | Where-Object { [int]$_.id -eq $id })
            if (-not $p.Count) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = ('no proposal #' + $id) }) 404
                return
            }
            $p = $p[0]
            if ([string]$p.status -ne 'open') {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = ('proposal #' + $id + ' is already ' + $p.status) }) 409
                return
            }
            $model = ''
            if ($body -and $body.model) { $model = [string]$body.model }
            if (-not $model) { try { $model = [string](Get-ConfigValue $S 'model.tools') } catch { } }
            if (-not $model) { try { $model = [string](Get-ConfigValue $S 'model.code') } catch { } }
            if (-not $model) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'no model is configured - set Settings > Models by task > Coding and app generation' }) 400
                return
            }
            $engine = 'ollama'
            if ($body -and $body.engine) { $engine = [string]$body.engine }
            # Whoever owns the thing being changed does the work: an app names its
            # bot in crew.json (`from`), so "modules\tank" goes to that bot.
            $botSlug = Get-ProposalTargetBot -A $S.Agent -Target ([string]$p.target)
            $objective = ([string]$p.title) + ".`n`n" + ([string]$p.body)
            if ([string]$p.target) { $objective += "`n`nTarget: " + [string]$p.target }
            $objective += "`n`nThis was approved by the operator. Make the smallest change that does the job, prove it with the project's own test or a real request, and do not change anything outside the target."
            try {
                $run = Start-AgentJob $S ([pscustomobject]@{
                    objective = $objective
                    model     = $model
                    engine    = $engine
                    agent     = $botSlug
                })
                $runId = [string]$run.id
                [void](Set-ProposalStatus -A $S.Agent -Id $id -Status 'approved' -Run $runId)
                try {
                    [void](Add-OperatorLine -A $S.Agent -Name 'you' -Channel 'main' -Text ('approved proposal #' + $id + ': ' + $p.title))
                } catch { }
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; id = $id; run = $runId; bot = $botSlug })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
            }
            return
        }

        if ($path -eq '/api/agent/proposals/reject' -and $method -eq 'POST') {
            if (-not $S.Agent) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
                return
            }
            $body = Read-JsonBody $Ctx
            $id = 0
            if ($body -and $null -ne $body.id) { $id = [int]$body.id }
            if ($id -le 0) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'which proposal?' }) 400
                return
            }
            try {
                $r = Set-ProposalStatus -A $S.Agent -Id $id -Status 'rejected'
                Send-JsonResponse $Ctx $r
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
            }
            return
        }

        if ($path -eq '/api/agent/crew/stop' -and $method -eq 'POST') {
            $n = 0
            try { $n = Stop-CrewRuns -A $S.Agent } catch { }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; stopped = $n })
            return
        }

        if ($path -eq '/api/agent/crew/profile' -and $method -eq 'GET') {
            # A bot's card: the same fields the sidebar shows, for the overlay.
            $key = ''
            try { $key = [string]$Ctx.Request.QueryString['bot'] } catch { }
            $member = $null
            try { $member = Get-CrewMember -A $S.Agent -Key $key } catch { }
            if (-not $member) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = ('no bot called ' + $key) }) 404
                return
            }
            $kudos = @()
            $lines = @()
            try {
                $kudos = @(Get-TeamKudos -A $S.Agent -Limit 200 | Where-Object { [string]$_.bot -eq [string]$member.slug } | Select-Object -First 12)
                $lines = @(Get-CrewFeedMessages -A $S.Agent -Channel ('crew:' + [string]$member.slug) -Limit 8)
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = ('could not read that bot: ' + $_.Exception.Message) }) 500
                return
            }
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok     = $true
                bot    = [pscustomobject]@{
                    slug = [string]$member.slug; name = [string]$member.name; role = [string]$member.role
                    avatar = [string]$member.avatar; blurb = [string]$member.blurb
                    handles = [string]$member.handles; persona = [string]$member.persona
                    learned = [string[]]@([string]$member.learned -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 10)
                }
                kudos  = [object[]]$kudos
                room   = [object[]]$lines
            })
            return
        }

        if ($path -eq '/api/agent/team' -and $method -eq 'GET') {
            # The team feed behind Chat > Team. It reads the same runs.db the
            # team_say tool writes; `team` (a root job id) narrows it to one family.
            if (-not $S.Agent) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
                return
            }
            $minutes = 60
            try { if ($Ctx.Request.QueryString['minutes']) { $minutes = [Math]::Min(10080, [Math]::Max(1, [int]$Ctx.Request.QueryString['minutes'])) } } catch { }
            $limit = 80
            try { if ($Ctx.Request.QueryString['limit']) { $limit = [Math]::Min(300, [Math]::Max(1, [int]$Ctx.Request.QueryString['limit'])) } } catch { }
            $team = ''
            try { $team = [string]$Ctx.Request.QueryString['team'] } catch { }
            # A channel is a room: "main" is where the foreman and the bots talk,
            # "crew:<slug>" is one bot's own room (its helpers included).
            $channel = ''
            try { $channel = [string]$Ctx.Request.QueryString['channel'] } catch { }
            $msgs = @(Get-TeamMessages -A $S.Agent -Team $team -Minutes $minutes -Limit $limit -Channel $channel)
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok       = $true
                messages = [object[]]$msgs
                count    = $msgs.Count
                minutes  = $minutes
                channel  = $channel
                channels = [object[]](Get-TeamChannels -A $S.Agent -Minutes 1440)
            })
            return
        }
        if ($path -eq '/api/agent/team/clear' -and $method -eq 'POST') {
            # Empty the room's log. Scoped by channel/team when given, otherwise
            # every team message goes. Runs and their transcripts are untouched.
            if (-not $S.Agent) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'agent is not available' }) 503
                return
            }
            $body = Read-JsonBody $Ctx
            $channel = ''
            if ($body -and $body.channel) { $channel = [string]$body.channel }
            $team = ''
            if ($body -and $body.team) { $team = [string]$body.team }
            $where = @()
            if ($channel) { $where += ('channel = ' + (ConvertTo-SqlText $channel)) }
            if ($team) { $where += ('team = ' + (ConvertTo-SqlText $team)) }
            $sql = 'DELETE FROM team_messages'
            if ($where.Count) { $sql += ' WHERE ' + ($where -join ' AND ') }
            $before = 0
            try {
                $n = @(Invoke-Sqlite $S.Agent 'SELECT COUNT(*) AS n FROM team_messages;' -Json)
                if ($n.Count) { $before = [int]$n[0].n }
            } catch { }
            try { $null = Invoke-Sqlite $S.Agent $sql } catch { }
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok       = $true
                removed  = $before
                channels = [object[]](Get-TeamChannels -A $S.Agent -Minutes 1440)
            })
            return
        }
        if ($path -eq '/api/agent/library' -and $method -eq 'GET') {
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok       = $true
                projects = [object[]](Get-JobProjects $S.Agent)
                entries  = $(if ($S.Agent) { Get-JobLibrary $S.Agent } else { @{} })
            })
            return
        }

        if ($path -eq '/api/agent/library' -and $method -eq 'POST') {
            $body = Read-JsonBody $Ctx

            # Bulk filing: {jobs: [ids], project} moves several runs at once,
            # which is the only way this is usable with a hundred of them.
            if ($body -and $body.jobs) {
                $moved = @()
                $failed = @()
                foreach ($one in (Snapshot $body.jobs)) {
                    $jid = ([string]$one).Trim()
                    if (-not $jid) { continue }
                    try {
                        [void](Set-JobLibraryEntry -A $S.Agent -Id $jid -Project ([string]$body.project))
                        $moved += $jid
                    } catch { $failed += $jid }
                }
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok       = $true
                    moved    = [object[]]$moved
                    failed   = [object[]]$failed
                    projects = [object[]](Get-JobProjects $S.Agent)
                    jobs     = [object[]](Get-AgentSummary $S.Agent).jobs
                })
                return
            }

            $id = ''
            if ($body -and $body.job) { $id = [string]$body.job }
            if (-not $id) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'job is required' }) 400
                return
            }
            $params = @{ A = $S.Agent; Id = $id }
            if ($body.PSObject.Properties.Name -contains 'project') { $params.Project = [string]$body.project }
            if ($body.PSObject.Properties.Name -contains 'note')    { $params.Note = [string]$body.note }
            if ($body.PSObject.Properties.Name -contains 'tags')    { $params.Tags = $body.tags }
            try {
                $entry = Set-JobLibraryEntry @params
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok       = $true
                    entry    = $entry
                    projects = [object[]](Get-JobProjects $S.Agent)
                })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
            }
            return
        }

        if ($path -eq '/api/config') {
            if ($method -eq 'GET') {
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    backend = [string]$S.Backend
                    hosts   = [pscustomobject]@{
                        ollama   = [string]$S.Engines['ollama'].host
                        lmstudio = [string]$S.Engines['lmstudio'].host
                    }
                })
                return
            }
            if ($method -eq 'POST') {
                $body = Read-JsonBody $Ctx
                $errors = @()
                if ($body -and $body.hosts) {
                    foreach ($name in @('ollama', 'lmstudio')) {
                        if ($body.hosts.PSObject.Properties.Name -contains $name) {
                            $h = [string]$body.hosts.$name
                            if ($h.Trim()) {
                                if (-not (Set-EngineHost $S $name $h)) { $errors += "$name host is not a usable URL" }
                            }
                        }
                    }
                }
                if ($body -and $body.backend) {
                    if (-not (Set-ActiveBackend $S ([string]$body.backend))) { $errors += 'unknown backend' }
                }
                if ($body -and $null -ne $body.watch) { $S.Watch = [bool]$body.watch }
                if ($body -and $null -ne $body.yolo) { $S.Yolo = [bool]$body.yolo }
                if ($body -and $body.profile -and $S.Agent) {
                    $p = [string]$body.profile
                    if ($p -in @('full', 'minimal')) { $S.Agent.Profile = $p }
                }
                Save-MonitorSettings $S
                try { Update-Engines $S -Force } catch { }
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok      = ($errors.Count -eq 0)
                    errors  = [object[]]$errors
                    backend = [string]$S.Backend
                })
                return
            }
        }

        if ($path -eq '/api/backend' -and $method -eq 'POST') {
            $body = Read-JsonBody $Ctx
            $ok = Set-ActiveBackend $S ([string]$body.backend)
            if ($ok) {
                Save-MonitorSettings $S
                try { Update-Engines $S -Force } catch { }
            }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $ok; backend = [string]$S.Backend })
            return
        }

        if ($path -eq '/api/engine/start' -and $method -eq 'POST') {
            # The banner's "start ollama" button. Only a local engine can be
            # started, and only if the executable is installed; the page shows
            # the button only when the status payload says canStart.
            $started = $false
            try { $started = [bool](Start-LocalOllama $S) } catch { }
            $health = Get-EngineHealth $S
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok       = $true
                started  = $started
                canStart = [bool]$health.canStart
                message  = $(if ($started) { 'starting ' + $health.name + ' - this takes a few seconds' }
                    elseif ($health.canStart) { 'already asked recently - give it a few seconds' }
                    else { 'nothing to start: not a local engine, or the executable is not installed' })
            })
            return
        }

        if ($path -eq '/api/models') {
            Send-JsonResponse $Ctx (Get-ActiveInstalled $S)
            return
        }

        if ($path -eq '/favicon.ico') {
            $Ctx.Response.StatusCode = 204
            $Ctx.Response.Close()
            return
        }

        if ($path -eq '/mcp' -or $path -like '/api/agent*' -or $path -like '/api/store*' -or $path -like '/api/tools*' -or $path -like '/api/providers*') {
            # Agent paths are ours; an unknown one is a 404 here, not something
            # to forward to the model server.
            if (-not (Invoke-AgentApi $Ctx $S)) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ error = 'no such agent endpoint' }) 404
            }
            return
        }

        if ($path -like '/api/*' -or $path -like '/v1/*') { Invoke-Proxy $Ctx $S; return }

        Send-JsonResponse $Ctx ([pscustomobject]@{ error = 'not found' }) 404
    } catch {
        try {
            Send-JsonResponse $Ctx ([pscustomobject]@{ error = $_.Exception.Message }) 500
        } catch {
            # headers may already be on the wire: reset instead of hanging
            try { $Ctx.Response.Abort() } catch { }
        }
    }
}

