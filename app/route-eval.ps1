# route-eval.ps1
#
# Does the router pick the right bot? Ten objectives, one expected owner, scored
# without a model call - so it is free, instant, and safe to run after editing a
# handle.
#
#   pwsh -File .\route-eval.ps1                    # against a running app on 7795
#   pwsh -File .\route-eval.ps1 -Base http://127.0.0.1:7800
#
# The pair list is the specification: if you change a bot's `handles`, this is the
# thing that tells you whether you improved it or just moved the mistake.

param(
    [string]$Base = 'http://127.0.0.1:7795'
)

$cases = @(
    @{ q = 'summarise all the mail i have had today';      want = 'comms' }
    @{ q = 'draft a whatsapp reply to Dave';               want = 'comms' }
    @{ q = 'what is the weather in Exampletown';                 want = 'weather' }
    @{ q = 'fix the bug in the parser test';               want = 'coder' }
    @{ q = 'scan my network for open ports';               want = 'sentinel' }
    @{ q = 'play shades and map the east wing';            want = 'gamer' }
    @{ q = 'write a short summary of the meeting notes';   want = 'talker' }
    @{ q = 'is my disk full';                              want = 'ops' }
    @{ q = 'what is on my calendar tomorrow';              want = 'organiser' }
    @{ q = 'who won the election';                         want = 'recon' }
)

$pass = 0
$fail = @()

foreach ($c in $cases) {
    $got = '(none)'
    $confident = $false
    try {
        $r = Invoke-RestMethod ($Base + '/api/crew/route?q=' + [uri]::EscapeDataString($c.q)) -TimeoutSec 20
        $top = @($r.ranked) | Select-Object -First 1
        if ($top) { $got = [string]$top.slug; $confident = [bool]$top.confident }
    } catch {
        Write-Host ('  ERR  ' + $c.q + ' - ' + $_.Exception.Message) -ForegroundColor Red
        $fail += $c
        continue
    }
    if ($got -eq $c.want) {
        $pass++
        Write-Host ('  ok   ' + $c.q.PadRight(44) + ' -> ' + $got + $(if ($confident) { '  (confident)' } else { '' })) -ForegroundColor Green
    } else {
        $fail += $c
        Write-Host ('  FAIL ' + $c.q.PadRight(44) + ' -> ' + $got + '  (wanted ' + $c.want + ')') -ForegroundColor Yellow
    }
}

Write-Host ''
if ($fail.Count) {
    Write-Host ('routing: ' + $pass + ' of ' + $cases.Count + ' - the misses are a vocabulary problem, not a code one.') -ForegroundColor Yellow
    exit 1
}
Write-Host ('routing: ' + $pass + ' of ' + $cases.Count + ' - all correct.') -ForegroundColor Green
exit 0
