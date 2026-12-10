# core\85-update.ps1
#
# One-button update, tier 1: the app updating itself.
#
# git is in the image, so the container can fetch its own source even on a NAS whose
# host has no git. What it cannot do is build an image, so this file only ever moves
# *app code*: a checkout on the volume (/data/src), a syntax check, a copy over /app,
# and an exit that lets Docker's restart policy bring the process back on the new code.
#
# Anything that needs the image (Dockerfile, entrypoint, compose, games, npm/pip) is
# reported as tier 2 and refused here — the host builder owns that, see docs/TODO.md.

function Get-UpdateRepoUrl {
    $u = [string]$env:PA_UPDATE_REPO
    if (-not $u) { $u = 'https://github.com/magicalmutation-coder/DebbieV2.git' }
    return $u
}

function Get-UpdateDir { return '/data/src' }
function Get-UpdateTokenFile { return '/data/git-token' }
function Get-UpdateLog { return '/data/logs/update.log' }
function Get-UpdateBackupDir { return '/data/prev-app' }

function Write-UpdateLog {
    param([string]$Line)
    try {
        $p = Get-UpdateLog
        $dir = Split-Path $p -Parent
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [System.IO.File]::AppendAllText($p, ((Get-Date).ToString('s') + '  ' + $Line + "`n"))
    } catch { }
}

function Get-UpdateAuthArgs {
    # The repo is private. A read-only token lives on the volume, never in the image and
    # never in .env (that file sits in the repo directory and is world-readable).
    # x-access-token is the form GitHub documents for fine-grained tokens over HTTPS.
    param()
    $file = Get-UpdateTokenFile
    if (-not (Test-Path -LiteralPath $file)) { return @() }
    try {
        $token = ([System.IO.File]::ReadAllText($file)).Trim()
        if (-not $token) { return @() }
        $basic = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes('x-access-token:' + $token))
        return @('-c', ('http.extraheader=AUTHORIZATION: basic ' + $basic))
    } catch { return @() }
}

function Invoke-UpdateGit {
    # Runs git with the token header and returns @{ ok; out; code }.
    param([string[]]$GitArgs)
    $all = @()
    $all += (Get-UpdateAuthArgs)
    $all += $GitArgs
    try {
        $out = & git @all 2>&1 | ForEach-Object { [string]$_ }
        return [pscustomobject]@{ ok = ($LASTEXITCODE -eq 0); out = ($out -join "`n"); code = $LASTEXITCODE }
    } catch {
        return [pscustomobject]@{ ok = $false; out = $_.Exception.Message; code = -1 }
    }
}

function Get-RepoHead {
    param([string]$Dir)
    try {
        $r = Invoke-UpdateGit @('-C', $Dir, 'rev-parse', '--short', 'HEAD')
        if ($r.ok) { return $r.out.Trim() }
    } catch { }
    return ''
}

function Get-UpdateStatus {
    # What the page needs to decide what the button would do.
    param($S)
    $dir = Get-UpdateDir
    $haveRepo = Test-Path -LiteralPath (Join-Path $dir '.git')
    $st = [pscustomobject]@{
        ok        = $true
        repo      = $dir
        present   = $haveRepo
        head      = ''
        branch    = ''
        dirty     = $false
        hasToken  = (Test-Path -LiteralPath (Get-UpdateTokenFile))
        log       = (Get-UpdateLog)
        running   = 0
    }
    if ($haveRepo) {
        $st.head = Get-RepoHead $dir
        $b = Invoke-UpdateGit @('-C', $dir, 'rev-parse', '--abbrev-ref', 'HEAD')
        if ($b.ok) { $st.branch = $b.out.Trim() }
        $d = Invoke-UpdateGit @('-C', $dir, 'status', '--porcelain')
        $st.dirty = ($d.ok -and $d.out.Trim().Length -gt 0)
    }
    try { $st.running = @(Get-AgentSummary $S.Agent -Status 'running' -Limit 50).Count } catch { }
    return $st
}

function Test-UpdateNeedsImage {
    # Paths that cannot be applied by copying files: the image has to be rebuilt.
    param([string[]]$Paths)
    foreach ($p in $Paths) {
        $q = '/' + ($p -replace '\\', '/').TrimStart('/')
        if ($q -match '^/(Dockerfile|entrypoint\.sh|docker-compose\.ya?ml|install\.sh)$') { return $true }
        if ($q -match '^/games/') { return $true }
        if ($q -match '(^|/)(package(-lock)?\.json|requirements\.txt)$') { return $true }
        if ($q -match '^/scripts/') { return $true }
    }
    return $false
}

function Test-PsSyntax {
    # Every changed .ps1/.psm1 must parse before it is allowed near /app. A broken file
    # here would leave the container unable to start, and the operator with no page to
    # press.
    param([string]$Root, [string[]]$Paths)
    $bad = @()
    foreach ($p in $Paths) {
        if ($p -notmatch '\.(ps1|psm1)$') { continue }
        $full = Join-Path $Root $p
        if (-not (Test-Path -LiteralPath $full)) { continue }
        try {
            $errs = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($full, [ref]$null, [ref]$errs)
            if ($errs -and $errs.Count -gt 0) { $bad += ($p + ': ' + $errs[0].Message) }
        } catch { $bad += ($p + ': ' + $_.Exception.Message) }
    }
    return $bad
}

function Invoke-CodeUpdate {
    # Fetch, verify, copy. Returns a status object; the caller restarts the process.
    param($S)
    $dir = Get-UpdateDir
    $log = New-Object System.Collections.Generic.List[string]

    $status = Get-UpdateStatus $S
    if (-not $status.hasToken -and -not (Test-Path -LiteralPath (Join-Path $dir '.git'))) {
        return [pscustomobject]@{ ok = $false; error = ('no read-only token at ' + (Get-UpdateTokenFile) + ' - create one for this repo and paste it there (mode 600)') }
    }

    if (-not (Test-Path -LiteralPath (Join-Path $dir '.git'))) {
        $log.Add('clone ' + (Get-UpdateRepoUrl) + ' -> ' + $dir)
        $r = Invoke-UpdateGit @('clone', '--depth', '1', (Get-UpdateRepoUrl), $dir)
        if (-not $r.ok) { return [pscustomobject]@{ ok = $false; error = ('clone failed: ' + $r.out); log = $log } }
    } else {
        $dirty = Invoke-UpdateGit @('-C', $dir, 'status', '--porcelain')
        if ($dirty.ok -and $dirty.out.Trim().Length -gt 0) {
            return [pscustomobject]@{ ok = $false; error = ('the checkout in ' + $dir + ' has local edits - resolve them first (git -C ' + $dir + ' status)'); log = $log }
        }
        $log.Add('fetch origin main')
        $r = Invoke-UpdateGit @('-C', $dir, 'fetch', '--depth', '1', 'origin', 'main')
        if (-not $r.ok) { return [pscustomobject]@{ ok = $false; error = ('fetch failed: ' + $r.out); log = $log } }
        $r = Invoke-UpdateGit @('-C', $dir, 'reset', '--hard', 'FETCH_HEAD')
        if (-not $r.ok) { return [pscustomobject]@{ ok = $false; error = ('reset failed: ' + $r.out); log = $log } }
    }

    $after = Get-RepoHead $dir
    $before = [string]$S.UpdateHead
    if (-not $before) { $before = $after }

    # What arrived? Empty means the first clone; apply everything.
    $changed = @()
    if ($before -and $before -ne $after) {
        $d = Invoke-UpdateGit @('-C', $dir, 'diff', '--name-only', $before, $after)
        if ($d.ok) { $changed = @($d.out -split "`n" | Where-Object { $_.Trim() } | ForEach-Object { $_.Trim() }) }
    }
    if ($changed.Count -eq 0) {
        $changed = @('app/')
    }
    $log.Add(('commits ' + $before + ' -> ' + $after + ', ' + $changed.Count + ' paths'))

    if (Test-UpdateNeedsImage $changed) {
        return [pscustomobject]@{
            ok = $false; tier = 2; head = $after; changed = $changed
            error = 'this change includes the image (Dockerfile, entrypoint, compose, games, package files or scripts) - rebuild on a host with Docker, then pull the image'
            log = $log
        }
    }

    $bad = Test-PsSyntax $dir $changed
    if ($bad.Count -gt 0) {
        return [pscustomobject]@{ ok = $false; error = ('syntax check failed, nothing copied: ' + ($bad -join '; ')); head = $after; changed = $changed; log = $log }
    }

    # Keep the tree we are about to overwrite, so one press can go back.
    try {
        $bak = Get-UpdateBackupDir
        if (Test-Path -LiteralPath $bak) { Remove-Item -LiteralPath $bak -Recurse -Force }
        New-Item -ItemType Directory -Path $bak -Force | Out-Null
        Copy-Item -Path (Join-Path $dir 'app') -Destination (Join-Path $bak 'app') -Recurse -Force
        [System.IO.File]::WriteAllText((Join-Path $bak 'head.txt'), [string]$S.UpdateHead)
    } catch { $log.Add('backup failed: ' + $_.Exception.Message) }

    # Copy only what changed, but from the verified checkout.
    $copied = 0
    foreach ($p in $changed) {
        $src = Join-Path $dir $p
        $rel = $p -replace '^app/', ''
        $dst = Join-Path '/app' $rel
        if (Test-Path -LiteralPath $src -PathType Leaf) {
            $parent = Split-Path $dst -Parent
            if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
            Copy-Item -LiteralPath $src -Destination $dst -Force
            $copied++
        }
    }
    if ($copied -eq 0) {
        # A path that is not under app/ and not image-relevant: copy the app tree whole.
        Copy-Item -Path (Join-Path $dir 'app\*') -Destination '/app' -Recurse -Force
        $copied = -1
    }

    $S.UpdateHead = $after
    try { Save-MonitorSettings $S } catch { }
    $msg = ('applied ' + $after + ' (' + $(if ($copied -lt 0) { 'whole app tree' } else { [string]$copied + ' files' }) + ')')
    $log.Add($msg)
    Write-UpdateLog ($msg + ' :: ' + ($changed -join ', '))
    return [pscustomobject]@{ ok = $true; head = $after; changed = $changed; copied = $copied; log = $log; restart = $true }
}

function Invoke-UpdateRollback {
    param($S)
    $bak = Get-UpdateBackupDir
    if (-not (Test-Path -LiteralPath $bak)) { return [pscustomobject]@{ ok = $false; error = 'no previous tree saved yet' } }
    try {
        Copy-Item -Path (Join-Path $bak 'app\*') -Destination '/app' -Recurse -Force
        $headFile = Join-Path $bak 'head.txt'
        if (Test-Path -LiteralPath $headFile) { $S.UpdateHead = ([System.IO.File]::ReadAllText($headFile)).Trim() }
        try { Save-MonitorSettings $S } catch { }
        Write-UpdateLog ('rolled back to ' + [string]$S.UpdateHead)
        return [pscustomobject]@{ ok = $true; head = [string]$S.UpdateHead; restart = $true }
    } catch {
        return [pscustomobject]@{ ok = $false; error = $_.Exception.Message }
    }
}

function Restart-AppSoon {
    # Answer first, then leave. The entrypoint ends with `exec pwsh`, so this process IS
    # the container: exiting it makes Docker's restart policy start a fresh one on the
    # files we just wrote - which also re-runs the entrypoint, linking /data/mcp.json
    # and friends into /app.
    #
    # It has to be this process that exits. A child cannot: the kernel refuses signals to
    # PID 1, so `Stop-Process -Id 1` from a helper silently did nothing, every pull
    # updated the files and left the old process serving them.
    try {
        $null = New-Object System.Threading.Timer(
            [System.Threading.TimerCallback] { [Environment]::Exit(0) },
            $null, 2000, [System.Threading.Timeout]::Infinite)
    } catch { }
}

function Invoke-UpdateApi {
    # Returns $true when it handled the request.
    param($Ctx, $S)
    $path = $Ctx.Request.Url.AbsolutePath
    $method = $Ctx.Request.HttpMethod

    if ($path -eq '/api/update/status' -and $method -eq 'GET') {
        Send-JsonResponse $Ctx (Get-UpdateStatus $S)
        return $true
    }

    if ($path -eq '/api/update/pull' -and $method -eq 'POST') {
        $r = Invoke-CodeUpdate $S
        Send-JsonResponse $Ctx $r
        if ($r.ok) { Restart-AppSoon }
        return $true
    }

    if ($path -eq '/api/update/rollback' -and $method -eq 'POST') {
        $r = Invoke-UpdateRollback $S
        Send-JsonResponse $Ctx $r
        if ($r.ok) { Restart-AppSoon }
        return $true
    }

    return $false
}
