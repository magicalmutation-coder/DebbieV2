# agent\31-discovery.ps1
#
# Two tools that keep a small tool set complete: tools_search finds any tool by
# words, tools_run invokes an allow-policy tool by name. With these in the
# minimal profile, a small window no longer means lost capability - the model
# can still reach mail, calendar, an MCP server or a module tool.

function Get-DiscoveryTools {
    param($A)
    $all = @(Get-AgentTools -A $A -Profile 'full')
    if ($A.FeatureTools) { $all += @(To-Array $A.FeatureTools) }
    try { $all += @(Get-McpToolDefinitions $A) } catch { }
    # Flatten. A nested array used to arrive at tools_search as a single entry, and
    # PowerShell member enumeration then turned `$t.name` into every tool name at
    # once: the reply began with a blob of ~150 names and a second blob of their
    # policies, which is the entire saving the discovery set exists to make.
    #
    # De-duplicate too. Get-AgentTools already carries the feature and MCP tools,
    # so adding them again listed every one of them twice - and a doubled hit scores
    # twice, which quietly reorders the results.
    $flat = @()
    foreach ($x in @($all)) {
        if ($null -eq $x) { continue }
        if ($x -is [array]) { foreach ($y in $x) { if ($y) { $flat += $y } } }
        else { $flat += $x }
    }
    $seen = @{}
    $out = @()
    foreach ($t in $flat) {
        if ($t.name -is [array]) { continue }
        $n = [string]$t.name
        if (-not $n -or $seen.ContainsKey($n)) { continue }
        $seen[$n] = 1
        $out += $t
    }
    return $out
}

function Invoke-ToolsSearch {
    param($A, $ArgsObj)

    $q = ([string]$ArgsObj.query).Trim().ToLowerInvariant()
    if (-not $q) { return 'tools_search needs a query.' }
    $limit = 20
    if ($ArgsObj.limit) { try { $limit = [math]::Max(1, [math]::Min(50, [int]$ArgsObj.limit)) } catch { } }

    $words = @($q -split '\s+' | Where-Object { $_.Length -ge 2 })
    $hits = @()
    foreach ($t in @(Get-DiscoveryTools $A)) {
        if (-not $t -or -not $t.name) { continue }
        # A list that is meant to be flat can arrive nested; member enumeration would
        # then join every name into one, which is worse than no result at all.
        if ($t.name -is [array]) { continue }
        $name = [string]$t.name
        if ($name -in @('tools_search', 'tools_run')) { continue }
        $hay = ($name + ' ' + [string]$t.description).ToLowerInvariant()
        $score = 0
        foreach ($w in $words) { if ($hay.Contains($w)) { $score++ } }
        if ($score -lt 1) { continue }
        $desc = [string]$t.description
        $cut = $desc.IndexOf('. ')
        if ($cut -gt 0) { $desc = $desc.Substring(0, $cut + 1) }
        if ($desc.Length -gt 120) { $desc = $desc.Substring(0, 117) + '...' }
        $hits += [pscustomobject]@{ name = $name; policy = [string]$t.policy; desc = $desc; score = $score }
    }
    if (-not $hits.Count) { return ('No tool matches "' + $q + '". Try fewer or different words.') }

    $top = @($hits | Sort-Object -Property @{ Expression = { $_.score }; Descending = $true }, @{ Expression = { $_.name } } |
        Select-Object -First $limit)
    # The best hit gets its argument schema, the rest get a name and a line. The
    # gateway was search-then-guess: a model told only "fs_read [allow] - reads a
    # file" has to invent the parameter names, and a 4B invents them wrong. One
    # schema is ~150 tokens and turns the guess into a call; twenty would defeat
    # the point of the small set.
    $lines = @()
    $first = $true
    foreach ($t in $top) {
        $line = '{0} [{1}] - {2}' -f $t.name, $t.policy, $t.desc
        if ($first) {
            $first = $false
            try {
                $tool = Find-ToolForDiscovery $A $t.name
                if ($tool -and $tool.parameters) {
                    $line += "`n  arguments: " + (ConvertTo-Json -InputObject $tool.parameters -Depth 8 -Compress)
                }
            } catch { }
        }
        $lines += $line
    }
    return ($lines -join "`n")
}

function Find-ToolForDiscovery {
    param($A, [string]$Name)
    $t = Get-ToolByName $Name
    if ($t) { return $t }
    if ($A.FeatureTools) {
        foreach ($ft in (To-Array $A.FeatureTools)) { if ($ft.name -eq $Name) { return $ft } }
    }
    try {
        foreach ($d in (Get-McpToolDefinitions $A)) { if ($d.name -eq $Name) { return $d } }
    } catch { }
    return $null
}

function Invoke-ToolsRun {
    param($A, $Job, $ArgsObj)

    $name = [string]$ArgsObj.name
    if (-not $name) { return 'tools_run needs name (from tools_search).' }
    if ($name -in @('tools_run', 'tools_search')) { return 'tools_run cannot call the discovery tools.' }

    $tool = Find-ToolForDiscovery $A $name
    if (-not $tool) { return ('unknown tool: ' + $name + ' - use tools_search to find the right name.') }
    if ([string]$tool.policy -ne 'allow') {
        # An auto-approve run is the operator opting out of reviewing this run, and
        # the dispatcher's own gate honours that for ask tools. This wrapper must
        # not be a second, stricter gate: doing so made every MCP tool refuse with
        # "needs the operator's approval" in a YOLO run while the pane happily
        # showed the server as connected. An ask tool in a reviewed run is still
        # refused here, because a discovery call has no approval prompt of its own.
        if (-not ([string]$tool.policy -eq 'ask' -and $Job -and $Job.autoApprove)) {
            return ($name + ' has policy ' + [string]$tool.policy + ', so it needs the operator''s approval; do not retry. ' +
                'Say in your answer that it needs them.')
        }
    }

    $args = $ArgsObj.args
    if ($null -eq $args) { $args = [pscustomobject]@{} }
    return [string](Invoke-AgentTool $A $Job $name $args)
}
