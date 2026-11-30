# modules\invest\invest.psm1
#
# Trading 121 is a portfolio and risk engine, not a learner. The thing that
# never worked in the original was an ML model deciding what to buy; what a
# person actually needs is the answer to "what am I holding, what is it worth,
# and would this order break a rule I set". So this app does three jobs:
#
#   * read the real account from Trading 212 (read-only endpoints first),
#   * keep a paper book that costs nothing to be wrong in, and
#   * put every live order behind a kill switch, a per-order cap, a daily cap,
#     a ticker allowlist and a concentration limit - checked in code, not in
#     prose, with the decision written to a row whether it was allowed or not.
#
# Nothing here runs on a timer and nothing here places an order on its own. A
# routine may read (`invest_account`, `invest_risk`) and speak; only a person
# (or a run with an approval) can send `invest_live_order`.
#
# The paper book is `jobs\invest.db` through the vendored sqlite3.exe, the same
# way modules\home and modules\contacts do it. No new dependency.

$script:AppRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$script:HttpModule = Join-Path $script:AppRoot 'http.psm1'
if (Test-Path -LiteralPath $script:HttpModule) {
    Import-Module $script:HttpModule -Force -DisableNameChecking -WarningAction SilentlyContinue
}

$script:InvestCache = @{}

$script:InvestDefaults = [pscustomobject]@{
    enabled        = $false
    environment    = 'paper'
    apiKey         = ''
    apiSecret      = ''
    killSwitch     = $true
    dailyCap       = 0
    maxOrder       = 0
    maxPositionPct = 25
    allowTickers   = ''
    paperCash      = 10000
}

function Get-InvestJobsDir {
    $dir = Join-Path $script:AppRoot 'jobs'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return $dir
}

function Get-InvestDbPath { return (Join-Path (Get-InvestJobsDir) 'invest.db') }

function Get-InvestValue {
    param($S, [string]$Key, $Default)
    try {
        if ($S -and $S.Config) {
            if ($S.Config -is [System.Collections.IDictionary] -and $S.Config.Contains($Key)) { return $S.Config[$Key] }
            if ($S.Config.PSObject.Properties.Name -contains $Key) { return $S.Config.$Key }
        }
    } catch { }
    return $Default
}

function ConvertTo-InvestNumber {
    param($Value, [double]$Default = 0)
    try {
        if ($null -eq $Value) { return $Default }
        $t = ([string]$Value).Trim()
        if (-not $t) { return $Default }
        return [double]::Parse($t, [System.Globalization.CultureInfo]::InvariantCulture)
    } catch { return $Default }
}

function Get-InvestConfig {
    param($S)
    $env = ([string](Get-InvestValue $S 'invest.environment' 'paper')).Trim().ToLowerInvariant()
    if ($env -ne 'live') { $env = 'paper' }
    $tickers = @()
    $rawTickers = [string](Get-InvestValue $S 'invest.allowTickers' '')
    if ($rawTickers) {
        $tickers = @($rawTickers -split '[,;\s]+' | Where-Object { $_.Trim() } | ForEach-Object { $_.Trim().ToUpperInvariant() })
    }
    $cap = ConvertTo-InvestNumber (Get-InvestValue $S 'invest.dailyCap' 0)
    if ($cap -lt 0) { $cap = 0 }
    $max = ConvertTo-InvestNumber (Get-InvestValue $S 'invest.maxOrder' 0)
    if ($max -lt 0) { $max = 0 }
    $pct = ConvertTo-InvestNumber (Get-InvestValue $S 'invest.maxPositionPct' 25)
    if ($pct -le 0 -or $pct -gt 100) { $pct = 25 }
    $paper = ConvertTo-InvestNumber (Get-InvestValue $S 'invest.paperCash' 10000)
    if ($paper -le 0) { $paper = 10000 }
    # How often the app records telemetry. 0 is a deliberate "off", not a blank
    # to be defaulted: a routine that was turned off must stay off.
    $check = ConvertTo-InvestNumber (Get-InvestValue $S 'invest.checkMinutes' 60)
    if ($check -lt 0) { $check = 0 }
    if ($check -gt 1440) { $check = 1440 }
    return [pscustomobject]@{
        enabled        = [bool](Get-InvestValue $S 'invest.enabled' $false)
        environment    = $env
        apiKey         = ([string](Get-InvestValue $S 'invest.apiKey' '')).Trim()
        apiSecret      = ([string](Get-InvestValue $S 'invest.apiSecret' '')).Trim()
        killSwitch     = [bool](Get-InvestValue $S 'invest.killSwitch' $true)
        dailyCap       = $cap
        maxOrder       = $max
        maxPositionPct = $pct
        allowTickers   = [string[]]$tickers
        paperCash      = $paper
        checkMinutes   = $check
        baseUrl        = $(if ($env -eq 'live') { 'https://live.trading212.com' } else { 'https://demo.trading212.com' })
    }
}

function Get-InvestSqlite {
    $exe = Join-Path (Join-Path $script:AppRoot 'vendor\sqlite') 'sqlite3.exe'
    if (Test-Path -LiteralPath $exe) { return $exe }
    $cmd = Get-Command 'sqlite3' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return ''
}

function ConvertTo-InvestSql {
    param($Value)
    if ($null -eq $Value) { return 'NULL' }
    return ("'" + ([string]$Value).Replace("'", "''") + "'")
}

function Invoke-InvestWrite {
    param([string]$Sql)

    $exe = Get-InvestSqlite
    if (-not $exe) { throw 'sqlite3.exe is missing - run install.ps1 -Deps' }
    $db = Get-InvestDbPath
    $tmp = Join-Path (Get-InvestJobsDir) ('invest-' + [guid]::NewGuid().ToString('n') + '.sql')
    [System.IO.File]::WriteAllText($tmp, (".timeout 8000`n" + $Sql), (New-Object System.Text.UTF8Encoding($false)))
    try {
        $out = & $exe -bail $db ('.read "' + $tmp.Replace('\', '/') + '"') 2>&1
        if ($LASTEXITCODE -ne 0) { throw (($out | Out-String).Trim()) }
        return (($out | Out-String).Trim())
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-InvestQuery {
    param([string]$Sql)

    $exe = Get-InvestSqlite
    if (-not $exe) { return @() }
    if (-not (Test-Path -LiteralPath (Get-InvestDbPath))) {
        try { Initialize-InvestDb } catch { return @() }
    }
    try {
        $out = & $exe -readonly -json (Get-InvestDbPath) $Sql 2>&1
        if ($LASTEXITCODE -ne 0) { return @() }
        $text = (($out | Out-String).Trim())
        if (-not $text) { return @() }
        return @($text | ConvertFrom-Json)
    } catch { return @() }
}

function Initialize-InvestDb {
    $sql = @'
CREATE TABLE IF NOT EXISTS paper_trades (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    ticker TEXT NOT NULL,
    side TEXT NOT NULL,
    quantity REAL NOT NULL,
    price REAL NOT NULL,
    value REAL NOT NULL,
    realized REAL DEFAULT 0,
    note TEXT,
    created TEXT
);
CREATE TABLE IF NOT EXISTS invest_prices (
    ticker TEXT PRIMARY KEY,
    price REAL NOT NULL,
    source TEXT,
    updated TEXT
);
CREATE TABLE IF NOT EXISTS orders (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    mode TEXT NOT NULL,
    ticker TEXT NOT NULL,
    side TEXT NOT NULL,
    quantity REAL NOT NULL,
    price REAL,
    value REAL,
    decision TEXT NOT NULL,
    reason TEXT,
    created TEXT
);
CREATE INDEX IF NOT EXISTS invest_orders_created ON orders(created);
CREATE TABLE IF NOT EXISTS snapshots (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    taken TEXT NOT NULL,
    total REAL NOT NULL,
    cash REAL DEFAULT 0,
    invested REAL DEFAULT 0,
    currency TEXT,
    source TEXT
);
CREATE INDEX IF NOT EXISTS invest_snapshots_taken ON snapshots(taken);
'@
    [void](Invoke-InvestWrite $sql)
}

function Get-InvestNow { return ([DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')) }

function Get-InvestAuthHeader {
    param($Cfg)
    if (-not $Cfg.apiKey -or -not $Cfg.apiSecret) { throw 'Trading 212 is not configured - set the API key and secret in Settings > Trading' }
    $raw = $Cfg.apiKey + ':' + $Cfg.apiSecret
    return 'Basic ' + [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($raw))
}

function Invoke-InvestApi {
    # Read calls go out exactly as asked; a failure comes back as a sentence a
    # person can act on, never a silent empty list.
    #
    # GETs are cached for a few seconds on purpose. Trading 212 limits one call
    # per second on positions and one per five on the summary, and one dashboard
    # load asks for the account, the positions and the orders together. Without
    # this the second call in that burst 429s, the caught error turned into an
    # empty positions list, and the review said "no holdings" about an account
    # that had two.
    param($S, [string]$Method, [string]$Path, $Body = $null)

    $cfg = Get-InvestConfig $S
    if (-not $cfg.apiKey -or -not $cfg.apiSecret) { throw 'Trading 212 is not configured - set the API key and secret in Settings > Trading' }

    $cacheKey = $Method.ToUpperInvariant() + ' ' + $Path
    $now = [DateTime]::UtcNow
    if ($Method -eq 'GET' -and $script:InvestCache.ContainsKey($cacheKey)) {
        $hit = $script:InvestCache[$cacheKey]
        if ($hit.until -gt $now) { return $hit.value }
    }

    $headers = @{ Authorization = (Get-InvestAuthHeader $cfg); Accept = 'application/json' }
    $params = @{ Uri = ($cfg.baseUrl + $Path); Method = $Method; Headers = $headers; TimeoutSec = 25; ErrorAction = 'Stop' }
    if ($null -ne $Body) {
        $params.ContentType = 'application/json'
        $params.Body = ($Body | ConvertTo-Json -Depth 8 -Compress)
    }
    $result = $null
    $attempt = 0
    while ($true) {
        $attempt++
        try {
            $result = Invoke-RestMethod @params
            break
        } catch {
            $status = 0
            try { $status = [int]$_.Exception.Response.StatusCode } catch { }
            # A 429 is not a failure to report, it is "not yet". Trading 212
            # allows one summary call per five seconds per account, and a page
            # load plus a tool call can collide. Wait and try again rather than
            # telling the operator the account could not be read.
            if ($status -eq 429 -and $attempt -lt 3) {
                Start-Sleep -Seconds 3
                continue
            }
            $detail = $_.Exception.Message
            try {
                $stream = $_.Exception.Response.GetResponseStream()
                if ($stream) {
                    $reader = New-Object System.IO.StreamReader($stream)
                    $text = $reader.ReadToEnd()
                    if ($text) { $detail = $text }
                }
            } catch { }
            if ($status -eq 429) { $detail = 'rate limited by Trading 212 (one call per few seconds) - try again shortly' }
            throw ('Trading 212 [' + $cfg.environment + ']: ' + $detail)
        }
    }
    if ($Method -eq 'GET') {
        $script:InvestCache[$cacheKey] = [pscustomobject]@{ value = $result; until = $now.AddSeconds(5) }
    }
    return $result
}

function Get-InvestAccount {
    param($S)
    $r = Invoke-InvestApi $S 'GET' '/api/v0/equity/account/summary'
    if (-not $r) { throw 'Trading 212 returned no account summary' }
    return [pscustomobject]@{
        currency       = [string]$r.currency
        accountId      = [string]$r.id
        totalValue     = [double]$r.totalValue
        available      = [double]$r.cash.availableToTrade
        inPies         = [double]$r.cash.inPies
        reserved       = [double]$r.cash.reservedForOrders
        invested       = [double]$r.investments.currentValue
        totalCost      = [double]$r.investments.totalCost
        unrealized     = [double]$r.investments.unrealizedProfitLoss
        realized       = [double]$r.investments.realizedProfitLoss
    }
}

function Get-InvestPositions {
    param($S)
    $r = Invoke-InvestApi $S 'GET' '/api/v0/equity/positions'
    $out = @()
    foreach ($p in @($r)) {
        if (-not $p) { continue }
        $qty = [double]$p.quantity
        $avg = [double]$p.averagePricePaid
        $pnl = [double]$p.walletImpact.unrealizedProfitLoss
        $value = [double]$p.walletImpact.currentValue
        # Percent is computed in the account currency. averagePricePaid is quoted
        # in the instrument's own pence/dollars, so dividing by it mixes units and
        # made a 12% loss on an LSE line read as 0.13%.
        $pnlPct = 0.0
        $cost = $value - $pnl
        if ($cost -ne 0) { $pnlPct = [math]::Round(($pnl / [math]::Abs($cost)) * 100, 2) }
        $out += [pscustomobject]@{
            ticker      = [string]$p.instrument.ticker
            name        = [string]$p.instrument.name
            quantity    = $qty
            averageCost = $avg
            price       = [double]$p.currentPrice
            value       = $value
            pnl         = $pnl
            pnlPct      = $pnlPct
            currency    = [string]$p.instrument.currencyCode
        }
    }
    return $out
}

function Get-InvestOpenOrders {
    param($S)
    $r = Invoke-InvestApi $S 'GET' '/api/v0/equity/orders'
    $out = @()
    foreach ($o in @($r)) {
        if (-not $o) { continue }
        $out += [pscustomobject]@{
            id        = [string]$o.id
            ticker    = [string]$o.ticker
            type      = [string]$o.type
            quantity  = [double]$o.quantity
            limit     = [double]$o.limitPrice
            stop      = [double]$o.stopPrice
            status    = [string]$o.status
            createdAt = [string]$o.createdAt
        }
    }
    return $out
}

function Get-InvestInstrumentsFile { return (Join-Path (Get-InvestJobsDir) 'invest-instruments.json') }

function Get-InvestInstruments {
    # The full list is ~17k rows and the endpoint allows one call per 50 s, so it
    # is cached to disk for a day. A stale list is better than hammering the API.
    param($S, [switch]$Force)

    $path = Get-InvestInstrumentsFile
    if (-not $Force -and (Test-Path -LiteralPath $path)) {
        try {
            $age = (Get-Date) - (Get-Item -LiteralPath $path).LastWriteTime
            if ($age.TotalHours -lt 24) {
                return @(Get-Content -LiteralPath $path -Raw | ConvertFrom-Json)
            }
        } catch { }
    }
    $r = Invoke-InvestApi $S 'GET' '/api/v0/equity/metadata/instruments'
    $list = @()
    foreach ($i in @($r)) {
        if (-not $i) { continue }
        $list += [pscustomobject]@{
            ticker       = [string]$i.ticker
            name         = [string]$i.name
            shortName    = [string]$i.shortName
            isin         = [string]$i.isin
            type         = [string]$i.type
            currencyCode = [string]$i.currencyCode
        }
    }
    try {
        [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject @($list) -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
    return $list
}

function Find-InvestInstrument {
    param($S, [string]$Query, [int]$Limit = 15)

    $q = ([string]$Query).Trim().ToUpperInvariant()
    $all = @(Get-InvestInstruments $S)
    if (-not $q) { return @($all | Select-Object -First $Limit) }
    return @($all | Where-Object {
            ([string]$_.ticker).ToUpperInvariant().Contains($q) -or
            ([string]$_.name).ToUpperInvariant().Contains($q) -or
            ([string]$_.shortName).ToUpperInvariant().Contains($q) -or
            ([string]$_.isin).ToUpperInvariant().Contains($q)
        } | Select-Object -First $Limit)
}

function Get-InvestPaperCash {
    param($S)
    # The paper book's cash is derived, never stored twice: the starting balance
    # from settings minus what the recorded trades took out, plus what they put
    # back. One source of truth means a reset cannot leave stale money behind.
    $cfg = Get-InvestConfig $S
    $rows = @(Invoke-InvestQuery 'SELECT side, quantity, price, value, realized FROM paper_trades ORDER BY id')
    $cash = [double]$cfg.paperCash
    $realized = 0.0
    foreach ($t in $rows) {
        $value = [double]$t.value
        if ([string]$t.side -eq 'buy') { $cash -= $value } else { $cash += $value }
        $realized += [double]$t.realized
    }
    return [pscustomobject]@{ cash = [math]::Round($cash, 2); realized = [math]::Round($realized, 2); trades = $rows.Count }
}

function Get-InvestLastPrice {
    param($S, [string]$Ticker, $Positions = $null)

    $t = ([string]$Ticker).Trim().ToUpperInvariant()
    if (-not $t) { return 0 }
    if ($null -eq $Positions) {
        try { $Positions = @(Get-InvestPositions $S) } catch { $Positions = @() }
    }
    foreach ($p in @($Positions)) {
        if ([string]$p.ticker -eq $t -and [double]$p.price -gt 0) { return [double]$p.price }
    }
    $row = @(Invoke-InvestQuery ("SELECT price FROM invest_prices WHERE ticker = " + (ConvertTo-InvestSql $t) + " LIMIT 1"))
    if ($row.Count -and [double]$row[0].price -gt 0) { return [double]$row[0].price }
    return 0
}

function Save-InvestPrice {
    param($S, [string]$Ticker, [double]$Price, [string]$Source)

    $t = ([string]$Ticker).Trim().ToUpperInvariant()
    if (-not $t -or $Price -le 0) { return }
    $sql = 'INSERT INTO invest_prices (ticker, price, source, updated) VALUES (' +
        (ConvertTo-InvestSql $t) + ', ' + $Price.ToString([System.Globalization.CultureInfo]::InvariantCulture) + ', ' +
        (ConvertTo-InvestSql $Source) + ', ' + (ConvertTo-InvestSql (Get-InvestNow)) + ') ' +
        'ON CONFLICT(ticker) DO UPDATE SET price = excluded.price, source = excluded.source, updated = excluded.updated;'
    [void](Invoke-InvestWrite $sql)
}

function Get-InvestBook {
    param($S)

    $live = @()
    $liveError = ''
    try { $live = @(Get-InvestPositions $S) } catch { $liveError = $_.Exception.Message }

    $cfg = Get-InvestConfig $S
    $cash = Get-InvestPaperCash $S
    $trades = @(Invoke-InvestQuery 'SELECT id, ticker, side, quantity, price, value, realized, note, created FROM paper_trades ORDER BY id')
    $positions = @()
    $byTicker = @{}
    foreach ($t in $trades) {
        $key = [string]$t.ticker
        if (-not $byTicker.ContainsKey($key)) {
            $byTicker[$key] = [pscustomobject]@{ ticker = $key; quantity = 0.0; cost = 0.0; last = 0.0; lastAt = '' }
        }
        $p = $byTicker[$key]
        $qty = [double]$t.quantity
        $value = [double]$t.value
        if ([string]$t.side -eq 'buy') {
            $p.quantity += $qty
            $p.cost += $value
        } else {
            $avg = 0.0
            if ($p.quantity -gt 0) { $avg = $p.cost / $p.quantity }
            $p.cost -= ($avg * $qty)
            $p.quantity -= $qty
        }
    }
    foreach ($key in $byTicker.Keys) {
        $p = $byTicker[$key]
        if ([math]::Abs($p.quantity) -lt 0.0000001) { continue }
        $price = 0.0
        foreach ($lp in $live) { if ([string]$lp.ticker -eq $key -and [double]$lp.price -gt 0) { $price = [double]$lp.price } }
        if ($price -le 0) { $price = Get-InvestLastPrice $S $key $live }
        $avg = 0.0
        if ($p.quantity -gt 0) { $avg = $p.cost / $p.quantity }
        $value = $price * $p.quantity
        $pnl = $value - ($avg * $p.quantity)
        $pnlPct = 0.0
        $costBasis = $avg * $p.quantity
        if ($costBasis -ne 0) { $pnlPct = [math]::Round(($pnl / [math]::Abs($costBasis)) * 100, 2) }
        $positions += [pscustomobject]@{
            ticker      = $key
            quantity    = [math]::Round($p.quantity, 6)
            averageCost = [math]::Round($avg, 4)
            price       = [math]::Round($price, 4)
            value       = [math]::Round($value, 2)
            pnl         = [math]::Round($pnl, 2)
            pnlPct      = $pnlPct
            priced      = [bool]($price -gt 0)
        }
    }
    $positions = @($positions | Sort-Object ticker)
    $invested = 0.0
    foreach ($p in $positions) { $invested += [double]$p.value }
    return [pscustomobject]@{
        cash       = $cash.cash
        realized   = $cash.realized
        currency   = $(if ($live.Count) { [string]$live[0].currency } else { '' })
        invested   = [math]::Round($invested, 2)
        totalValue = [math]::Round($cash.cash + $invested, 2)
        positions  = [object[]]$positions
        trades     = [object[]]@($trades | Select-Object -Last 20)
        liveError  = $liveError
    }
}

function Get-InvestSpentToday {
    $day = [DateTime]::UtcNow.ToString('yyyy-MM-dd')
    $rows = @(Invoke-InvestQuery ("SELECT COALESCE(SUM(value), 0) AS spent FROM orders WHERE mode = 'live' AND decision = 'allowed' AND side = 'buy' AND created LIKE " + (ConvertTo-InvestSql ($day + '%'))))
    if ($rows.Count) { return [double]$rows[0].spent }
    return 0
}

function Get-InvestRisk {
    param($S, $Account = $null, [switch]$SkipAccount)

    $cfg = Get-InvestConfig $S
    $spent = 0.0
    try { $spent = Get-InvestSpentToday } catch { }
    $remaining = 0.0
    if ($cfg.dailyCap -gt 0) { $remaining = [math]::Max(0, $cfg.dailyCap - $spent) }

    $account = $Account
    $accountError = 'the account was not read on this pass'
    if ($null -eq $account -and -not $SkipAccount) {
        try { $account = Get-InvestAccount $S; $accountError = '' } catch { $accountError = $_.Exception.Message }
    }

    $checks = @()
    $checks += [pscustomobject]@{ name = 'Kill switch off'; ok = [bool](-not $cfg.killSwitch); detail = $(if ($cfg.killSwitch) { 'orders are blocked until the kill switch is turned off' } else { 'live orders are permitted' }) }
    $checks += [pscustomobject]@{ name = 'Live environment'; ok = [bool]($cfg.environment -eq 'live'); detail = $(if ($cfg.environment -eq 'live') { 'live keys are in use' } else { 'paper mode: nothing reaches the real account' }) }
    $checks += [pscustomobject]@{ name = 'Ticker allowlist'; ok = [bool]($cfg.allowTickers.Count -gt 0); detail = $(if ($cfg.allowTickers.Count) { ($cfg.allowTickers -join ', ') } else { 'no ticker is allowed, so no live order can be sent' }) }
    $checks += [pscustomobject]@{ name = 'Daily cap set'; ok = [bool]($cfg.dailyCap -gt 0); detail = $(if ($cfg.dailyCap -gt 0) { ('cap ' + $cfg.dailyCap + ', spent ' + $spent + ' today, ' + $remaining + ' left') } else { 'no daily cap, so live orders are refused' }) }
    $checks += [pscustomobject]@{ name = 'Single-order cap set'; ok = [bool]($cfg.maxOrder -gt 0); detail = $(if ($cfg.maxOrder -gt 0) { ('max ' + $cfg.maxOrder + ' per order') } else { 'no per-order cap, so live orders are refused' }) }
    $checks += [pscustomobject]@{ name = 'Account readable'; ok = [bool]($null -ne $account); detail = $(if ($account) { ($account.currency + ' ' + $account.totalValue + ' total') } else { $accountError }) }

    return [pscustomobject]@{
        configured   = [bool]($cfg.apiKey -and $cfg.apiSecret)
        mode         = $cfg.environment
        killSwitch   = [bool]$cfg.killSwitch
        allowTickers = [string[]]$cfg.allowTickers
        dailyCap     = $cfg.dailyCap
        maxOrder     = $cfg.maxOrder
        maxPosition  = $cfg.maxPositionPct
        spentToday   = [math]::Round($spent, 2)
        remaining    = [math]::Round($remaining, 2)
        canTrade     = [bool](-not $cfg.killSwitch -and $cfg.environment -eq 'live' -and $cfg.allowTickers.Count -gt 0 -and $cfg.dailyCap -gt 0 -and $cfg.maxOrder -gt 0 -and $cfg.apiKey -and $cfg.apiSecret)
        checks       = [object[]]$checks
        account      = $account
    }
}

function Write-InvestOrderRow {
    param([string]$Mode, [string]$Ticker, [string]$Side, [double]$Quantity, [double]$Price, [double]$Value, [string]$Decision, [string]$Reason)

    $sql = 'INSERT INTO orders (mode, ticker, side, quantity, price, value, decision, reason, created) VALUES (' +
        (ConvertTo-InvestSql $Mode) + ', ' + (ConvertTo-InvestSql $Ticker) + ', ' + (ConvertTo-InvestSql $Side) + ', ' +
        $Quantity.ToString([System.Globalization.CultureInfo]::InvariantCulture) + ', ' +
        $Price.ToString([System.Globalization.CultureInfo]::InvariantCulture) + ', ' +
        $Value.ToString([System.Globalization.CultureInfo]::InvariantCulture) + ', ' +
        (ConvertTo-InvestSql $Decision) + ', ' + (ConvertTo-InvestSql $Reason) + ', ' + (ConvertTo-InvestSql (Get-InvestNow)) + ');'
    [void](Invoke-InvestWrite $sql)
}

function Get-InvestRecentOrders {
    param([int]$Limit = 25)
    return @(Invoke-InvestQuery ("SELECT id, mode, ticker, side, quantity, price, value, decision, reason, created FROM orders ORDER BY id DESC LIMIT " + [int]$Limit))
}

function Send-InvestPaperOrder {
    # Paper orders are free to be wrong, but they still go through the same
    # validation and the same audit row, so the paper run teaches the rules.
    param($S, [string]$Ticker, [double]$Quantity, [double]$Price, [string]$Note)

    $t = ([string]$Ticker).Trim().ToUpperInvariant()
    if ($t -notmatch '^[A-Z0-9_.\-]{1,32}$') { throw 'ticker looks wrong - use the exact Trading 212 ticker, e.g. AAPL_US_EQ' }
    if ($Quantity -eq 0) { throw 'quantity must not be zero' }
    $side = $(if ($Quantity -gt 0) { 'buy' } else { 'sell' })
    $qty = [math]::Abs($Quantity)

    if ($Price -le 0) {
        $Price = Get-InvestLastPrice $S $t
        if ($Price -le 0) { throw ('no price known for ' + $t + ' - give one (paper trades record the price you name) or search the instrument first') }
    }

    $value = [math]::Round($qty * $Price, 2)
    if ($side -eq 'buy') {
        $cash = (Get-InvestPaperCash $S).cash
        if ($value -gt $cash) { throw ('paper cash is ' + $cash + ', this order is ' + $value) }
    } else {
        $rows = @(Invoke-InvestQuery ("SELECT COALESCE(SUM(CASE WHEN side = 'buy' THEN quantity ELSE -quantity END), 0) AS q FROM paper_trades WHERE ticker = " + (ConvertTo-InvestSql $t)))
        $held = 0.0
        if ($rows.Count) { $held = [double]$rows[0].q }
        if ($qty -gt ($held + 0.0000001)) { throw ('paper book holds ' + $held + ' of ' + $t + ', cannot sell ' + $qty) }
    }

    # Realised profit on a sale: the difference between the sale and the
    # weighted average cost of what is held, so the book does not pretend.
    $realized = 0.0
    if ($side -eq 'sell') {
        $rows = @(Invoke-InvestQuery ("SELECT side, quantity, price, value FROM paper_trades WHERE ticker = " + (ConvertTo-InvestSql $t) + " ORDER BY id"))
        $heldQty = 0.0
        $heldCost = 0.0
        foreach ($r in $rows) {
            $rq = [double]$r.quantity
            if ([string]$r.side -eq 'buy') {
                $heldQty += $rq
                $heldCost += [double]$r.value
            } elseif ($heldQty -gt 0) {
                # Reduce the cost basis by what the sold shares actually cost,
                # not by what they sold for: proceeds are not cost.
                $avg = $heldCost / $heldQty
                $heldCost -= ($avg * $rq)
                $heldQty -= $rq
            }
        }
        if ($heldQty -gt 0) { $realized = [math]::Round(($Price - ($heldCost / $heldQty)) * $qty, 2) }
    }

    $sql = 'INSERT INTO paper_trades (ticker, side, quantity, price, value, realized, note, created) VALUES (' +
        (ConvertTo-InvestSql $t) + ', ' + (ConvertTo-InvestSql $side) + ', ' +
        $qty.ToString([System.Globalization.CultureInfo]::InvariantCulture) + ', ' +
        $Price.ToString([System.Globalization.CultureInfo]::InvariantCulture) + ', ' +
        $value.ToString([System.Globalization.CultureInfo]::InvariantCulture) + ', ' +
        $realized.ToString([System.Globalization.CultureInfo]::InvariantCulture) + ', ' +
        (ConvertTo-InvestSql $Note) + ', ' + (ConvertTo-InvestSql (Get-InvestNow)) + ');'
    [void](Invoke-InvestWrite $sql)
    Save-InvestPrice $S $t $Price 'paper order'
    Write-InvestOrderRow -Mode 'paper' -Ticker $t -Side $side -Quantity $qty -Price $Price -Value $value -Decision 'allowed' -Reason 'paper trade'
    return [pscustomobject]@{ ok = $true; mode = 'paper'; ticker = $t; side = $side; quantity = $qty; price = $Price; value = $value; realized = $realized }
}

function Send-InvestLiveOrder {
    # A live market order. Every refusal reason is checked here, in order, and
    # written to the audit row: the kill switch is not a suggestion, and a cap
    # that cannot be computed refuses instead of guessing.
    param($S, [string]$Ticker, [double]$Quantity)

    $cfg = Get-InvestConfig $S
    # T212 tickers are case-sensitive: the trailing letter encodes the exchange
    # (LLOYl_EQ is London, LLOYd_EQ is Xetra, VUSAl_EQ is the GBP line). This
    # upper-cased the whole symbol and sent LLOYL_EQ, which is not an instrument,
    # so a live order for any ticker with a lowercase exchange letter could never
    # fill. Keep the case, and take the exact spelling from a holding when the
    # caller typed it loosely.
    $t = ([string]$Ticker).Trim()
    # A T212 price is quoted in the instrument's OWN currency: LLOYl_EQ is in
    # pence (GBX), FB_US_EQ in dollars, VUSAl_EQ in pounds. Multiplying by the
    # quantity and calling the answer a cap value read one Lloyds share as
    # 97.17 of account currency instead of 0.97, so every LSE order looked over
    # a 10 cap. The only account-currency value T212 gives us is a holding's
    # currentValue, so size from that and refuse when there is no holding.
    $price = 0.0
    $unit = 0.0
    $heldQty = 0.0
    try {
        foreach ($p in @(Get-InvestPositions $S)) {
            if ([string]$p.ticker -ieq $t) {
                $t = [string]$p.ticker
                $price = [double]$p.price
                $heldQty = [double]$p.quantity
                if ($heldQty -gt 0) { $unit = [double]$p.value / $heldQty }
                break
            }
        }
    } catch { }
    if ($unit -le 0) {
        try { $price = Get-InvestLastPrice $S $t } catch { }
    }
    $side = $(if ($Quantity -gt 0) { 'buy' } else { 'sell' })
    $qty = [math]::Abs($Quantity)
    $value = [math]::Round($qty * $unit, 2)

    $refusals = @()
    if ($t -notmatch '^[A-Za-z0-9_.\-]{1,32}$') { $refusals += 'ticker looks wrong - use the exact Trading 212 ticker' }
    if ($qty -eq 0) { $refusals += 'quantity must not be zero' }
    if (-not $cfg.apiKey -or -not $cfg.apiSecret) { $refusals += 'Trading 212 is not configured' }
    if ($cfg.killSwitch) { $refusals += 'kill switch is on' }
    if ($cfg.environment -ne 'live') { $refusals += 'the app is in paper mode, so a live order cannot be sent' }
    if (-not ($cfg.allowTickers -contains $t)) { $refusals += ('ticker ' + $t + ' is not in the allowlist') }
    if ($cfg.dailyCap -le 0) { $refusals += 'no daily cap is set' }
    if ($cfg.maxOrder -le 0) { $refusals += 'no per-order cap is set' }
    if ($unit -le 0) { $refusals += ('no account-currency value for ' + $t + ', so the caps cannot be checked - only a ticker already held can be priced from the account') }
    if ($unit -gt 0 -and $cfg.maxOrder -gt 0 -and $value -gt $cfg.maxOrder) { $refusals += ('order value ' + $value + ' is over the per-order cap ' + $cfg.maxOrder) }

    if (-not $refusals -and $side -eq 'buy') {
        $spent = 0.0
        try { $spent = Get-InvestSpentToday } catch { }
        if (($spent + $value) -gt $cfg.dailyCap) { $refusals += ('daily cap ' + $cfg.dailyCap + ' would be exceeded: ' + $spent + ' spent, ' + $value + ' more') }
        try {
            $account = Get-InvestAccount $S
            $positions = @(Get-InvestPositions $S)
            $held = 0.0
            foreach ($p in $positions) { if ([string]$p.ticker -eq $t) { $held = [double]$p.value } }
            $after = $held + $value
            $pct = 0.0
            if ($account.totalValue -gt 0) { $pct = ($after / $account.totalValue) * 100 }
            if ($account.totalValue -gt 0 -and $pct -gt $cfg.maxPositionPct) {
                $refusals += ('that would make ' + $t + ' ' + [math]::Round($pct, 1) + '% of the account, over the ' + $cfg.maxPositionPct + '% limit')
            }
        } catch {
            $refusals += ('could not read the account to check concentration: ' + $_.Exception.Message)
        }
    }

    if ($refusals.Count) {
        $reason = ($refusals -join '; ')
        Write-InvestOrderRow -Mode 'live' -Ticker $t -Side $side -Quantity $qty -Price $price -Value $value -Decision 'refused' -Reason $reason
        throw ('live order refused: ' + $reason)
    }

    $body = [pscustomobject]@{ ticker = $t; quantity = $(if ($side -eq 'sell') { -1 * $qty } else { $qty }) }
    $r = Invoke-InvestApi $S 'POST' '/api/v0/equity/orders/market' $body
    $id = ''
    if ($r -and $r.id) { $id = [string]$r.id }
    Write-InvestOrderRow -Mode 'live' -Ticker $t -Side $side -Quantity $qty -Price $price -Value $value -Decision 'allowed' -Reason ('sent, id ' + $id)
    if ($price -gt 0) { Save-InvestPrice $S $t $price 'live order' }
    return [pscustomobject]@{ ok = $true; mode = 'live'; id = $id; ticker = $t; side = $side; quantity = $qty; price = $price; value = $value }
}

function Reset-InvestPaper {
    param($S)
    [void](Invoke-InvestWrite "DELETE FROM paper_trades;")
    [void](Invoke-InvestWrite "DELETE FROM orders WHERE mode = 'paper';")
    $cfg = Get-InvestConfig $S
    return [pscustomobject]@{ ok = $true; cash = $cfg.paperCash }
}

function Confirm-InvestDb {
    # Initialize is idempotent, but it only ran when the file was missing, so a
    # table added later (snapshots) was absent on an existing jobs\invest.db.
    if ($script:InvestDbReady) { return }
    Initialize-InvestDb
    $script:InvestDbReady = $true
}

function Save-InvestSnapshot {
    # A value history without a poller: every time the page or a run reads the
    # portfolio, at most one row per ten minutes. That is enough to draw a month
    # of trend without hammering the API or growing the file.
    param($S, $Review)

    if (-not $Review -or [double]$Review.total -le 0) { return }
    Confirm-InvestDb
    # Compare in SQL. The row comes back through ConvertFrom-Json, which turns an
    # ISO string into a DateTime, and formatting that back with the current
    # culture ("11/26/2026 22:24:03") made Parse fail - so the guard silently
    # never fired and every page load wrote a row.
    # Ten minutes, not fifteen: the routine can run every 15, and a guard equal to
    # the interval drops every other point when the scheduler is a second early.
    $recent = @(Invoke-InvestQuery "SELECT 1 AS fresh FROM snapshots WHERE taken > strftime('%Y-%m-%dT%H:%M:%SZ','now','-10 minutes') LIMIT 1")
    if ($recent.Count) { return }
    $sql = 'INSERT INTO snapshots (taken, total, cash, invested, currency, source) VALUES (' +
        (ConvertTo-InvestSql (Get-InvestNow)) + ', ' +
        ([double]$Review.total).ToString([System.Globalization.CultureInfo]::InvariantCulture) + ', ' +
        ([double]$Review.cash).ToString([System.Globalization.CultureInfo]::InvariantCulture) + ', ' +
        ([double]$Review.invested).ToString([System.Globalization.CultureInfo]::InvariantCulture) + ', ' +
        (ConvertTo-InvestSql ([string]$Review.currency)) + ', ' +
        (ConvertTo-InvestSql ([string]$Review.source)) + ');'
    [void](Invoke-InvestWrite $sql)
    # Keep the history bounded: a snapshot every 15 minutes for a year is 35k
    # rows; 2000 is about three weeks of dense use and plenty for a trend.
    try { [void](Invoke-InvestWrite 'DELETE FROM snapshots WHERE id NOT IN (SELECT id FROM snapshots ORDER BY id DESC LIMIT 2000);') } catch { }
}

function Get-InvestHistory {
    param([int]$Limit = 200)
    Confirm-InvestDb
    return @(Invoke-InvestQuery ("SELECT taken, total, cash, invested, currency FROM snapshots ORDER BY id DESC LIMIT " + [int]$Limit))
}

function Get-InvestToolState {
    # Tool handlers get the agent context, not the server state. Settings are all
    # this app needs, so the same small wrapper tuya uses works here.
    param($A)
    $config = $null
    try { $config = $A.Settings.Config } catch { }
    return @{ Config = $config }
}

function Get-InvestReview {
    # The answer to "look at what I hold and tell me if anything needs doing".
    # Deliberately deterministic: weights, cash drag, profit and the rule checks
    # this app already owns. It has no view on whether a share will rise, and it
    # says "nothing to do" rather than inventing a reason to trade.
    param($S, $Account = $null, [switch]$SkipAccount, $Positions = $null)

    $cfg = Get-InvestConfig $S
    $account = $Account
    $accountError = ''
    if ($null -eq $account -and -not $SkipAccount) {
        try { $account = Get-InvestAccount $S } catch { $accountError = $_.Exception.Message }
    }

    $source = 'paper'
    $posList = @()
    $cash = 0.0
    $currency = ''
    $realized = 0.0
    $unrealized = 0.0

    if ($account) {
        $source = 'live'
        $currency = [string]$account.currency
        $cash = [double]$account.available
        $unrealized = [double]$account.unrealized
        $realized = [double]$account.realized
        try {
            if ($null -eq $Positions -or @($Positions).Count -eq 0) { $Positions = @(Get-InvestPositions $S) }
            $posList = @($Positions | ForEach-Object {
                    [pscustomobject]@{
                        ticker = [string]$_.ticker; name = [string]$_.name; quantity = [double]$_.quantity
                        averageCost = [double]$_.averageCost; price = [double]$_.price; value = [double]$_.value
                        pnl = [double]$_.pnl; pnlPct = [double]$_.pnlPct; priced = $true
                    }
                })
        } catch { }
    } elseif ($cfg.apiKey -and $cfg.apiSecret) {
        # Keys are set but the account did not answer. Do NOT fall back to the
        # paper book: showing play money as the portfolio is how a review lies.
        $source = 'live'
    } else {
        $book = Get-InvestBook $S
        $currency = [string]$book.currency
        $cash = [double]$book.cash
        $realized = [double]$book.realized
        $posList = @($book.positions | ForEach-Object {
                [pscustomobject]@{
                    ticker = [string]$_.ticker; name = ''; quantity = [double]$_.quantity
                    averageCost = [double]$_.averageCost; price = [double]$_.price; value = [double]$_.value
                    pnl = [double]$_.pnl; pnlPct = [double]$_.pnlPct; priced = [bool]$_.priced
                }
            })
        $unrealized = 0.0
        foreach ($p in $posList) { $unrealized += [double]$p.pnl }
    }

    $invested = 0.0
    foreach ($p in $posList) { $invested += [double]$p.value }
    $total = $invested + $cash
    if ($account -and [double]$account.totalValue -gt 0) { $total = [double]$account.totalValue }

    $holdings = @()
    $positionsError = ''
    if ($account -and @($posList).Count -eq 0 -and [double]$account.invested -gt 0.01) {
        $positionsError = 'the account reports ' + [string]$account.invested + ' invested but no positions came back'
    }
    foreach ($p in $posList) {
        $pct = 0.0
        if ($total -gt 0) { $pct = ([double]$p.value / $total) * 100 }
        $holdings += [pscustomobject]@{
            ticker = $p.ticker; name = $p.name; quantity = $p.quantity
            averageCost = $p.averageCost; price = $p.price; value = [math]::Round([double]$p.value, 2)
            pnl = [math]::Round([double]$p.pnl, 2); pnlPct = [math]::Round([double]$p.pnlPct, 2)
            pct = [math]::Round($pct, 2); priced = $p.priced
        }
    }
    $holdings = @($holdings | Sort-Object -Property @{ Expression = 'value'; Descending = $true })

    $findings = @()
    if ($positionsError) { $findings += [pscustomobject]@{ level = 'warn'; text = $positionsError } }
    if ($source -eq 'live' -and $null -eq $account) {
        $findings += [pscustomobject]@{ level = 'warn'; text = ('the real account could not be read: ' + $accountError) }
    }
    $maxPct = [double]$cfg.maxPositionPct
    # A percentage cap on a £12 account is arithmetic, not risk: 25% of £12 is
    # £3, so almost any holding trips it. Below the floor the same fact is
    # reported as information and does not turn the verdict into "act on this".
    $pctFloor = 1000
    $topPct = 0.0
    if ($holdings.Count) { $topPct = [double]$holdings[0].pct }
    foreach ($h in $holdings) {
        if ($total -gt 0 -and [double]$h.pct -gt $maxPct) {
            $level = $(if ($total -lt $pctFloor) { 'info' } else { 'warn' })
            $findings += [pscustomobject]@{ level = $level; text = ($h.ticker + ' is ' + $h.pct + '% of the account, over the ' + $maxPct + '% concentration limit') }
        }
        if (-not $h.priced) {
            $findings += [pscustomobject]@{ level = 'warn'; text = ($h.ticker + ' has no known price, so its value and profit are not real numbers') }
        }
    }
    $cashPct = 0.0
    if ($total -gt 0) { $cashPct = ($cash / $total) * 100 }
    if ($total -gt 0 -and $cashPct -gt 80) {
        $findings += [pscustomobject]@{ level = 'info'; text = ('cash is ' + [math]::Round($cashPct, 1) + '% of the account') }
    }
    if ($source -eq 'paper' -and -not $cfg.enabled) {
        $findings += [pscustomobject]@{ level = 'info'; text = 'Trading is switched off in Settings, so this review is the paper book only' }
    } elseif ($source -eq 'paper' -and -not ($cfg.apiKey -and $cfg.apiSecret)) {
        $findings += [pscustomobject]@{ level = 'info'; text = 'no Trading 212 key is set, so this review is the paper book' }
    }
    $blockers = @()
    if ($cfg.killSwitch) { $blockers += 'kill switch on' }
    if ($cfg.environment -ne 'live') { $blockers += 'paper mode' }
    if ($cfg.allowTickers.Count -eq 0) { $blockers += 'no ticker allowlist' }
    if ($cfg.dailyCap -le 0) { $blockers += 'no daily cap' }
    if ($cfg.maxOrder -le 0) { $blockers += 'no per-order cap' }
    if ($blockers.Count) {
        $findings += [pscustomobject]@{ level = 'info'; text = ('live orders are blocked: ' + ($blockers -join ', ')) }
    }

    $warnings = @($findings | Where-Object { $_.level -eq 'warn' })
    $verdict = $(if ($warnings.Count) { ([string]$warnings.Count + ' thing(s) to look at') } elseif ($holdings.Count) { 'within the limits - nothing to do' } else { 'no holdings' })

    return [pscustomobject]@{
        ok         = $true
        source     = $source
        mode       = $cfg.environment
        currency   = $currency
        total      = [math]::Round($total, 2)
        cash       = [math]::Round($cash, 2)
        cashPct    = [math]::Round($cashPct, 2)
        invested   = [math]::Round($invested, 2)
        unrealized = [math]::Round($unrealized, 2)
        realized   = [math]::Round($realized, 2)
        holdings   = [object[]]$holdings
        topPct     = [math]::Round($topPct, 2)
        findings   = [object[]]$findings
        verdict    = $verdict
        accountError = $accountError
    }
}

function Format-InvestReview {
    param($S, $Review = $null)

    # $Review lets a caller that already computed the numbers (and recorded the
    # snapshot from them) format them without reading the API a second time.
    $r = $(if ($Review) { $Review } else { Get-InvestReview $S })
    $lines = @()
    $lines += ('portfolio review (' + $r.source + ', ' + $r.currency + ')')
    $lines += ('  total ' + $r.total + ', invested ' + $r.invested + ', cash ' + $r.cash + ' (' + $r.cashPct + '% of the account)')
    $lines += ('  unrealised ' + $(if ($r.unrealized -ge 0) { '+' } else { '' }) + $r.unrealized + ', realised ' + $r.realized)
    if (@($r.holdings).Count) {
        $lines += '  holdings:'
        foreach ($h in @($r.holdings)) {
            $lines += ('    ' + $h.ticker + ' ' + $h.pct + '% of the account, ' + $h.quantity + ' units at ' + $h.price + ' = ' + $h.value + ', P/L ' + $h.pnl + $(if ($h.pnlPct) { ' (' + $h.pnlPct + '%)' } else { '' }))
        }
    } else {
        $lines += '  no holdings'
    }
    if (@($r.findings).Count) {
        $lines += '  findings:'
        foreach ($f in @($r.findings)) { $lines += ('    [' + $f.level + '] ' + $f.text) }
    }
    $lines += ('  verdict: ' + $r.verdict)
    return ($lines -join "`n")
}

function Get-InvestRoutineObjective {
    # Kept as a function, not a literal in two places: the routine entry and the
    # help text must not drift apart.
    return 'Read the portfolio and record one telemetry point. First call invest_account: if it says "nothing to report" (the app is switched off or has no key), finish immediately - no other tool, no team message. Otherwise call invest_review, which is read-only and saves the value snapshot. Post one short line to the team feed with team_say only if invest_review reports a warning, a holding has no known price, or the account could not be read; name the item and nothing else. If everything is in order, say nothing. Never call invest_paper_order or invest_live_order - money is not touched on a timer.'
}

function Get-InvestRoutinePath {
    param($S)
    $root = ''
    try { $root = [string]$S.Agent.Root } catch { }
    if (-not $root) { try { $root = [string]$S.Root } catch { } }
    if (-not $root) { return '' }
    return (Join-Path $root 'schedules.json')
}

function Sync-InvestSetup {
    # The routine belongs to the app, not to the operator's schedules.json: a
    # fresh install must create it without anyone editing a file, and an interval
    # changed in Settings must reach the scheduler in the same request. Called by
    # "syncFunction" at boot and after a settings save (features.psm1). It is
    # idempotent and writes only when the entry actually differs.
    #
    # It reads and writes schedules.json itself instead of calling the core
    # Read-Routines/Write-Routines helpers. At boot those live in poweragent.psm1's
    # module scope and a nested module cannot see them, so the first version threw
    # "Read-Routines is not recognized" inside a catch and did nothing - the
    # routine only reconciled when a request happened to run in a handler
    # runspace, where the helpers are global. An app that owns its routine has to
    # be able to write it in any scope.
    param($S)

    $cfg = Get-InvestConfig $S
    $minutes = [int]$cfg.checkMinutes
    if ($minutes -lt 0) { $minutes = 0 }
    if ($minutes -gt 1440) { $minutes = 1440 }
    $objective = Get-InvestRoutineObjective
    $wantedEnabled = [bool]($cfg.enabled -and $minutes -gt 0)

    $path = Get-InvestRoutinePath $S
    if (-not $path) { return $false }
    $doc = $null
    if (Test-Path -LiteralPath $path) {
        try { $doc = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $doc = $null }
    }
    $list = @()
    if ($doc -and $doc.schedules) { $list = @($doc.schedules) }

    $out = @()
    $found = $false
    $changed = $false
    foreach ($e in $list) {
        if ([string]$e.name -ne 'trading check') { $out += $e; continue }
        $found = $true
        if ([int]$e.every_minutes -ne $minutes) { $changed = $true }
        if ([string]$e.objective -ne $objective) { $changed = $true }
        if ([bool]$e.enabled -ne $wantedEnabled) { $changed = $true }
        if ([string]$e.agent -ne 'investor') { $changed = $true }
        if ([string]$e.from -ne 'invest') { $changed = $true }
        $e | Add-Member -NotePropertyName every_minutes -NotePropertyValue $minutes -Force
        $e | Add-Member -NotePropertyName objective -NotePropertyValue $objective -Force
        $e | Add-Member -NotePropertyName enabled -NotePropertyValue $wantedEnabled -Force
        $e | Add-Member -NotePropertyName agent -NotePropertyValue 'investor' -Force
        # "from" is what lets the uninstaller find a routine it can no longer ask
        # the app to remove: once modules\invest is gone, its sync cannot run.
        $e | Add-Member -NotePropertyName from -NotePropertyValue 'invest' -Force
        $out += $e
    }
    if (-not $found) {
        $out += [pscustomobject]@{
            name             = 'trading check'
            every_minutes    = $minutes
            objective        = $objective
            model            = ''
            enabled          = $wantedEnabled
            offload          = $false
            matrix           = $true
            category         = 'Money'
            agent            = 'investor'
            task             = ''
            precheck         = ''
            profile          = ''
            cooldown_minutes = 10
            trigger          = $null
            from             = 'invest'
        }
        $changed = $true
    }
    if (-not $changed) { return $false }

    $comment = ''
    try { $comment = [string]$doc._comment } catch { }
    if (-not $comment) {
        $comment = 'Runs started automatically on a timer. every_minutes is checked on the 10-second sampler tick. Unattended runs have no one to approve an ask tool: notify is allow, mail_send and calendar_add are ask and only fire when Yolo is on.'
    }
    $newDoc = [pscustomobject]@{ _comment = $comment; schedules = [object[]]$out }
    try {
        $dir = Split-Path -Parent $path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [System.IO.File]::WriteAllText($path, ($newDoc | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
        return $true
    } catch { return $false }
}

function Get-InvestState {
    param($S)

    # The routine and the bot are the app's own. Reconciling here as well as at
    # boot means a direct settings edit (or a hand-restored schedules.json)
    # converges on the next page load without a restart. Sync is a no-op when the
    # entry already matches.
    try { [void](Sync-InvestSetup $S) } catch { }

    $cfg = Get-InvestConfig $S
    $out = [pscustomobject]@{
        ok         = $true
        enabled    = [bool]$cfg.enabled
        configured = [bool]($cfg.apiKey -and $cfg.apiSecret)
        mode       = $cfg.environment
        killSwitch = [bool]$cfg.killSwitch
        account    = $null
        positions  = @()
        orders     = @()
        book       = $null
        risk       = $null
        review     = $null
        history    = @()
        recent     = @()
        error      = ''
    }
    if (-not $cfg.enabled) { $out.error = 'Trading is switched off in Settings > Trading' }
    if ($out.configured) {
        try { $out.account = Get-InvestAccount $S } catch { $out.error = $_.Exception.Message }
        if ($out.account) {
            try { $out.positions = [object[]]@(Get-InvestPositions $S) } catch { }
            try { $out.orders = [object[]]@(Get-InvestOpenOrders $S) } catch { }
        }
    }
    try { $out.book = Get-InvestBook $S } catch { }
    try { $out.risk = Get-InvestRisk -S $S -Account $out.account -SkipAccount:$($null -eq $out.account) } catch { }
    try { $out.review = Get-InvestReview -S $S -Account $out.account -Positions $out.positions -SkipAccount:$($null -eq $out.account) } catch { }
    if ($out.review) { try { Save-InvestSnapshot -S $S -Review $out.review } catch { } }
    try { $out.history = [object[]]@(Get-InvestHistory 200) } catch { }
    try { $out.recent = [object[]]@(Get-InvestRecentOrders 25) } catch { }
    return $out
}

function Get-InvestTools {
    return @(
        [pscustomobject]@{
            name        = 'invest_account'
            policy      = 'allow'
            description = 'Read the Trading 212 account summary: currency, total value, cash available, invested, unrealized and realized profit. Read-only. Says plainly when the app is in paper mode or the keys are missing.'
            parameters  = [pscustomobject]@{ type = 'object'; properties = [pscustomobject]@{} }
            handler     = 'Invoke-InvestAccountTool'
        }
        [pscustomobject]@{
            name        = 'invest_positions'
            policy      = 'allow'
            description = 'Read the open positions on the real account and the paper book side by side: ticker, name, quantity, average cost, current price, value and profit/loss. Read-only.'
            parameters  = [pscustomobject]@{ type = 'object'; properties = [pscustomobject]@{} }
            handler     = 'Invoke-InvestPositionsTool'
        }
        [pscustomobject]@{
            name        = 'invest_risk'
            policy      = 'allow'
            description = 'Read the trading guard rails and whether a live order could be sent right now: kill switch, mode, ticker allowlist, daily cap and how much is left, per-order cap, concentration limit, and one line per check. Read-only; use this before suggesting an order.'
            parameters  = [pscustomobject]@{ type = 'object'; properties = [pscustomobject]@{} }
            handler     = 'Invoke-InvestRiskTool'
        }
        [pscustomobject]@{
            name        = 'invest_review'
            policy      = 'allow'
            description = 'Analyse what is held and say whether anything needs doing: total value, cash and how much of the account it is, invested, unrealised and realised profit, each holding as a percentage of the account, and findings - a holding over the concentration limit, a holding with no known price, cash drag, and which limits currently block a live order. Deterministic and read-only; it has no view on whether a share will rise, and it says "nothing to do" when nothing is out of line. Use this for any "look at my investments" request.'
            parameters  = [pscustomobject]@{ type = 'object'; properties = [pscustomobject]@{} }
            handler     = 'Invoke-InvestReviewTool'
        }
        [pscustomobject]@{
            name        = 'invest_find'
            policy      = 'allow'
            description = 'Search the Trading 212 instrument list by ticker, name or ISIN and return up to 15 matches with the exact ticker to use. Read-only; the list is cached for a day.'
            parameters  = [pscustomobject]@{
                type       = 'object'
                properties = [pscustomobject]@{ query = [pscustomobject]@{ type = 'string'; description = 'ticker, company name or ISIN' } }
                required   = @('query')
            }
            handler     = 'Invoke-InvestFindTool'
        }
        [pscustomobject]@{
            name        = 'invest_paper_order'
            policy      = 'ask'
            description = 'Record a paper trade, no money and no network. ticker is the exact Trading 212 ticker; quantity is positive to buy and negative to sell (fractions allowed); price is optional when it is already known. Paper cash, the holding check and the audit row are the same as a live order.'
            parameters  = [pscustomobject]@{
                type       = 'object'
                properties = [pscustomobject]@{
                    ticker   = [pscustomobject]@{ type = 'string'; description = 'exact ticker, e.g. AAPL_US_EQ' }
                    quantity = [pscustomobject]@{ type = 'number'; description = 'positive buys, negative sells' }
                    price    = [pscustomobject]@{ type = 'number'; description = 'optional; omit to use the last known price' }
                    note     = [pscustomobject]@{ type = 'string' }
                }
                required   = @('ticker', 'quantity')
            }
            handler     = 'Invoke-InvestPaperTool'
        }
        [pscustomobject]@{
            name        = 'invest_live_order'
            policy      = 'ask'
            description = 'Send a MARKET order to the real Trading 212 account. Refused unless the kill switch is off, the app is in live mode, the ticker is on the allowlist, and the per-order and daily caps and the concentration limit all pass with a known price. quantity is positive to buy, negative to sell. Never call this on your own initiative: the operator must ask for the trade.'
            parameters  = [pscustomobject]@{
                type       = 'object'
                properties = [pscustomobject]@{
                    ticker   = [pscustomobject]@{ type = 'string'; description = 'exact ticker, e.g. AAPL_US_EQ' }
                    quantity = [pscustomobject]@{ type = 'number'; description = 'positive buys, negative sells' }
                }
                required   = @('ticker', 'quantity')
            }
            handler     = 'Invoke-InvestLiveTool'
        }
    )
}

function Format-InvestAccount {
    param($S)
    $cfg = Get-InvestConfig $S
    # A routine calls this on a timer. "Nothing is configured" must be one short
    # sentence it can act on, not a paragraph of checks it might report as news.
    if (-not $cfg.enabled) { return 'trading is switched off in Settings > Trading - nothing to report' }
    if (-not $cfg.apiKey -or -not $cfg.apiSecret) { return 'Trading 212 has no API key in Settings > Trading - nothing to report' }
    $r = Get-InvestRisk $S
    $lines = @()
    $lines += ('mode: ' + $cfg.environment + '; kill switch ' + $(if ($cfg.killSwitch) { 'ON - live orders blocked' } else { 'off' }))
    if ($r.account) {
        $a = $r.account
        $lines += ('account ' + $a.accountId + ' in ' + $a.currency + ': total ' + $a.totalValue + ', cash ' + $a.available + ', invested ' + $a.invested)
        $lines += ('unrealized ' + $a.unrealized + ', realized ' + $a.realized)
    } else {
        $lines += 'the account could not be read: ' + [string]$r.checks[-1].detail
    }
    $lines += ('today: ' + $r.spentToday + ' spent of ' + $r.dailyCap + ' cap')
    return ($lines -join "`n")
}

function Invoke-InvestAccountTool {
    param($A, $Job, $ArgsObj)
    try { return (Format-InvestAccount (Get-InvestToolState $A)) } catch { return ('trading: ' + $_.Exception.Message) }
}

function Invoke-InvestPositionsTool {
    param($A, $Job, $ArgsObj)

    $S = Get-InvestToolState $A
    $lines = @()
    try {
        $live = @(Get-InvestPositions $S)
        if ($live.Count) {
            $lines += 'real account:'
            foreach ($p in $live) {
                $lines += ('  ' + $p.ticker + ' ' + $p.quantity + ' @ ' + $p.price + ' = ' + $p.value + ' (' + $p.pnl + ', ' + $p.pnlPct + '%)')
            }
        } else {
            $lines += 'real account: no open positions (or the keys are not set)'
        }
    } catch {
        $lines += 'real account: ' + $_.Exception.Message
    }
    try {
        $book = Get-InvestBook $S
        $lines += ('paper book: cash ' + $book.cash + ', invested ' + $book.invested + ', total ' + $book.totalValue + ', realized ' + $book.realized)
        foreach ($p in @($book.positions)) {
            $lines += ('  ' + $p.ticker + ' ' + $p.quantity + ' @ cost ' + $p.averageCost + ', last ' + $p.price + ' = ' + $p.value + ' (' + $p.pnl + ')')
        }
        if (-not @($book.positions).Count) { $lines += '  (no paper positions)' }
    } catch {
        $lines += 'paper book: ' + $_.Exception.Message
    }
    return ($lines -join "`n")
}

function Invoke-InvestRiskTool {
    param($A, $Job, $ArgsObj)

    try {
        $r = Get-InvestRisk (Get-InvestToolState $A)
        $lines = @()
        $lines += ('live orders possible now: ' + $(if ($r.canTrade) { 'yes' } else { 'no' }))
        foreach ($c in @($r.checks)) {
            $lines += ('  ' + $(if ($c.ok) { 'OK  ' } else { 'NO  ' }) + $c.name + ' - ' + $c.detail)
        }
        return ($lines -join "`n")
    } catch {
        return ('trading: ' + $_.Exception.Message)
    }
}

function Invoke-InvestReviewTool {
    param($A, $Job, $ArgsObj)
    try {
        $S = Get-InvestToolState $A
        $r = Get-InvestReview $S
        # A scheduled check calls this with nobody watching. The snapshot is what
        # makes the value-over-time chart real, so record it here and not only on
        # the page - one point per interval, guarded inside Save-InvestSnapshot.
        try { Save-InvestSnapshot -S $S -Review $r } catch { }
        return (Format-InvestReview $S $r)
    } catch { return ('trading: ' + $_.Exception.Message) }
}

function Invoke-InvestFindTool {
    param($A, $Job, $ArgsObj)

    $q = ''
    if ($ArgsObj -and $null -ne $ArgsObj.query) { $q = [string]$ArgsObj.query }
    try {
        $hits = @(Find-InvestInstrument -S (Get-InvestToolState $A) -Query $q -Limit 15)
        if (-not $hits.Count) { return ('no instrument matches "' + $q + '"') }
        return (($hits | ForEach-Object { $_.ticker + '  ' + $_.name + '  [' + $_.type + ', ' + $_.currencyCode + ']' }) -join "`n")
    } catch {
        return ('trading: ' + $_.Exception.Message)
    }
}

function Invoke-InvestPaperTool {
    param($A, $Job, $ArgsObj)

    try {
        $qty = 0.0
        $price = 0.0
        if ($ArgsObj -and $null -ne $ArgsObj.quantity) { $qty = ConvertTo-InvestNumber $ArgsObj.quantity }
        if ($ArgsObj -and $null -ne $ArgsObj.price) { $price = ConvertTo-InvestNumber $ArgsObj.price }
        $note = ''
        if ($ArgsObj -and $ArgsObj.note) { $note = [string]$ArgsObj.note }
        $r = Send-InvestPaperOrder -S (Get-InvestToolState $A) -Ticker ([string]$ArgsObj.ticker) -Quantity $qty -Price $price -Note $note
        return ('paper ' + $r.side + ' ' + $r.quantity + ' ' + $r.ticker + ' @ ' + $r.price + ' = ' + $r.value + ' (cash is now ' + (Get-InvestPaperCash (Get-InvestToolState $A)).cash + ')')
    } catch {
        return ('trading: ' + $_.Exception.Message)
    }
}

function Invoke-InvestLiveTool {
    param($A, $Job, $ArgsObj)

    try {
        $qty = 0.0
        if ($ArgsObj -and $null -ne $ArgsObj.quantity) { $qty = ConvertTo-InvestNumber $ArgsObj.quantity }
        $r = Send-InvestLiveOrder -S (Get-InvestToolState $A) -Ticker ([string]$ArgsObj.ticker) -Quantity $qty
        return ('live ' + $r.side + ' ' + $r.quantity + ' ' + $r.ticker + ' sent, id ' + $r.id)
    } catch {
        return ('trading: ' + $_.Exception.Message)
    }
}

function Invoke-ModuleRoute {
    # /api/modules/invest/*
    param($S, $Ctx, [string]$Path, [string]$Method, $Body = $null)

    if ($Path -notlike '/api/modules/invest/*') { return $false }
    $action = $Path.Substring('/api/modules/invest/'.Length).Trim('/')

    try {
        switch ("$Method $action") {
            'GET state' {
                Send-JsonResponse $Ctx (Get-InvestState $S)
                return $true
            }
            'GET find' {
                $q = ''
                if ($Ctx -and $Ctx.Request -and $Ctx.Request.QueryString -and $Ctx.Request.QueryString['q']) { $q = [string]$Ctx.Request.QueryString['q'] }
                $hits = @(Find-InvestInstrument -S $S -Query $q -Limit 15)
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; items = [object[]]$hits })
                return $true
            }
            'POST paper' {
                $qty = 0.0
                $price = 0.0
                $note = ''
                if ($Body -and $null -ne $Body.quantity) { $qty = ConvertTo-InvestNumber $Body.quantity }
                if ($Body -and $null -ne $Body.price) { $price = ConvertTo-InvestNumber $Body.price }
                if ($Body -and $Body.note) { $note = [string]$Body.note }
                $r = Send-InvestPaperOrder -S $S -Ticker ([string]$Body.ticker) -Quantity $qty -Price $price -Note $note
                Send-JsonResponse $Ctx $r
                return $true
            }
            'POST live' {
                $qty = 0.0
                if ($Body -and $null -ne $Body.quantity) { $qty = ConvertTo-InvestNumber $Body.quantity }
                $r = Send-InvestLiveOrder -S $S -Ticker ([string]$Body.ticker) -Quantity $qty
                Send-JsonResponse $Ctx $r
                return $true
            }
            'POST kill' {
                $value = $true
                if ($Body -and $null -ne $Body.value) { $value = [bool]$Body.value }
                $set = Set-ConfigValues $S @{ 'invest.killSwitch' = $value }
                try { Save-MonitorSettings $S } catch { }
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = [bool]($set.errors.Count -eq 0); killSwitch = $value; errors = [object[]]$set.errors })
                return $true
            }
            'POST paper-reset' {
                if (-not ($Body -and $Body.confirm -eq $true)) { throw 'paper-reset needs confirm: true' }
                $r = Reset-InvestPaper $S
                Send-JsonResponse $Ctx $r
                return $true
            }
        }
    } catch {
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        return $true
    }
    return $false
}

Export-ModuleMember -Function @(
    'Get-InvestState', 'Get-InvestTools', 'Invoke-InvestAccountTool',
    'Invoke-InvestPositionsTool', 'Invoke-InvestRiskTool', 'Invoke-InvestFindTool',
    'Invoke-InvestReviewTool', 'Get-InvestReview', 'Format-InvestReview',
    'Invoke-InvestPaperTool', 'Invoke-InvestLiveTool', 'Invoke-ModuleRoute',
    'Get-InvestConfig', 'Get-InvestRisk', 'Get-InvestBook', 'Get-InvestAccount',
    'Get-InvestPositions', 'Get-InvestOpenOrders', 'Get-InvestInstruments',
    'Find-InvestInstrument', 'Send-InvestPaperOrder', 'Send-InvestLiveOrder',
    'Reset-InvestPaper', 'Initialize-InvestDb', 'Get-InvestDbPath',
    'Get-InvestRecentOrders', 'Save-InvestPrice', 'Get-InvestLastPrice',
    'Save-InvestSnapshot', 'Get-InvestHistory', 'Sync-InvestSetup',
    'Get-InvestRoutineObjective'
)
