# modules\contacts\crm.psm1
#
# CRM mining, ported from DebbieBot v1's server-modules\crm.js and
# relationship-miner.js. Dot-sourced by contacts.psm1, so it runs in that
# module's scope and calls Read-Contacts / Save-Contacts directly instead of
# opening the database itself - one owner of contacts.db, one writer of
# contacts.md.
#
# Three jobs:
#   duplicates  - two records that are one person: same phone or email (strong,
#                 safe to merge) or the same name (weak, a human looks first)
#   merge       - fold one record into another, keeping every number, address,
#                 tag and relationship either of them had
#   relationships - "my wife Emma" / "Emma is my sister" read out of message
#                 text, stored on the person's record so the agent can answer
#                 "who is Emma" without re-reading a thread

# Relation vocabulary. Fixed on purpose: guessing relations from free text is how
# a "friend" becomes a "wife". Lower-case; matched case-insensitively, but a name
# only counts when it is Proper Case (the same heuristic v1 used).
$script:CrmRelationWords = @(
    'wife', 'husband', 'partner', 'fiance', 'fiancee', 'girlfriend', 'boyfriend',
    'mum', 'mom', 'mother', 'dad', 'father', 'son', 'daughter', 'brother',
    'sister', 'boss', 'manager', 'assistant', 'colleague', 'neighbour',
    'neighbor', 'nephew', 'niece', 'uncle', 'aunt', 'grandad', 'grandma',
    'grandfather', 'grandmother', 'cousin', 'stepdad', 'stepmum',
    'mother-in-law', 'father-in-law', 'sister-in-law', 'brother-in-law'
)

function Get-CrmPhoneKey {
    # Last nine digits, which is the rule Get-ContactKey already uses, so
    # "+44 7700 900123", "07700 900123" and "7700 900123" are one key.
    param([string]$Phone)

    $d = ([string]$Phone) -replace '[^0-9]', ''
    if ($d.Length -lt 7) { return '' }
    if ($d.Length -ge 9) { return $d.Substring($d.Length - 9) }
    return $d
}

function Get-CrmNameKey {
    # A comparable form of a display name: lower-case, punctuation to spaces.
    param([string]$Name)

    return (([string]$Name).ToLowerInvariant() -replace '[^a-z0-9]+', ' ').Trim()
}

function Test-CrmOneEditAway {
    # True when two words differ by at most one insert/delete/substitute. This is
    # what makes "Ben Elman" find "Ben Ellman" without a fuzzy index.
    param([string]$A, [string]$B)

    $a = ([string]$A).ToLowerInvariant()
    $b = ([string]$B).ToLowerInvariant()
    if ($a -ceq $b) { return $true }
    if ([Math]::Abs($a.Length - $b.Length) -gt 1) { return $false }

    $i = 0
    $j = 0
    $diffs = 0
    while ($i -lt $a.Length -and $j -lt $b.Length) {
        if ($a[$i] -ceq $b[$j]) {
            $i++
            $j++
            continue
        }
        $diffs++
        if ($diffs -gt 1) { return $false }
        if ($a.Length -gt $b.Length) { $i++ }
        elseif ($a.Length -lt $b.Length) { $j++ }
        else { $i++; $j++ }
    }
    if ($i -lt $a.Length -or $j -lt $b.Length) { $diffs++ }
    return ($diffs -le 1)
}

function Add-CrmUnique {
    # Union of two string lists, case-insensitively, keeping the first spelling.
    # Returned as a plain array: callers assign it to a property, and a
    # one-element ArrayList would set the property to an ArrayList.
    param($Into, $Items)

    $out = New-Object System.Collections.ArrayList
    foreach ($x in @($Into)) {
        if (-not $x) { continue }
        if (-not $out.Contains($x)) { [void]$out.Add($x) }
    }
    foreach ($x in @($Items)) {
        if (-not $x) { continue }
        $exists = $false
        foreach ($y in @($out)) {
            if ([string]$y -ieq [string]$x) { $exists = $true; break }
        }
        if (-not $exists) { [void]$out.Add($x) }
    }
    return @($out)
}

function Get-CrmDuplicates {
    # Two tables of groups, never chained: a record that shares a phone with A and
    # an email with B appears in both groups, and merging stays a decision per
    # group. Transitive chaining once merged "Ian Batt" into an unrelated "Sam".
    param($List)

    $rows = @()
    foreach ($c in @($List)) {
        if (-not $c) { continue }
        $phones = @(@($c.phones) | Where-Object { $_ } | ForEach-Object { Get-CrmPhoneKey $_ } | Where-Object { $_ })
        $emails = @(@($c.emails) | Where-Object { $_ } | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() } | Where-Object { $_.Contains('@') })
        $name = [string]$c.name
        $rows += [pscustomobject]@{
            key     = [string]$c.key
            name    = $name
            phones  = @($phones)
            emails  = @($emails)
            nameKey = $(if ($name -match '^[0-9]+$') { '' } else { Get-CrmNameKey $name })
            updated = [string]$c.updated
            contact = $c
        }
    }

    $strong = @()
    $seenSets = @{}
    foreach ($kind in @('phone', 'email')) {
        $owners = @{}
        foreach ($r in $rows) {
            $values = $(if ($kind -eq 'phone') { @($r.phones) } else { @($r.emails) })
            foreach ($v in @($values)) {
                if (-not $v) { continue }
                $k = $kind + ':' + [string]$v
                if (-not $owners.ContainsKey($k)) { $owners[$k] = New-Object System.Collections.ArrayList }
                if (-not $owners[$k].Contains($r)) { [void]$owners[$k].Add($r) }
            }
        }
        foreach ($k in @($owners.Keys)) {
            $members = @($owners[$k])
            if ($members.Count -lt 2) { continue }
            $ids = @($members | ForEach-Object { [string]$_.key } | Sort-Object)
            $setKey = ($ids -join '|')
            if ($seenSets.ContainsKey($setKey)) { continue }
            $seenSets[$setKey] = $true
            $strong += [pscustomobject]@{
                kind    = $kind
                value   = ([string]$k).Substring($kind.Length + 1)
                ids     = @($ids)
                members = @($members)
            }
        }
    }

    $weak = @()
    $byName = @{}
    foreach ($r in $rows) {
        if (-not $r.nameKey) { continue }
        if (-not $byName.ContainsKey($r.nameKey)) { $byName[$r.nameKey] = New-Object System.Collections.ArrayList }
        [void]$byName[$r.nameKey].Add($r)
    }
    foreach ($k in @($byName.Keys)) {
        $members = @($byName[$k])
        if ($members.Count -lt 2) { continue }
        $weak += [pscustomobject]@{
            kind    = 'name'
            value   = [string]$k
            ids     = @($members | ForEach-Object { [string]$_.key })
            members = @($members)
        }
    }

    # Biggest groups first: a five-way duplicate is more worth a minute than a
    # pair, and it is usually the import that made it.
    $strong = @($strong | Sort-Object -Property @{ Expression = { @($_.members).Count }; Descending = $true })
    $weak = @($weak | Sort-Object -Property @{ Expression = { @($_.members).Count }; Descending = $true })
    return [pscustomobject]@{ strong = @($strong); weak = @($weak) }
}

function Merge-CrmContactPair {
    # Fold the duplicate into the primary and return the new list. The primary is
    # the record that survives, so callers choose it deliberately: the one with a
    # real name, not the number-only stub.
    param($List, [string]$PrimaryKey, [string]$DuplicateKey, [string]$Log = '')

    $list = @($List)
    if (-not $PrimaryKey -or -not $DuplicateKey) { throw 'primary and duplicate keys are required' }
    if ($PrimaryKey -eq $DuplicateKey) { throw 'primary and duplicate must be two different contacts' }

    $primary = $null
    $duplicate = $null
    foreach ($c in $list) {
        if ([string]$c.key -eq $PrimaryKey) { $primary = $c }
        if ([string]$c.key -eq $DuplicateKey) { $duplicate = $c }
    }
    if (-not $primary) { throw ('no contact ' + $PrimaryKey) }
    if (-not $duplicate) { throw ('no contact ' + $DuplicateKey) }

    $primary.phones = @(Add-CrmUnique $primary.phones $duplicate.phones)
    $primary.emails = @(Add-CrmUnique $primary.emails $duplicate.emails)
    $primary.sources = @(Add-CrmUnique $primary.sources $duplicate.sources)
    $primary.tags = @(Add-CrmUnique $primary.tags $duplicate.tags)
    $primary.relationships = @(Add-CrmUnique $primary.relationships $duplicate.relationships)
    if (-not [string]$primary.name -and [string]$duplicate.name) { $primary.name = [string]$duplicate.name }
    if (-not [string]$primary.jid) { $primary.jid = [string]$duplicate.jid }
    if (-not [string]$primary.graphId) { $primary.graphId = [string]$duplicate.graphId }
    if ($duplicate.emergency) { $primary.emergency = $true }
    $primary.updated = (Get-Date).ToString('o')

    $kept = @($list | Where-Object { [string]$_.key -ne $DuplicateKey })
    return [pscustomobject]@{
        list      = @($kept)
        primaryId = $PrimaryKey
        removedId = $DuplicateKey
        name      = [string]$primary.name
        phones    = @($primary.phones)
        emails    = @($primary.emails)
    }
}

function Get-CrmRelationshipFacts {
    # "my wife Emma", "our son Tom", "the boss Priya", "Emma is my wife",
    # "Tom's my brother". Anchored on the possessive cue so other people's
    # conversations are not read as the speaker's own family.
    param([string]$Text)

    $t = [string]$Text
    if (-not $t.Trim()) { return @() }

    $rel = (($script:CrmRelationWords | ForEach-Object { [regex]::Escape($_) }) -join '|')
    $name = '([A-Z][a-z]+)'
    $ignore = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase

    $patterns = @(
        [pscustomobject]@{ re = ('\b(?:my|our|the)\s+(' + $rel + ')\s+(?:is\s+)?' + $name); relGroup = 1; nameGroup = 2 },
        [pscustomobject]@{ re = ($name + "\s+(?:is|'s)\s+my\s+(" + $rel + ')'); relGroup = 2; nameGroup = 1 }
    )

    $out = @()
    $seen = @{}
    foreach ($p in $patterns) {
        $found = [regex]::Matches($t, $p.re, $ignore)
        foreach ($m in @($found)) {
            $relation = ([string]$m.Groups[$p.relGroup].Value).ToLowerInvariant()
            $raw = [string]$m.Groups[$p.nameGroup].Value
            # Proper Case only: a lower-case word after "my wife" is a noun, not
            # somebody's name.
            $parts = @($raw -split '\s+' | Where-Object { $_ -match '^[A-Z][a-z]{1,}$' })
            if (-not $parts.Count) { continue }
            $nameText = (@($parts | Select-Object -First 3) -join ' ')
            if ($nameText.Length -gt 60) { $nameText = $nameText.Substring(0, 60) }
            $k = $relation + '|' + $nameText.ToLowerInvariant()
            if ($seen.ContainsKey($k)) { continue }
            $seen[$k] = $true
            $out += [pscustomobject]@{ relation = $relation; name = $nameText }
        }
    }
    return @($out)
}

function Add-CrmRelationshipFacts {
    # Attach facts to one contact. Repeating the same relation+name is a no-op,
    # so the agent can mine a whole thread without filling the record with copies.
    param($List, [string]$Key, $Facts)

    $list = @($List)
    $target = $null
    foreach ($c in $list) {
        if ([string]$c.key -eq $Key) { $target = $c; break }
    }
    if (-not $target) { throw ('no contact ' + $Key) }

    $rows = @(@($target.relationships) | Where-Object { $_ })
    $added = 0
    foreach ($f in @($Facts)) {
        if (-not $f) { continue }
        $dup = $false
        foreach ($r in $rows) {
            if (([string]$r.relation).ToLowerInvariant() -eq ([string]$f.relation).ToLowerInvariant() -and
                ([string]$r.name).ToLowerInvariant() -eq ([string]$f.name).ToLowerInvariant()) {
                $dup = $true
                break
            }
        }
        if ($dup) { continue }
        $rows += [pscustomobject]@{
            relation = [string]$f.relation
            name     = [string]$f.name
            at       = (Get-Date).ToString('o')
        }
        $added++
    }
    $target.relationships = @($rows)
    if ($added -gt 0) { $target.updated = (Get-Date).ToString('o') }
    return [pscustomobject]@{ list = @($list); added = $added; facts = @($rows); contact = $target }
}

function Format-CrmDuplicateReport {
    param($Groups)

    $strong = @($Groups.strong)
    $weak = @($Groups.weak)
    if (-not $strong.Count -and -not $weak.Count) { return 'No duplicate contacts found.' }

    $lines = @()
    if ($strong.Count) {
        $lines += 'Strong (same phone or email - safe to merge):'
        foreach ($g in $strong) {
            $names = @($g.members | ForEach-Object { $(if ($_.name) { $_.name } else { '(no name)' }) + ' [' + $_.key + ']' })
            $lines += ('  ' + $g.kind + ' ' + $g.value + ': ' + ($names -join ' + '))
        }
    }
    if ($weak.Count) {
        $lines += 'Weak (same name only - look before merging):'
        foreach ($g in $weak) {
            $ids = @($g.members | ForEach-Object { $_.key })
            $lines += ('  ' + $g.value + ': ' + ($ids -join ' + '))
        }
    }
    return ($lines -join "`n")
}

function Format-CrmRelationshipFacts {
    param($Facts)
    $rows = @(@($Facts) | Where-Object { $_ })
    if (-not $rows.Count) { return 'no relationships recorded' }
    return (@($rows | ForEach-Object { [string]$_.relation + ': ' + [string]$_.name }) -join ', ')
}

function Invoke-CrmDuplicatesTool {
    param($A, $Job, $ArgsObj)

    $groups = Get-CrmDuplicates -List (Read-Contacts)
    return (Format-CrmDuplicateReport -Groups $groups)
}

function Invoke-CrmMergeTool {
    param($A, $Job, $ArgsObj)

    $primary = [string]$ArgsObj.primary
    $duplicate = [string]$ArgsObj.duplicate
    $result = Merge-CrmContactPair -List (Read-Contacts) -PrimaryKey $primary -DuplicateKey $duplicate
    $null = Save-Contacts $result.list
    $label = $(if ($result.name) { $result.name } else { $result.primaryId })
    return ('kept ' + $label + ' [' + $result.primaryId + '], removed ' + $result.removedId +
        '; now ' + (@($result.phones).Count) + ' number(s), ' + (@($result.emails).Count) + ' address(es)')
}

function Invoke-CrmMineTool {
    param($A, $Job, $ArgsObj)

    $text = [string]$ArgsObj.text
    $key = [string]$ArgsObj.key
    $facts = @(Get-CrmRelationshipFacts -Text $text)
    if (-not $facts.Count) { return 'No relationships found. Only "my wife Emma" / "Emma is my sister" shapes with a capitalised name count.' }
    if (-not $key) {
        return ('Found: ' + (Format-CrmRelationshipFacts -Facts $facts) + ' (pass key to store them on a contact)')
    }
    $saved = Add-CrmRelationshipFacts -List (Read-Contacts) -Key $key -Facts $facts
    $null = Save-Contacts $saved.list
    return ('stored ' + $saved.added + ' new relationship(s) on ' + $key + ': ' + (Format-CrmRelationshipFacts -Facts $saved.facts))
}
