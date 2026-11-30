# diag-browser.ps1
#
# Drives modules\browser against a data: URL, so it needs no network and no
# accounts. It calls the tool handlers exactly as the agent does
# ($A, $Job, $ArgsObj), which is the point: a handler that only works from a
# PowerShell prompt is not a working tool.
#
#   pwsh -File .\diag-browser.ps1
#
# It leaves no browser running and no rows anywhere.

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'modules\browser\browser.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue

$script:pass = 0
$script:fail = 0

function Check {
    param([string]$Name, [bool]$Ok, [string]$Detail = '')

    if ($Ok) { $script:pass++; Write-Host ("   PASS  " + $Name + $(if ($Detail) { '   ' + $Detail } else { '' })) -ForegroundColor Green }
    else { $script:fail++; Write-Host ("   FAIL  " + $Name + $(if ($Detail) { '   ' + $Detail } else { '' })) -ForegroundColor Red }
}

Write-Host ''
Write-Host ' browser module diagnostic' -ForegroundColor White
Write-Host ' ------------------------------------------------------------'

$cfg = Get-BrowserConfig
Write-Host ("   port " + $cfg.port + "   headless " + $cfg.headless + "   timeout " + $cfg.timeoutSeconds + "s")
Write-Host ''

# A page with a heading, a field and a button that changes the heading. The URL
# has no '#' and no '?' so a data: URL cannot be truncated by URL parsing.
$html = @'
<title>probe</title><h1 id=h>hello browser</h1><input id=q><button id=b onclick="document.getElementById('h').textContent='clicked'">go</button>
'@
$url = 'data:text/html,' + [uri]::EscapeDataString($html.Trim())

try {
    # -- open --------------------------------------------------------------
    $open = Invoke-BrowserOpen $null $null @{ url = $url }
    Check 'browser_open loads a page' ($open -match 'hello browser') (($open -split "`n")[0])

    # -- read --------------------------------------------------------------
    $text = Invoke-BrowserText $null $null @{ selector = 'h1' }
    Check 'browser_text reads one element' ($text.Trim() -eq 'hello browser') $text.Trim()

    # -- fill --------------------------------------------------------------
    $filled = Invoke-BrowserFill $null $null @{ selector = '#q'; value = 'beer labels' }
    Check 'browser_fill accepts text' ($filled -match 'filled') $filled
    $value = Invoke-BrowserEval $null $null @{ expression = "document.getElementById('q').value" }
    Check 'the field really holds the value' ($value -eq 'beer labels') $value

    # -- click -------------------------------------------------------------
    $clicked = Invoke-BrowserClick $null $null @{ text = 'go' }
    Check 'browser_click finds a button by its text' ($clicked -match 'clicked <BUTTON>') $clicked
    $after = Invoke-BrowserText $null $null @{ selector = 'h1' }
    Check 'the click changed the page' ($after.Trim() -eq 'clicked') $after.Trim()

    # -- wait --------------------------------------------------------------
    $waited = Invoke-BrowserWait $null $null @{ selector = 'h1'; timeoutMs = 3000 }
    Check 'browser_wait returns immediately for a present element' ($waited -match '^found') $waited

    # -- screenshot --------------------------------------------------------
    $shot = Invoke-BrowserScreenshot $null $null @{ fullPage = $true }
    $path = ''
    if ($shot -match 'screenshot saved: (.+?) \(') { $path = $Matches[1] }
    Check 'browser_screenshot writes a png' ($path -and (Test-Path -LiteralPath $path) -and ((Get-Item -LiteralPath $path).Length -gt 1000)) $shot

    # -- state -------------------------------------------------------------
    $state = Get-BrowserStatus $cfg
    Check 'state reports the running browser' ($state.running -and $state.tabs -ge 1) ($state.tabs.ToString() + ' tab(s), ' + $state.title)

    # -- close -------------------------------------------------------------
    $closed = Invoke-BrowserCloseTool $null $null @{}
    Start-Sleep -Milliseconds 800
    $after2 = Get-BrowserStatus $cfg
    Check 'browser_close stops it' ((-not $after2.running) -or $closed -match 'closed') ($closed + ' / running=' + $after2.running)
} catch {
    Check 'the browser tools ran without throwing' $false $_.Exception.Message
} finally {
    try { [void](Stop-Browser) } catch { }
}

Write-Host ' ------------------------------------------------------------'
if ($script:fail -eq 0) {
    Write-Host (" all " + $script:pass + " browser checks passed.") -ForegroundColor Green
    exit 0
} else {
    Write-Host (" " + $script:fail + " failed, " + $script:pass + " passed.") -ForegroundColor Red
    exit 1
}
