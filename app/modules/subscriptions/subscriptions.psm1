# subscriptions.psm1 - what you want sent to you, and how.
#
# A subscription is not a new scheduler: it is a routine in schedules.json that ends by
# calling notify_user. That means quiet hours, the every_minutes tick, the run list and
# the "from" ownership rules all already apply, and disabling the app disables its
# routines.
#
#   jobs\subscriptions.json  { subscriptions: [ { id, label, prompt, channel,
#                                every_minutes, enabled, app, updated } ] }
#
# channel: whatsapp | email | both. The target is always the primary user, taken from
# the profile (WhatsApp id, email address) - a subscription cannot be pointed at anybody
# else, which is what keeps a digest from becoming a broadcast.
#
# notify_user is policy allow because it only ever writes to the operator, and because
# an unattended routine has nobody to approve an ask.

$script:AppRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$script:HttpModule = Join-Path $script:AppRoot 'http.psm1'
if (Test-Path -LiteralPath $script:HttpModule) {
    Import-Module $script:HttpModule -Force -DisableNameChecking -WarningAction SilentlyContinue
}
$script:SubFile = Join-Path $script:AppRoot 'jobs\subscriptions.json'
$script:Utf8 = New-Object System.Text.UTF8Encoding($false)
$script:Channels = @('whatsapp', 'email', 'both', 'ticker')

# The starter topics the Settings page offers. An app can add its own with "prompt".
$script:Catalogue = @(
    [pscustomobject]@{
        id = 'morning-brief'; label = 'Morning Brief'; app = 'brief'; every_minutes = 1440; channel = 'email'
        prompt = 'Write the morning brief for the primary user: today''s weather (weather_now), the newest reading-list headlines (rss_latest), the appointments today (calendar_list), anything unread that matters (mail_digest) and how the machine is doing (ops_status). Six short bullets, no preamble, most important first.'
    }
    [pscustomobject]@{
        id = 'weather-digest'; label = 'Weather at 7'; app = 'weather'; every_minutes = 1440; channel = 'whatsapp'
        prompt = 'Send the primary user the weather for today: current conditions and the high, low and rain chance for the next three days (weather_now and weather_forecast). Three lines at most.'
    }
    [pscustomobject]@{
        id = 'reading-list'; label = 'What is worth reading'; app = 'rss'; every_minutes = 1440; channel = 'email'
        prompt = 'Pick the five most interesting items from the reading list (rss_latest, limit 30), one line each with the feed and the headline, and say why in a few words. Send that.'
    }
)

function Read-Subscriptions {
    if (-not (Test-Path -LiteralPath $script:SubFile)) { return @() }
    try {
        $doc = Get-Content -LiteralPath $script:SubFile -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($doc -and $doc.subscriptions) { return @($doc.subscriptions) }
    } catch { }
    return @()
}

function Save-Subscriptions {
    param($List)
    try {
        $dir = Split-Path $script:SubFile -Parent
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [System.IO.File]::WriteAllText($script:SubFile, ([pscustomobject]@{
                    _comment = 'What gets sent to the primary user, and how. Managed in Settings > Subscriptions; each entry owns a routine in schedules.json.'
                    subscriptions = [object[]]@($List)
                } | ConvertTo-Json -Depth 6), $script:Utf8)
        return $true
    } catch { return $false }
}

function Get-PrimaryTarget {
    # The operator's own address and WhatsApp id, from the profile. A subscription is
    # only ever aimed here: "send this to me" is the whole feature.
    $out = [pscustomobject]@{ email = ''; whatsapp = ''; name = '' }
    $profile = Join-Path $script:AppRoot 'jobs\profile.json'
    if (-not (Test-Path -LiteralPath $profile)) { return $out }
    try {
        $p = Get-Content -LiteralPath $profile -Raw | ConvertFrom-Json
        $out.name = [string]$p.identity.preferred
        if (-not $out.name) { $out.name = [string]$p.identity.name }
        $accts = @($p.contact.emailAccounts | Where-Object { $_ -and ([string]$_.purpose) -ne 'agent' })
        if ($accts.Count) { $out.email = ([string]$accts[0].address).Trim() }
        if (-not $out.email -and @($p.contact.emails).Count) { $out.email = [string](@($p.contact.emails)[0]) }
        if (@($p.contact.whatsapp).Count) { $out.whatsapp = [string](@($p.contact.whatsapp)[0]) }
    } catch { }
    return $out
}

function Invoke-LocalJson {
    param([string]$Path, [int]$TimeoutSec = 20, $Body = $null)
    $port = 7795
    try {
        $f = Join-Path $script:AppRoot 'jobs\server.port'
        if (Test-Path -LiteralPath $f) { $port = [int]((Get-Content -LiteralPath $f -Raw).Trim()) }
    } catch { }
    try {
        $u = 'http://127.0.0.1:' + $port + $Path
        if ($null -ne $Body) {
            $json = ($Body | ConvertTo-Json -Depth 6 -Compress)
            return (Invoke-WebRequest $u -Method Post -Body $json -ContentType 'application/json' -UseBasicParsing -TimeoutSec $TimeoutSec).Content | ConvertFrom-Json
        }
        return (Invoke-WebRequest $u -UseBasicParsing -TimeoutSec $TimeoutSec).Content | ConvertFrom-Json
    } catch { return $null }
}

function Send-SubscriptionEmail {
    param([string]$To, [string]$Subject, [string]$Text)
    if (-not $To) { return [pscustomobject]@{ ok = $false; error = 'no email address in the profile' } }
    # The agent's own mailbox first (it is the agent writing), then the operator's own
    # account as a fallback, so a digest still arrives if only one is signed in.
    foreach ($account in @('agent', 'me')) {
        $r = Invoke-LocalJson ('/api/modules/graph/send?account=' + $account) 60 @{ to = $To; subject = $Subject; body = $Text }
        if ($r -and $r.ok) { return [pscustomobject]@{ ok = $true; via = ('graph/' + $account); detail = [string]$r.error } }
    }
    return [pscustomobject]@{ ok = $false; error = 'no signed-in mailbox would send it (see /graph)' }
}

function Send-SubscriptionWhatsApp {
    param([string]$To, [string]$Text)
    if (-not $To) { return [pscustomobject]@{ ok = $false; error = 'no WhatsApp number in the profile' } }
    # A profile number ("07700900001") is not a JID. The WhatsApp module already knows
    # how to turn one into "4477...@s.whatsapp.net", so use the same resolver rather
    # than a second guess: it also searches the bridge's own chat list, which is how a
    # number that was typed with spaces still lands.
    try {
        if (-not (Get-Command Resolve-WaChatTarget -ErrorAction SilentlyContinue)) {
            $waPath = Join-Path $script:AppRoot 'modules\whatsapp\whatsapp.psm1'
            if (Test-Path -LiteralPath $waPath) {
                Import-Module $waPath -Force -DisableNameChecking -WarningAction SilentlyContinue
            }
        }
        if (Get-Command Resolve-WaChatTarget -ErrorAction SilentlyContinue) {
            $t = Resolve-WaChatTarget $To
            if (-not $t.ok) { return [pscustomobject]@{ ok = $false; error = ('WhatsApp: ' + [string]$t.error) } }
            $To = [string]$t.jid
        }
    } catch { }
    $port = 8120
    try {
        $s = Get-Content -LiteralPath (Join-Path $script:AppRoot 'ollamamon.settings.json') -Raw | ConvertFrom-Json
        if ($s.config.'wa.port') { $port = [int]$s.config.'wa.port' }
    } catch { }
    try {
        $body = (@{ to = $To; text = $Text } | ConvertTo-Json -Compress)
        $r = Invoke-WebRequest ('http://127.0.0.1:' + $port + '/send') -Method Post -Body $body -ContentType 'application/json' -UseBasicParsing -TimeoutSec 60
        return [pscustomobject]@{ ok = $true; via = 'whatsapp'; detail = [string]$r.StatusCode }
    } catch {
        return [pscustomobject]@{ ok = $false; error = $_.Exception.Message }
    }
}

function Invoke-NotifyUserTool {
    param($A, $Job, $ArgsObj)
    $text = [string]$ArgsObj.text
    if (-not $text.Trim()) { return 'notify_user needs text' }
    $subject = [string]$ArgsObj.subject
    if (-not $subject.Trim()) { $subject = 'From PowerAgent' }
    $channel = ([string]$ArgsObj.channel).Trim().ToLowerInvariant()
    if ($script:Channels -notcontains $channel) { $channel = 'whatsapp' }
    $t = Get-PrimaryTarget
    $lines = @()
    if ($channel -eq 'ticker') {
        # Not a message: one line in the header. It goes through the app-output gate
        # as 'subscriptions', so Settings > App output can mute it like any app.
        $line = (([string]$text) -replace '\s+', ' ').Trim()
        $posted = $null
        try { $posted = Add-MatrixItem $A $line 'info' -App 'subscriptions' } catch { }
        if ($posted) { return 'ticker: line posted to the primary user''s header' }
        return 'ticker: not posted (Settings > App output has the subscriptions ticker off, or the line is a repeat within 15 minutes)'
    }
    if ($channel -eq 'whatsapp' -or $channel -eq 'both') {
        $r = Send-SubscriptionWhatsApp $t.whatsapp $text
        $lines += ($(if ($r.ok) { 'whatsapp sent to ' + $t.whatsapp } else { 'whatsapp failed: ' + $r.error }))
    }
    if ($channel -eq 'email' -or $channel -eq 'both') {
        $r = Send-SubscriptionEmail $t.email $subject $text
        $lines += ($(if ($r.ok) { 'email sent to ' + $t.email } else { 'email failed: ' + $r.error }))
    }
    return ($lines -join '; ')
}

function Get-SubscriptionView {
    $list = @(Read-Subscriptions)
    $out = @()
    foreach ($s in $list) {
        if (-not $s) { continue }
        $out += [pscustomobject]@{
            id = [string]$s.id; label = [string]$s.label; prompt = [string]$s.prompt
            channel = [string]$s.channel; every_minutes = [int]$s.every_minutes
            enabled = [bool]$s.enabled; app = [string]$s.app; updated = [string]$s.updated
        }
    }
    return @($out)
}

function Sync-SubscriptionRoutines {
    # syncFunction: one routine per enabled subscription, rewritten whenever the
    # subscription changes. Idempotent - it only writes when something differs - and it
    # removes the routine of a subscription that is gone.
    param($S)

    $root = ''
    try { $root = [string]$S.Agent.Root } catch { }
    if (-not $root) { return 0 }
    $path = Join-Path $root 'schedules.json'
    if (-not (Test-Path -LiteralPath $path)) { return 0 }

    $doc = $null
    try { $doc = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json } catch { return 0 }
    if (-not $doc) { return 0 }
    $list = @($doc.schedules | Where-Object { $_ })
    $mine = @($list | Where-Object { [string]$_.from -eq 'subscribe' })
    $subs = @(Read-Subscriptions)
    $changed = $false
    $keep = @($list | Where-Object { [string]$_.from -ne 'subscribe' })

    foreach ($s in $subs) {
        if (-not $s -or -not $s.id) { continue }
        $name = 'sub-' + [string]$s.id
        $channel = $(if ($s.channel) { [string]$s.channel } else { 'whatsapp' })
        # 'ticker' is not a message: the routine posts one short line to the header
        # instead of sending anything. Same tool, different instruction, so there is
        # one delivery path (and one place that can be muted).
        $delivery = $(if ($channel -eq 'ticker') {
            "`n`nWhen you have it, post it as ONE line to the header ticker with notify_user using channel ticker: " +
            'no greeting, no markdown, no preamble, at most about twenty words. ' +
            'If there is nothing worth posting, post nothing and stop.'
        } else {
            "`n`nWhen you have it, send it to the primary user with notify_user using channel " + $channel +
            '. Write it to be read on a phone: short lines, no markdown tables, no preamble. Sign it as yourself. ' +
            'If there is nothing worth sending, send nothing and stop.'
        })
        $objective = ([string]$s.prompt).Trim() + $delivery
        $every = [Math]::Max(1, [int]$s.every_minutes)
        $entry = [pscustomobject]@{
            name = $name; every_minutes = $every; objective = $objective
            model = ''; enabled = [bool]$s.enabled; offload = $false; matrix = $false
            category = 'Subscriptions'; agent = ''; task = 'chat'
            precheck = ''; profile = ''; cooldown_minutes = 5; trigger = $null
            from = 'subscribe'
        }
        $keep += $entry
        $changed = $true
    }

    # Only write when the shape really changed: this runs at boot and after every
    # settings save, and rewriting schedules.json every time would churn the file.
    if ($changed) {
        $same = $false
        try {
            $before = ($mine | ForEach-Object { $_.name + '|' + $_.objective + '|' + $_.every_minutes + '|' + $_.enabled }) -join "`n"
            $after = ($keep | Where-Object { [string]$_.from -eq 'subscribe' } | ForEach-Object { $_.name + '|' + $_.objective + '|' + $_.every_minutes + '|' + $_.enabled }) -join "`n"
            $same = ($before -eq $after)
        } catch { }
        if ($same) { return 0 }
        $comment = 'Runs started automatically on a timer.'
        try { if ($doc._comment) { $comment = [string]$doc._comment } } catch { }
        try {
            [System.IO.File]::WriteAllText($path, ([pscustomobject]@{ _comment = $comment; schedules = [object[]]$keep } | ConvertTo-Json -Depth 8), $script:Utf8)
            return 1
        } catch { return 0 }
    }
    if ($mine.Count -and -not $subs.Count) {
        # Every subscription was deleted: drop their routines.
        $comment = 'Runs started automatically on a timer.'
        try { if ($doc._comment) { $comment = [string]$doc._comment } } catch { }
        try {
            [System.IO.File]::WriteAllText($path, ([pscustomobject]@{ _comment = $comment; schedules = [object[]]$keep } | ConvertTo-Json -Depth 8), $script:Utf8)
            return 1
        } catch { return 0 }
    }
    return 0
}

function Get-SubscriptionTools {
    return @(
        [pscustomobject]@{
            name        = 'notify_user'
            policy      = 'allow'
            description = 'Send a message to the primary user - the operator, from the profile - by WhatsApp, email or both. Only ever to them; a subscription digest ends with this. Keep it short and phone-readable. channel ticker posts one line to the header strip instead of sending anything.'
            parameters  = @{
                type       = 'object'
                properties = @{
                    text    = @{ type = 'string'; description = 'The message, plain text' }
                    subject = @{ type = 'string'; description = 'Email subject (ignored for WhatsApp and ticker)' }
                    channel = @{ type = 'string'; description = 'whatsapp | email | both | ticker (default whatsapp). ticker = one line in the header, no message sent.' }
                }
                required   = @('text')
            }
            handler     = 'Invoke-NotifyUserTool'
        }
        [pscustomobject]@{
            name        = 'subscribe_list'
            policy      = 'allow'
            description = 'What is being sent to the primary user, on which channel and how often.'
            parameters  = @{ type = 'object'; properties = @{}; required = @() }
            handler     = 'Invoke-SubscribeListTool'
        }
        [pscustomobject]@{
            name        = 'subscribe_add'
            policy      = 'ask'
            description = 'Subscribe the primary user to something: a prompt (what to produce) and a channel (whatsapp, email, both, or ticker for a header line), sent every N minutes.'
            parameters  = @{
                type       = 'object'
                properties = @{
                    id            = @{ type = 'string'; description = 'Short id, letters and dashes, e.g. morning-brief' }
                    label         = @{ type = 'string'; description = 'What the operator will see it called' }
                    prompt        = @{ type = 'string'; description = 'What to produce each time, in one or two sentences' }
                    channel       = @{ type = 'string'; description = 'whatsapp | email | both | ticker' }
                    every_minutes = @{ type = 'integer'; description = 'How often, 1-10080 (1440 = daily)' }
                }
                required   = @('id', 'prompt')
            }
            handler     = 'Invoke-SubscribeAddTool'
        }
        [pscustomobject]@{
            name        = 'subscribe_remove'
            policy      = 'ask'
            description = 'Remove a subscription by id.'
            parameters  = @{ type = 'object'; properties = @{ id = @{ type = 'string' } }; required = @('id') }
            handler     = 'Invoke-SubscribeRemoveTool'
        }
    )
}

function Invoke-SubscribeListTool {
    param($A, $Job, $ArgsObj)
    $list = @(Get-SubscriptionView)
    if (-not $list.Count) { return 'Nothing is being sent. Add one in Settings > Subscriptions.' }
    $lines = $list | ForEach-Object { '  ' + $_.label + ' (' + $_.id + ') - ' + $_.channel + ', every ' + $_.every_minutes + 'm, ' + $(if ($_.enabled) { 'on' } else { 'off' }) }
    $t = Get-PrimaryTarget
    return ('To ' + $t.name + ' <' + $t.email + '> / ' + $t.whatsapp + "`n" + ($lines -join "`n"))
}

function Invoke-SubscribeAddTool {
    param($A, $Job, $ArgsObj)
    $id = ([string]$ArgsObj.id).Trim().ToLowerInvariant()
    if ($id -notmatch '^[a-z0-9][a-z0-9-]{0,30}$') { return 'subscribe_add: the id must be letters, digits or dashes (max 31)' }
    $prompt = ([string]$ArgsObj.prompt).Trim()
    if (-not $prompt) { return 'subscribe_add needs a prompt' }
    $channel = ([string]$ArgsObj.channel).Trim().ToLowerInvariant()
    if ($script:Channels -notcontains $channel) { $channel = 'whatsapp' }
    $every = 1440
    try { if ($ArgsObj.every_minutes) { $every = [Math]::Max(1, [Math]::Min(10080, [int]$ArgsObj.every_minutes)) } } catch { }
    $label = ([string]$ArgsObj.label).Trim()
    if (-not $label) { $label = $id }
    $list = @(Read-Subscriptions | Where-Object { $_ -and [string]$_.id -ne $id })
    $list += [pscustomobject]@{ id = $id; label = $label; prompt = $prompt; channel = $channel; every_minutes = $every; enabled = $true; app = ''; updated = (Get-Date).ToString('s') }
    if (-not (Save-Subscriptions $list)) { return 'could not write jobs\subscriptions.json' }
    return ('subscribed ' + $label + ' by ' + $channel + ' every ' + $every + ' minutes')
}

function Invoke-SubscribeRemoveTool {
    param($A, $Job, $ArgsObj)
    $id = ([string]$ArgsObj.id).Trim().ToLowerInvariant()
    $list = @(Read-Subscriptions)
    $keep = @($list | Where-Object { [string]$_.id -ne $id })
    if ($keep.Count -eq $list.Count) { return ('no subscription called ' + $id) }
    if (-not (Save-Subscriptions $keep)) { return 'could not write jobs\subscriptions.json' }
    return ('removed ' + $id)
}

function Invoke-ModuleRoute {
    param($S, $Ctx, [string]$Path, [string]$Method, $Body = $null)

    if ($Path -notlike '/api/modules/subscriptions/*') { return $false }
    $action = $Path.Substring('/api/modules/subscriptions/'.Length).Trim('/')

    switch ("$Method $action") {
        'GET state' {
            $t = Get-PrimaryTarget
            Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok = $true; subscriptions = [object[]](Get-SubscriptionView)
                    catalogue = [object[]]$script:Catalogue
                    target = $t
                })
            return $true
        }
        'POST save' {
            if (-not $Body -or -not $Body.id) { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'id and prompt are required' }) 400; return $true }
            $id = ([string]$Body.id).Trim().ToLowerInvariant()
            if ($id -notmatch '^[a-z0-9][a-z0-9-]{0,30}$') { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'id: letters, digits or dashes' }) 400; return $true }
            $prompt = ([string]$Body.prompt).Trim()
            if (-not $prompt) { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'prompt is required' }) 400; return $true }
            $channel = ([string]$Body.channel).Trim().ToLowerInvariant()
            if ($script:Channels -notcontains $channel) { $channel = 'whatsapp' }
            $every = 1440
            try { if ($Body.every_minutes) { $every = [Math]::Max(1, [Math]::Min(10080, [int]$Body.every_minutes)) } } catch { }
            $enabled = $true
            if ($null -ne $Body.enabled) { $enabled = [bool]$Body.enabled }
            $label = ([string]$Body.label).Trim(); if (-not $label) { $label = $id }
            $list = @(Read-Subscriptions | Where-Object { $_ -and [string]$_.id -ne $id })
            $list += [pscustomobject]@{ id = $id; label = $label; prompt = $prompt; channel = $channel; every_minutes = $every; enabled = $enabled; app = [string]$Body.app; updated = (Get-Date).ToString('s') }
            if (-not (Save-Subscriptions $list)) { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'could not write subscriptions.json' }) 500; return $true }
            try { [void](Sync-SubscriptionRoutines $S) } catch { }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; subscriptions = [object[]](Get-SubscriptionView) })
            return $true
        }
        'POST remove' {
            $id = ''
            if ($Body) { $id = ([string]$Body.id).Trim().ToLowerInvariant() }
            Save-Subscriptions @(Read-Subscriptions | Where-Object { [string]$_.id -ne $id }) | Out-Null
            try { [void](Sync-SubscriptionRoutines $S) } catch { }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; subscriptions = [object[]](Get-SubscriptionView) })
            return $true
        }
        'POST test' {
            # Sends a real message, deliberately: a subscription that silently cannot
            # deliver is worse than none, and this is the button that proves the channel.
            $channel = 'whatsapp'
            if ($Body -and $Body.channel) { $channel = [string]$Body.channel }
            $r = Invoke-NotifyUserTool $S $null ([pscustomobject]@{ text = 'Test from PowerAgent: if you can read this, subscriptions can reach you here.'; subject = 'PowerAgent test'; channel = $channel })
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = ($r -notmatch 'failed'); result = $r })
            return $true
        }
        default {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = ('no such subscriptions action: ' + $action) }) 404
            return $true
        }
    }
}

Export-ModuleMember -Function @(
    'Get-SubscriptionTools', 'Invoke-ModuleRoute', 'Sync-SubscriptionRoutines', 'Get-SubscriptionView',
    'Read-Subscriptions', 'Save-Subscriptions', 'Invoke-NotifyUserTool', 'Get-PrimaryTarget'
)
