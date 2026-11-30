$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$gm = Import-Module (Join-Path $root 'modules\games\games.psm1') -Force -PassThru -DisableNameChecking
$sqlite = Join-Path $root 'vendor\sqlite\sqlite3.exe'
$db = Join-Path $root 'jobs\games.db'

function Call($fn, $params) {
    return (& $gm { param($f, $p) & (Get-Command $f -CommandType Function -ErrorAction Stop) @p } $fn $params)
}
function Assert($what, $ok) { if (-not $ok) { throw ('FAIL: ' + $what) }; Write-Output ('  ok  ' + $what) }

# A host sets up a table for two guests. 'local' is the desktop, so it may seat
# anyone and keeps the who names it was given.
$g = Call 'New-GamesGame' @{
    S = $null; Pack = 'risk'; Title = 'Identity test'
    Seats = @(
        [pscustomobject]@{ kind = 'human'; who = 'alice'; name = 'Alice' },
        [pscustomobject]@{ kind = 'human'; who = 'bob'; name = 'Bob' }
    )
    As = 'local'
}
$id = [int]$g.id
Write-Output ('table #' + $id + ' seats: ' + (($g.seats | ForEach-Object { $_.name + '=' + $_.who }) -join ', '))
Assert 'the seats kept their names' ((@($g.seats | Where-Object { $_.who -eq 'alice' })).Count -eq 1)

try {
    # Seen from each caller: mySeat is the seat that belongs to them.
    $asAlice = Call 'Get-GamesGame' @{ S = $null; Id = $id; As = 'alice' }
    $asEve = Call 'Get-GamesGame' @{ S = $null; Id = $id; As = 'eve' }
    $asLocal = Call 'Get-GamesGame' @{ S = $null; Id = $id; As = 'local' }
    Assert ('alice sees her seat (' + $(if ($asAlice.mySeat) { $asAlice.mySeat.name } else { 'none' }) + ')') ([string]$asAlice.mySeat.who -eq 'alice')
    Assert 'eve sees no seat of her own' ($null -eq $asEve.mySeat)
    Assert 'the desktop is not bound to a seat' ($null -eq $asLocal.mySeat)

    $legal = @(Call 'Get-LegalMoves' @{ State = (@($asLocal.state)) ; Seat = 0 }) 2>$null
    $state = $asLocal.state
    $legal = @(& $gm { param($s) Get-LegalMoves -State $s -Seat 0 } $state)
    $move = (@($legal) | Where-Object { $_.id -notlike 'trade *' } | Select-Object -First 1).id
    Write-Output ('  using move "' + $move + '" for the checks')

    # Wrong person.
    try { $null = Call 'Submit-GamesMove' @{ S = $null; Id = $id; Move = $move; As = 'bob' }; throw 'BUG: bob moved alice''s seat' }
    catch { Write-Output ('  ok  bob refused: ' + $_.Exception.Message) }
    try { $null = Call 'Submit-GamesMove' @{ S = $null; Id = $id; Move = $move; As = 'eve' }; throw 'BUG: eve moved alice''s seat' }
    catch { Write-Output ('  ok  eve refused: ' + $_.Exception.Message) }

    # A bot run must never move a human seat.
    $job = [pscustomobject]@{ crew = 'investor' }
    try { $null = Call 'Submit-GamesMove' @{ S = $null; Id = $id; Move = $move; Job = $job; As = '' }; throw 'BUG: a bot run moved a human seat' }
    catch { Write-Output ('  ok  bot run refused: ' + $_.Exception.Message) }

    # The right person may move it.
    $ok = Call 'Submit-GamesMove' @{ S = $null; Id = $id; Move = $move; As = 'alice' }
    Assert ('alice moved her seat (' + $ok.moves[-1].move + ')') ($ok.moves.Count -ge 2)
} finally {
    & $sqlite $db "DELETE FROM game_moves WHERE game_id = $id; DELETE FROM games WHERE id = $id;" | Out-Null
    Write-Output ('  cleaned up #' + $id)
}

Write-Output 'PASS'
