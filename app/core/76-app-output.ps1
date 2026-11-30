# core\76-app-output.ps1
#
# What each app may say, and where.
#
# An app can put a line in the header ticker (Add-MatrixItem) and write a line to
# the dashboard's terminal output (Write-AppConsole). Both used to be unconditional,
# which is fine for three apps and noise for eleven: a games tick announcing a move
# every five minutes, a watcher saying nothing new, a mail poller seeding its
# backlog. This is the one place that decides, so every caller and every route obeys
# the same switch.
#
# Settings > App output lists every app - every module in modules\, plus the two
# built-in speakers ("mail" for the new-mail ticker, "agent" for run checkpoints) -
# with a ticker and a terminal box. Stored in jobs\app-output.json:
#
#   { "apps": { "games": { "ticker": false, "terminal": true } } }
#
# A missing app or flag means **on**. That is deliberate: a new app should be able
# to say something the day it is installed, and an operator who wants quiet turns it
# off rather than discovering that nothing ever speaks. It also means this file
# never needs migrating.

function Get-AppOutputFile {
    param($S)

    $dir = ''
    try { if ($S.Agent -and $S.Agent.JobsDir) { $dir = [string]$S.Agent.JobsDir } } catch { }
    if (-not $dir) {
        $jobs = [string]$env:POWERAGENT_JOBS_DIR
        if ($jobs) { $dir = $jobs } else { $dir = Join-Path $S.Root 'jobs' }
    }
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return (Join-Path $dir 'app-output.json')
}

function Read-AppOutput {
    # name -> @{ ticker = bool; terminal = bool }. Unknown apps are not in here;
    # Test-AppOutput treats them as on.
    param($S)

    $out = @{}
    $path = Get-AppOutputFile $S
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return $out }
    try {
        $doc = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($doc -and $doc.apps) {
            foreach ($p in $doc.apps.PSObject.Properties) {
                $t = $true
                $c = $true
                if ($null -ne $p.Value.ticker) { $t = [bool]$p.Value.ticker }
                if ($null -ne $p.Value.terminal) { $c = [bool]$p.Value.terminal }
                $out[[string]$p.Name.ToLowerInvariant()] = [pscustomobject]@{ ticker = $t; terminal = $c }
            }
        }
    } catch { }
    return $out
}

function Save-AppOutput {
    param($S, $Map)

    $path = Get-AppOutputFile $S
    if (-not $path) { return $false }
    $apps = [ordered]@{}
    foreach ($k in @($Map.Keys | Sort-Object)) {
        $v = $Map[$k]
        $apps[[string]$k] = [pscustomobject]@{ ticker = [bool]$v.ticker; terminal = [bool]$v.terminal }
    }
    try {
        $doc = [pscustomobject]@{ apps = [pscustomobject]$apps }
        [System.IO.File]::WriteAllText($path, ($doc | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
        return $true
    } catch { return $false }
}

function Test-AppOutput {
    # The single gate. $App empty means "not an app's line" (the agent's own summary,
    # a route the operator called by hand) and is always allowed.
    param($S, [string]$App, [string]$Channel = 'ticker')

    $name = ([string]$App).Trim().ToLowerInvariant()
    if (-not $name) { return $true }
    $ch = ([string]$Channel).Trim().ToLowerInvariant()
    if ($ch -ne 'terminal') { $ch = 'ticker' }
    $map = Read-AppOutput $S
    if (-not $map.ContainsKey($name)) { return $true }
    $row = $map[$name]
    if ($ch -eq 'terminal') { return [bool]$row.terminal }
    return [bool]$row.ticker
}

function Set-AppOutput {
    param($S, [string]$App, $Ticker = $null, $Terminal = $null)

    $name = ([string]$App).Trim().ToLowerInvariant()
    if (-not $name) { return $false }
    $map = Read-AppOutput $S
    $cur = $map[$name]
    $t = $(if ($null -ne $Ticker) { [bool]$Ticker } elseif ($cur) { [bool]$cur.ticker } else { $true })
    $c = $(if ($null -ne $Terminal) { [bool]$Terminal } elseif ($cur) { [bool]$cur.terminal } else { $true })
    $map[$name] = [pscustomobject]@{ ticker = $t; terminal = $c }
    return (Save-AppOutput $S $map)
}

function Get-AppOutputView {
    # Everything that can speak, in one list: every enabled-capable module (a
    # python app is a module too), then the two built-in speakers that are not
    # modules. `kind` is for the page's label only.
    param($S)

    $map = Read-AppOutput $S
    $out = @()
    foreach ($f in @(Get-FeatureView $S)) {
        $name = ([string]$f.name).Trim().ToLowerInvariant()
        if (-not $name) { continue }
        $row = $map[$name]
        $out += [pscustomobject]@{
            name     = $name
            label    = [string]$f.label
            kind     = 'app'
            enabled  = [bool]$f.enabled
            ticker   = $(if ($row) { [bool]$row.ticker } else { $true })
            terminal = $(if ($row) { [bool]$row.terminal } else { $true })
        }
    }
    foreach ($b in @(
        @{ name = 'mail';  label = 'New mail ticker'; kind = 'core' },
        @{ name = 'agent'; label = 'Run checkpoints'; kind = 'core' }
    )) {
        $row = $map[$b.name]
        $out += [pscustomobject]@{
            name     = $b.name
            label    = $b.label
            kind     = $b.kind
            enabled  = $true
            ticker   = $(if ($row) { [bool]$row.ticker } else { $true })
            terminal = $(if ($row) { [bool]$row.terminal } else { $true })
        }
    }
    return @($out | Sort-Object label)
}

function Write-AppConsole {
    # The terminal channel: one line in the dashboard's own output - what Settings >
    # Storage & logs calls "Terminal output" - prefixed with the app so it can be
    # told from a request line. Write-ConsoleLine is the same writer every core
    # path uses, so the console level (quiet/info/debug) still decides whether
    # anything is printed.
    param($S, [string]$App, [string]$Text, [string]$Level = 'info')

    if (-not (Test-AppOutput $S $App 'terminal')) { return $false }
    $line = (([string]$Text) -replace '\s+', ' ').Trim()
    if (-not $line) { return $false }
    $name = ([string]$App).Trim().ToLowerInvariant()
    $kind = ([string]$Level).Trim().ToLowerInvariant()
    if ($kind -notin @('debug', 'info', 'warn', 'error')) { $kind = 'info' }
    try {
        if (Get-Command Write-ConsoleLine -ErrorAction SilentlyContinue) {
            Write-ConsoleLine (('[{0}] {1}' -f $name, $line)) -Kind $kind
            return $true
        }
    } catch { }
    return $false
}

function Add-AppUpdate {
    # What an app calls instead of Add-MatrixItem when it wants both channels to
    # obey the switches. Returns which channels actually took it.
    param($S, [string]$App, [string]$Text, [string]$Channel = 'ticker')

    $posted = @()
    $ch = ([string]$Channel).Trim().ToLowerInvariant()
    if (-not $ch) { $ch = 'ticker' }
    if ($ch -eq 'both' -or $ch -eq 'ticker') {
        $item = $null
        try { $item = Add-MatrixItem $S $Text 'info' -App $App } catch { }
        if ($item) { $posted += 'ticker' }
    }
    if ($ch -eq 'both' -or $ch -eq 'terminal') {
        if (Write-AppConsole $S $App $Text) { $posted += 'terminal' }
    }
    return @($posted)
}
