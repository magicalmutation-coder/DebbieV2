# tools\test-tool-routing.ps1
#
# Checks the group map, the catalogue, the router and the scopes without loading
# the agent. Run it in the container:
#
#   docker exec debbiev2 pwsh -NoProfile -File /app/tools/test-tool-routing.ps1
#
# It fails loudly and exits 1, so it can be used as a gate.

$ErrorActionPreference = 'Stop'
$here = Split-Path $PSScriptRoot -Parent
. (Join-Path (Join-Path $here 'agent') '29-toolgroups.ps1')

$fail = 0
function Check($label, $actual, $expected) {
    if ("$actual" -eq "$expected") { "  ok    $label = $actual" ; return }
    "  FAIL  $label = '$actual', expected '$expected'" ; $script:fail++
}

# A stand-in tool list: the router only reads names, so the real app is not needed.
$fake = @(
    'fs_read', 'fs_write', 'fs_list', 'shell', 'git_status', 'git_diff',
    'docker_logs', 'docker_restart', 'sysinfo', 'time', 'web_fetch', 'web_search', 'rss_read',
    'mail_list', 'agentmail_check', 'wa_reply', 'term_walk', 'atlas_route',
    'weather', 'invest_buy', 'calendar_list',
    'tools_search', 'tools_run', 'ask_copilot', 'app_create', 'mem_save',
    'voice_say', 'image_describe', 'game_list', 'starlanes_status', 'store_install',
    'totally_unknown_tool'
) | ForEach-Object { [pscustomobject]@{ name = $_; description = ''; parameters = @{}; policy = 'allow' } }

"== group map =="
Check 'fs_read'      (Get-ToolGroup 'fs_read')      'files'
Check 'shell'        (Get-ToolGroup 'shell')        'shell'
Check 'shell_sandbox' (Get-ToolGroup 'shell_sandbox') 'shell'
Check 'git_status'   (Get-ToolGroup 'git_status')   'git'
Check 'docker_logs'  (Get-ToolGroup 'docker_logs')  'docker'
Check 'sysinfo'      (Get-ToolGroup 'sysinfo')      'system'
Check 'time'         (Get-ToolGroup 'time')         'system'
Check 'web_fetch'    (Get-ToolGroup 'web_fetch')    'web'
Check 'agentmail_check' (Get-ToolGroup 'agentmail_check') 'mail'
Check 'wa_reply'     (Get-ToolGroup 'wa_reply')     'comms'
Check 'term_walk'    (Get-ToolGroup 'term_walk')    'world'
Check 'tools_search' (Get-ToolGroup 'tools_search') 'agent'
Check 'mcp__thing'   (Get-ToolGroup 'mcp__thing')   'mcp'
Check 'totally_unknown_tool' (Get-ToolGroup 'totally_unknown_tool') 'other'

"== catalogue =="
$cat = @(Get-ToolRouterCatalog $fake)
Check 'catalogue is not empty' ($cat.Count -gt 5) $true
Check 'no empty groups' (@($cat | Where-Object { $_.tools -lt 1 }).Count) 0
Check 'catalogue has files' (@($cat | Where-Object { $_.group -eq 'files' }).Count) 1

"== router =="
$cases = @(
    @{ text = 'What time is it?';                                  want = @('system') }
    @{ text = 'Show me the Git status.';                           want = @('git') }
    @{ text = 'Read the README and summarise it.';                 want = @('files') }
    @{ text = 'Check the docker logs and restart the container.';  want = @('docker', 'system') }
    @{ text = 'Email Bob and tell him the build passed.';          want = @('mail') }
    @{ text = 'What is the meaning of life?';                      want = @() }
    # The requests that motivated the second pass: a real inbox search, the
    # week's weather, and a shopping question the keyword table cannot name.
    @{ text = 'Find me an email from amazon.co.uk';                want = @('mail') }
    @{ text = "What's the weather going to be this week?";         want = @('home') }
    @{ text = 'Find me where to buy socks near me';                want = @('web') }
    @{ text = 'Show me my emails';                                 want = @('mail') }
    @{ text = 'List my meetings';                                  want = @('home') }
)
foreach ($c in $cases) {
    $r = Select-ToolGroups -Text $c.text -MaxGroups 2 -Tools $fake
    $got = @($r.groups)
    $ok = $true
    if ($c.want.Count -eq 0) { if ($got.Count -ne 0) { $ok = $false } }
    else { foreach ($w in $c.want) { if ($got -notcontains $w) { $ok = $false } } }
    if ($got.Count -gt 2) { $ok = $false }
    if ($ok) { "  ok    '$($c.text)' -> [$($got -join ',')]" }
    else { "  FAIL  '$($c.text)' -> [$($got -join ',')], wanted [$($c.want -join ',')]"; $script:fail++ }
}

"== scopes =="
Check 'web scope groups'   ((Get-ToolScope 'web').groups -join ',') 'web'
Check 'code scope groups'  ((Get-ToolScope 'code').groups -join ',') 'files,shell,git'
Check 'unknown scope -> auto' (Resolve-ToolScope -Name 'nonsense').id 'auto'
Check 'surface admin-chat -> comms' (Resolve-ToolScope -Name '' -Surface 'admin-chat').id 'comms'
Check 'surface trade -> web' (Resolve-ToolScope -Name '' -Surface 'trade-crypto').id 'web'
Check 'job scope wins' (Resolve-ToolScope -Name 'mail' -Surface 'admin-chat').id 'mail'

"== scope filtering =="
Check 'fs_read inside web'  (Test-ToolInScope 'fs_read' @('web')) $false
Check 'fs_read inside files' (Test-ToolInScope 'fs_read' @('files')) $true
Check 'tools_search always'  (Test-ToolInScope 'tools_search' @('mail')) $true
Check 'time always'          (Test-ToolInScope 'time' @('comms')) $true
Check 'auto takes everything' (Test-ToolInScope 'fs_read' @()) $true
# A blank entry is not a family: it used to match nothing and refuse every tool,
# which stopped the games tick every five minutes with "scope ()".
Check 'blank entry is unrestricted' (Test-ToolInScope 'games_tick' @('')) $true
Check 'blank plus a real family still filters' (Test-ToolInScope 'fs_read' @('', 'web')) $false

"== tool tree =="
$crew = @(
    [pscustomobject]@{ slug = 'coder'; name = 'Coder'; role = 'Coding'; avatar = 'robot'; enabled = $true }
    [pscustomobject]@{ slug = 'comms'; name = 'Comms'; role = 'Mail'; avatar = 'thief'; enabled = $true; toolScope = 'mail' }
    [pscustomobject]@{ slug = 'talker'; name = 'Talker'; role = 'Words'; avatar = 'bard'; enabled = $false; toolGroups = 'web, memory' }
)
$tree = Get-ToolTreeData -Tools $fake -Crew $crew
Check 'tree tool count' $tree.counts.tools $fake.Count
Check 'tree always has discovery' (@($tree.always) -contains 'tools_search') $true
$files = @($tree.families | Where-Object { $_.id -eq 'files' })[0]
Check 'tree files count' $files.count 3
Check 'tree coder on files (inferred)' (@($files.agents | ForEach-Object { $_.slug }) -contains 'coder') $true
$mail = @($tree.families | Where-Object { $_.id -eq 'mail' })[0]
Check 'tree comms on mail (scope)' (@($mail.agents | Where-Object { $_.slug -eq 'comms' })[0].basis) 'scope'
$web = @($tree.families | Where-Object { $_.id -eq 'web' })[0]
Check 'tree talker on web (grants)' (@($web.agents | Where-Object { $_.slug -eq 'talker' })[0].basis) 'grants'
Check 'tree grants parsed' ((ConvertTo-ToolGroupList 'web, memory ,web') -join ',') 'web,memory'
$other = @($tree.families | Where-Object { $_.id -eq 'other' })[0]
Check 'tree other is visible' $other.count 1
$mailScope = @($tree.scopes | Where-Object { $_.id -eq 'mail' })[0]
Check 'tree mail scope names comms' (@($mailScope.agents) -contains 'comms') $true
# mail family (2) + the always tools present in the fake list (tools_search,
# tools_run, time; http_request is not in it)
Check 'tree mail scope tool count' $mailScope.tools 5

""
if ($fail -gt 0) { "FAILED: $fail check(s)"; exit 1 }
"all checks passed"
