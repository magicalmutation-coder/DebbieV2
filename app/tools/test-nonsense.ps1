# tools\test-nonsense.ps1
#
# Absolute Nonsense: the parts a card engine gets wrong - the upkeep and draw, a
# targeted card needing a target, a steal that cannot take more than the victim has,
# a duel that always produces exactly one Fame, a boss that dies and is replaced, a
# quest that pays when it is finished, and the fame win.
# Run: pwsh -File .\tools\test-nonsense.ps1

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$mod = Import-Module (Join-Path $root 'modules\nonsense\nonsense.psm1') -Force -PassThru -DisableNameChecking -WarningAction SilentlyContinue
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host ('  ok   ' + $Name) -ForegroundColor DarkGreen }
    else { Write-Host ('  FAIL ' + $Name + ' ' + $Detail) -ForegroundColor Red; $script:fail++ }
}
function Snap($s) { $s | ConvertTo-Json -Depth 14 | ConvertFrom-Json }
function Seats([int]$n) { @(0..($n - 1) | ForEach-Object { [pscustomobject]@{ i = $_ } }) }

& $mod {
    function SetHand($s, $seat, $ids) {
        $x = $s.seats[$seat]
        $x.hand = [object[]]@($ids)
        $s.seats = @(@($s.seats) | ForEach-Object { if ([int]$_.i -eq $seat) { $x } else { $_ } })
        return $s
    }

    $s = Snap (New-GameState -Seats (Seats 3))
    Check 'three seats, and a dealt hand' (@($s.seats).Count -eq 3 -and @($s.seats[0].hand).Count -ge 5 -and @($s.seats[1].hand).Count -eq 5)
    Check 'the first boss is scaled to the table' ([string]$s.boss.name -eq 'Karen the Eternal' -and [int]$s.boss.max -eq 18) ('hp ' + $s.boss.max)
    Check 'everyone has a quest' (@($s.seats | Where-Object { -not $_.quest }).Count -eq 0)

    Check 'the table opens on a full first turn' ([int]$s.round -eq 1 -and [int]$s.actions -eq 2 -and [int]$s.seats[0].gold -eq 6 -and @($s.seats[0].hand).Count -eq 7)

    # A plain gold card.
    $s = SetHand $s 0 @('ITE02')
    $before = [int]$s.seats[0].gold
    $r = Apply-Move -State $s -Seat 0 -Move 'play ITE02'
    Check 'a gold card pays its number' ([int]$r.state.seats[0].gold -eq $before + 2) ('got ' + $r.state.seats[0].gold)
    Check 'playing costs one action' ([int]$r.state.actions -eq 1)
    Check 'the card leaves the hand' (@($r.state.seats[0].hand).Count -eq 0)
    Check 'the note names the card and its line is logged' ($r.note -match 'Suspicious Sausage' -and @($r.state.log | Where-Object { $_ -match 'narrator|goose|dice|competence|rules' }).Count -ge 1)

    # A targeted card must name a rival.
    $s = Snap $r.state
    $s.actions = 2
    $s = SetHand $s 0 @('MIS01')
    try { Apply-Move -State $s -Seat 0 -Move 'play MIS01'; Check 'a steal needs a target' $false }
    catch { Check 'a steal needs a target' ($_.Exception.Message -match 'target') }
    $r = Apply-Move -State $s -Seat 0 -Move 'play MIS01 1'
    Check 'a steal takes from the victim' ([int]$r.state.seats[1].gold -eq [int]$s.seats[1].gold - 1)

    # A steal cannot conjure gold the victim does not have.
    $s = Snap $r.state
    $s.actions = 2
    $s.seats[1].gold = 0
    $s = SetHand $s 0 @('MIS06')
    $mine = [int]$s.seats[0].gold
    $r = Apply-Move -State $s -Seat 0 -Move 'play MIS06 1'
    Check 'a steal from an empty purse takes nothing' ([int]$r.state.seats[0].gold -eq $mine)

    # A duel always moves exactly one Fame.
    $s = Snap $r.state
    $s.actions = 2
    $s = SetHand $s 0 @('CHA01')
    $f0 = [int]$s.seats[0].fame; $f1 = [int]$s.seats[1].fame
    $r = Apply-Move -State $s -Seat 0 -Move 'play CHA01 1'
    $gained = ([int]$r.state.seats[0].fame - $f0) + ([int]$r.state.seats[1].fame - $f1)
    Check 'a duel gives exactly one Fame' ($gained -eq 1) ('fame moved ' + $gained)

    # A boss takes damage and, at zero, is replaced and pays Fame.
    $s = Snap $r.state
    $s.actions = 2
    $s.boss.hp = 1
    $s.seats[0].power = 2
    $r = Apply-Move -State $s -Seat 0 -Move 'attack boss'
    Check 'a defeated boss is replaced' ([string]$r.state.boss.name -ne [string]$s.boss.name)
    Check 'the killer gains 3 Fame' ([int]$r.state.seats[0].fame -ge $f0 + 3) ('fame ' + $r.state.seats[0].fame)
    Check 'the killer takes a relic' ([int]$r.state.seats[0].relics -eq 1)

    $rel = Snap $r.state
    $rel.seats[0].companion = 0
    $rel.seats[0].relics = 2
    $rel.seats[0].gold = 5
    $rel.seats[0].curse = $false
    $rel = Snap (Start-Turn -State $rel -Seat 0)
    Check 'a relic pays an extra Gold each upkeep' ([int]$rel.seats[0].gold -eq 8) ('gold ' + $rel.seats[0].gold)

    # A finished quest pays 2 Fame at the end of the turn and draws a new one.
    $s = Snap $r.state
    $s.seats[0].quest = [pscustomobject]@{ kind = 'gold'; need = 1; have = 0; text = 'Hold 1 Gold.' }
    $f = [int]$s.seats[0].fame
    $r = Apply-Move -State $s -Seat 0 -Move 'end'
    Check 'a finished quest pays 2 Fame' ([int]$r.state.seats[0].fame -eq $f + 2)
    Check 'a new quest is drawn' ([string]$r.state.seats[0].quest.text -ne 'Hold 1 Gold.')
    Check 'ending the turn ends it' ([bool]$r.turnDone -eq $true)

    # The fame target wins.
    $s = Snap $r.state
    $s.seats[0].fame = [int]$s.fameTarget
    $s.actions = 2
    $r = Apply-Move -State $s -Seat 0 -Move 'end'
    $w = Get-Winner -State $r.state
    Check 'the fame target wins the game' ($w -and [int]$w.seat -eq 0) (($w | ConvertTo-Json -Compress))

    # Refusals.
    $one = Snap (New-GameState -Seats (Seats 2))
    $one = SetHand $one 0 @('ITE02')
    try { Apply-Move -State $one -Seat 0 -Move 'play ZZZ99'; Check 'it refuses a card that does not exist' $false }
    catch { Check 'it refuses a card that does not exist' $true }
    try { Apply-Move -State $one -Seat 0 -Move 'play ITE02 1'; Check 'a plain card refuses a target' $false }
    catch { Check 'a plain card refuses a target' ($_.Exception.Message -match 'does not take a target') }

    # The board: the boss, the table and the hand.
    $b = @(Get-Board -State $one -Seat 0)
    Check 'the board is three card panels' ($b.Count -eq 3 -and $b[0].kind -eq 'cards')
    Check 'the hand panel is clickable' (@($b[2].cells | Where-Object { $_.move }).Count -ge 2)
}

if ($fail) { Write-Host ('FAIL (' + $fail + ')') -ForegroundColor Red; exit 1 }
Write-Host 'PASS' -ForegroundColor Green
