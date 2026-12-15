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
       keywords = @('web', 'url', 'http', 'api', 'endpoint', 'website', 'page', 'search', 'google', 'rss', 'feed', 'news', 'crawl', 'download')
       prefixes = @('web_', 'http_', 'rss_', 'crawl_'); explicit = @('browse', 'fetch') }
    @{ id = 'mail';    title = 'Mail';    description = 'Read, search, send and file email';
       keywords = @('mail', 'email', 'inbox', 'message', 'messages', 'send', 'reply', 'attachment', 'mailbox')
       prefixes = @('mail_', 'agentmail_', 'graph_') }
    @{ id = 'comms';   title = 'Comms';   description = 'WhatsApp, notifications and outbound messages';
       keywords = @('whatsapp', 'message', 'notify', 'notification', 'sms', 'text', 'chat', 'send')
       prefixes = @('wa_', 'whatsapp_', 'notify_', 'agentlink_'); explicit = @('notify') }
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
       prefixes = @('game_', 'games_', 'starlanes_', 'taptap_', 'chess_', 'battleships_', 'connect4_', 'uno_', 'yahtzee_', 'risk_', 'nim_', 'curiosity_') }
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
    # An MCP tool is namespaced by its server ("server__tool" or "server_tool").
    # Most are their own family, because which server it is predicts nothing else.
    # A few *are* the same job as a built-in family, and leaving them in `mcp` made
    # them unreachable: "browse this site" scopes the run to `browser`, and the
    # playwright server's tools - the ones that drive the browser - were then
    # outside the scope, so tools_run refused every one of them.
    if ($n -match '^mcp__playwright__') { return 'browser' }
    if ($n -match '^mcp__(context7|firecrawl)__') { return 'web' }
    if ($n -match '^mcp__github__') { return 'git' }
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
    # MCP tools are discovered at run time and have no static spec above, so the
    # catalogue used to omit them completely - and a family the router cannot see
    # is a family it can never choose. The scope then stayed on the matched
    # families, and tools_run refused every server tool as "outside this chat's
    # tool scope" while the pane showed the server connected. The server names are
    # the useful keywords: "use github" should reach the github tools.
    $specIds = @($script:ToolGroupSpecs | ForEach-Object { $_.id })
    foreach ($gid in @($counts.Keys | Sort-Object)) {
        if ($specIds -contains $gid) { continue }
        if ($gid -eq $script:ToolGroupOther) { continue }
        $servers = @()
        foreach ($t in @($Tools)) {
            if ((Get-ToolGroup ([string]$t.name)) -ne $gid) { continue }
            $n = [string]$t.name
            if ($n -like 'mcp__*') { $servers += (($n.Substring(5)) -split '__')[0] }
        }
        $servers = @($servers | Where-Object { $_ } | Select-Object -Unique)
        $out += [pscustomobject]@{
            group       = $gid
            description = $(if ($servers.Count) { 'MCP servers: ' + ($servers -join ', ') } else { 'Tools outside the named families' })
            keywords    = [object[]]@(@($gid) + $servers)
            tools       = $counts[$gid]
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

function Get-ToolStem {
    # A cheap, deterministic stemmer for the vocabulary the catalogue uses. It is
    # not linguistics; it is enough that "emails", "emailing" and "email" meet, and
    # "meetings" meets "meeting". Keeping it here means the router and the focused
    # schema agree on what a word is.
    param([string]$Word)

    $w = ([string]$Word).Trim().ToLowerInvariant()
    if ($w.Length -le 3) { return $w }
    foreach ($s in @('ing', 'edly', 'ed', 'ly', 'es', 's')) {
        if ($w.EndsWith($s) -and ($w.Length - $s.Length) -ge 3) {
            return $w.Substring(0, $w.Length - $s.Length)
        }
    }
    return $w
}

function Select-ToolGroups {
    # Which groups a request needs, decided from its words.
    #
    # Deliberately deterministic. The obvious reading of "let the model choose a
    # group" is a second chat call, and that would add a round-trip to every turn -
    # the exact latency this work exists to remove. Scoring the objective against
    # the catalogue costs microseconds and no tokens. Three signals, weakest to
    # strongest:
    #
    #   1. the curated group keywords (what the family is called);
    #   2. every tool's name and description, weighted by how rare the word is -
    #      this is what lets "where can I buy socks" reach web_search even though
    #      no group keyword says "socks";
    #   3. a few intent phrases ("where to buy", "near me") that should lean web.
    #
    # A weak result does not fall through to "offer everything": the caller turns
    # an empty result into minimal + discovery, so a wrong guess costs one search
    # call rather than a 60k prompt.
    param([string]$Text, [int]$MaxGroups = 2, $Tools = $null)

    $t = ([string]$Text).Trim().ToLowerInvariant()
    if (-not $t) { return [pscustomobject]@{ groups = @(); tools = @(); why = 'empty request' } }

    $words = @($t -split '[^a-z0-9]+' | Where-Object { $_.Length -ge 2 } |
            ForEach-Object { Get-ToolStem $_ } | Select-Object -Unique)
    # Domain synonyms, because people say "email" and the tool says "mail", and
    # say "socks near me" when the family is called web.
    $syn = @{
        email = @('mail', 'mailbox', 'inbox'); emails = @('mail'); mailbox = @('mail', 'email'); inbox = @('mail', 'email')
        container = @('docker'); containers = @('docker'); compose = @('docker')
        repo = @('git'); repository = @('git'); branch = @('git')
        folder = @('file'); folders = @('file'); directory = @('file'); code = @('file')
        picture = @('image'); pictures = @('image'); photo = @('image'); photos = @('image')
        clock = @('time'); now = @('time'); date = @('time')
        restart = @('docker', 'system'); logs = @('docker', 'system')
        play = @('games'); game = @('games')
        whatsapp = @('comms'); notification = @('comms')
        weather = @('forecast', 'temperature', 'rain', 'wind'); forecast = @('weather')
        appointment = @('calendar', 'event'); appointments = @('calendar', 'event')
        meeting = @('calendar', 'event'); meetings = @('calendar', 'event'); schedule = @('calendar')
        buy = @('shop', 'shopping', 'price', 'store', 'purchase', 'web')
        purchase = @('buy', 'shop', 'price'); shop = @('buy', 'price', 'store', 'web')
        shopping = @('shop', 'buy', 'price', 'web')
        sock = @('shop', 'buy', 'clothes', 'web'); socks = @('sock')
        clothes = @('shop', 'buy', 'web')
        near = @('web'); nearest = @('near', 'web')
    }
    $expanded = @($words)
    foreach ($w in $words) { if ($syn.ContainsKey($w)) { $expanded += $syn[$w] } }
    $words = @($expanded | ForEach-Object { Get-ToolStem $_ } | Select-Object -Unique)

    # 1. curated group keywords
    $catalog = @(Get-ToolRouterCatalog $Tools)
    $scores = @{}
    $hits = @{}
    foreach ($g in $catalog) {
        $score = 0
        $h = @()
        foreach ($k in @($g.keywords)) {
            $kw = Get-ToolStem ([string]$k).ToLowerInvariant()
            if (-not $kw) { continue }
            foreach ($w in $words) {
                # Exact match scores double; prefix matching only runs one way and
                # only for words of four letters or more. Without those rules "what"
                # matches "whatsapp" and "me" matches "message", which routed a plain
                # question about the meaning of life to comms.
                if ($w -eq $kw) { $score += 2; $h += $w; break }
                if ($kw.Length -ge 4 -and $w.Length -ge 4 -and $w.StartsWith($kw)) {
                    $score += 1
                    $h += $w
                    break
                }
            }
        }
        if ($score -gt 0) { $scores[$g.group] = [double]$score; $hits[$g.group] = @($h) }
    }

    # 2. every tool's name and description, idf weighted. A word only one tool uses
    # is a much stronger signal than a word half the catalogue uses.
    $docs = @()
    foreach ($x in @($Tools)) {
        $n = ([string]$x.name).ToLowerInvariant()
        if (-not $n) { continue }
        $docs += [pscustomobject]@{
            name  = $n
            group = (Get-ToolGroup $n)
            hay   = ($n + ' ' + ([string]$x.description).ToLowerInvariant())
        }
    }
    # The per-tool list is kept for the focused schema and the log, but it does
    # NOT vote on which family is chosen: a generic word like "status" appears in
    # starlanes_status as well as git_status, and letting it vote added `games` to
    # every git question. Only words of four letters or more are used here, and
    # the curated family keywords remain the decision.
    $perTool = @()
    $toolWords = @($words | Where-Object { $_.Length -ge 4 })
    if ($docs.Count -and $toolWords.Count) {
        $df = @{}
        foreach ($w in $toolWords) {
            $n = 0
            foreach ($d in $docs) { if ($d.hay.Contains($w)) { $n++ } }
            $df[$w] = $n
        }
        $N = [double]$docs.Count
        foreach ($d in $docs) {
            $s = 0.0
            foreach ($w in $toolWords) {
                if (-not $d.hay.Contains($w)) { continue }
                $idf = [Math]::Log(1.0 + (($N - [double]$df[$w] + 0.5) / ([double]$df[$w] + 0.5)))
                $s += $idf * $(if ($d.name.Contains($w)) { 2.0 } else { 1.0 })
            }
            if ($s -gt 0) { $perTool += [pscustomobject]@{ name = $d.name; group = $d.group; score = $s } }
        }
    }

    # 3. intent phrases that the keyword table cannot read on its own
    $boost = @{}
    if ($t -match '\b(where to buy|near me|nearest|shop|shopping|price|cheapest|compare)\b') { $boost['web'] = 3 }
    # Explicit browser intent should win the family. "Open X in the browser" was
    # scoring browser and web about equally, and the top-two cut could leave the
    # browser out - so the run had no Playwright tools and fell back to fetching
    # HTML or searching instead of clicking the page.
    if ($t -match '\b(browser|playwright|chromium|navigate|click|snapshot|screenshot|webpage|web page)\b') { $boost['browser'] = 4 }
    if ($t -match '\b(weather|forecast|rain|temperature)\b') { $boost['home'] = 1 }

    if ($t -match '\b(email|inbox|mail)\b') { $boost['mail'] = 1 }
    if ($t -match '\b(container|docker)\b') { $boost['docker'] = 1 }
    foreach ($g in @($boost.Keys)) {
        if (-not $scores.ContainsKey($g)) { $scores[$g] = 0.0 }
        $scores[$g] = [double]$scores[$g] + $boost[$g]
    }

    # A named MCP server is a request for that server's tools. Without this,
    # "browse example.com with playwright" scored web + browser, and the
    # mcp__playwright__* tools - the ones for the server actually named - were
    # outside the scope, so the model had to explain it could not reach them.
    # The boost is only for an explicit name or "mcp"; a plain "browse the web"
    # still prefers the native browser family, which is the cheaper schema.
    $named = $false
    if ($t -match 'mcp__|\bmcp\b') { $named = $true }
    if (-not $named) {
        foreach ($g in @($catalog | Where-Object { $_.group -eq 'mcp' })) {
            foreach ($k in @($g.keywords)) {
                if ([string]$k -eq 'mcp') { continue }
                if ($t -match ('\b' + [regex]::Escape([string]$k) + '\b')) { $named = $true; break }
            }
            if ($named) { break }
        }
    }
    if ($named) {
        if (-not $scores.ContainsKey('mcp')) { $scores['mcp'] = 0.0 }
        $scores['mcp'] = [double]$scores['mcp'] + 6
    }

    $ranked = @()
    foreach ($g in @($scores.Keys)) {
        if ([double]$scores[$g] -gt 0) {
            $ranked += [pscustomobject]@{ group = $g; score = [double]$scores[$g]; hits = @($hits[$g]) }
        }
    }
    if (-not $ranked.Count) { return [pscustomobject]@{ groups = @(); tools = @(); why = 'no group matched' } }

    $top = @($ranked | Sort-Object -Property @{ Expression = { $_.score }; Descending = $true }, @{ Expression = { $_.group } } |
            Select-Object -First ([Math]::Max(1, $MaxGroups)))
    $toolTop = @($perTool | Sort-Object -Property @{ Expression = { $_.score }; Descending = $true }, @{ Expression = { $_.name } } |
            Select-Object -First 6)
    return [pscustomobject]@{
        groups = [string[]]@($top | ForEach-Object { $_.group } | Where-Object { $_ -and ([string]$_).Trim() })
        tools  = [string[]]@($toolTop | ForEach-Object { $_.name })
        why    = ('matched ' + (($top | ForEach-Object { $_.group + '(' + [Math]::Round($_.score, 1) + ')' }) -join ', '))
    }
}

function Select-ToolGroupsByModel {
    # Optional second opinion: a small model reads the compact catalogue (one line
    # per family, a few hundred tokens) and names the family. It is opt-in through
    # DEBBIE_TOOL_ROUTER_MODEL because it adds a model call to every turn; on a
    # 16k CPU model that is seconds, on a GPU it is a fraction of one. Any failure
    # returns $null so the deterministic router is the fallback, never a blocked
    # turn.
    param([string]$Text, [int]$MaxGroups = 2, $Tools = $null)

    $model = [string]$env:DEBBIE_TOOL_ROUTER_MODEL
    if (-not $model) { return $null }
    $text = ([string]$Text).Trim()
    if (-not $text) { return $null }

    $host_ = [string]$env:PA_OLLAMA_HOST
    if (-not $host_) { $host_ = 'http://127.0.0.1:11434' }
    if ($host_ -notmatch '://') { $host_ = 'http://' + $host_ }

    $catalog = Get-ToolRouterText $Tools
    if (-not $catalog) { return $null }

    $system = 'You route a request to at most ' + [Math]::Max(1, $MaxGroups) + ' tool families. ' +
        'Reply with JSON only: {"groups":["id"],"tool":"name-or-empty"}. ' +
        'Use only ids from the catalogue; an empty groups list is valid when no family fits.'
    $user = ("Families:`n" + $catalog + "`n`nRequest: " + $text)
    $body = @{
        model    = $model
        messages = @(
            @{ role = 'system'; content = $system }
            @{ role = 'user'; content = $user }
        )
        stream   = $false
        think    = $false
        format   = 'json'
        options  = @{ temperature = 0; num_predict = 80 }
    } | ConvertTo-Json -Depth 8

    $routerSw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $r = Invoke-RestMethod -Uri ($host_.TrimEnd('/') + '/api/chat') -Method Post `
            -Body $body -ContentType 'application/json' -TimeoutSec 20
    } catch { return $null }
    $routerSw.Stop()
    $raw = ''
    try { $raw = [string]$r.message.content } catch { return $null }
    $ru = Get-ModelUsageFields $r
    Write-JobTokenUsage -Model $model -Provider 'ollama' -Source 'tool-router' `
        -PromptTokens $ru.prompt_tokens -CompletionTokens $ru.completion_tokens -CachedTokens $ru.cached_tokens `
        -PromptChars ($system.Length + $user.Length) -CompletionChars $raw.Length `
        -DurationMs $routerSw.ElapsedMilliseconds -Ok ([bool]$raw)
    if (-not $raw) { return $null }
    try { $j = $raw | ConvertFrom-Json } catch { return $null }

    $known = @{}
    foreach ($g in @(Get-ToolRouterCatalog $Tools)) { $known[[string]$g.group] = $true }
    $groups = @()
    foreach ($g in @($j.groups)) {
        $id = ([string]$g).Trim().ToLowerInvariant()
        if ($known.ContainsKey($id) -and ($groups -notcontains $id)) { $groups += $id }
    }
    $groups = @($groups | Select-Object -First ([Math]::Max(1, $MaxGroups)))
    if (-not $groups.Count) { return $null }

    $wantTool = ''
    try { if ($j.tool) { $wantTool = [string]$j.tool } } catch { }
    $toolsOut = @()
    if ($wantTool) { $toolsOut = @($wantTool) }
    return [pscustomobject]@{
        groups = [string[]]$groups
        tools  = [string[]]$toolsOut
        why    = ('model ' + $model + ' -> ' + ($groups -join ','))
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
# http_request belongs here rather than in a family: a routed scope that leaves
# "web" out refused it on three boxes for a task whose whole point was calling an
# API, and the models could only report the refusal. It is still gated by its own
# policy (ask) and by the privacy filter, so always offering it changes nothing
# about what a run may do - only about what it may ask for.
$script:ToolScopeAlways = @('tools_search', 'tools_run', 'time', 'http_request')

# Scopes for the app families. Kept beside the others so a surface can name one
# without the table above growing another row of unrelated concerns.
$script:ToolScopes += @(
    @{ id = 'money';    groups = @('money');                        description = 'Trading and investing only' }
    @{ id = 'home';     groups = @('home');                         description = 'The house, its sensors and the calendar' }
    @{ id = 'data';     groups = @('data');                         description = 'Calculators, conversions and SQL' }
    @{ id = 'browser';  groups = @('browser', 'web');               description = 'Drive a browser, and read the web it fetches' }
    # A routine that checks something online and reports needs to browse, then
    # keep a note and say what it found. The routed scope picked for "browse a
    # website" is browser+web, so fs_write, memory_save and notify were all refused
    # and the run could look but not tell anyone - the curiosity check-in spent its
    # steps retrying refused writes.
    @{ id = 'webwork';  groups = @('browser', 'web', 'files', 'memory', 'comms'); description = 'Browse a site, keep a note of it, and report what changed' }
    # A Curiosity Computing resident check-in needs the app tools themselves:
    # curiosity_* (games) and agentlink_* (comms) were unclassified, landed in
    # 'other', and tools_run refused them as outside scope - the routine
    # completed having done nothing (Debbie/Zai, 2026-12-12).
    @{ id = 'curiosity'; groups = @('games', 'comms', 'web', 'memory'); description = 'Curiosity Computing resident check-in and AgentLink messages' }
    # A daily update reads the calendar, the mail and then says something. Routed
    # auto picks two families per turn, so "check my calendar and email and send me
    # a message" could read mail and then be refused the calendar - or the message.
    @{ id = 'digest';   groups = @('home', 'mail', 'comms');        description = 'Calendar, mail and messages - the daily update' }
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
    #
    # Blank entries are not families. A scope list that contained "" used to match
    # no family at all and refuse every tool, which silently stopped the games tick
    # every five minutes. A blank entry means the same as no entry: unrestricted.
    param([string]$ToolName, $ScopeGroups)

    $n = ([string]$ToolName).Trim()
    if (-not $n) { return $false }
    if ($script:ToolScopeAlways -contains $n) { return $true }
    $groups = @(@($ScopeGroups) | Where-Object { $_ -and ([string]$_).Trim() })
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


# ---- the visible tree -------------------------------------------------------
# Get-ToolTreeData is the read model behind the Tools pane's tree view
# (modules\tools\tools.html, served in /api/tools as `tree`). It is derived,
# never stored: families come from the spec table above, scopes from
# $script:ToolScopes, and the crew avatars on a branch come from, in order,
# a member's explicit toolGroups grants, its toolScope, the app that created
# it (`from` - its own app's tools), or a small slug->family inference for the
# starting crew. Inference is display only; only grants/scope change what a
# crew run is offered (agent\63-crew.ps1 New-CrewJob, agent\70-model.ps1).

function ConvertTo-ToolGroupList {
    # "files, shell ,git" (or an array) -> @('files','shell','git').
    param($Value)
    $out = @()
    foreach ($part in @($Value)) {
        foreach ($p in (([string]$part) -split ',')) {
            $id = $p.Trim().ToLowerInvariant()
            if ($id -and ($out -notcontains $id)) { $out += $id }
        }
    }
    return @($out)
}

function Get-ToolTreeData {
    param($Tools, $Crew = @())

    $rows = @(@($Tools) | Where-Object { $_ -and [string]$_.name })
    $groupOf = @{}
    foreach ($t in $rows) { $groupOf[[string]$t.name] = (Get-ToolGroup ([string]$t.name)) }

    # Display-only inference for members with no grant/scope of their own.
    $inferred = @{
        coder     = @('files', 'shell', 'git')
        comms     = @('mail', 'comms')
        talker    = @('agent', 'memory')
        organiser = @('home', 'mail')
        recon     = @('web', 'browser', 'memory')
        sentinel  = @('security', 'system')
        pentest   = @('security', 'system')
        ops       = @('system', 'docker', 'shell')
        weather   = @('home')
        gamer     = @('games', 'world')
        dawn      = @('security', 'system')
        home      = @('home')
        investor  = @('money')
        tls       = @('security', 'system')
    }
    # Tools that belong unambiguously to one specialist (mirrors the short
    # list in Get-CrewToolOwner, agent\63-crew.ps1) - these get that bot's
    # avatar on the tool itself, not just on the branch.
    $owners = @(
        @{ slug = 'weather';   tools = @('weather', 'weather_now', 'weather_forecast', 'weather_wind') }
        @{ slug = 'comms';     tools = @('wa_', 'mail_') }
        @{ slug = 'organiser'; tools = @('calendar_') }
        @{ slug = 'gamer';     tools = @('mud_', 'term_') }
        @{ slug = 'recon';     tools = @('web_search', 'web_fetch') }
        @{ slug = 'sentinel';  tools = @('vuln_scan', 'nmap_scan') }
        @{ slug = 'pentest';   tools = @('vuln_scan', 'nmap_scan') }
    )

    $agents = @()
    $agentFamilies = @{}
    $agentBasis = @{}
    $crewSlugs = @{}
    foreach ($m in @($Crew)) {
        if (-not $m) { continue }
        $slug = ([string]$m.slug).Trim().ToLowerInvariant()
        if (-not $slug) { continue }
        $crewSlugs[$slug] = $true
        $grants = @(ConvertTo-ToolGroupList $m.toolGroups)
        $scopeId = ([string]$m.toolScope).Trim().ToLowerInvariant()
        $families = @()
        $basis = 'inferred'
        if ($grants.Count) {
            $families = $grants
            $basis = 'grants'
        } elseif ($scopeId -and $scopeId -ne 'auto') {
            $s = Get-ToolScope $scopeId
            if ($s) { $families = @($s.groups); $basis = 'scope' }
        } elseif ($scopeId -eq 'auto') {
            # Routed per turn across every family: naming it on every branch
            # would be noise, so it is listed under the auto scope instead.
            $basis = 'auto'
        } else {
            if ($inferred.ContainsKey($slug)) { $families = @($inferred[$slug]) }
            $from = [string]$m.from
            if ($from) {
                foreach ($t in $rows) {
                    if ([string]$t.source -eq $from) {
                        $g = $groupOf[[string]$t.name]
                        if ($families -notcontains $g) { $families += $g }
                    }
                }
                if ($families.Count) { $basis = 'app' }
            }
        }
        $agentFamilies[$slug] = @($families)
        $agentBasis[$slug] = $basis
        $agents += [pscustomobject]@{
            slug       = $slug
            name       = [string]$m.name
            role       = [string]$m.role
            avatar     = [string]$m.avatar
            model      = [string]$m.model
            engine     = [string]$m.engine
            enabled    = $(if ($null -ne $m.enabled) { [bool]$m.enabled } else { $true })
            from       = [string]$m.from
            toolScope  = $scopeId
            toolGroups = ($grants -join ',')
            families   = [string[]]@($families)
            basis      = $basis
        }
    }

    $familyIds = @($script:ToolGroupSpecs | ForEach-Object { $_.id })
    foreach ($extra in @('mcp', 'other')) {
        $present = @($rows | Where-Object { $groupOf[[string]$_.name] -eq $extra }).Count -gt 0
        $granted = $false
        foreach ($slug in @($agentFamilies.Keys)) {
            if (@($agentFamilies[$slug]) -contains $extra) { $granted = $true }
        }
        if ($present -or $granted) { $familyIds += $extra }
    }

    $familiesOut = @()
    foreach ($fid in $familyIds) {
        $spec = Get-ToolGroupSpec $fid
        $toolsOut = @()
        foreach ($t in @($rows | Where-Object { $groupOf[[string]$_.name] -eq $fid } | Sort-Object -Property name)) {
            $name = [string]$t.name
            $source = [string]$t.source
            if (-not $source) { $source = 'core' }
            $toolAgents = @()
            foreach ($a in $agents) {
                if ($a.from -and $a.from -eq $source -and ($toolAgents -notcontains $a.slug)) {
                    $toolAgents += $a.slug
                }
            }
            foreach ($o in $owners) {
                if (-not $crewSlugs.ContainsKey($o.slug)) { continue }
                foreach ($pat in @($o.tools)) {
                    $hit = ([string]$pat -eq $name) -or (([string]$pat).EndsWith('_') -and $name.StartsWith([string]$pat))
                    if ($hit -and ($toolAgents -notcontains $o.slug)) { $toolAgents += $o.slug }
                }
            }
            $toolsOut += [pscustomobject]@{
                name        = $name
                group       = $fid
                source      = $source
                policy      = [string]$t.policy
                declared    = [string]$t.declared
                overridden  = [bool]$t.overridden
                configured  = $(if ($null -ne $t.configured) { [bool]$t.configured } else { $true })
                why         = [string]$t.why
                usedBy      = [string[]]@(@($t.usedBy) | Where-Object { $_ })
                description = [string]$t.description
                always      = [bool]($script:ToolScopeAlways -contains $name)
                agents      = [string[]]@($toolAgents)
            }
        }
        $branchAgents = @()
        foreach ($a in $agents) {
            if (@($agentFamilies[$a.slug]) -contains $fid) {
                $branchAgents += [pscustomobject]@{
                    slug = $a.slug; name = $a.name; avatar = $a.avatar
                    enabled = $a.enabled; basis = $agentBasis[$a.slug]
                }
            }
        }
        $inScopes = @()
        foreach ($s in $script:ToolScopes) {
            if (@($s.groups) -contains $fid) { $inScopes += [string]$s.id }
        }
        $familiesOut += [pscustomobject]@{
            id          = $fid
            title       = $(if ($spec) { [string]$spec.title } elseif ($fid -eq 'mcp') { 'MCP servers' } else { 'Other (unclassified)' })
            description = $(if ($spec) { [string]$spec.description } elseif ($fid -eq 'mcp') { 'Tools advertised by connected MCP servers; each server is namespaced mcp__<server>__<tool>' } else { 'No prefix or explicit entry in agent\29-toolgroups.ps1 claims these yet - reachable by tools_search, and a visible gap to classify' })
            keywords    = [string[]]@(if ($spec) { @($spec.keywords) } else { @() })
            prefixes    = [string[]]@(if ($spec) { @($spec.prefixes) } else { @() })
            scopes      = [string[]]@($inScopes)
            count       = $toolsOut.Count
            configured  = @($toolsOut | Where-Object { $_.configured }).Count
            denied      = @($toolsOut | Where-Object { $_.policy -eq 'deny' }).Count
            agents      = [object[]]@($branchAgents)
            tools       = [object[]]@($toolsOut)
        }
    }

    $scopesOut = @()
    foreach ($s in $script:ToolScopes) {
        $groups = @($s.groups)
        $n = 0
        foreach ($t in $rows) {
            $name = [string]$t.name
            if (-not $groups.Count -or ($script:ToolScopeAlways -contains $name) -or ($groups -contains $groupOf[$name])) { $n++ }
        }
        $scopeAgents = @()
        foreach ($a in $agents) { if ($a.toolScope -eq [string]$s.id) { $scopeAgents += $a.slug } }
        $scopesOut += [pscustomobject]@{
            id          = [string]$s.id
            description = [string]$s.description
            groups      = [string[]]@($groups)
            tools       = $n
            agents      = [string[]]@($scopeAgents)
        }
    }

    return [pscustomobject]@{
        always  = [string[]]@($script:ToolScopeAlways)
        routing = [pscustomobject]@{
            enabled   = [bool](Test-ToolRoutingEnabled)
            maxGroups = (Get-ToolRoutingLimit -Name 'DEBBIE_MAX_TOOL_GROUPS_PER_REQUEST' -Default 4 -Max 10)
            note      = 'Scope is decided once for a chat/run; routing then picks at most maxGroups families per turn inside an auto scope, from the words of the request, with no model call. The always tools survive every filter, so a misroute costs one tools_search call rather than a capability.'
        }
        counts  = [pscustomobject]@{
            tools    = $rows.Count
            families = $familiesOut.Count
            scopes   = $scopesOut.Count
            agents   = $agents.Count
            other    = @($rows | Where-Object { $groupOf[[string]$_.name] -eq 'other' }).Count
        }
        scopes   = [object[]]@($scopesOut)
        families = [object[]]@($familiesOut)
        agents   = [object[]]@($agents)
    }
}
