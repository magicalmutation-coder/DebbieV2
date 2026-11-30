# core\78-mailticker.ps1
#
# New mail in the header ticker, without a run per message.
#
# The mail trigger in schedules.json answers "should a routine start?", which costs
# a run. This is the cheap half: one Graph read every few minutes, one ticker line
# per message the operator has not been told about yet. No model call, no run, no
# entry in the Run list.
#
# Why a ticker and not a notification: the header is already the place where apps
# say one thing, and Add-MatrixItem drops an identical line seen in the last 15
# minutes, so a poll that runs often cannot fill it with repeats. The ids in
# jobs\mail-ticker.json are the real dedupe - a message is announced once, however
# often the poll runs and however long it stays unread.
#
# Settings (Settings > Notifications):
#   mailticker.enabled  bool, default on
#   mailticker.minutes  int, default 5, 0 disables the poll
#
# Folders: every mail folder with unread mail, except the ones that are never news
# (Sent, Drafts, Deleted, Outbox). Junk is read on purpose - Outlook files a new
# sender there, and that is exactly the mail worth a line.

# Where the announced ids and the last poll live. The agent's jobs folder, so an
# isolated instance (POWERAGENT_JOBS_DIR, see test-agent.ps1) keeps its own.
function Get-MailTickerStateFile {
    param($S)

    $dir = ''
    try { if ($S.Agent -and $S.Agent.JobsDir) { $dir = [string]$S.Agent.JobsDir } } catch { }
    if (-not $dir) { $dir = Join-Path $S.Root 'jobs' }
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return (Join-Path $dir 'mail-ticker.json')
}

function Read-MailTickerState {
    param($S)

    $path = Get-MailTickerStateFile $S
    $state = [pscustomobject]@{ seen = @(); lastPoll = 0.0; lastError = ''; seeded = $false }
    if (-not (Test-Path -LiteralPath $path)) { return $state }
    try {
        $doc = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($doc) {
            if ($null -ne $doc.seen) { $state.seen = @($doc.seen) }
            if ($null -ne $doc.lastPoll) { $state.lastPoll = [double]$doc.lastPoll }
            if ($null -ne $doc.lastError) { $state.lastError = [string]$doc.lastError }
            if ($null -ne $doc.seeded) { $state.seeded = [bool]$doc.seeded }
        }
    } catch { }
    return $state
}

function Save-MailTickerState {
    param($S, $State)

    $path = Get-MailTickerStateFile $S
    # 800 ids is weeks of mail and keeps the file small. Newest first, so the old
    # ids fall off the end rather than the new ones being truncated.
    $seen = @($State.seen)
    if ($seen.Count -gt 800) { $seen = @($seen[0..799]) }
    $doc = [pscustomobject]@{
        seen      = [object[]]$seen
        lastPoll  = [double]$State.lastPoll
        lastError = [string]$State.lastError
        seeded    = [bool]$State.seeded
    }
    try {
        [System.IO.File]::WriteAllText($path, ($doc | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function ConvertTo-MailTickerLine {
    # "new mail from Jane Doe: Invoice 1234", with the folder only when it is not
    # the inbox - a line that says "Inbox" every time is noise in a narrow header.
    param([string]$Folder, $Message)

    $sender = ''
    try {
        if ($Message.from -and $Message.from.emailAddress) {
            $sender = [string]$Message.from.emailAddress.name
            if (-not $sender.Trim()) { $sender = [string]$Message.from.emailAddress.address }
        }
    } catch { }
    if (-not $sender.Trim()) { $sender = 'someone' }

    $subject = ([string]$Message.subject -replace '\s+', ' ').Trim()
    if (-not $subject) { $subject = '(no subject)' }
    if ($subject.Length -gt 90) { $subject = $subject.Substring(0, 87) + '...' }

    $line = ('new mail from {0}: {1}' -f $sender, $subject)
    if ($Folder -and $Folder -notmatch '^(Inbox|inbox)$') { $line += (' [{0}]' -f $Folder) }
    return $line
}

function Invoke-MailTicker {
    # One poll. Called from the 10-second sampler, which is why the interval check
    # is the first thing it does: the sampler should not know about mail cadence.
    param($S)

    if (-not $S) { return }

    $enabled = $true
    try { $v = Get-ConfigValue $S 'mailticker.enabled'; if ($null -ne $v) { $enabled = [bool]$v } } catch { }
    if (-not $enabled) { return }

    $minutes = 5
    try { $v = Get-ConfigValue $S 'mailticker.minutes'; if ($null -ne $v) { $minutes = [int]$v } } catch { }
    if ($minutes -le 0) { return }

    $state = Read-MailTickerState $S
    $now = Now-Sec
    if ($state.lastPoll -gt 0 -and ($now - [double]$state.lastPoll) -lt ($minutes * 60)) { return }

    # Claim the slot before the calls, so a slow or failing Graph does not make the
    # next sampler tick try again 10 seconds later.
    $state.lastPoll = $now

    $folders = @()
    $messages = @()
    try {
        # No wellKnownName in $select: Graph rejects it ("Could not find a property
        # named 'wellKnownName' on type 'microsoft.graph.mailFolder'"), so the
        # skip list below matches displayName. The four names are the English ones;
        # a mailbox in another language simply announces its Sent mail too, which
        # is noise, not a failure.
        $r = Invoke-CoreGraph -S $S -Path '/me/mailFolders?$top=60&$select=id,displayName,unreadItemCount'
        $folders = @($r.value)
    } catch {
        $state.lastError = ('folders: ' + $_.Exception.Message)
        Save-MailTickerState $S $state
        return
    }

    $skipped = @('sent items', 'sent', 'drafts', 'deleted items', 'deleted', 'outbox', 'conversation history', 'sync issues')
    $unreadTotal = 0
    $folderCounts = @{}
    foreach ($f in $folders) {
        $folderName = [string]$f.displayName
        if (-not $folderName) { $folderName = 'mail' }
        if ($skipped -contains $folderName.ToLowerInvariant()) { continue }
        if ([int]$f.unreadItemCount -le 0) { continue }
        # The folder's own count, not the number of rows fetched: $top caps the
        # page at 25, so counting rows would say "75 unread" about a mailbox with
        # 300 in it.
        $unreadTotal += [int]$f.unreadItemCount
        $folderCounts[$folderName] = [int]$f.unreadItemCount
        try {
            $path = '/me/mailFolders/' + [System.Uri]::EscapeDataString([string]$f.id) +
                '/messages?$filter=' + [System.Uri]::EscapeDataString('isRead eq false') +
                '&$orderby=' + [System.Uri]::EscapeDataString('receivedDateTime desc') +
                '&$top=25&$select=id,subject,from,receivedDateTime'
            $r = Invoke-CoreGraph -S $S -Path $path
            foreach ($m in @($r.value)) {
                if (-not $m -or -not $m.id) { continue }
                $messages += [pscustomobject]@{ folder = $folderName; msg = $m }
            }
        } catch {
            $state.lastError = ('folder ' + $folderName + ': ' + $_.Exception.Message)
        }
    }

    $seen = @{}
    foreach ($id in @($state.seen)) { if ($id) { $seen[[string]$id] = $true } }

    # First run: the backlog is not news. Record what is unread now, say how much
    # there is, and announce only what arrives afterwards.
    if (-not $state.seeded) {
        foreach ($entry in $messages) { $seen[[string]$entry.msg.id] = $true }
        $state.seen = @($seen.Keys)
        $state.seeded = $true
        $state.lastError = ''
        if ($unreadTotal -gt 0) {
            $parts = @()
            foreach ($k in @($folderCounts.Keys | Sort-Object)) { $parts += (('{0} {1}' -f $folderCounts[$k], $k)) }
            try { $null = Add-MatrixItem $S (('Mail: {0} unread ({1}) - new mail appears here from now on' -f $unreadTotal, ($parts -join ', '))) 'info' -App 'mail' } catch { }
        }
        Save-MailTickerState $S $state
        return
    }

    $fresh = @()
    foreach ($entry in $messages) {
        $id = [string]$entry.msg.id
        if ($seen.ContainsKey($id)) { continue }
        # Newest first from Graph; keep the array in that order for the cap below.
        $fresh += $entry
    }

    if ($fresh.Count -eq 0) {
        $state.lastError = ''
        Save-MailTickerState $S $state
        return
    }

    # A burst (a newsletter sweep, a mailing list) must not push everything else out
    # of the 40-line ticker: six lines, then one honest count.
    $cap = 6
    $shown = 0
    foreach ($entry in $fresh) {
        $seen[[string]$entry.msg.id] = $true
        if ($shown -ge $cap) { continue }
        $line = ConvertTo-MailTickerLine -Folder $entry.folder -Message $entry.msg
        $posted = $null
        try { $posted = Add-MatrixItem $S $line 'info' -App 'mail' } catch { }
        if ($posted) { $shown++ }
    }
    if ($fresh.Count -gt $shown -and $shown -ge $cap) {
        try { $null = Add-MatrixItem $S (('Mail: {0} more new message(s) alongside the ones above' -f ($fresh.Count - $shown))) 'info' -App 'mail' } catch { }
    }

    # Newest first: the fresh ids go in front of what was already announced.
    $newIds = @($fresh | ForEach-Object { [string]$_.msg.id })
    $state.seen = @($newIds + @($state.seen))
    $state.lastError = ''
    Save-MailTickerState $S $state
}
