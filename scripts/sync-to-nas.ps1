# scripts/sync-to-nas.ps1
#
# Ship this PC's build to nas-02: rebuild (optional), save the image, copy
# it over SSH, load it, and recreate the container. The NAS instance is a standby
# copy with its own name and its own data - this updates CODE, not the volume,
# unless -Data is given.
#
#   pwsh -File scripts\sync-to-nas.ps1              # build, copy, load, restart
#   pwsh -File scripts\sync-to-nas.ps1 -NoBuild     # copy the image that exists
#   pwsh -File scripts\sync-to-nas.ps1 -Data        # ALSO replace /data (stops it)
#
# One instance at a time: the copy shares the routines, so starting it while this
# PC is running makes every routine fire twice. The script stops the NAS copy
# before a data replace and starts it again afterwards; it does not decide for you
# whether it should be running at all.

param(
    [string]$Nas = '',
    [string]$RemoteDir = '/share/Container/debbiev2',
    [string]$Context = 'D:\DebbieV2-git',
    [string]$Image = 'debbiev2:local',
    [string]$LanIp = '192.168.122.21',
    [string]$Probe = '',
    [string]$Token = '49ac3f7dd03a4e1d',
    [switch]$NoBuild,
    [switch]$Data,
    # Front-end only: copy ui.html into the running container. Seconds, not
    # minutes, and no restart - the page is read from disk per request.
    [switch]$Ui
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
# A stable place, not %TEMP%: a scheduled run's log must survive until someone
# looks at it. The image tar is deleted after a successful load.
$work = 'D:\backups\debbiev2\nas-sync'
New-Item -ItemType Directory -Force -Path $work | Out-Null
$log = Join-Path $work ('sync-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.log')

function Say([string]$Line) {
    $Line | Tee-Object -FilePath $log -Append | ForEach-Object { Write-Host ("  " + $_) }
}

# A remote step is a shell script, not a pipe: Windows writes CRLF and `sh -` reads
# the \r as part of the command ("unknown shorthand flag: '\r' in -"). Write LF,
# copy it, run it.
function Invoke-Remote([string]$Remote, [string]$Script, [string]$FailMessage) {
    $path = Join-Path $work ('remote-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.sh')
    [System.IO.File]::WriteAllText($path, ($Script -replace "`r`n", "`n"), (New-Object System.Text.UTF8Encoding($false)))
    & scp -o BatchMode=yes -o StrictHostKeyChecking=accept-new $path ($Remote + ':/tmp/debbiev2-step.sh') | Out-Null
    if ($LASTEXITCODE -ne 0) { Say $FailMessage; exit 1 }
    & ssh -o BatchMode=yes $Remote 'sh /tmp/debbiev2-step.sh'
    if ($LASTEXITCODE -ne 0) { Say $FailMessage; exit 1 }
}

Say ("sync to {0}: {1}" -f $Nas, (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))

# ---- 0. which address -------------------------------------------------------
# The same 2.4 GB takes ~4 minutes over Tailscale and well under a minute over the
# LAN. Prefer the LAN address when the NAS answers on it; fall back to the name.
if (-not $Nas) {
    $Nas = 'gmgd@nas-02'
    if ($LanIp) {
        try {
            $lan = (& ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 ('gmgd@' + $LanIp) 'echo lan-ok' 2>$null | Out-String)
            if ($lan -match 'lan-ok') {
                $Nas = 'gmgd@' + $LanIp
                Say ('using the LAN address ' + $LanIp + ' (Tailscale would be the slow path)')
            } else {
                Say 'the LAN address did not answer; using the Tailscale name'
            }
        } catch { Say 'LAN probe failed; using the Tailscale name' }
    }
}
if (-not $Probe) {
    $Probe = $(if ($Nas -match 'gmgd@(\d+\.\d+\.\d+\.\d+)') { 'http://' + $Matches[1] + ':7795' } else { 'http://100.120.225.118:7795' })
}

# ---- 0b. UI only ------------------------------------------------------------
if ($Ui) {
    $uiPath = Join-Path $Context 'app/ui.html'
    if (-not (Test-Path -LiteralPath $uiPath)) { Say ('no ui.html at ' + $uiPath); exit 1 }
    Say 'UI only: copying ui.html into the running container'
    & scp -o BatchMode=yes -o StrictHostKeyChecking=accept-new $uiPath ($Nas + ':/tmp/debbiev2-ui.html')
    if ($LASTEXITCODE -ne 0) { Say 'COPY FAILED'; exit 1 }
    $remote = @'
CS=/share/CACHEDEV1_DATA/.qpkg/container-station/bin
"$CS/docker" cp /tmp/debbiev2-ui.html debbiev2:/app/ui.html
'@
    Invoke-Remote $Nas $remote 'UI COPY FAILED'
    Say 'done - reload the page (the tab will offer it)'
    exit 0
}

# ---- 1. build ---------------------------------------------------------------
if (-not $NoBuild) {
    Say 'building the image (this is minutes, not seconds)'
    $buildLog = Join-Path $work 'build.log'
    & docker build --progress=plain -t $Image $Context *> $buildLog
    if ($LASTEXITCODE -ne 0) {
        Say ("BUILD FAILED - see " + $buildLog)
        exit 1
    }
    Say ('built ' + ((docker images --format '{{.ID}}' $Image | Select-Object -First 1)))
} else {
    Say ('using the image that exists: ' + ((docker images --format '{{.ID}}' $Image | Select-Object -First 1)))
}

# ---- 2. is the NAS already on this image? ----------------------------------
# The QNAP's `docker images` does not report the same id the PC does for the same
# image, so the marker is written by this script after a successful sync: it is
# the only comparison both ends agree on.
$localId = (docker images --format '{{.ID}}' $Image | Select-Object -First 1)
$marker = ''
try { $marker = ((& ssh -o BatchMode=yes $Nas 'cat /share/Container/debbiev2/bundle/debbiev2-image.id 2>/dev/null') 2>$null | Out-String).Trim() } catch { $marker = '' }
Say ("image here $localId, last synced to the NAS $marker")
if (-not $Data -and $localId -and $marker -and $marker -eq $localId) {
    Say 'the NAS already runs this image; nothing to copy'
    exit 0
}

# ---- 2b. save ---------------------------------------------------------------
$tar = Join-Path $work 'debbiev2-image.tar'
Say 'saving the image'
if (Test-Path -LiteralPath $tar) { Remove-Item -LiteralPath $tar -Force }
& docker save -o $tar $Image
if ($LASTEXITCODE -ne 0) { Say 'SAVE FAILED'; exit 1 }
Say ('saved ' + [math]::Round((Get-Item -LiteralPath $tar).Length / 1GB, 2) + ' GB')

# ---- 3. copy ----------------------------------------------------------------
Say 'copying to the NAS'
& scp -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 $tar ($Nas + ':' + $RemoteDir + '/bundle/debbiev2-image.tar.new')
if ($LASTEXITCODE -ne 0) { Say 'COPY FAILED'; exit 1 }

# ---- 4. data (opt-in) -------------------------------------------------------
if ($Data) {
    Say 'stopping the NAS copy and replacing its data'
    $remote = @'
CS=/share/CACHEDEV1_DATA/.qpkg/container-station/bin
"$CS/docker" compose -f /share/Container/debbiev2/docker-compose.yml stop
rm -rf /share/Container/debbiev2/data
mkdir -p /share/Container/debbiev2/data
tar -xzf /share/Container/debbiev2/bundle/debbiev2-state.tgz -C /share/Container/debbiev2/data
'@
    Invoke-Remote $Nas $remote 'DATA REPLACE FAILED'
    Say 'data replaced from bundle/debbiev2-state.tgz'
}

# ---- 5. load and recreate ---------------------------------------------------
# Remember whether the standby was running: an update must not start a copy the
# operator parked. `compose up -d` always starts, so it is stopped again after.
$wasRunning = (& ssh -o BatchMode=yes $Nas 'CS=/share/CACHEDEV1_DATA/.qpkg/container-station/bin; if "$CS/docker" ps | grep -q " debbiev2$"; then echo yes; else echo no; fi') -match 'yes'
Say ('the NAS copy was ' + $(if ($wasRunning) { 'running' } else { 'stopped' }) + ' before this update')

Say 'loading and recreating on the NAS'
$remote = @'
set -e
CS=/share/CACHEDEV1_DATA/.qpkg/container-station/bin
D="$CS/docker"
cd /share/Container/debbiev2
"$D" load -i bundle/debbiev2-image.tar.new
mv bundle/debbiev2-image.tar.new bundle/debbiev2-image.tar
"$D" compose up -d
'@
Invoke-Remote $Nas $remote 'LOAD/RECREATE FAILED'
# The marker the next run compares against (the QNAP's ids do not match ours).
& ssh -o BatchMode=yes $Nas ('echo ' + $localId + ' > /share/Container/debbiev2/bundle/debbiev2-image.id') | Out-Null
# The tar is 2.4 GB and the copy on the NAS is the one that matters.
try { Remove-Item -LiteralPath $tar -Force -ErrorAction SilentlyContinue } catch { }

if (-not $wasRunning) {
    Say 'it was parked, so it is stopped again'
    & ssh -o BatchMode=yes $Nas 'CS=/share/CACHEDEV1_DATA/.qpkg/container-station/bin; "$CS/docker" compose -f /share/Container/debbiev2/docker-compose.yml stop' | Out-Null
}

# ---- 6. prove it answers ----------------------------------------------------
if (-not $wasRunning) {
    Say 'the copy is parked; not starting it to test'
    Say ('done. log: ' + $log)
    exit 0
}
Say 'waiting for the NAS dashboard'
$code = ''
for ($i = 0; $i -lt 60; $i++) {
    $code = & curl.exe -s -o NUL -w '%{http_code}' --max-time 5 ($Probe + '/api/auth/state')
    if ($code -eq '401' -or $code -eq '200') { break }
    Start-Sleep -Seconds 3
}
if ($code -eq '401' -or $code -eq '200') {
    Say ('dashboard answers: ' + $code)
} else {
    Say ('dashboard did NOT answer (last code ' + $code + ') - docker logs debbiev2 on the NAS')
}

Say ('done. log: ' + $log)
exit 0
