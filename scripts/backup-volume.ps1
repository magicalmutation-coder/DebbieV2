# scripts\backup-volume.ps1
#
# Back up the one thing that cannot be rebuilt: the debbiev2-state volume.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\backup-volume.ps1
#   powershell ... -Keep 14 -Destination E:\backups
#
# Register it once (Task Scheduler, daily, 03:30, "run whether user is signed in"):
#
#   schtasks /Create /TN "debbiev2 backup" /SC DAILY /ST 03:30 /RL HIGHEST ^
#     /TR "powershell -NoProfile -ExecutionPolicy Bypass -File C:\path\to\DebbieV2\scripts\backup-volume.ps1"
#
# The archive holds settings, runs, memories, the store clone, the Piper voices and
# data\secrets.key. Without that key the saved credentials cannot be read again, so
# a backup that excludes it is not a backup of the vault.
param(
    [string]$Volume = 'debbiev2_debbiev2-state',
    [string]$Destination = 'D:\backups\debbiev2',
    [string]$Image = 'debbiev2:local',
    [int]$Keep = 7,
    # The Ollama store is ~87% of the volume and can be pulled again; keeping it
    # makes a 7.8 GB volume into a 7.8 GB daily archive for little gain.
    [switch]$IncludeModels
)

$ErrorActionPreference = 'Stop'
$stamp = (Get-Date).ToString('yyyyMMdd-HHmm')
$file = "debbiev2-state-$stamp.tgz"
$exclude = if ($IncludeModels) { "" } else { "--exclude=./ollama " }

if (-not (Test-Path $Destination)) { New-Item -ItemType Directory -Path $Destination -Force | Out-Null }

# tar runs inside the image, with the volume read-only and the destination mounted:
# no docker cp of a live volume, and no half-written archive on the host.
docker run --rm -v "${Volume}:/data:ro" -v "${Destination}:/backup" --entrypoint sh $Image -c `
    "tar czf /backup/$file $exclude -C /data . && ls -l /backup/$file"
if ($LASTEXITCODE -ne 0) { throw "tar failed (exit $LASTEXITCODE) - nothing was written" }

# Keep the newest $Keep archives; the rest are older than the policy allows.
$old = Get-ChildItem $Destination -Filter 'debbiev2-state-*.tgz' |
    Sort-Object LastWriteTime -Descending | Select-Object -Skip $Keep
foreach ($f in $old) { Remove-Item $f.FullName -Force; "  removed $($f.Name)" }

$new = Get-ChildItem $Destination -Filter 'debbiev2-state-*.tgz' | Sort-Object LastWriteTime -Descending
"  wrote $Destination\$file ({0:N0} MB), {1} archive(s) kept" -f ((Get-Item (Join-Path $Destination $file)).Length / 1MB), $new.Count
