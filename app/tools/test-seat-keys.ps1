$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$gm = Import-Module (Join-Path $root 'modules\games\games.psm1') -Force -PassThru -DisableNameChecking
$sqlite = Join-Path $root 'vendor\sqlite\sqlite3.exe'
$db = Join-Path $root 'jobs\games.db'

function Call($fn, $params) {
    return (& $gm { param($f, $p) & (Get-Command $f -CommandType Function -ErrorAction Stop) @p } $fn $params)
}
function Assert($what, $ok) { if (-not $ok) { throw ('FAIL: ' + $what) }; Write-Output ('  ok  ' + $what) }

$g = Call 'New-GamesGame' @{
    S = $null; Pack = 'connect4'; Title = 'Key test'
    Seats = @(
        [pscustomobject]@{ kind = 'human'; who = 'alice'; name = 'Alice' },
        [pscustomobject]@{ kind = 'human'; who = 'bob'; name = 'Bob' }
    )
    As = 'local'
}
$id = [int]$g.id
try {
    $seats = (& $sqlite $db "SELECT seats FROM games WHERE id = $id;") | ConvertFrom-Json
    $aliceKey = [string]$seats[0].key
    $bobKey = [string]$seats[1].key
    Assert ('each human seat got a key (' + $aliceKey + ', ' + $bobKey + ')') ($aliceKey -and $bobKey -and $aliceKey -ne $bobKey)

    # The key is never handed out with the table.
    $view = Call 'Get-GamesGame' @{ S = $null; Id = $id; As = ''; Key = '' }
    Assert 'seats are returned without keys' (@($view.seats | Where-Object { $_.PSObject.Properties['key'] }).Count -eq 0)

    # A guest with alice's link sees alice's seat; bob's link sees bob's.
    $aView = Call 'Get-GamesGame' @{ S = $null; Id = $id; As = ''; Key = $aliceKey }
    $bView = Call 'Get-GamesGame' @{ S = $null; Id = $id; As = ''; Key = $bobKey }
    Assert ('alice''s link resolves her seat (' + $aView.mySeat.name + ')') ([string]$aView.mySeat.who -eq 'alice')
    Assert ('bob''s link resolves his seat (' + $bView.mySeat.name + ')') ([string]$bView.mySeat.who -eq 'bob')

    $move = (@($aView.legal)[0])
    # It is alice's turn. Bob's link must not move it.
    try { $null = Call 'Submit-GamesMove' @{ S = $null; Id = $id; Move = $move; As = 'guest-bob'; Key = $bobKey }; throw 'BUG: bob''s key moved alice''s seat' }
    catch { Write-Output ('  ok  bob''s key refused: ' + $_.Exception.Message) }
    # No key and no name is the anonymous case: refused too.
    try { $null = Call 'Submit-GamesMove' @{ S = $null; Id = $id; Move = $move; As = 'stranger'; Key = '' }; throw 'BUG: a stranger moved alice''s seat' }
    catch { Write-Output ('  ok  stranger refused: ' + $_.Exception.Message) }
    # The right link works.
    $ok = Call 'Submit-GamesMove' @{ S = $null; Id = $id; Move = $move; As = 'guest-alice'; Key = $aliceKey }
    Assert ('alice''s link moved her seat (' + $ok.moves[-1].move + ')') ($ok.moves.Count -ge 2)
} finally {
    & $sqlite $db "DELETE FROM game_moves WHERE game_id = $id; DELETE FROM games WHERE id = $id;" | Out-Null
    Write-Output ('  cleaned up #' + $id)
}
Write-Output 'PASS'
