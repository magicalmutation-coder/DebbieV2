# agent\29-toolgroups.ps1
#
# Tool groups: which family a tool belongs to, and the compact catalogue the
# router chooses from.
#
# Why a table here rather than a `group` field on all 150 tool definitions in
# 30-tools.ps1: the definitions are inline objects written for their schemas, and
# adding one field to each is 150 edits that can silently drift. A name-prefix
# table is one place, is data, and a tool nobody classified lands in `other`
# where it is visible rather than lost.
#
# The groups exist because the full set is 153 built-ins plus whatever the MCP
# servers advertised - tens of thousands of tokens on every turn, chosen from by
# models that pick well from ten. Offering one family instead is the difference
# between a 3k prompt and a 60k one, and it is a better prompt, not just a
# cheaper one.

# Ordered: the first matching prefix wins, so the specific entries sit above the
# general ones. `explicit` is for a tool whose name does not carry its family.
$script:ToolGroupSpecs = @(
    @{ id = 'files';   title = 'Files';   description = 'Read, write, list, patch and search local files';
       keywords = @('file', 'files', 'folder', 'directory', 'read', 'write', 'edit', 'patch', 'search', 'grep', 'workspace', 'source', 'code', 'text')
       prefixes = @('fs_') }
    @{ id = 'shell';   title = 'Shell';   description = 'Run a shell command, and the sandbox around it';
       keywords = @('shell', 'command', 'run', 'terminal', 'bash', 'script', 'execute', 'sandbox')
       prefixes = @('shell_'); explicit = @('shell') }
    @{ id = 'git';     title = 'Git';     description = 'Inspect and manage Git repositories';
       keywords = @('git', 'commit', 'branch', 'diff', 'log', 'status', 'clone', 'pull', 'push', 'merge', 'rebase', 'repository', 'repo')
       prefixes = @('git_') }
    @{ id = 'docker';  title = 'Docker';  description = 'Containers, images, logs and compose projects';
       keywords = @('docker', 'container', 'containers', 'image', 'images', 'compose', 'logs', 'restart', 'volume', 'deploy')
       prefixes = @('docker_', 'compose_', 'podman_') }
    @{ id = 'system';  title = 'System';  description = 'Processes, ports, services, disk, clock and diagnostics';
       keywords = @('system', 'process', 'processes', 'port', 'ports', 'service', 'services', 'disk', 'cpu', 'memory', 'ram', 'time', 'clock', 'date', 'uptime', 'network', 'diagnose', 'logs', 'restart')
       prefixes = @('sys_', 'net_', 'proc_', 'svc_'); explicit = @('sysinfo', 'time') }
    @{ id = 'web';     title = 'Web';     description = 'Fetch pages, search the web, read feeds';
       keywords = @('web', 'url', 'http', 'website', 'page', 'search', 'google', 'rss', 'feed', 'news', 'crawl', 'download')
       prefixes = @('web_', 'http_', 'rss_', 'crawl_'); explicit = @('browse', 'fetch') }
    @{ id = 'mail';    title = 'Mail';    description = 'Read, search, send and file email';
       keywords = @('mail', 'email', 'inbox', 'message', 'messages', 'send', 'reply', 'attachment', 'mailbox')
       prefixes = @('mail_', 'agentmail_', 'graph_') }
    @{ id = 'comms';   title = 'Comms';   description = 'WhatsApp, notifications and outbound messages';
       keywords = @('whatsapp', 'message', 'notify', 'notification', 'sms', 'text', 'chat', 'send')
       prefixes = @('wa_', 'whatsapp_', 'notify_'); explicit = @('notify') }
    @{ id = 'voice';   title = 'Voice';   description = 'Speech, text-to-speech and the avatar';
       keywords = @('voice', 'speak', 'speech', 'say', 'audio', 'tts', 'listen', 'avatar')
       prefixes = @('voice_', 'tts_', 'avatar_', 'piper_') }
    @{ id = 'media';   title = 'Media';   description = 'Images, screenshots and looking at pictures';
       keywords = @('image', 'images', 'picture', 'photo', 'screenshot', 'vision', 'look', 'video', 'media')
       prefixes = @('image_', 'vision_', 'media_'); explicit = @('look_at') }
    @{ id = 'memory';  title = 'Memory';  description = 'Recall, remember, search the notes and RAG index';
       keywords = @('memory', 'remember', 'recall', 'note', 'notes', 'knowledge', 'rag', 'search', 'forget')
       prefixes = @('mem_', 'memory_', 'rag_', 'recall_', 'note_', 'notes_') }
    @{ id = 'agent';   title = 'Agent';   description = 'Apps, skills, routines, plans and the agent asking a second model';
       keywords = @('app', 'apps', 'skill', 'skills', 'routine', 'routines', 'schedule', 'plan', 'crew', 'agent', 'personality', 'copilot')
       prefixes = @('app_', 'agent_', 'crew_', 'routine_', 'skills_', 'runbook_')
       explicit = @('ask_copilot', 'plan', 'run_skill', 'tools_search', 'tools_run') }
    @{ id = 'games';   title = 'Games';   description = 'The Game House, StarLanes, Tap-Tap and the board games';
       keywords = @('game', 'games', 'play', 'chess', 'battleships', 'connect4', 'uno', 'yahtzee', 'risk', 'nim', 'starlanes', 'taptap', 'nonsense', 'table', 'seat')
       prefixes = @('game_', 'games_', 'starlanes_', 'taptap_', 'chess_', 'battleships_', 'connect4_', 'uno_', 'yahtzee_', 'risk_', 'nim_') }
    @{ id = 'world';   title = 'Terminal worlds'; description = 'MUD sessions, the atlas and room maps';
       keywords = @('mud', 'terminal', 'atlas', 'room', 'walk', 'north', 'south', 'map', 'world')
       prefixes = @('term_', 'mud_', 'atlas_') }
    @{ id = 'store';   title = 'App store'; description = 'Install, publish and remove apps from a store';
       keywords = @('store', 'install', 'publish', 'package', 'app store', 'remove app')
       prefixes = @('store_', 'publish_') }
)

# The groups the core ten tools belong to. `other` is not offered as a group: it
# is where an unclassified tool lands, and it is deliberately reachable only by
# tools_search so that a gap in this table shows up as one missing tool rather
# than as a silently empty family.
$script:ToolGroupOther = 'other'

# ---- the app families -------------------------------------------------------
# The table above classifies the core tools by name prefix. The rest come from
# modules - calc, daybook, tuya, invest, browser - and their names carry the app,
# not the family: `drive_sync` is files, `market_risk` is trading. This is the
# second pass, and the audit prints whatever is still in `other` so a gap is always
# visible rather than silently unreachable.
#
# Six more families live here rather than above because they are app-shaped rather
# than core: money, home, data, security, browser and vm.

$script:ToolGroupSpecs += @(
    @{ id = 'money';    title = 'Money';    description = 'Trading, investing and market data';
       keywords = @('trade', 'trading', 'invest', 'investment', 'market', 'markets', 'order', 'orders', 'portfolio', 'position', 'positions', 'stock', 'stocks', 'share', 'shares', 'price', 'risk', 'buy', 'sell')
       prefixes = @('invest_', 'market_') }
    @{ id = 'home';     title = 'Home';     description = 'The house: devices, sensors, weather, calendar and contacts';
       keywords = @('home', 'house', 'light', 'lights', 'heating', 'thermostat', 'sensor', 'sensors', 'tuya', 'unifi', 'wifi', 'weather', 'forecast', 'temperature', 'rain', 'wind', 'calendar', 'appointment', 'contact', 'contacts', 'satellite', 'watch', 'watches')
       prefixes = @('tuya_', 'unifi_', 'weather_', 'sat_', 'watch_', 'calendar_', 'contact_', 'daybook_') }
    @{ id = 'data';     title = 'Data';     description = 'Calculate, convert and query structured data';
       keywords = @('calculate', 'calculator', 'convert', 'conversion', 'json', 'csv', 'sql', 'sqlite', 'query', 'table', 'tables', 'database', 'number', 'sum')
       prefixes = @('json_', 'csv_', 'sqlite_'); explicit = @('calc') }
    @{ id = 'security'; title = 'Secrets';  description = 'Credentials, one-time codes and certificates';
       keywords = @('credential', 'credentials', 'password', 'secret', 'secrets', 'totp', '2fa', 'certificate', 'cert', 'tls', 'vulnerability', 'nmap', 'scan')
       prefixes = @('cred_', 'tls_', 'vuln_', 'nmap_') }
    @{ id = 'browser';  title = 'Browser';  description = 'Drive a real browser: open, click, fill, screenshot';
       keywords = @('browser', 'click', 'fill', 'form', 'screenshot', 'navigate', 'selenium')
       prefixes = @('browser_') }
    @{ id = 'vm';       title = 'Sandbox';  description = 'Throwaway containers and virtual machines';
       keywords = @('vm', 'virtual', 'sandbox', 'throwaway', 'isolated')
       prefixes = @('vm_') }
)

# Names whose prefix says nothing useful. Explicit beats prefixes, so these are
# checked before the prefix table is consulted.
$script:ToolGroupOverrides = @{
    'apply_patch' = 'files'; 'find_files' = 'files'; 'grep' = 'files'; 'diff_text' = 'files'
    'hash_file' = 'files'; 'doc_read' = 'files'; 'code_search' = 'files'; 'repo_map' = 'files'
    'zip_create' = 'files'; 'zip_extract' = 'files'; 'zip_list' = 'files'
    'trash_list' = 'files'; 'trash_restore' = 'files'
    'drive_delete' = 'files'; 'drive_list' = 'files'; 'drive_mkdir' = 'files'; 'drive_read' = 'files'
    'drive_search' = 'files'; 'drive_sync' = 'files'; 'drive_write' = 'files'
    'ssh_exec' = 'shell'; 'scp_fetch' = 'shell'; 'scp_send' = 'shell'
    'run_tests' = 'shell'; 'verify' = 'shell'; 'install_tool' = 'shell'
    'diagnostics' = 'system'; 'dns_lookup' = 'system'; 'dns_reverse' = 'system'
    'whois_lookup' = 'system'; 'traceroute' = 'system'; 'eventlog' = 'system'
    'ops_status' = 'system'; 'port_owner' = 'system'
    'net_clients' = 'system'; 'net_devices' = 'system'; 'net_info' = 'system'; 'net_new' = 'system'
    'net_overview' = 'system'; 'net_probe' = 'system'; 'net_scan' = 'system'; 'net_speed' = 'system'
    'dawn_chat' = 'system'; 'dawn_report' = 'system'; 'dawn_scan' = 'system'; 'dawn_status' = 'system'
    'http_head' = 'web'; 'http_request' = 'web'; 'http_upload' = 'web'
    'crawl_site' = 'web'; 'extract_links' = 'web'
    'link_list' = 'web'; 'link_run' = 'web'; 'link_save' = 'web'
    'rss_add' = 'web'; 'rss_latest' = 'web'
    'image_resize' = 'media'; 'screenshot' = 'media'; 'media_list' = 'media'
    'spotify_next' = 'media'; 'spotify_now' = 'media'; 'spotify_pause' = 'media'
    'spotify_play' = 'media'; 'spotify_previous' = 'media'; 'spotify_search' = 'media'; 'spotify_status' = 'media'
    'plex_on_deck' = 'media'; 'plex_recent' = 'media'; 'plex_search' = 'media'; 'plex_status' = 'media'
    'speak' = 'voice'
    'project_recall' = 'memory'; 'route_findings' = 'memory'
    'agent_backup' = 'agent'; 'ask_agent' = 'agent'; 'ask_coder' = 'agent'; 'ask_helper' = 'agent'
    'crew_list' = 'agent'; 'crew_meeting' = 'agent'
    'mcp_list' = 'agent'; 'mcp_remove' = 'agent'; 'mcp_save' = 'agent'
    'me_profile' = 'agent'; 'me_save' = 'agent'
    'propose' = 'agent'; 'rewind' = 'agent'; 'second_opinion' = 'agent'
    'session_list' = 'agent'; 'session_read' = 'agent'; 'session_tag' = 'agent'
    'skill_save' = 'agent'; 'spawn_agent' = 'agent'; 'spawn_agents' = 'agent'
    'subscribe_add' = 'agent'; 'subscribe_list' = 'agent'; 'subscribe_remove' = 'agent'
    'team_read' = 'agent'; 'team_say' = 'agent'
    'notify_user' = 'comms'
    'csv_to_json' = 'data'; 'json_query' = 'data'; 'json_to_csv' = 'data'
    # The last three the audit found: the ftp pair is file transfer, and `weather`
    # is the one tool in that module without the `weather_` prefix.
    'ftp_fetch' = 'files'; 'ftp_send' = 'files'; 'weather' = 'home'
}

function Get-ToolGroupSpec {
    param([string]$Group)
    foreach ($g in $script:ToolGroupSpecs) { if ($g.id -eq $Group) { return $g } }
    return $null
}

function Get-ToolGroup {
    # Which family one tool belongs to. Explicit entries are checked first, then
    # the prefixes in table order, because `shell` is a tool and `shell_sandbox`
    # is the same family, while `sysinfo` shares no prefix with anything.
    param([string]$Name)

    $n = ([string]$Name).Trim().ToLowerInvariant()
    if (-not $n) { return $script:ToolGroupOther }
    foreach ($g in $script:ToolGroupSpecs) {
        if ($g.explicit -and ($g.explicit -contains $n)) { return $g.id }
    }
    # Names the prefix table cannot read: an app's tool is named after its app
    # (`drive_sync`, `market_risk`), not after its family.
    if ($script:ToolGroupOverrides -and $script:ToolGroupOverrides.ContainsKey($n)) {
        return $script:ToolGroupOverrides[$n]
    }
    foreach ($g in $script:ToolGroupSpecs) {
        foreach ($p in @($g.prefixes)) {
            if ($p -and $n.StartsWith($p)) { return $g.id }
        }
    }
    # An MCP tool is namespaced by its server ("server__tool" or "server_tool");
    # it is its own family, because which server it belongs to is the only thing
    # that predicts it and the group table has no business guessing.
    if ($n -match '^mcp' -or $n -match '__') { return 'mcp' }
    return $script:ToolGroupOther
}

function Get-ToolGroupMap {
    # name -> group, for a set of tools. One pass, so the schema builder can filter
    # without calling Get-ToolGroup for every tool twice.
    param($Tools)
    $map = @{}
    foreach ($t in @($Tools)) {
        $n = [string]$t.name
        if ($n) { $map[$n] = (Get-ToolGroup $n) }
    }
    return $map
}

function Get-ToolRouterCatalog {
    # What the router chooses between: group, one line, keywords, and how many
    # tools it holds. Small enough to send on every request - the whole point.
    param($Tools)

    $counts = @{}
    foreach ($t in @($Tools)) {
        $g = Get-ToolGroup ([string]$t.name)
        if (-not $counts.ContainsKey($g)) { $counts[$g] = 0 }
        $counts[$g]++
    }
    $out = @()
    foreach ($g in $script:ToolGroupSpecs) {
        $n = 0
        if ($counts.ContainsKey($g.id)) { $n = $counts[$g.id] }
        if ($n -eq 0) { continue }
        $out += [pscustomobject]@{
            group       = $g.id
            description = $g.description
            keywords    = [object[]]@($g.keywords)
            tools       = $n
        }
    }
    # A plain array, not ,@($out): the wrapped form hands the whole array to a
    # piped ForEach-Object as one item, which is a trap this codebase has hit.
    return @($out)
}

function Get-ToolRouterText {
    # The compact catalogue as one line per group, for a prompt. Roughly 40 tokens
    # per group rather than the ~40 tokens per *tool* the full schemas cost.
    param($Tools)
    $lines = @()
    foreach ($g in (Get-ToolRouterCatalog $Tools)) {
        $lines += ('- ' + $g.group + ': ' + $g.description + ' (' + $g.tools + ' tools)')
    }
    return ($lines -join "`n")
}

function Select-ToolGroups {
    # Which groups a request needs, decided from its words.
    #
    # Deliberately deterministic. The obvious reading of "let the model choose a
    # group" is a second chat call, and that would add a round-trip to every turn -
    # the exact latency this work exists to remove, and paid again on every step of
    # a run. Scoring the objective against the catalogue costs microseconds, needs
    # no tokens, and the tool names and descriptions already carry the vocabulary
    # (30-tools.ps1 wrote them to say when to use them). A weak result does not
    # fall through to "offer everything": it returns `minimal`, which is the core
    # ten plus tools_search, so a wrong guess costs one search call rather than a
    # 60k prompt.
    param([string]$Text, [int]$MaxGroups = 2, $Tools = $null)

    $t = ([string]$Text).Trim().ToLowerInvariant()
    if (-not $t) { return [pscustomobject]@{ groups = @(); why = 'empty request' } }

    $words = @($t -split '[^a-z0-9]+' | Where-Object { $_.Length -ge 2 } | Select-Object -Unique)
    # Domain synonyms, because people say "email" and the tool says "mail", and
    # say "container" when the family is called docker.
    $syn = @{
        email = @('mail'); emails = @('mail'); mailbox = @('mail'); inbox = @('mail')
        container = @('docker'); containers = @('docker'); compose = @('docker')
        repo = @('git'); repository = @('git'); branch = @('git')
        folder = @('file'); folders = @('file'); directory = @('file'); code = @('file')
        picture = @('image'); pictures = @('image'); photo = @('image'); photos = @('image')
        clock = @('time'); now = @('time'); date = @('time')
        restart = @('docker', 'system'); logs = @('docker', 'system')
        play = @('games'); game = @('games')
        whatsapp = @('comms'); notification = @('comms')
    }
    $expanded = @($words)
    foreach ($w in $words) { if ($syn.ContainsKey($w)) { $expanded += $syn[$w] } }
    $words = @($expanded | Select-Object -Unique)

    $catalog = @(Get-ToolRouterCatalog $Tools)
    $ranked = @()
    foreach ($g in $catalog) {
        $score = 0
        $hits = @()
        foreach ($k in @($g.keywords)) {
            $kw = ([string]$k).ToLowerInvariant()
            if (-not $kw) { continue }
            foreach ($w in $words) {
                # Exact match scores double, and prefix matching only runs both ways
                # for words of four letters or more. Without those two rules "what"
                # matches "whatsapp" and "me" matches "message", which routed a plain
                # question about the meaning of life to comms.
                if ($w -eq $kw) { $score += 2; $hits += $w; break }
                if ($kw.Length -ge 4 -and $w.Length -ge 4 -and $w.StartsWith($kw)) {
                    $score += 1
                    $hits += $w
                    break
                }
            }
        }
        if ($score -gt 0) { $ranked += [pscustomobject]@{ group = $g.group; score = $score; hits = @($hits) } }
    }

    if (-not $ranked.Count) { return [pscustomobject]@{ groups = @(); why = 'no group matched' } }

    $top = @($ranked | Sort-Object -Property @{ Expression = { $_.score }; Descending = $true }, @{ Expression = { $_.group } } |
            Select-Object -First ([Math]::Max(1, $MaxGroups)))
    return [pscustomobject]@{
        groups = [string[]]@($top | ForEach-Object { $_.group })
        why    = ('matched ' + (($top | ForEach-Object { $_.group + '(' + $_.score + ')' }) -join ', '))
    }
}

# ---- remembering the choice -------------------------------------------------
# Per project rather than per run: a chat is continued under its project, so the
# choice survives every message without the UI resending it. One small JSON file,
# because this is a preference, not state worth a table.

$script:ToolScopeStorePath = $null

function Get-ToolScopeStorePath {
    if ($script:ToolScopeStorePath) { return $script:ToolScopeStorePath }
    $root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    if (-not (Test-Path -LiteralPath $root)) { $root = '/app' }
    $dir = Join-Path $root 'jobs'
    $script:ToolScopeStorePath = Join-Path $dir 'tool-scopes.json'
    return $script:ToolScopeStorePath
}

function Read-ToolScopeStore {
    $p = Get-ToolScopeStorePath
    try {
        if (Test-Path -LiteralPath $p -PathType Leaf) {
            $raw = Get-Content -LiteralPath $p -Raw -ErrorAction Stop
            $map = @{}
            foreach ($e in ($raw | ConvertFrom-Json).PSObject.Properties) { $map[$e.Name] = [string]$e.Value }
            return $map
        }
    } catch { }
    return @{}
}

function Get-ChatToolScope {
    param($S, [string]$Key)
    $k = ([string]$Key).Trim()
    if (-not $k) { $k = 'default' }
    $map = Read-ToolScopeStore
    if ($map.ContainsKey($k)) { return [string]$map[$k] }
    return ''
}

function Set-ChatToolScope {
    param($S, [string]$Key, [string]$Scope)
    $k = ([string]$Key).Trim()
    if (-not $k) { $k = 'default' }
    $p = Get-ToolScopeStorePath
    $map = Read-ToolScopeStore
    $map[$k] = [string]$Scope
    try {
        $dir = Split-Path $p -Parent
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Set-Content -LiteralPath $p -Value ($map | ConvertTo-Json -Depth 3) -Encoding utf8
    } catch { }
}

# ---- settings and logging ---------------------------------------------------
# Read from the environment with defaults, so a container can tune this without a
# settings key for every knob. Every one of them is optional.

function Test-ToolRoutingEnabled {
    $v = [string]$env:DEBBIE_TOOL_ROUTING_ENABLED
    if (-not $v) { return $true }
    return -not ($v -match '^(0|false|no|off)$')
}

function Get-ToolRoutingLimit {
    param([string]$Name, [int]$Default, [int]$Min = 1, [int]$Max = 1000)
    $v = 0
    # Not "$env:$Name": a colon after a variable name starts a scope qualifier, so
    # that is a parse error rather than an environment lookup.
    try { $v = [int]([Environment]::GetEnvironmentVariable($Name)) } catch { $v = 0 }
    if ($v -lt $Min -or $v -gt $Max) { return $Default }
    return $v
}

function Write-ToolRouteLog {
    # Off by default: a line per turn is noise in normal use. Write-Verbose keeps it
    # available to anyone running with -Verbose, and DEBBIE_ROUTING_LOG=/path makes
    # it a file so "why was that tool missing" is answerable after the fact.
    param([string]$Line)
    if (-not $Line) { return }
    Write-Verbose $Line
    $path = [string]$env:DEBBIE_ROUTING_LOG
    if (-not $path) { return }
    try {
        $dir = Split-Path $path -Parent
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Add-Content -LiteralPath $path -Value ((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') + ' ' + $Line)
    } catch { }
}

# ---- scopes -----------------------------------------------------------------
# A scope is the set of families a chat or process is allowed to see. It is
# decided once, by whoever knows what the chat is for, and it is the layer above
# routing: the router only ever chooses inside it.
#
# Scoping is what stops a reply chat wandering into the filesystem. Routing only
# makes each turn cheaper; scope makes the wrong tool absent, which is the thing
# that actually changes behaviour over a long conversation.

$script:ToolScopes = @(
    @{ id = 'auto';    groups = @();                                            description = 'Every family; the router chooses per turn' }
    @{ id = 'web';     groups = @('web');                                       description = 'Fetching pages, feeds and search results' }
    @{ id = 'mail';    groups = @('mail');                                      description = 'Reading, searching and sending email' }
    @{ id = 'comms';   groups = @('comms');                                     description = 'Chat and notifications only' }
    @{ id = 'files';   groups = @('files', 'shell');                            description = 'Reading, writing and running things locally' }
    @{ id = 'code';    groups = @('files', 'shell', 'git');                      description = 'A coding chat: files, shell and git' }
    @{ id = 'system';  groups = @('system', 'docker');                           description = 'Processes, ports, services and containers' }
    @{ id = 'media';   groups = @('media');                                      description = 'Images, screenshots and vision' }
    @{ id = 'voice';   groups = @('voice');                                      description = 'Speech in and out' }
    @{ id = 'memory';  groups = @('memory');                                     description = 'Recall, notes and the RAG index' }
    @{ id = 'games';   groups = @('games');                                      description = 'The Game House and the bundled games' }
    @{ id = 'world';   groups = @('world');                                      description = 'MUD sessions and the atlas' }
    @{ id = 'store';   groups = @('store');                                      description = 'Installing and publishing apps' }
    @{ id = 'agent';   groups = @('agent');                                      description = 'Apps, skills, routines and plans' }
)

# Tools every scope keeps, because they are the escape hatch and cost almost
# nothing. `time` is here because "what time is it" must never need routing.
$script:ToolScopeAlways = @('tools_search', 'tools_run', 'time')

# Scopes for the app families. Kept beside the others so a surface can name one
# without the table above growing another row of unrelated concerns.
$script:ToolScopes += @(
    @{ id = 'money';    groups = @('money');                        description = 'Trading and investing only' }
    @{ id = 'home';     groups = @('home');                         description = 'The house, its sensors and the calendar' }
    @{ id = 'data';     groups = @('data');                         description = 'Calculators, conversions and SQL' }
    @{ id = 'browser';  groups = @('browser', 'web');               description = 'Drive a browser, and read the web it fetches' }
    @{ id = 'vm';       groups = @('vm', 'shell');                  description = 'Throwaway containers and VMs' }
)

function Get-ToolScope {
    param([string]$Name)
    $n = ([string]$Name).Trim().ToLowerInvariant()
    foreach ($s in $script:ToolScopes) { if ($s.id -eq $n) { return $s } }
    return $null
}

function Get-ToolScopeDefault {
    # What a surface gets when nobody has said otherwise. The schedule name is the
    # only signal a routine carries about its purpose, and these are the ones the
    # app creates itself; anything unknown is `auto`, which routes.
    param([string]$Surface, [string]$Objective)

    $s = ([string]$Surface).Trim().ToLowerInvariant()
    switch -Wildcard ($s) {
        'admin-chat'   { return 'comms' }
        'replies'      { return 'comms' }
        'email'        { return 'mail' }
        'mud*'         { return 'world' }
        'trade*'       { return 'web' }
        '121*'         { return 'web' }
        'games*'       { return 'games' }
        ''             { return 'auto' }
        default        { return 'auto' }
    }
}

function Resolve-ToolScope {
    # Precedence: what the job was given, then the surface's default, then auto.
    # A scope name nobody knows is not an error - it falls back rather than
    # throwing, because a stale schedules.json must not stop a run.
    param([string]$Name, [string]$Surface, [string]$Objective)

    $s = Get-ToolScope $Name
    if ($s) { return $s }
    $d = Get-ToolScopeDefault -Surface $Surface -Objective $Objective
    $s = Get-ToolScope $d
    if ($s) { return $s }
    return (Get-ToolScope 'auto')
}

function Test-ToolInScope {
    # One tool against a scope. An empty group list means `auto`, which takes
    # everything; the always-list applies to every scope including auto.
    param([string]$ToolName, $ScopeGroups)

    $n = ([string]$ToolName).Trim()
    if (-not $n) { return $false }
    if ($script:ToolScopeAlways -contains $n) { return $true }
    $groups = @($ScopeGroups)
    if (-not $groups.Count) { return $true }
    return ($groups -contains (Get-ToolGroup $n))
}

# ---- schema cache -----------------------------------------------------------
# The OpenAI tools array is rebuilt and re-serialised on every model turn, and at
# 150 tools that is tens of kilobytes of JSON per step. The array only changes
# when a module, an MCP server or the enabled set does, so it is cached for the
# same five minutes python-apps.psm1 already uses for Get-AgentTools - short
# enough that installing an app is noticed without a restart, long enough that a
# twenty-step run builds it once.
$script:ToolSchemaCache = @{}
$script:ToolSchemaCacheAt = [datetime]::MinValue
# A minute, not five: installing an app or reconnecting an MCP server changes the
# inventory, and a stale schema is a model calling a tool that no longer exists (or
# missing one that now does). A minute is cheap because a run builds the array once
# per scope and reuses it for every step of that run.
$script:ToolSchemaCacheTtl = [TimeSpan]::FromMinutes(1)
$script:ToolSchemaGeneration = 0

function Get-AgentToolSchemaCached {
    param($A, [string[]]$Groups = @(), [string]$Privacy = 'any', [string]$ToolProfile = '')

    # The key carries the inventory size and a generation counter as well as the
    # request: keyed only on groups/privacy/profile it would keep serving the tool
    # set of an app that has since been uninstalled.
    $n = 0
    try { if ($A -and $A.FeatureTools) { $n = @(To-Array $A.FeatureTools).Count } } catch { $n = 0 }
    $key = ((@($Groups) | Sort-Object -Unique) -join ',') + '|' +
        $Privacy.ToLowerInvariant() + '|' + $ToolProfile.ToLowerInvariant() + '|' +
        $n + '|' + $script:ToolSchemaGeneration

    $now = [datetime]::UtcNow
    if (($now - $script:ToolSchemaCacheAt) -gt $script:ToolSchemaCacheTtl) {
        $script:ToolSchemaCache = @{}
        $script:ToolSchemaCacheAt = $now
    }
    if ($script:ToolSchemaCache.ContainsKey($key)) { return $script:ToolSchemaCache[$key] }

    $built = @(Get-AgentToolSchema $A -Groups $Groups -Privacy $Privacy -ToolProfile $ToolProfile)
    $script:ToolSchemaCache[$key] = $built
    return $built
}

function Clear-ToolSchemaCache {
    # Called when the inventory is known to have changed - a settings save, an app
    # install or an MCP reconnect. The generation counter is what makes an already
    # computed key stop matching.
    $script:ToolSchemaCache = @{}
    $script:ToolSchemaCacheAt = [datetime]::MinValue
    $script:ToolSchemaGeneration = $script:ToolSchemaGeneration + 1
}
