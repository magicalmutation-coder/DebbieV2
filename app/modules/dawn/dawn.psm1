# modules\dawn\dawn.psm1
#
# Thin agent tools over Dawn's HTTP API.  The app is the thing that scans,
# exploits and writes the report; these four tools only translate a job's
# request into one call and a short answer back.  Keeping them thin is the
# point: the scope guard, the exploit toggle and the audit rows live in the
# Python app, where every path - page, scan loop, swarm, report - meets them.
#
# The app is a python app (`"runtime": "python"`), so its port is chosen once by
# python-apps.psm1 and written to jobs\apps\dawn.port.  Nothing here guesses a
# port or starts a process: Apps > Dawn owns Install/Start, and a stopped app
# gives an answer that says so.

$script:AppRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent

function Get-DawnPort {
    $path = Join-Path (Join-Path (Join-Path $script:AppRoot 'jobs') 'apps') 'dawn.port'
    if (-not (Test-Path -LiteralPath $path)) { return 0 }
    try { return [int]((Get-Content -LiteralPath $path -Raw).Trim()) } catch { return 0 }
}

function Get-DawnBase {
    $port = Get-DawnPort
    if ($port -le 0) { return '' }
    return ('http://127.0.0.1:' + $port)
}

function Invoke-DawnApi {
    param(
        [string]$Path,
        [string]$Method = 'GET',
        $Body = $null,
        [int]$TimeoutSec = 30
    )

    $base = Get-DawnBase
    if (-not $base) {
        throw 'Dawn is not running (no jobs\apps\dawn.port). Open Apps > Dawn and press Start - press Install first on a new copy.'
    }
    $args = @{ Uri = ($base + $Path); Method = $Method; TimeoutSec = $TimeoutSec; ErrorAction = 'Stop' }
    if ($Body -ne $null) {
        $args.ContentType = 'application/json'
        $args.Body = ($Body | ConvertTo-Json -Depth 10 -Compress)
    }
    try {
        return Invoke-RestMethod @args
    } catch {
        $msg = $_.Exception.Message
        # PowerShell 7 keeps the response body here; the .NET stream is already
        # spent by the time the exception is caught.  Prefer the JSON error so a
        # scope refusal reads as the policy reason, not "403 Forbidden".
        try {
            if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $msg = [string]$_.ErrorDetails.Message }
        } catch { }
        try {
            $stream = $_.Exception.Response.GetResponseStream()
            if ($stream) {
                $reader = New-Object System.IO.StreamReader($stream)
                $text = $reader.ReadToEnd()
                if ($text) { $msg = $text }
            }
        } catch { }
        try {
            $parsed = $msg | ConvertFrom-Json
            if ($parsed -and $parsed.error) { $msg = [string]$parsed.error }
        } catch { }
        throw ('Dawn API: ' + $msg)
    }
}

function ConvertTo-DawnText {
    param($Value)
    if ($Value -eq $null) { return '' }
    return ([string]$Value)
}

function Get-DawnTools {
    # policy 'ask' for anything that changes a target or starts work; the
    # read-only status/report calls are 'allow'.  A run never gets a settings
    # writer: scope and exploitation are the operator's page, not a tool.
    @(
        [pscustomobject]@{
            name        = 'dawn_scan'
            policy      = 'ask'
            description = 'Start a scoped scan in Dawn. The scope policy is checked before anything runs, so an out-of-scope target is refused with the reason. Use for discovery (passive/intrusive) or the full infiltration path. Returns a scan id to poll with dawn_status.'
            parameters  = @{
                type       = 'object'
                properties = @{
                    target       = @{ type = 'string'; description = 'Host, CIDR or comma-separated list. Must pass the operator scope policy.' }
                    mode         = @{ type = 'string'; enum = @('passive', 'intrusive', 'full_infiltration'); description = 'How far to go. Default intrusive (service discovery + safe checks).' }
                    scope_narrow = @{ type = 'string'; description = 'Optional narrower target list for this scan. It can only shrink what the allow list permits.' }
                }
                required   = @('target')
            }
            handler     = 'Invoke-DawnScanTool'
        }
        [pscustomobject]@{
            name        = 'dawn_status'
            policy      = 'allow'
            description = 'What Dawn is doing: the live HUD (model, swarm, successes/failures) or one scan''s progress when a scan id is given. Also reports the effective scope and whether exploitation is on, so a run can read the policy without changing it.'
            parameters  = @{
                type       = 'object'
                properties = @{
                    scan_id = @{ type = 'string'; description = 'Optional scan id from dawn_scan.' }
                }
            }
            handler     = 'Invoke-DawnStatusTool'
        }
        [pscustomobject]@{
            name        = 'dawn_report'
            policy      = 'allow'
            description = 'Read a Dawn report: list the recent scans, or summarise one by id (target, mode, open services, exploit outcomes and sessions). Use it before drawing conclusions; the report is the record.'
            parameters  = @{
                type       = 'object'
                properties = @{
                    scan_id = @{ type = 'string'; description = 'Optional scan id. Omit to list the most recent reports.' }
                    limit   = @{ type = 'integer'; description = 'How many reports/open services to show (default 10).' }
                }
            }
            handler     = 'Invoke-DawnReportTool'
        }
        [pscustomobject]@{
            name        = 'dawn_chat'
            policy      = 'ask'
            description = 'Talk to Dawn in its own words. Dawn can start a scan or a swarm campaign from the conversation, within the same policy, and answers from its live context. Use when the operator asks Dawn a question or wants its judgement.'
            parameters  = @{
                type       = 'object'
                properties = @{
                    message = @{ type = 'string'; description = 'What to ask or tell Dawn.' }
                }
                required   = @('message')
            }
            handler     = 'Invoke-DawnChatTool'
        }
    )
}

function Invoke-DawnScanTool {
    param($A, $Job, $ArgsObj)

    $target = [string]$ArgsObj.target
    if (-not $target) { return 'dawn_scan needs a target.' }
    $mode = [string]$ArgsObj.mode
    if (-not $mode) { $mode = 'intrusive' }

    $body = @{ target = $target; mode = $mode }
    if ($ArgsObj.scope_narrow) { $body.scope_narrow = [string]$ArgsObj.scope_narrow }

    try {
        $resp = Invoke-DawnApi -Path '/api/scan' -Method 'POST' -Body $body -TimeoutSec 45
    } catch {
        return ('Could not start the scan: ' + $_.Exception.Message)
    }
    if ($resp.error) { return ('Dawn refused the scan: ' + [string]$resp.error) }
    return ('Dawn scan ' + [string]$resp.scan_id + ' started (' + $mode + ' on ' + $target + '). ' +
            'Poll with dawn_status {scan_id:"' + [string]$resp.scan_id + '"} or open the Dawn tab.')
}

function Invoke-DawnStatusTool {
    param($A, $Job, $ArgsObj)

    $scanId = [string]$ArgsObj.scan_id
    try {
        if ($scanId) {
            $path = '/api/scan/progress/' + [System.Uri]::EscapeDataString($scanId)
            $p = Invoke-DawnApi -Path $path -TimeoutSec 20
            if ($p.error) { return ('Dawn: ' + [string]$p.error) }
            $lines = @()
            $lines += ('scan ' + [string]$p.scan_id + ': ' + [string]$p.status +
                       ' | target ' + [string]$p.target + ' | mode ' + [string]$p.mode)
            $progress = @($p.progress)
            foreach ($line in @($progress | Select-Object -Last 8)) { $lines += ('  ' + [string]$line) }
            if ($p.report_available) { $lines += ('Report ready: dawn_report {scan_id:"' + $scanId + '"}') }
            return ($lines -join [Environment]::NewLine)
        }

        $h = Invoke-DawnApi -Path '/api/hud' -TimeoutSec 20
        $lines = @()
        $lines += ('Dawn: ' + [string]$h.app + ' | target ' + [string]$h.target +
                   ' | ' + [string]$h.running + ' running campaign(s)')
        $lines += ('successes ' + [string]$h.successes + ' | failures ' + [string]$h.failures +
                   ' | nodes ' + [string]$h.nodes + ' | kudos ' + [string]$h.kudos)
        if ($h.model) { $lines += ('model: ' + [string]$h.model.provider + ' / ' + [string]$h.model.name) }
        if ($h.swarm) { $lines += ('swarm: ' + [string]$h.swarm.active_campaigns + ' active, ' + [string]$h.swarm.bots + ' bot(s)') }
        try {
            $pol = Invoke-DawnApi -Path '/api/settings/policy' -TimeoutSec 15
            $scopeText = $(if ($pol.unrestricted) { 'UNRESTRICTED (deny still applies)' } else { 'allow list' })
            $lines += ('scope: ' + $scopeText + ' | allow ' + (@($pol.allow) -join ', ') +
                       ' | deny ' + (@($pol.deny) -join ', '))
            $lines += ('exploitation: ' + $(if ($pol.exploit_enabled) { 'on (operator enabled)' } else { 'off (operator only)' }))
        } catch { }
        return ($lines -join [Environment]::NewLine)
    } catch {
        return ('Dawn status unavailable: ' + $_.Exception.Message)
    }
}

function Invoke-DawnReportTool {
    param($A, $Job, $ArgsObj)

    $scanId = [string]$ArgsObj.scan_id
    $limit = 10
    try { if ($ArgsObj.limit) { $limit = [Math]::Max(1, [Math]::Min(50, [int]$ArgsObj.limit)) } } catch { }
    try {
        if (-not $scanId) {
            $r = Invoke-DawnApi -Path '/api/reports' -TimeoutSec 20
            $rows = @($r.reports | Select-Object -First $limit)
            if (-not $rows.Count) { return 'Dawn has no reports yet.' }
            $lines = @('Dawn reports (newest first):')
            foreach ($row in $rows) {
                $lines += ('  ' + [string]$row.scan_id + ' | ' + [string]$row.date + ' | ' +
                           [string]$row.mode + ' | ' + [string]$row.status + ' | ' + [string]$row.target)
            }
            return ($lines -join [Environment]::NewLine)
        }

        $rep = Invoke-DawnApi -Path ('/api/report/' + [System.Uri]::EscapeDataString($scanId)) -TimeoutSec 30
        if ($rep.error) { return ('Dawn: ' + [string]$rep.error) }
        $findings = @($rep.findings)
        $open = @($findings | Where-Object { [string]$_.state -eq 'open' })
        $lines = @()
        $lines += ('report ' + $scanId + ' | ' + [string]$rep.status + ' | ' + [string]$rep.mode +
                   ' | target ' + [string]$rep.target)
        $lines += ('services: ' + $open.Count + ' open of ' + $findings.Count + ' finding(s)')
        foreach ($f in @($open | Select-Object -First $limit)) {
            $svc = ([string]$f.service).Trim()
            $prod = (([string]$f.product) + ' ' + ([string]$f.version)).Trim()
            $lines += ('  ' + [string]$f.port + '/' + [string]$f.protocol + ' ' + $svc + ' ' + $prod)
        }
        $exploits = @($rep.exploit_results | Where-Object { $_ -and $_.status })
        if ($exploits.Count) {
            $ok = @($exploits | Where-Object { [string]$_.status -eq 'success' }).Count
            $lines += ('exploit attempts: ' + $exploits.Count + ' (' + $ok + ' successful)')
        }
        $sessions = @($rep.exploit_sessions | Where-Object { $_ })
        if ($sessions.Count) { $lines += ('sessions: ' + $sessions.Count) }
        if ($rep.error) { $lines += ('error: ' + [string]$rep.error) }
        return ($lines -join [Environment]::NewLine)
    } catch {
        return ('Could not read the report: ' + $_.Exception.Message)
    }
}

function Invoke-DawnChatTool {
    param($A, $Job, $ArgsObj)

    $message = [string]$ArgsObj.message
    if (-not $message) { return 'dawn_chat needs a message.' }
    try {
        $r = Invoke-DawnApi -Path '/api/dawn/chat' -Method 'POST' -Body @{ message = $message } -TimeoutSec 240
    } catch {
        return ('Dawn chat failed: ' + $_.Exception.Message)
    }
    if ($r.error) { return ('Dawn: ' + [string]$r.error) }
    $out = ConvertTo-DawnText $r.reply
    if ($r.action) {
        $act = $r.action
        $name = [string]$act.action
        if ($name) { $out += (' [action: ' + $name + ']') }
    }
    if ($r.action_result) {
        $res = $r.action_result
        if ($res.error) { $out += (' [result: ' + [string]$res.error + ']') }
        elseif ($res.scan_id) { $out += (' [scan: ' + [string]$res.scan_id + ']') }
        elseif ($res.campaign_id) { $out += (' [campaign: ' + [string]$res.campaign_id + ']') }
    }
    return $out
}

Export-ModuleMember -Function @(
    'Get-DawnTools',
    'Invoke-DawnScanTool',
    'Invoke-DawnStatusTool',
    'Invoke-DawnReportTool',
    'Invoke-DawnChatTool'
)
