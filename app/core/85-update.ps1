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
function Get-UpdateHeadFile { return '/data/update-head.txt' }

# State files that live in the repo as seeds but are symlinked to /data in a
# running install. Copying the repo copy over the symlink writes THROUGH it
# and wipes the live file - on 2026-12-11 a whole-tree update emptied
# users.json on two agents and locked the operator out. Never copy these,
# and never copy through any symlink, whatever it points at.
$script:UpdateStateFiles = @(
    'users.json', 'evals.json', 'eval-results.json', 'ollamamon.settings.json',
    'crew.json', 'mcp.json', 'schedules.json', 'store.json',
    'routines-state.json', 'voice-agents.json'
)

function Read-UpdateHead {
    # The applied version, remembered on the volume. It used to live only in
    # the monitor settings - one of the files a whole-tree copy overwrites -
    # so after such a copy the updater forgot where it was and copied the
    # whole tree again, every time.
    try {
        $f = Get-UpdateHeadFile
        if (Test-Path -LiteralPath $f) {
            $h = ([System.IO.File]::ReadAllText($f)).Trim()
            if ($h) { return $h }
        }
    } catch { }
    return ''
}
function Write-UpdateHead {
    param([string]$Head)
    try { [System.IO.File]::WriteAllText((Get-UpdateHeadFile), $Head) } catch { }
}

function Test-UpdateStatePath {
    param([string]$RelPath)
    $rel = ($RelPath -replace '\\', '/').TrimStart('/')
    if ($rel -match '^(data|modules)/') { return $true }
    return ($script:UpdateStateFiles -contains (Split-Path $rel -Leaf)) -and ($rel -notmatch '/')
}

function Copy-UpdateFile {
    # Copy one file, refusing state files and symlink destinations.
    # Returns $true when copied.
    param([string]$Src, [string]$Dst, [string]$RelPath)
    if (Test-UpdateStatePath $RelPath) { return $false }
    $existing = Get-Item -LiteralPath $Dst -Force -ErrorAction SilentlyContinue
    if ($existing -and $existing.LinkType) { return $false }
    $parent = Split-Path $Dst -Parent
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    Copy-Item -LiteralPath $Src -Destination $Dst -Force
    return $true
}

function Copy-UpdateTree {
    # Whole-tree copy, file by file, skipping state files, symlinked
    # destinations, and the data/modules symlinks into the volume.
    param([string]$SrcRoot, [string]$DstRoot)
    $copied = 0
    foreach ($file in @(Get-ChildItem -LiteralPath $SrcRoot -Recurse -File -Force -ErrorAction SilentlyContinue)) {
        $rel = $file.FullName.Substring($SrcRoot.Length).TrimStart([char[]]@('/', '\'))
        if (Copy-UpdateFile $file.FullName (Join-Path $DstRoot $rel) $rel) { $copied++ }
    }
    return $copied
}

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
    # The repo is public, so no token is needed. If a read-only token is present
    # on the volume (a private fork, say) it is used; it never lives in the image
    # and never in .env (that file sits in the repo directory and is world-readable).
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
    # Never let git prompt for credentials: a private repo without a token
    # must fail fast with its error, not hang the update waiting for input
    # nobody can type.
    $prevPrompt = $env:GIT_TERMINAL_PROMPT
    $env:GIT_TERMINAL_PROMPT = '0'
    try {
        $out = & git @all 2>&1 | ForEach-Object { [string]$_ }
        return [pscustomobject]@{ ok = ($LASTEXITCODE -eq 0); out = ($out -join "`n"); code = $LASTEXITCODE }
    } catch {
        return [pscustomobject]@{ ok = $false; out = $_.Exception.Message; code = -1 }
    } finally {
        $env:GIT_TERMINAL_PROMPT = $prevPrompt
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
    # No token gate: the repository is public, so a fresh install clones and
    # updates with nothing pasted anywhere. A token on the volume is still
    # honoured for private forks; if git fails without one, say so in the
    # error rather than refusing up front (Zap, 2026-12-11: button greyed
    # out on a tokenless install that could have pulled fine).
    $tokenHint = ''
    if (-not $status.hasToken) {
        $tokenHint = ' (no token at ' + (Get-UpdateTokenFile) + ' - only needed if this repository is private)'
    }

    if (-not (Test-Path -LiteralPath (Join-Path $dir '.git'))) {
        $log.Add('clone ' + (Get-UpdateRepoUrl) + ' -> ' + $dir)
        $r = Invoke-UpdateGit @('clone', '--depth', '1', (Get-UpdateRepoUrl), $dir)
        if (-not $r.ok) { return [pscustomobject]@{ ok = $false; error = ('clone failed: ' + $r.out + $tokenHint); log = $log } }
    } else {
        $dirty = Invoke-UpdateGit @('-C', $dir, 'status', '--porcelain')
        if ($dirty.ok -and $dirty.out.Trim().Length -gt 0) {
            return [pscustomobject]@{ ok = $false; error = ('the checkout in ' + $dir + ' has local edits - resolve them first (git -C ' + $dir + ' status)'); log = $log }
        }
        $log.Add('fetch origin main')
        $r = Invoke-UpdateGit @('-C', $dir, 'fetch', '--depth', '1', 'origin', 'main')
        if (-not $r.ok) { return [pscustomobject]@{ ok = $false; error = ('fetch failed: ' + $r.out + $tokenHint); log = $log } }
        $r = Invoke-UpdateGit @('-C', $dir, 'reset', '--hard', 'FETCH_HEAD')
        if (-not $r.ok) { return [pscustomobject]@{ ok = $false; error = ('reset failed: ' + $r.out); log = $log } }
    }

    $after = Get-RepoHead $dir
    $before = Read-UpdateHead
    if (-not $before) { $before = [string]$S.UpdateHead }

    # Already on this version: say so and copy nothing. The old code treated
    # 'no diff' as 'apply the whole tree', which overwrote live state files
    # through their symlinks (users.json, 2026-12-11).
    if ($before -and $before -eq $after) {
        $log.Add(('already on ' + $after))
        return [pscustomobject]@{ ok = $true; head = $after; changed = @(); copied = 0; log = $log; restart = $false }
    }

    # What arrived? With no remembered version (first update on an install
    # that predates update-head.txt) apply the tree, state-safely. With a
    # remembered version, a failed/empty diff is an error, not a licence to
    # copy everything.
    $changed = @()
    if ($before) {
        $d = Invoke-UpdateGit @('-C', $dir, 'diff', '--name-only', $before, $after)
        if (-not $d.ok) {
            return [pscustomobject]@{ ok = $false; head = $after; log = $log
                error = ('cannot diff ' + $before + ' -> ' + $after + ' (' + $d.out.Trim() + ') - nothing copied') }
        }
        $changed = @($d.out -split "`n" | Where-Object { $_.Trim() } | ForEach-Object { $_.Trim() })
        if ($changed.Count -eq 0) {
            return [pscustomobject]@{ ok = $false; head = $after; log = $log
                error = ('diff ' + $before + ' -> ' + $after + ' is empty but versions differ - nothing copied') }
        }
    } else {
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
        # Back up what is running now, not the checkout we are about to
        # apply - the old backup was a copy of the NEW tree, so rollback
        # rolled forwards.
        [void](Copy-UpdateTree '/app' (Join-Path $bak 'app'))
        [System.IO.File]::WriteAllText((Join-Path $bak 'head.txt'), [string]$before)
    } catch { $log.Add('backup failed: ' + $_.Exception.Message) }

    # Copy only what changed, but from the verified checkout.
    $copied = 0
    foreach ($p in $changed) {
        $src = Join-Path $dir $p
        $rel = $p -replace '^app/', ''
        $dst = Join-Path '/app' $rel
        if (Test-Path -LiteralPath $src -PathType Leaf) {
            if (Copy-UpdateFile $src $dst $rel) { $copied++ }
        }
    }
    if ($copied -eq 0) {
        # First update with no remembered version, or a change with no app/
        # files in it: copy the app tree whole, state-safely.
        $copied = Copy-UpdateTree (Join-Path $dir 'app') '/app'
    }

    $S.UpdateHead = $after
    Write-UpdateHead $after
    try { Save-MonitorSettings $S } catch { }
    # Built-in modules live on the volume (/app/modules -> /data/modules),
    # so the copy above deliberately skips them. Run the same seed sync
    # the entrypoint runs, from the verified checkout: it upgrades a
    # volume module only when the checkout version is newer and respects
    # apps-removed.txt, so store installs and operator removals survive.
    if ($true) {  # always: also heals a volume module left behind by an earlier update
        try {
            $syncOut = & python3 /usr/local/bin/modules-sync.py (Join-Path $dir 'app/modules') '/data/modules' '/data/apps-removed.txt' 2>&1
            foreach ($line in @($syncOut)) { if ([string]$line -match 'upgraded|installed') { $log.Add([string]$line) } }
        } catch { $log.Add('modules sync failed: ' + $_.Exception.Message) }
    }
    $msg = ('applied ' + $after + ' (' + ([string]$copied + ' files') + ')')
    $log.Add($msg)
    Write-UpdateLog ($msg + ' :: ' + ($changed -join ', '))
    return [pscustomobject]@{ ok = $true; head = $after; changed = $changed; copied = $copied; log = $log; restart = $true }
}

function Invoke-UpdateRollback {
    param($S)
    $bak = Get-UpdateBackupDir
    if (-not (Test-Path -LiteralPath $bak)) { return [pscustomobject]@{ ok = $false; error = 'no previous tree saved yet' } }
    try {
        [void](Copy-UpdateTree (Join-Path $bak 'app') '/app')
        $headFile = Join-Path $bak 'head.txt'
        if (Test-Path -LiteralPath $headFile) { $S.UpdateHead = ([System.IO.File]::ReadAllText($headFile)).Trim(); Write-UpdateHead ([string]$S.UpdateHead) }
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
        # Keep the timer referenced: assigning it to $null let the GC collect
        # it before it fired, so updates applied files and never restarted.
        $script:RestartTimer = New-Object System.Threading.Timer(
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
        if ($r.ok -and $r.restart) { Restart-AppSoon }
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
