# tools\test-chronicle.ps1
#
# The house record behind the AI host's memory: a win counts, a loss starts a
# streak, a second loss lengthens it, a draw does not, a win clears it, and the
# history comes back per seat. Uses two throwaway names and deletes them.
# Run: pwsh -File .\tools\test-chronicle.ps1
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$mod = Import-Module (Join-Path $root 'modules\games\games.psm1') -Force -PassThru -DisableNameChecking -WarningAction SilentlyContinue
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host ('  ok   ' + $Name) -ForegroundColor DarkGreen }
    else { Write-Host ('  FAIL ' + $Name + ' ' + $Detail) -ForegroundColor Red; $script:fail++ }
}

& $mod {
    param($Root)
    $script:AppRoot = $Root
    Confirm-GamesDb
    $a = '__chronicle_a__'
    $b = '__chronicle_b__'
    $seats = @(
        [pscustomobject]@{ i = 0; name = $a; team = '' }
        [pscustomobject]@{ i = 1; name = $b; team = '' }
    )
    try {
        [void](Invoke-GamesExec ("DELETE FROM game_people WHERE person IN ('name:$a','name:$b');"))
        Update-GamesChronicle -Seats $seats -Winner 'seat:0' -Status 'won' -Title 'test one'
        $h = @(Get-GamesHistory -Seats $seats)
        $ha = @($h | Where-Object { $_.name -eq $a })[0]
        $hb = @($h | Where-Object { $_.name -eq $b })[0]
        Check 'a win is recorded' ($null -ne $ha -and [int]$ha.finished -eq 1 -and [int]$ha.wins -eq 1)
        Check 'a loser starts a streak' ($null -ne $hb -and [int]$hb.lossStreak -eq 1 -and [int]$hb.wins -eq 0)
        Check 'the last table is remembered' ([string]$ha.lastTitle -eq 'test one')

        Update-GamesChronicle -Seats $seats -Winner 'seat:1' -Status 'won' -Title 'test two'
        $h = @(Get-GamesHistory -Seats $seats)
        $ha = @($h | Where-Object { $_.name -eq $a })[0]
        Check 'a loss lengthens the streak' ([int]$ha.lossStreak -eq 1 -and [int]$ha.finished -eq 2)

        Update-GamesChronicle -Seats $seats -Winner 'seat:1' -Status 'won' -Title 'test three'
        $h = @(Get-GamesHistory -Seats $seats)
        $ha = @($h | Where-Object { $_.name -eq $a })[0]
        Check 'two losses make it two in a row' ([int]$ha.lossStreak -eq 2)

        Update-GamesChronicle -Seats $seats -Winner 'draw' -Status 'drawn' -Title 'test four'
        $h = @(Get-GamesHistory -Seats $seats)
        $ha = @($h | Where-Object { $_.name -eq $a })[0]
        Check 'a draw finishes a game but keeps the streak' ([int]$ha.finished -eq 4 -and [int]$ha.lossStreak -eq 2)

        Update-GamesChronicle -Seats $seats -Winner 'seat:0' -Status 'won' -Title 'test five'
        $h = @(Get-GamesHistory -Seats $seats)
        $ha = @($h | Where-Object { $_.name -eq $a })[0]
        Check 'a win clears the streak' ([int]$ha.wins -eq 2 -and [int]$ha.lossStreak -eq 0)

        # The label-to-people migration is one-shot. Re-running it on every import
        # resurrected a record somebody had deleted, which is worse than either
        # outcome on its own.
        [void](Invoke-GamesExec ("DELETE FROM game_people WHERE person IN ('name:$a','name:$b');"))
        & $mod { $script:GamesDbReady = $false; Confirm-GamesDb }
        $after = @(Invoke-GamesQuery ("SELECT person FROM game_people WHERE person IN ('name:$a','name:$b');"))
        Check 'a deleted record does not come back on the next import' (@($after).Count -eq 0) (@($after).Count.ToString() + ' row(s)')
        Update-GamesChronicle -Seats $seats -Winner 'seat:0' -Status 'won' -Title 'test six'
        $back = @(Invoke-GamesQuery ("SELECT finished FROM game_people WHERE person = 'name:$a';"))
        Check 'and a real record still starts from scratch' (@($back).Count -eq 1 -and [int]$back[0].finished -eq 1)

        # Identity: the record follows the person, not the label. A seat renamed
        # between tables is the same player; two people who happen to be called the
        # same thing are two players.
        $renamed = @(
            [pscustomobject]@{ i = 0; name = 'Derek'; contactKey = 'kontact_derek'; contact = '+447700900999'; team = '' }
            [pscustomobject]@{ i = 1; name = 'Derek B'; contactKey = 'kontact_other'; contact = '+447700900111'; team = '' }
        )
        # The same person, now labelled differently at a different table.
        $same = @(
            [pscustomobject]@{ i = 0; name = 'Derek B'; contactKey = 'kontact_derek'; contact = '+447700900999'; team = '' }
            [pscustomobject]@{ i = 1; name = 'Derek'; contactKey = 'kontact_third'; contact = '+447700900222'; team = '' }
        )
        try {
            [void](Invoke-GamesExec "DELETE FROM game_people WHERE person IN ('c:kontact_derek','c:kontact_other','c:kontact_third','name:Derek','name:Derek B');")
            Update-GamesChronicle -Seats $renamed -Winner 'seat:0' -Status 'won' -Title 'identity one'
            Update-GamesChronicle -Seats $same -Winner 'seat:0' -Status 'won' -Title 'identity two'
            $rows = @(Invoke-GamesQuery "SELECT person, finished, wins, name FROM game_people WHERE person IN ('c:kontact_derek','c:kontact_other','c:kontact_third');")
            $dk = @($rows | Where-Object { $_.person -eq 'c:kontact_derek' })[0]
            $other = @($rows | Where-Object { $_.person -eq 'c:kontact_other' })[0]
            Check 'one contact is one player across two labels' ($null -ne $dk -and [int]$dk.finished -eq 2 -and [int]$dk.wins -eq 2)
            Check 'the record keeps the latest label' ($null -ne $dk -and [string]$dk.name -eq 'Derek B')
            Check 'a different contact with a label already used is another player' ($null -ne $other -and [int]$other.finished -eq 1)
        } finally {
            try { [void](Invoke-GamesExec "DELETE FROM game_people WHERE person IN ('c:kontact_derek','c:kontact_other','c:kontact_third','name:Derek','name:Derek B');") } catch { }
        }
    } finally {
        try { [void](Invoke-GamesExec ("DELETE FROM game_people WHERE person IN ('name:$a','name:$b');")) } catch { }
    }
} $root

if ($fail) { Write-Host ('FAIL (' + $fail + ')') -ForegroundColor Red; exit 1 }
Write-Host 'PASS' -ForegroundColor Green
