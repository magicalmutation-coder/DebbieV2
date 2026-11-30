# modules\agentmail\agentmail.psm1 - the agent's own email, IMAP/SMTP.
#
# A second mailbox the agent sends and reads from, so it can hold conversations
# without using the operator's address. The provider is any host with IMAP and
# SMTP: Gmail with an app password, Fastmail, a hosting company's mail server.
#
# Settings live in the "Agent comms" section of the config schema (agentcomms.*).
# The password is type 'secret', so it is DPAPI-protected by the settings reader
# and never exported. The address goes into the system prompt via the profile's
# emailAccounts list (purpose: agent).
#
# The bridge is Python: the venv is the same one the WhatsApp bridge uses, so
# imaplib and smtplib (both stdlib) work with no extra install. The bridge is
# called per action, one short-lived process per check or send.

$script:AppRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
# A module is its own scope: http.psm1 has to be imported here or Send-JsonResponse
# is not found the moment a route answers (which looks like a 404 to the caller).
$script:HttpModule = Join-Path $script:AppRoot 'http.psm1'
if (Test-Path -LiteralPath $script:HttpModule) {
    Import-Module $script:HttpModule -Force -DisableNameChecking -WarningAction SilentlyContinue
}
$script:BridgePy = Join-Path $PSScriptRoot 'agentmail-bridge.py'
$script:PythonExe = ''
# The conversational-contact store lives beside this file so both the IMAP bridge
# and the M365 path (through the graph module) read the same list.
if (-not $script:AppRoot) { $script:AppRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent }
$script:ContactsFile = Join-Path $script:AppRoot 'jobs\email-contacts.json'
$script:Utf8 = New-Object System.Text.UTF8Encoding($false)

function Read-EmailContacts {
    if (-not (Test-Path -LiteralPath $script:ContactsFile)) { return @() }
    try {
        $doc = Get-Content -LiteralPath $script:ContactsFile -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($doc -and $doc.contacts) { return @($doc.contacts) }
    } catch { }
    return @()
}

function Save-EmailContacts {
    param($Contacts)
    $dir = Split-Path $script:ContactsFile -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $doc = [pscustomobject]@{
        _comment = 'Email conversations: who the agent may answer, and how. The primary user comes from the profile and is always conversational.'
        contacts = [object[]]@($Contacts | Sort-Object -Property address)
    }
    [System.IO.File]::WriteAllText($script:ContactsFile, ($doc | ConvertTo-Json -Depth 6), $script:Utf8)
}

function Get-EmailContactMode {
    param([string]$Address)
    $a = ([string]$Address).Trim().ToLowerInvariant()
    if (-not $a) { return 'off' }
    # The primary user's own addresses come from the profile and are always
    # conversational - that is a property of being the person the agent works for,
    # not a tag someone can accidentally set to off. Checked first, so the list
    # cannot contradict the profile (the page already forces it to 'always').
    foreach ($p in @(Get-PrimaryUserEmails)) {
        if (([string]$p.address).Trim().ToLowerInvariant() -eq $a) { return 'always' }
    }
    foreach ($c in @(Read-EmailContacts)) {
        if (([string]$c.address).Trim().ToLowerInvariant() -eq $a) { return ([string]$c.mode) }
    }
    return 'off'
}

function Set-EmailContactMode {
    param([string]$Address, [string]$Mode, [string]$Name = '', [string]$Notes = '')
    $a = ([string]$Address).Trim()
    if (-not $a) { throw 'an address is required' }
    $m = ([string]$Mode).Trim().ToLowerInvariant()
    if ($m -notin @('always', 'mention', 'off')) { throw 'mode must be always, mention or off' }
    $list = @(Read-EmailContacts)
    $entry = @($list | Where-Object { ([string]$_.address).Trim().ToLowerInvariant() -eq $a.ToLowerInvariant() })[0]
    if (-not $entry) { $entry = [pscustomobject]@{ address = $a; mode = ''; name = ''; notes = ''; updated = '' } }
    $entry.mode = $m
    if ($Name) { $entry.name = $Name }
    if ($Notes) { $entry.notes = $Notes }
    $entry.updated = (Get-Date).ToString('s')
    $out = @($list | Where-Object { ([string]$_.address).Trim().ToLowerInvariant() -ne $a.ToLowerInvariant() })
    $out += $entry
    Save-EmailContacts $out
    return $m
}

function Get-PrimaryUserEmails {
    # The profile's own addresses, so the agent always knows it can answer its
    # operator without asking. Purpose 'agent' is the agent's own address, not the
    # operator's, so it is excluded.
    $out = @()
    $profile = Join-Path $script:AppRoot 'jobs\profile.json'
    if (-not (Test-Path -LiteralPath $profile)) { return @() }
    try {
        $p = Get-Content -LiteralPath $profile -Raw | ConvertFrom-Json
        foreach ($a in @($p.contact.emailAccounts)) {
            if (-not $a) { continue }
            $purpose = ([string]$a.purpose).Trim().ToLowerInvariant()
            $addr = ([string]$a.address).Trim()
            if (-not $addr) { continue }
            if ($purpose -eq 'agent') { continue }
            $out += [pscustomobject]@{ address = $addr; name = [string]$a.label; purpose = $purpose }
        }
    } catch { }
    return @($out)
}

function Get-ConversationalContacts {
    # Everyone the agent may answer, with the primary user first and marked so.
    $map = @{}
    foreach ($c in @(Read-EmailContacts)) {
        $a = ([string]$c.address).Trim()
        if ($a) { $map[$a.ToLowerInvariant()] = [pscustomobject]@{ address = $a; mode = [string]$c.mode; name = [string]$c.name; notes = [string]$c.notes; primary = $false } }
    }
    foreach ($p in @(Get-PrimaryUserEmails)) {
        $k = $p.address.ToLowerInvariant()
        if ($map.ContainsKey($k)) { $map[$k].primary = $true; $map[$k].mode = 'always' }
        else { $map[$k] = [pscustomobject]@{ address = $p.address; mode = 'always'; name = $p.name; notes = 'primary user (from the profile)'; primary = $true } }
    }
    return @($map.Values | Where-Object { $_.mode -ne 'off' })
}

$script:EmailStateFile = Join-Path $script:AppRoot 'jobs\email-state.json'
$script:EmailMaxPerDay = 20

function Get-EmailMaxPerDay {
    # A config value, because "20 a day" is a guess about someone else's life.
    try {
        $v = Get-ConfigValue $S 'agentcomms.maxRepliesPerDay'
        if ($null -ne $v -and [string]$v -ne '') { return [Math]::Max(1, [Math]::Min(200, [int]$v)) }
    } catch { }
    return $script:EmailMaxPerDay
}

function Get-EmailMaxAgeHours {
    # Only answer recent mail. Without this the first run after switching the poll
    # on would "reply" to every message in the mailbox - months of Microsoft
    # notices and old tests - because an untouched inbox is all new to the state
    # file. 24 hours by default; 0 means no limit.
    try {
        $v = Get-ConfigValue $S 'agentcomms.maxAgeHours'
        if ($null -ne $v -and [string]$v -ne '') { return [Math]::Max(0, [int]$v) }
    } catch { }
    return 24
}

function Test-EmailRecent {
    param([string]$When, [int]$MaxAgeHours)
    if ($MaxAgeHours -le 0) { return $true }
    if (-not $When) { return $false }
    try {
        $t = [datetime]::Parse($When, [System.Globalization.CultureInfo]::InvariantCulture)
        return ((Get-Date) - $t).TotalHours -le $MaxAgeHours
    } catch { return $true }
}

function Read-EmailState {
    $base = [pscustomobject]@{ handled = [pscustomobject]@{}; notified = [pscustomobject]@{}; day = ''; sent = 0 }
    if (-not (Test-Path -LiteralPath $script:EmailStateFile)) { return $base }
    try {
        $doc = Get-Content -LiteralPath $script:EmailStateFile -Raw -ErrorAction Stop | ConvertFrom-Json
        if (-not $doc) { return $base }
        $today = (Get-Date).ToString('yyyy-MM-dd')
        $sent = 0
        if ([string]$doc.day -eq $today) { $sent = [int]$doc.sent }
        $handled = [pscustomobject]@{}
        if ($doc.handled) { $handled = $doc.handled }
        $notified = [pscustomobject]@{}
        if ($doc.notified) { $notified = $doc.notified }
        return [pscustomobject]@{ handled = $handled; notified = $notified; day = $today; sent = $sent }
    } catch { return $base }
}

function Save-EmailState {
    param($State)
    $dir = Split-Path $script:EmailStateFile -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $doc = [pscustomobject]@{ handled = $State.handled; notified = $State.notified; day = $State.day; sent = [int]$State.sent }
    [System.IO.File]::WriteAllText($script:EmailStateFile, ($doc | ConvertTo-Json -Depth 5), $script:Utf8)
}

function Get-AgentMailProvider {
    # Settings say imap or m365. An unconfigured provider means "use whatever is
    # actually signed in": choosing imap without a host would silently fail even
    # though the agent's Microsoft account is connected.
    $cfg = Get-AgentMailConfig $S $null
    $p = ([string]$cfg.provider).Trim().ToLowerInvariant()
    $imapReady = [bool]([string]$cfg.imap_host -and [string]$cfg.imap_user -and [string]$cfg.imap_pass)
    if ($p -eq 'imap' -and $imapReady) { return 'imap' }
    if ($p -eq 'm365') { return 'm365' }
    if ($p -eq 'imap' -and -not $imapReady) {
        # Fall through: an M365 sign-in is the only thing that can work.
    }
    try {
        $st = Invoke-LocalJson '/api/modules/graph/status?account=agent' 10
        if ($st -and $st.signedIn) { return 'm365' }
    } catch { }
    return 'imap'
}

function Invoke-LocalJson {
    param([string]$Path, [int]$TimeoutSec = 10)
    $port = 0
    try {
        $f = Join-Path $script:AppRoot 'jobs\server.port'
        if (Test-Path -LiteralPath $f) { $port = [int]((Get-Content -LiteralPath $f -Raw).Trim()) }
    } catch { }
    if (-not $port) {
        try {
            $j = Get-Content -LiteralPath (Join-Path $script:AppRoot 'jobs\server.json') -Raw | ConvertFrom-Json
            $port = [int]$j.port
        } catch { }
    }
    if (-not $port) { return $null }
    try { return (Invoke-WebRequest ('http://127.0.0.1:' + $port + $Path) -UseBasicParsing -TimeoutSec $TimeoutSec).Content | ConvertFrom-Json } catch { return $null }
}

function Invoke-LocalPost {
    param([string]$Path, $Body, [int]$TimeoutSec = 30)
    $port = 0
    try {
        $f = Join-Path $script:AppRoot 'jobs\server.port'
        if (Test-Path -LiteralPath $f) { $port = [int]((Get-Content -LiteralPath $f -Raw).Trim()) }
    } catch { }
    if (-not $port) { return $null }
    try {
        $json = ($Body | ConvertTo-Json -Depth 6 -Compress)
        return (Invoke-WebRequest ('http://127.0.0.1:' + $port + $Path) -Method Post -Body $json -ContentType 'application/json' -UseBasicParsing -TimeoutSec $TimeoutSec).Content | ConvertFrom-Json
    } catch { return $null }
}

function Get-AgentMailRecent {
    # Every recent message in the inbox and in junk, with no opinion about the
    # sender. The inbox filter and the stranger watcher both read from here, so the
    # two folder scans happen once and cannot drift apart.
    param([int]$Limit = 20, [int]$MaxAgeHours = -1)
    $provider = Get-AgentMailProvider
    if ($MaxAgeHours -lt 0) { $MaxAgeHours = Get-EmailMaxAgeHours }
    $out = @()
    if ($provider -eq 'm365') {
        # Inbox *and* junk. Outlook files mail from a new sender into Junk Email by
        # default, so watching only the inbox means a real message from a contact
        # sits unanswered in junk and the poll reports "nothing waiting" - which is
        # exactly what happened to the first test message.
        foreach ($folder in @('inbox', 'junkemail')) {
            $r = Invoke-LocalJson ('/api/modules/graph/messages?top=' + [Math]::Max(5, [Math]::Min(50, $Limit)) + '&account=agent&folder=' + $folder) 30
            if (-not $r -or -not $r.ok) { continue }
            foreach ($m in @($r.messages)) {
                $id = [string]$m.id
                $from = [string]$m.fromAddress
                if (-not $id -or -not $from) { continue }
                if (-not (Test-EmailRecent ([string]$m.when) $MaxAgeHours)) { continue }
                $out += [pscustomobject]@{
                    id = $id; from = $from; subject = [string]$m.subject; when = [string]$m.when
                    preview = [string]$m.preview; provider = 'm365'; folder = $folder
                }
            }
        }
    } else {
        $r = Invoke-AgentMailBridge $S $null 'check' @{} ([Math]::Max(5, [Math]::Min(50, $Limit)))
        if (-not $r.ok) { return @() }
        foreach ($m in @($r.messages)) {
            $from = ([string]$m.from)
            # "Name <a@b>" -> "a@b"
            $addr = ''
            $mm = [regex]::Match($from, '<([^>]+)>')
            if ($mm.Success) { $addr = $mm.Groups[1].Value } else { $addr = $from }
            $addr = $addr.Trim().ToLowerInvariant()
            if (-not $addr) { continue }
            if (-not (Test-EmailRecent ([string]$m.date) $MaxAgeHours)) { continue }
            $subject = [string]$m.subject
            $out += [pscustomobject]@{
                id = ($addr + '|' + [string]$m.date + '|' + $subject); from = $addr; subject = $subject
                when = [string]$m.date; preview = [string]$m.snippet; provider = 'imap'; folder = 'inbox'
            }
        }
    }
    return @($out)
}

function Send-StrangerNotices {
    # One ticker line per stranger, once. Split out of the route so the whole
    # announce-and-remember loop can be exercised with a synthetic list instead of
    # waiting for a real stranger to write in.
    param($Strangers)
    $list = @($Strangers | Where-Object { $_ -and $_.id })
    if (-not $list.Count) { return @() }
    $state = Read-EmailState
    $sent = @()
    foreach ($s in $list) {
        # Idempotent: a second caller (or a second tick) must not announce the same
        # message twice, even if it skipped Get-AgentMailStrangers.
        if ($state.notified.PSObject.Properties[[string]$s.id]) { continue }
        $line = 'Mail for the agent from ' + $s.from + ': ' + $s.subject
        $posted = Invoke-LocalPost '/api/agent/matrix' @{ text = $line; level = 'info'; app = 'agentmail' } 10
        if ($posted) {
            $state.notified | Add-Member -NotePropertyName $s.id -NotePropertyValue ((Get-Date).ToString('s')) -Force
            $sent += $s
        }
    }
    if ($sent.Count) { Save-EmailState $state }
    return @($sent)
}

function Get-AgentMailInbox {
    # New, unhandled messages from a conversational contact, newest first.
    param([int]$Limit = 10)
    $state = Read-EmailState
    $out = @()
    foreach ($m in @(Get-AgentMailRecent -Limit ([Math]::Max(10, $Limit * 2)))) {
        if ($state.handled.PSObject.Properties[$m.id]) { continue }
        $mode = Get-EmailContactMode $m.from
        if ($mode -eq 'off') { continue }
        if ($mode -eq 'mention' -and -not (Test-AgentNamed $m.subject $m.preview)) { continue }
        $out += [pscustomobject]@{
            id = $m.id; from = $m.from; subject = $m.subject; when = $m.when
            preview = $m.preview; mode = $mode; provider = $m.provider; folder = $m.folder
        }
    }
    return @($out | Select-Object -First ([Math]::Max(1, $Limit)))
}

function Get-AgentMailStrangers {
    # Mail the agent is NOT allowed to answer (mode off) and has not been told
    # about yet. Nothing replies to these - they are surfaced instead, because a
    # message that vanishes without anyone knowing is worse than a message that
    # waits for a tag. -Recent takes a list (the test path) instead of reading the
    # mailbox, so the filter can be proved without waiting for a real stranger.
    param([int]$Limit = 20, $Recent = $null)
    $state = Read-EmailState
    $source = $(if ($null -ne $Recent) { @($Recent) } else { @(Get-AgentMailRecent -Limit ([Math]::Max(20, $Limit * 2))) })
    $self = ''
    try { $self = ([string](Get-AgentMailConfig $S $null).address).Trim().ToLowerInvariant() } catch { }
    $out = @()
    foreach ($m in $source) {
        if (-not $m -or -not $m.id) { continue }
        # The agent's own address is not a stranger: a copy of something it sent is
        # not news, and announcing it would be a loop.
        if ($self -and ([string]$m.from).Trim().ToLowerInvariant() -eq $self) { continue }
        if ($state.notified.PSObject.Properties[$m.id]) { continue }
        if ((Get-EmailContactMode $m.from) -ne 'off') { continue }
        $out += $m
    }
    return @($out | Select-Object -First ([Math]::Max(1, $Limit)))
}

function Test-AgentNamed {
    # "mention" means the agent is named in the subject or the opening of the body.
    param([string]$Subject, [string]$Body)
    $name = ''
    try {
        $cfg = Get-AgentMailConfig $S $null
        $name = [string]$cfg.displayName
    } catch { }
    if (-not $name) {
        try { $name = [string](Get-ConfigValue $S 'agent.name') } catch { }
    }
    if (-not $name) { $name = 'debbie' }
    $hay = ($Subject + ' ' + $Body).ToLowerInvariant()
    return ($hay.Contains($name.ToLowerInvariant()))
}

function Invoke-AgentMailInboxTool {
    param($A, $Job, $ArgsObj)
    $limit = 10
    try { if ($ArgsObj.limit) { $limit = [Math]::Max(1, [Math]::Min(20, [int]$ArgsObj.limit)) } } catch { }
    $list = @(Get-AgentMailInbox -Limit $limit)
    if (-not $list.Count) { return 'nothing new from a conversational contact' }
    $lines = @('New email from conversational contacts (reply with agentmail_reply):')
    foreach ($m in $list) {
        $lines += ('  [' + $m.mode + '] ' + $m.from + ' - "' + $m.subject + '" (' + $m.when + ')')
        $lines += ('    id: ' + $m.id)
        if ($m.preview) { $lines += ('    ' + ([string]$m.preview -replace '\s+', ' ').Trim().Substring(0, [Math]::Min(200, ([string]$m.preview -replace '\s+', ' ').Trim().Length))) }
    }
    return ($lines -join "`n")
}

function Invoke-AgentMailReplyTool {
    param($A, $Job, $ArgsObj)
    $to = ([string]$ArgsObj.to).Trim().ToLowerInvariant()
    $subject = [string]$ArgsObj.subject
    $body = [string]$ArgsObj.body
    $id = [string]$ArgsObj.message_id
    if (-not $to -or -not $subject.Trim() -or -not $body.Trim()) { return 'agentmail_reply needs to, subject and body' }
    $mode = Get-EmailContactMode $to
    if ($mode -eq 'off') { return ('agentmail_reply refused: ' + $to + ' is not a conversational contact (mode off). Add it with agentmail_contact_set if it should be.') }
    $state = Read-EmailState
    # One answer per message. A model that repeats the same message_id (easy with
    # three "at most three" slots and one waiting message) used to send the same
    # reply again for each repeat - three identical emails, three ticks off the cap.
    if ($id -and $state.handled.PSObject.Properties[$id]) {
        return ('agentmail_reply refused: that message has already been answered. Call agentmail_inbox to see what is still waiting.')
    }
    $cap = Get-EmailMaxPerDay
    if ([int]$state.sent -ge $cap) {
        return ('agentmail_reply refused: the daily cap of ' + $cap + ' replies is reached. The operator can raise it in Settings > Agent comms, or wait for tomorrow.')
    }
    $provider = Get-AgentMailProvider
    if ($provider -eq 'm365') {
        $r = Invoke-LocalPost ('/api/modules/graph/send?account=agent') @{ to = $to; subject = $subject; body = $body } 60
        if (-not $r -or -not $r.ok) { return ('agentmail_reply: ' + $(if ($r) { $r.error } else { 'the graph send route did not answer' })) }
    } else {
        $r = Invoke-AgentMailBridge $S $null 'send' @{ to = $to; subject = $subject; body = $body }
        if (-not $r.ok) { return ('agentmail_reply: ' + $r.error) }
    }
    if ($id) {
        $state.handled | Add-Member -NotePropertyName $id -NotePropertyValue ((Get-Date).ToString('s')) -Force
    }
    $state.sent = [int]$state.sent + 1
    $state.day = (Get-Date).ToString('yyyy-MM-dd')
    Save-EmailState $state
    return ('replied to ' + $to + ' as the agent (' + $state.sent + '/' + $cap + ' today)')
}

function Get-AgentMailPollTools {
    return @(
        [pscustomobject]@{
            name        = 'agentmail_inbox'
            policy      = 'allow'
            description = 'New email waiting for the agent: messages from conversational contacts (Settings > Agent comms / the profile) that have not been answered yet. Each line has the id to pass to agentmail_reply.'
            parameters  = @{
                type = 'object'
                properties = @{ limit = @{ type = 'integer'; description = 'How many, 1-20 (default 10)' } }
                required = @()
            }
            handler     = 'Invoke-AgentMailInboxTool'
        }
        [pscustomobject]@{
            name        = 'agentmail_reply'
            policy      = 'allow'
            description = 'Reply by email as the agent to a conversational contact. Refused for an address with mode off, and capped at 20 replies a day. This is the auto-reply path: the routine uses it, and it marks the message handled.'
            parameters  = @{
                type = 'object'
                properties = @{
                    to         = @{ type = 'string'; description = 'The address it came from' }
                    subject    = @{ type = 'string'; description = 'Usually "Re: the original subject"' }
                    body       = @{ type = 'string'; description = 'Plain text' }
                    message_id = @{ type = 'string'; description = 'The id from agentmail_inbox, so it is not answered twice' }
                }
                required = @('to', 'subject', 'body')
            }
            handler     = 'Invoke-AgentMailReplyTool'
        }
    )
}

function Get-AgentMailPython {
    # The WhatsApp bridge's venv has the stdlib we need; fall back to the system python.
    $candidates = @(
        (Join-Path $script:AppRoot 'bridges\whatsapp\.venv\Scripts\python.exe'),
        (Join-Path $script:AppRoot 'vendor\python\python.exe')
    )
    foreach ($c in $candidates) { if (Test-Path -LiteralPath $c) { return $c } }
    $cmd = Get-Command python -ErrorAction SilentlyContinue
    return $(if ($cmd) { $cmd.Source } else { 'python' })
}

function Get-AgentMailConfig {
    # Collect the agentcomms.* settings into a hashtable the bridge reads.
    param($S, $A)
    $cfg = @{}
    foreach ($k in @('address', 'displayName', 'provider', 'imap_host', 'imap_port', 'imap_user', 'imap_pass', 'smtp_host', 'smtp_port', 'smtp_user', 'smtp_pass')) {
        $key = 'agentcomms.' + $k
        $v = ''
        try {
            if ($S -and $S.Config -and $S.Config.Contains($key)) { $v = [string]$S.Config[$key] }
            elseif ($A -and $A.Settings -and $A.Settings.Config -and $A.Settings.Config.Contains($key)) { $v = [string]$A.Settings.Config[$key] }
        } catch { }
        $cfg[$k] = $v
    }
    return $cfg
}

function Invoke-AgentMailBridge {
    # One bridge process per action. Returns the parsed JSON, or a sentence.
    param($S, $A, [string]$Command, [hashtable]$Payload = @{}, [int]$Limit = 10)

    $python = Get-AgentMailPython
    if (-not $python -or -not (Test-Path -LiteralPath $python)) { throw 'python is not available on this machine' }

    $cfg = Get-AgentMailConfig $S $A
    $env:AGENTMAIL_CFG = ($cfg | ConvertTo-Json -Compress -Depth 4)
    $env:AGENTMAIL_LIMIT = [string]$Limit

    if ($Command -eq 'send') {
        $payload.display_name = $cfg.displayName
        $env:AGENTMAIL_PAYLOAD = ($Payload | ConvertTo-Json -Compress -Depth 6)
    }

    $out = & $python $script:BridgePy $Command 2>&1
    $text = ($out | Out-String).Trim()
    try { return ($text | ConvertFrom-Json) } catch { return @{ ok = $false; error = $text } }
}

# ---- tools ------------------------------------------------------------------

function Invoke-AgentMailCheckTool {
    param($A, $Job, $ArgsObj)
    $limit = 10
    try { if ($ArgsObj.limit) { $limit = [Math]::Max(1, [Math]::Min(50, [int]$ArgsObj.limit)) } } catch { }
    $r = Invoke-AgentMailBridge $S $null 'check' @{} $limit
    if (-not $r.ok) { return ('agentmail_check: ' + $r.error) }
    if (-not $r.count) { return 'the agent inbox is empty' }
    $lines = @("agent inbox ($($r.count) newest):")
    foreach ($m in @($r.messages)) {
        $lines += ('  ' + [string]$m.date + '  ' + [string]$m.subject + '  from: ' + [string]$m.from)
    }
    return ($lines -join "`n")
}

function Invoke-AgentMailContactsTool {
    param($A, $Job, $ArgsObj)
    $list = @(Get-ConversationalContacts)
    if (-not $list.Count) { return 'No email conversations are allowed yet. The primary user''s address (from the profile) is always allowed; others are added with agentmail_contact_set.' }
    $lines = @('Email conversations the agent may answer:')
    foreach ($c in $list) {
        $flags = @($c.mode)
        if ($c.primary) { $flags += 'primary user' }
        $lines += ('  ' + $c.address + '  [' + ($flags -join ', ') + ']' + $(if ($c.name) { ' - ' + $c.name } else { '' }))
    }
    return ($lines -join "`n")
}

function Invoke-AgentMailContactSetTool {
    param($A, $Job, $ArgsObj)
    $address = [string]$ArgsObj.address
    $mode = [string]$ArgsObj.mode
    if (-not $address.Trim()) { return 'agentmail_contact_set needs an address' }
    if (-not $mode.Trim()) { return 'agentmail_contact_set needs a mode: always, mention or off' }
    try {
        $m = Set-EmailContactMode $address $mode ([string]$ArgsObj.name) ([string]$ArgsObj.notes)
        return ('set ' + $address + ' to ' + $m)
    } catch {
        return ('agentmail_contact_set: ' + $_.Exception.Message)
    }
}

function Invoke-AgentMailSendTool {
    param($A, $Job, $ArgsObj)
    $to = [string]$ArgsObj.to
    $subject = [string]$ArgsObj.subject
    $body = [string]$ArgsObj.body
    if (-not $to.Trim() -or -not $subject.Trim() -or -not $body.Trim()) {
        return 'agentmail_send needs to, subject and body'
    }
    $r = Invoke-AgentMailBridge $S $null 'send' @{ to = $to; subject = $subject; body = $body }
    if (-not $r.ok) { return ('agentmail_send: ' + $r.error) }
    return ('sent from the agent''s address to ' + $r.sent_to + ': "' + $r.subject + '"')
}

function Get-AgentMailTools {
    # The polling tools (agentmail_inbox / agentmail_reply) are returned by their own
    # function so they can be read and tested in one place; the manifest has one
    # toolsFunction, so both lists are concatenated here.
    $base = @(
        [pscustomobject]@{
            name        = 'agentmail_check'
            policy      = 'allow'
            description = 'The agent''s own email inbox (the address in Settings > Agent comms). Returns the newest messages with from, subject and date. Use it to check for conversations the agent needs to respond to.'
            parameters  = @{
                type = 'object'
                properties = @{ limit = @{ type = 'integer'; description = 'How many messages, 1-50 (default 10)' } }
                required = @()
            }
            handler     = 'Invoke-AgentMailCheckTool'
        }
        [pscustomobject]@{
            name        = 'agentmail_contacts'
            policy      = 'allow'
            description = 'Who the agent may answer by email, with the mode for each: always (any mail), mention (only when the agent is named), off. The primary user''s own addresses from the profile are always included and marked primary.'
            parameters  = @{ type = 'object'; properties = @{}; required = @() }
            handler     = 'Invoke-AgentMailContactsTool'
        }
        [pscustomobject]@{
            name        = 'agentmail_contact_set'
            policy      = 'ask'
            description = 'Allow, restrict or stop email conversations with one address. mode: always = answer any email from it, mention = only when the subject or body names the agent, off = never auto-answer. The primary user is always on, from the profile.'
            parameters  = @{
                type = 'object'
                properties = @{
                    address = @{ type = 'string'; description = 'The email address' }
                    mode    = @{ type = 'string'; description = 'always | mention | off' }
                    name    = @{ type = 'string'; description = 'Optional display name' }
                    notes   = @{ type = 'string'; description = 'Optional note shown in agentmail_contacts' }
                }
                required = @('address', 'mode')
            }
            handler     = 'Invoke-AgentMailContactSetTool'
        }
        [pscustomobject]@{
            name        = 'agentmail_send'
            policy      = 'ask'
            description = 'Send a plain-text email from the agent''s own address (Settings > Agent comms). Irreversible, so it asks first. Use it for the agent''s own conversations, not for messages the operator should send from their address (that is mail_send).'
            parameters  = @{
                type = 'object'
                properties = @{
                    to      = @{ type = 'string'; description = 'One address or several separated by ; or ,' }
                    subject = @{ type = 'string' }
                    body    = @{ type = 'string'; description = 'Plain text; newlines are kept' }
                }
                required = @('to', 'subject', 'body')
            }
            handler     = 'Invoke-AgentMailSendTool'
        }
    )
    return @($base) + @(Get-AgentMailPollTools)
}

function Sync-AgentMailSetup {
    # The routine that answers the agent's mail is owned by this app: created on a
    # fresh install, its interval kept in step with agentcomms.pollMinutes, and
    # switched off with the app (Set-AppOwnedRoutines flips entries with
    # "from": "agentmail"). Idempotent - it writes only when something differs,
    # because it also runs after every settings save.
    param($S)

    $root = ''
    try { $root = [string]$S.Agent.Root } catch { }
    if (-not $root) { return 0 }
    $path = Join-Path $root 'schedules.json'
    if (-not (Test-Path -LiteralPath $path)) { return 0 }

    $poll = 5
    try { $v = Get-ConfigValue $S 'agentcomms.pollMinutes'; if ($null -ne $v -and [string]$v -ne '') { $poll = [int]$v } } catch { }
    if ($poll -lt 0) { $poll = 0 }
    if ($poll -gt 60) { $poll = 60 }

    $objective = 'Call agentmail_inbox once. It lists every message waiting for a reply, each with an id. If the list is empty, stop. Otherwise take at most three and, for each one, call agentmail_reply exactly once with: to = the sender address, subject = "Re: " plus the original subject, body = two or three sentences that answer what was actually asked in the sender''s own register - no filler openers like Certainly or I hope this helps, and no restating the question - ending with your own name on a new line, message_id = the id shown. Do not call agentmail_inbox a second time. Do not use mail_send - that is the operator''s mailbox, not yours.'

    # Which model writes the replies. Blank = whatever the chat seat is; a name here
    # is written into the routine on every sync, so changing it in Settings takes
    # effect without touching schedules.json by hand.
    $replyModel = ''
    try { $replyModel = [string](Get-ConfigValue $S 'agentcomms.replyModel') } catch { }
    $replyModel = $replyModel.Trim()

    $doc = $null
    try { $doc = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json } catch { return 0 }
    if (-not $doc) { return 0 }
    $list = @($doc.schedules | Where-Object { $_ })

    $mine = @($list | Where-Object { [string]$_.name -eq 'email-replies' -or [string]$_.from -eq 'agentmail' })
    $entry = @($mine | Where-Object { [string]$_.name -eq 'email-replies' })[0]
    $changed = $false

    if (-not $entry) {
        $entry = [pscustomobject]@{
            name = 'email-replies'; every_minutes = [Math]::Max(1, $poll); objective = $objective
            model = $replyModel; enabled = ($poll -gt 0); offload = $false; matrix = $false
            category = 'Email'; agent = ''; task = 'chat'
            precheck = 'email-candidates'; profile = 'email'; cooldown_minutes = 5; trigger = $null
            from = 'agentmail'
        }
        $list = @($list) + $entry
        $changed = $true
    } else {
        if ([string]$entry.objective -ne $objective) { $entry | Add-Member -NotePropertyName objective -NotePropertyValue $objective -Force; $changed = $true }
        if ([int]$entry.every_minutes -ne [Math]::Max(1, $poll)) { $entry | Add-Member -NotePropertyName every_minutes -NotePropertyValue ([Math]::Max(1, $poll)) -Force; $changed = $true }
        if ([bool]$entry.enabled -ne ($poll -gt 0)) { $entry | Add-Member -NotePropertyName enabled -NotePropertyValue ($poll -gt 0) -Force; $changed = $true }
        if ([string]$entry.from -ne 'agentmail') { $entry | Add-Member -NotePropertyName from -NotePropertyValue 'agentmail' -Force; $changed = $true }
        if ([string]$entry.profile -ne 'email') { $entry | Add-Member -NotePropertyName profile -NotePropertyValue 'email' -Force; $changed = $true }
        if ([string]$entry.precheck -ne 'email-candidates') { $entry | Add-Member -NotePropertyName precheck -NotePropertyValue 'email-candidates' -Force; $changed = $true }
        if ([string]$entry.agent) { $entry | Add-Member -NotePropertyName agent -NotePropertyValue '' -Force; $changed = $true }
        if ([string]$entry.model -ne $replyModel) { $entry | Add-Member -NotePropertyName model -NotePropertyValue $replyModel -Force; $changed = $true }
    }
    if (-not $changed) { return 0 }

    $comment = ''
    try { $comment = [string]$doc._comment } catch { }
    if (-not $comment) { $comment = 'Runs started automatically on a timer.' }
    try {
        $out = [pscustomobject]@{ _comment = $comment; schedules = [object[]]$list }
        [System.IO.File]::WriteAllText($path, ($out | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
        return 1
    } catch { return 0 }
}

# ---- HTTP surface -----------------------------------------------------------

function Invoke-ModuleRoute {
    param($S, $Ctx, [string]$Path, [string]$Method, $Body = $null)

    if ($Path -notlike '/api/modules/agentmail/*') { return $false }
    $action = $Path.Substring('/api/modules/agentmail/'.Length).Trim('/')

    switch ("$Method $action") {
        'GET candidates' {
            # For the routine's precheck: how many new emails from a conversational
            # contact are waiting. Nothing replies to a stranger, so this is also
            # where those are surfaced: one header-ticker line each, once, so a
            # message from someone not on the list does not vanish. No model is
            # involved in either half.
            $list = @(Get-AgentMailInbox -Limit 20)
            $strangers = @(Get-AgentMailStrangers -Limit 10)
            $fresh = @(Send-StrangerNotices $strangers)
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok = $true; waiting = $list.Count; candidates = [object[]]$list
                strangers = $fresh.Count; unknown = [object[]]$fresh
            })
            return $true
        }
        'GET contacts' {
            $list = @(Get-ConversationalContacts)
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; contacts = [object[]]$list })
            return $true
        }
        'POST contact' {
            $a = ''
            if ($Body) { $a = [string]$Body.address }
            $m = 'always'
            if ($Body -and $Body.mode) { $m = [string]$Body.mode }
            try {
                [void](Set-EmailContactMode $a $m ([string]$(if ($Body) { $Body.name } else { '' })) ([string]$(if ($Body) { $Body.notes } else { '' })))
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; contacts = [object[]]@(Get-ConversationalContacts) })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
            }
            return $true
        }
        'GET state' {
            $cfg = Get-AgentMailConfig $S $null
            $prov = ([string]$cfg.provider).Trim().ToLowerInvariant()
            $imapOk = [bool]($cfg.imap_host -and $cfg.imap_user -and $cfg.imap_pass)
            # m365 readiness is the agent's Microsoft account having a token on
            # file, not an IMAP password - without this the panel said "not
            # connected" while the agent was answering mail happily.
            $agentToken = Join-Path $script:AppRoot 'jobs\graph-tokens-agent.json'
            $m365Ok = $false
            if (Test-Path -LiteralPath $agentToken) {
                try { $m365Ok = ((Get-Item -LiteralPath $agentToken).Length -gt 20) } catch { $m365Ok = $false }
            }
            $ready = $(if ($prov -eq 'm365') { $m365Ok } elseif ($prov -eq 'imap') { $imapOk } else { $imapOk -or $m365Ok })
            Send-JsonResponse $Ctx ([pscustomobject]@{
                ok = $true
                address = [string]$cfg.address
                provider = $prov
                imapHost = [string]$cfg.imap_host
                smtpHost = [string]$cfg.smtp_host
                hasImapPass = [bool]([string]$cfg.imap_pass)
                hasSmtpPass = [bool]([string]$cfg.smtp_pass)
                m365SignedIn = $m365Ok
                configured = $ready
            })
            return $true
        }
        'GET check' {
            try {
                $r = Invoke-AgentMailBridge $S $null 'check' @{} 10
                Send-JsonResponse $Ctx ([pscustomobject]$r)
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 500
            }
            return $true
        }
        'POST send' {
            # One plain-text email from the agent's own address. This is the transport
            # other modules use when they must reach a person without a channel of
            # their own (games sends an invite code here); it is the same SMTP the
            # bridge's replies use, so there is one place a mail server is configured.
            $to = ''; $subject = ''; $text = ''
            if ($Body) {
                if ($null -ne $Body.to) { $to = [string]$Body.to }
                if ($null -ne $Body.subject) { $subject = [string]$Body.subject }
                if ($null -ne $Body.text) { $text = [string]$Body.text }
            }
            if (-not $to.Trim() -or -not $text.Trim()) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'to and text are required' }) 400
                return $true
            }
            if (-not $subject.Trim()) { $subject = 'poweragent' }
            try {
                $r = Invoke-AgentMailBridge $S $null 'send' @{ to = $to.Trim(); subject = $subject; body = $text }
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = [bool]$r.ok; to = $to.Trim(); error = [string]$r.error })
            } catch {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 500
            }
            return $true
        }
        default {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = ('no such agentmail action: ' + $action) }) 404
            return $true
        }
    }
}

Export-ModuleMember -Function @(
    'Get-AgentMailTools', 'Invoke-ModuleRoute',
    'Invoke-AgentMailBridge', 'Get-AgentMailConfig',
    'Invoke-AgentMailCheckTool', 'Invoke-AgentMailSendTool', 'Invoke-AgentMailContactsTool', 'Invoke-AgentMailContactSetTool',
    'Read-EmailContacts', 'Get-ConversationalContacts', 'Set-EmailContactMode', 'Get-PrimaryUserEmails',
    'Invoke-AgentMailInboxTool', 'Invoke-AgentMailReplyTool', 'Get-AgentMailPollTools', 'Get-AgentMailInbox', 'Get-AgentMailRecent', 'Get-AgentMailStrangers',
    'Read-EmailState', 'Save-EmailState', 'Get-AgentMailProvider', 'Test-AgentNamed', 'Send-StrangerNotices',
    'Sync-AgentMailSetup', 'Get-EmailMaxPerDay', 'Get-EmailMaxAgeHours', 'Test-EmailRecent'
)
