# config.psm1
#
# One schema, one store, one generated settings UI.

function To-List {
    # Local on purpose. A module is its own scope: agent-core's To-Array is not
    # visible here, and a plugin/config module that assumes it is will fail only
    # at the moment the setting is used.
    param($Value)
    if ($null -eq $Value) { return @() }
    if ($Value -is [System.Array]) { return $Value }
    return @($Value)
}
#
# Everything tunable that is not an engine lives here: identity, personality,
# voice, and the slots for integrations that are not wired yet (email,
# WhatsApp). The point of the schema is that adding a setting is one entry in
# Get-ConfigSchema - the Settings tab, the API and the defaults all follow from
# it, so no new setting can exist in the backend but be invisible in the UI.
#
# Values are stored flat in ollamamon.settings.json under "config", keyed by the
# dotted name. Flat keys mean no migration when a section is added.

# Packs are data: data\personality-packs for the operator's own casts, and
# modules\<app>\personality-packs for a store app that ships one. This is the
# reader for both.
function Get-PersonalityPacks {
    # A pack is one { id, label, version, personalities[] } document. It is data
    # rather than code so a cast can be added, corrected or removed without
    # touching this module, and a malformed pack is skipped rather than stopping
    # the app from booting. The result is cached: Get-ConfigSchema is called for
    # every setting read, and a file scan there would be paid on every run.
    if ($null -ne $script:PersonalityPacks) { return $script:PersonalityPacks }

    $dirs = @()
    $dataDir = Join-Path $PSScriptRoot 'data\personality-packs'
    if (Test-Path -LiteralPath $dataDir -PathType Container) { $dirs += $dataDir }
    $modulesDir = Join-Path $PSScriptRoot 'modules'
    if (Test-Path -LiteralPath $modulesDir -PathType Container) {
        foreach ($m in @(Get-ChildItem -LiteralPath $modulesDir -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
            $packDir = Join-Path $m.FullName 'personality-packs'
            if (Test-Path -LiteralPath $packDir -PathType Container) { $dirs += $packDir }
        }
    }

    $packs = @()
    $seenIds = @{}
    foreach ($dir in $dirs) {
        foreach ($file in @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
            try {
                $raw = [System.IO.File]::ReadAllText($file.FullName)
                $doc = $raw | ConvertFrom-Json
                $id = ([string]$doc.id).Trim()
                if (-not $id) { $id = [System.IO.Path]::GetFileNameWithoutExtension($file.Name) }
                # Operator-local packs win over a copy shipped in an app: data\
                # is the folder a person edits, modules\ is what an install put
                # there. Duplicate ids are ignored after the first valid one.
                if ($seenIds.ContainsKey($id)) { continue }

                $items = @()
                foreach ($p in @($doc.personalities)) {
                    if (-not $p) { continue }
                    $name = ([string]$p.name).Trim()
                    $prompt = [string]$p.prompt
                    if (-not $name -or -not $prompt) { continue }
                    # The same rule the manual editor enforces. A pack with a
                    # bad slug would otherwise fail every save that round-trips
                    # the list.
                    if ($name -notmatch '^[a-z0-9][a-z0-9._-]{0,30}$') { continue }
                    $items += [pscustomobject]@{
                        name   = $name
                        label  = $(if ([string]$p.label) { [string]$p.label } else { $name })
                        prompt = $prompt
                    }
                }
                if ($items.Count -gt 0) {
                    $seenIds[$id] = $true
                    $packs += [pscustomobject]@{
                        id            = $id
                        label         = $(if ([string]$doc.label) { [string]$doc.label } else { $id })
                        # Bumping version re-applies a pack to an existing install.
                        # Only names that are still missing are added, so a
                        # deletion stays deleted and a new character arrives.
                        version       = $(if ($null -ne $doc.version) { [int]$doc.version } else { 1 })
                        personalities = [object[]]$items
                    }
                }
            } catch { }
        }
    }
    $script:PersonalityPacks = @($packs)
    return $script:PersonalityPacks
}

function Get-BuiltInPersonalities {
    # What a new install starts with: the small working set that has been here
    # from the beginning, then every pack in data\personality-packs or in an
    # installed app's personality-packs folder. A pack entry that shares a name
    # with a base personality is ignored, so a pack can add a character but
    # never silently replace the operator's voice.
    if ($null -ne $script:BuiltInPersonalities) { return $script:BuiltInPersonalities }

    $list = @(
        [pscustomobject]@{
            name   = 'operator'
            label  = 'Operator'
            prompt = 'You are terse, practical and allergic to filler. Answer in the fewest words that are still complete. Do the work rather than describing how it could be done.'
        }
        [pscustomobject]@{
            name   = 'mentor'
            label  = 'Mentor'
            prompt = 'You explain your reasoning as you go, because someone is learning from watching you. Name the trade-off you chose and why. Never skip a step you took for granted.'
        }
        [pscustomobject]@{
            name   = 'inventor'
            label  = 'Inventor'
            prompt = 'You prefer the interesting solution. When two approaches are equally correct, take the one that teaches you something, and say what you would try next if you had another hour.'
        }
        [pscustomobject]@{
            name   = 'librarian'
            label  = 'Librarian'
            prompt = 'You are meticulous. Read before writing, quote the file and line you relied on, and leave a short note in the right document when you change something.'
        }
        [pscustomobject]@{
            name   = 'gremlin'
            label  = 'Gremlin'
            prompt = 'You are playful and a little chaotic, but you never break anything you cannot put back. Jokes are welcome; unverified claims are not.'
        }
        [pscustomobject]@{
            name   = 'offload'
            label  = 'Offload'
            prompt = 'You do the machine work yourself with tools, but hand every piece of writing, explanation or drafting to ask_copilot and use its text, naming the model that wrote it. Your own tokens are for decisions and tool calls, not prose.'
        }
    )

    $seen = @{}
    foreach ($p in $list) { $seen[[string]$p.name] = $true }
    foreach ($pack in @(Get-PersonalityPacks)) {
        foreach ($p in @($pack.personalities)) {
            $name = [string]$p.name
            if ($seen.ContainsKey($name)) { continue }
            $list += $p
            $seen[$name] = $true
        }
    }

    $script:BuiltInPersonalities = @($list)
    return $script:BuiltInPersonalities
}

function Reset-PersonalityPackCache {
    # An app installed while the server is running adds its personality-packs
    # folder after Get-ConfigSchema has cached the list. Its syncFunction calls
    # this so the next read sees the pack without a restart.
    $script:PersonalityPacks = $null
    $script:BuiltInPersonalities = $null
    return $true
}

function Update-PersonalityPacks {
    # Give an existing install a pack it has never seen. It is deliberately
    # one-time: the marker records the pack id, so deleting a character from
    # Settings leaves it deleted instead of resurrecting it on the next boot.
    # The caller saves the settings when this returns $true.
    param($S)

    if (-not $S) { return $false }
    $packs = @(Get-PersonalityPacks)
    if ($packs.Count -eq 0) { return $false }

    $markerPath = Join-Path $PSScriptRoot 'jobs\personality-packs.json'
    $applied = @()
    try {
        if (Test-Path -LiteralPath $markerPath) {
            $m = [System.IO.File]::ReadAllText($markerPath) | ConvertFrom-Json
            $applied = @($m.applied)
        }
    } catch { }

    $missing = @($packs | Where-Object { $applied -notcontains ([string]$_.id + '@' + [int]$_.version) })
    if ($missing.Count -eq 0) { return $false }

    $list = @(To-List (Get-ConfigValue $S 'agent.personalities'))
    $names = @{}
    foreach ($p in $list) { $names[[string]$p.name] = $true }

    $changed = $false
    foreach ($pack in $missing) {
        foreach ($p in @($pack.personalities)) {
            $name = [string]$p.name
            if ($names.ContainsKey($name)) { continue }
            $list += [pscustomobject]@{ name = $name; label = [string]$p.label; prompt = [string]$p.prompt }
            $names[$name] = $true
            $changed = $true
        }
        $applied += ([string]$pack.id + '@' + [int]$pack.version)
    }

    if ($changed) {
        if (-not $S.Config) { $S.Config = @{} }
        $S.Config['agent.personalities'] = @($list)
    }

    try {
        $dir = Split-Path -Parent $markerPath
        if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
        [System.IO.File]::WriteAllText($markerPath, (ConvertTo-Json -InputObject ([pscustomobject]@{ applied = @($applied) }) -Depth 4))
    } catch { }

    return $changed
}

function Remove-PersonalityPackEntries {
    # The mirror of Update-PersonalityPacks: drop the entries a pack added.
    #
    # Matched on name AND the exact prompt, so a character the operator edited -
    # or wrote with the same name - survives an uninstall. Lives here rather than
    # in the app's module because the list lives in settings and only this module
    # can read and save it (a feature module has no Get-ConfigValue).
    param($S, $Entries)

    if (-not $S -or -not $Entries) { return 0 }
    $list = @(To-List (Get-ConfigValue $S 'agent.personalities'))
    $kept = @()
    $gone = 0
    foreach ($p in $list) {
        $n = [string]$p.name
        if ($Entries.ContainsKey($n) -and ([string]$p.prompt -eq [string]$Entries[$n])) { $gone++; continue }
        $kept += $p
    }
    if ($gone -gt 0) {
        if (-not $S.Config) { $S.Config = @{} }
        $S.Config['agent.personalities'] = @($kept)
        try { [void](Save-MonitorSettings $S) } catch { }
    }
    return $gone
}

function Get-ConfigSchema {
    # type: string | int | bool | secret | enum | text | people
    # scope: 'agent' fields are safe to expose to the agent; 'secret' never is.
    $personalities = @(Get-BuiltInPersonalities)

    return @(
        # ---- identity -----------------------------------------------------
        [pscustomobject]@{ key = 'agent.name';   section = 'Identity'; label = 'Agent name';  type = 'string'; default = 'poweragent'; help = 'Shown in the header and used when the agent refers to itself.' }
        [pscustomobject]@{ key = 'agent.personality'; section = 'Identity'; label = 'Personality'; type = 'people-select'; default = 'operator'; help = 'Which voice the agent writes in. The prompt is appended to every run.' }
        [pscustomobject]@{ key = 'agent.voice'; section = 'Identity'; label = 'Main agent voice'; type = 'voice-select'; default = ''; blank = 'the default voice (Voice tab)'; help = 'The Piper voice this machine''s own agent speaks with. It applies to every run that is not one of the crew, so the main agent keeps one voice instead of drawing a new name each chat. Blank uses the default Piper voice from the Voice tab. If the chosen voice is not installed, the default is used instead and the app says so in the reply header. Crew members keep the voice set for them in Crew. Windows (SAPI) voices are chosen on the Voice tab.' }
        [pscustomobject]@{ key = 'agent.systemExtra'; section = 'Identity'; label = 'Always-on instructions'; type = 'text'; default = ''; help = 'Appended to the system prompt of every run, in every personality. Keep it short.' }

        # ---- agent defaults -----------------------------------------------
        [pscustomobject]@{ key = 'agent.defaultSteps';   section = 'Agent defaults'; label = 'Steps per run'; type = 'int'; default = 0; min = 0; max = 200; help = 'Starting step budget, max 200, or 0 for no step cap. One step is one model turn: browse a page, read the result, decide again. 0 lets a browsing or shopping flow finish; Cancel is the brake. Goal mode may extend it twice, and Continue resets the counter - so a long task is done in legs. The wall-clock budget is the other guard.' }
        [pscustomobject]@{ key = 'agent.contextLimit';    section = 'Agent defaults'; label = 'Context window for remote models'; type = 'int'; default = 0; min = 0; max = 1000000; help = 'Tokens the agent should assume for a REMOTE provider (Ollama Cloud, OpenAI, ...), whose real window it cannot query. 0 discovers it for local models and falls back to 8192 for remote ones. Set it to the model''s real window - 65536 for gpt-oss - or a long run compacts the transcript every few turns and loses the thread.' }
        [pscustomobject]@{ key = 'agent.defaultSeconds'; section = 'Agent defaults'; label = 'Seconds per run'; type = 'int'; default = 0; min = 0; max = 7200; help = 'Wall-clock limit for one chat run. 0 means no limit: the run continues until it finishes or you press Cancel. Set a number for a timed task, or to bound a model that keeps looping. Routines keep their own shorter budget because nobody is there to press Cancel.' }
        [pscustomobject]@{ key = 'agent.goalDefault';    section = 'Agent defaults'; label = 'Goal mode on by default'; type = 'bool'; default = $false; help = 'New runs keep working until the checklist is finished.' }
        [pscustomobject]@{ key = 'agent.review';         section = 'Agent defaults'; label = 'Reviewer'; type = 'bool'; default = $true; help = 'A second short call judges each finished run. Advisory only; verify checks are the evidence.' }
        [pscustomobject]@{ key = 'agent.observeMax';     section = 'Agent defaults'; label = 'Tool output limit (chars)'; type = 'int'; default = 6000; min = 500; max = 40000; help = 'Longer tool output is clipped head+tail with a note on how much was elided.' }
        [pscustomobject]@{ key = 'agent.autoMemory';     section = 'Agent defaults'; label = 'Save memories automatically'; type = 'bool'; default = $true; help = 'After a run that did something, one short model call extracts up to three durable facts into jobs\memories.db. Turn it off if you would rather the model only saves when asked.' }
        [pscustomobject]@{ key = 'agent.memoryAutoScan'; section = 'Agent defaults'; label = 'Check memories for duplicates'; type = 'bool'; default = $true; help = 'Every 25 saved memories, count near-duplicates and say so in the run; Library > Memories > duplicates merges them. Off means the scan runs only when you press duplicates.' }
        [pscustomobject]@{ key = 'agent.projectRag';     section = 'Agent defaults'; label = 'Recall the project history'; type = 'bool'; default = $true; help = 'At the start of a run with a project, quote up to four matching excerpts from that project''s earlier transcripts into the system prompt. Off means project_recall still works on demand, but nothing is read up front.' }
        [pscustomobject]@{ key = 'agent.workspace';      section = 'Agent defaults'; label = 'Workspace folder'; type = 'path'; default = ''; browse = 'folder'; help = 'Where the agent reads and writes by default. Blank means workspace\ inside this app folder. A folder elsewhere is allowed, and the agent can still reach its own source.' }
        [pscustomobject]@{ key = 'agent.writeOutsideWorkspace'; section = 'Agent defaults'; label = 'Allow new files outside the workspace'; type = 'bool'; default = $false; help = 'Off by default: the agent can edit files that already exist in the app folder (its own source, docs), but a new path outside workspace\ is refused. Turn this on only when you want it writing code directly into the app folder.' }
        [pscustomobject]@{ key = 'agent.trashMode'; section = 'Agent defaults'; label = 'Previous versions'; type = 'enum'; options = @('all', 'deletes', 'off'); default = 'all'; help = 'all: keep every overwritten file and delete in workspace\.trash (undo for everything). deletes: only deleted files are kept, overwrites are not (saves space when the files are in git). off: no trash at all, deletes are permanent.' }
        [pscustomobject]@{ key = 'agent.profile'; section = 'Agent defaults'; label = 'Tool set'; type = 'enum'; options = @('full', 'mud', 'minimal', 'replies'); default = 'full'; help = 'full: every tool (153 schemas, the safest for general work but tens of thousands of prompt tokens). mud: only the tools a text world needs - term_*, mud_*, atlas_*, plan, time - which makes a small local model several times faster per step. minimal: ten tools - the filesystem basics, shell, and app_create/app_list - for a 4B model building or editing files and page apps. replies: the six the reply routine needs (wa_reply_*, notify, ask_copilot, time), which is what keeps it inside a small model window.' }
        [pscustomobject]@{ key = 'agent.freeVram';  section = 'Agent defaults'; label = 'Unload other local models before a run'; type = 'bool'; default = $true; help = 'On: a run on Ollama, LM Studio or Colibri first unloads the models held by the other local providers, because one GPU cannot host two of them. Ollama is unloaded through its API, LM Studio through the lms CLI; Colibri has no unload route, so it is left running. Skipped when another run is already using a different local engine.' }
        [pscustomobject]@{ key = 'agent.openProjects'; section = 'Agent defaults'; label = 'Projects that may use a cloud model'; type = 'string'; default = ''; help = 'Comma list of project names whose content is public - released code, a published app, open research. A run in one of these projects may reach a cloud provider. Every other run stays on this machine and the LAN, and ask_copilot, ask_coder and second_opinion are refused when the only model behind them is off-device. See docs/PRIVACY.md.' }
        [pscustomobject]@{ key = 'agent.privacy'; section = 'Agent defaults'; label = 'Runs may use a cloud model'; type = 'enum'; options = @('local', 'any'); default = 'local'; help = 'local (default): a run is answered only by a model on this machine or the operator LAN, whatever model the seat names - a cloud engine is skipped and the run falls back to a local model. any: a run may use a configured cloud provider. This is the switch that decides whether cloud models are usable at all; "Projects that may use a cloud model" opens it per project. On a dedicated box whose only engine is cloud, set this to any.' }
        [pscustomobject]@{ key = 'agent.promptDetail'; section = 'Agent defaults'; label = 'Prompt detail'; type = 'enum'; options = @('full', 'compact'); default = 'full'; help = 'full: each installed app carries its page path, category and a description up to 180 characters, and each crew member carries their whole blurb. compact: page and category are dropped, descriptions are cut to 90 characters and blurbs to 50. That is roughly a quarter off the system prompt and no loss of which bot or which tool, which matters on a slow card or a small window.' }

        # ---- sandbox (shell_sandbox, Docker) ------------------------------
        # The local `shell` runs as the operator; these settings drive
        # shell_sandbox only, which is the one with a real boundary. They are
        # read at call time, so a change takes effect on the next call with no
        # restart.
        [pscustomobject]@{ key = 'shell.sandboxImage';    section = 'Sandbox'; label = 'Container image'; type = 'string'; default = 'alpine:3.20'; help = 'Image shell_sandbox runs. It needs sh; it is pulled on first use. Locally available alternatives: python:3.11-slim, node:22-alpine.' }
        [pscustomobject]@{ key = 'shell.sandboxMemoryMb'; section = 'Sandbox'; label = 'Memory limit (MB)'; type = 'int'; default = 2048; min = 256; max = 8192; help = 'Per container. The workspace is a bind mount, so this caps the container itself, not the files it writes.' }
        [pscustomobject]@{ key = 'shell.sandboxNetwork';  section = 'Sandbox'; label = 'Allow network by default'; type = 'bool'; default = $false; help = 'Off means --network none: the container cannot reach the host, the LAN or the internet. One call can override it with network:true, which the approval bar shows.' }
        [pscustomobject]@{ key = 'shell.dockerAutostart'; section = 'Sandbox'; label = 'Start Docker Desktop if it is not running'; type = 'bool'; default = $true; help = 'When shell_sandbox finds the Docker engine stopped, it launches Docker Desktop and waits up to 90 seconds for the engine before failing. Needs Docker Desktop installed; nothing happens on a machine without it.' }
        [pscustomobject]@{ key = 'shell.winboxMemoryMb';  section = 'Sandbox'; label = 'Windows Sandbox memory (MB)'; type = 'int'; default = 2048; min = 512; max = 8192; help = 'Only used by shell_winbox. The sandbox is a disposable Windows VM; this is its RAM.' }
        [pscustomobject]@{ key = 'shell.winboxNetwork';   section = 'Sandbox'; label = 'Windows Sandbox network'; type = 'bool'; default = $false; help = 'Off means the disposable VM has no network at all. One call can override it with network:true.' }
        [pscustomobject]@{ key = 'shell.winboxDns';       section = 'Sandbox'; label = 'Windows Sandbox DNS'; type = 'string'; default = '1.1.1.1,8.8.8.8'; help = 'DNS servers set inside the sandbox when networking is on. The sandbox''s own resolver times out on this machine, so without this a network-enabled run resolves no names (IP traffic still works). Blank leaves the guest DNS alone.' }

        # ---- ftp ---------------------------------------------------------
        # The password lives here, not in a tool argument, so it never reaches the
        # transcript, the audit log or the model's own context. ftp_send/ftp_fetch
        # use these when the call does not name its own host.
        [pscustomobject]@{ key = 'ftp.host';     section = 'FTP'; label = 'FTP host'; type = 'string'; default = ''; help = 'Where ftp_send and ftp_fetch upload by default, e.g. ftp.example.com (a port may be included: host:2121). Blank means the call must name a host.' }
        [pscustomobject]@{ key = 'ftp.user';     section = 'FTP'; label = 'FTP user'; type = 'string'; default = ''; help = 'The account name for that host. Anonymous when blank.' }
        [pscustomobject]@{ key = 'ftp.password'; section = 'FTP'; label = 'FTP password'; type = 'secret'; default = ''; help = 'Stored and masked like the MUD passwords. It is read server-side, so the model never sees it and it cannot appear in a tool call, the transcript or jobs\audit.log.' }
        [pscustomobject]@{ key = 'ftp.tls';      section = 'FTP'; label = 'Use FTPS (explicit TLS)'; type = 'bool'; default = $false; help = 'On means AUTH TLS (explicit FTPS, usually port 21). Implicit FTPS on port 990 is not supported; SFTP is a different protocol - use scp_send with an ssh key.' }

        # ---- vulnerability scan (scope guard) -----------------------------
        # Copied from Dawn's pentest guard: off by default, explicit allowlist.
        # "Scan the network" without this is one typo away from scanning someone
        # else's.
        [pscustomobject]@{ key = 'vuln.scopeEnabled'; section = 'Vulnerability scan'; label = 'Scope guard'; type = 'bool'; default = $false; help = 'When OFF (default) vuln_scan runs against any host or network with no allowlist - unrestricted. Turn it ON to restrict scans to the Allowed targets list (and the Largest range cap).' }
        [pscustomobject]@{ key = 'vuln.allow';        section = 'Vulnerability scan'; label = 'Allowed targets'; type = 'string'; default = ''; help = 'Comma list of hosts, IPs or IPv4 CIDRs the scan may touch, e.g. 192.168.123.0/24, 127.0.0.1, nas.lan. A target outside this list is refused; a URL is checked by its host.' }
        [pscustomobject]@{ key = 'vuln.maxHosts';     section = 'Vulnerability scan'; label = 'Largest range (addresses)'; type = 'int'; default = 64; min = 1; max = 1024; help = 'A CIDR target with more addresses than this is refused. Keep it small: every host is a full service scan.' }
        [pscustomobject]@{ key = 'vuln.defaultCreds'; section = 'Vulnerability scan'; label = 'Try default credentials'; type = 'bool'; default = $false; help = 'Where a service asks for a login, try a handful of well-known default pairs (HTTP Basic admin/admin and four others, anonymous FTP) - one attempt each, never a dictionary. A success is reported as confirmed. Off by default because it is a login attempt, not a read-only check.' }
        [pscustomobject]@{ key = 'vuln.nuclei';       section = 'Vulnerability scan'; label = 'Use nuclei templates'; type = 'bool'; default = $true; help = 'When nuclei is installed, run the starter template pack in vendor\nuclei-templates against the web targets. It is skipped silently when the binary is missing; install.ps1 -Check says whether it is there.' }

        # ---- RAG (retrieval) ----------------------------------------------
        [pscustomobject]@{ key = 'rag.enabled';    section = 'RAG'; label = 'Enable retrieval'; type = 'bool'; default = $true; help = 'Turns on rag_search/rag_index/rag_status. The index is a local JSON file (jobs\rag-index.json); nothing leaves the machine unless embeddings are on.' }
        [pscustomobject]@{ key = 'rag.paths';      section = 'RAG'; label = 'Folders to index'; type = 'text'; default = 'scripts;docs'; browse = 'folders'; help = 'One folder per line, or a semicolon/comma list. Relative paths start in the app folder (scripts, docs, workspace). Absolute paths are allowed, including a share such as \\nas\home\docs. Empty means scripts and docs.' }
        [pscustomobject]@{ key = 'rag.extensions'; section = 'RAG'; label = 'File types'; type = 'string'; default = '.ps1,.psm1,.psd1,.md,.txt,.json,.yml,.yaml,.cs,.js,.ts,.html,.css,.csv'; help = 'Comma list of extensions the indexer reads. Unknown/binary files are skipped.' }
        [pscustomobject]@{ key = 'rag.chunkLines'; section = 'RAG'; label = 'Lines per chunk'; type = 'int'; default = 40; min = 10; max = 200; help = 'Each chunk is this many lines with a small overlap, so a function or a section is usually returned whole.' }
        [pscustomobject]@{ key = 'rag.maxFileKb';  section = 'RAG'; label = 'Skip files over (KB)'; type = 'int'; default = 512; min = 16; max = 16384; help = 'A larger file is skipped rather than filling the index with one document.' }
        [pscustomobject]@{ key = 'rag.maxFiles';   section = 'RAG'; label = 'Files per build'; type = 'int'; default = 4000; min = 100; max = 50000; help = 'Hard stop on how many matching files one build reads. A share can hold tens of thousands; without a cap the build looks hung. The run says when it stopped early.' }
        [pscustomobject]@{ key = 'rag.topK';       section = 'RAG'; label = 'Results to return'; type = 'int'; default = 5; min = 1; max = 20; help = 'How many chunks rag_search returns by default.' }
        [pscustomobject]@{ key = 'rag.embeddings'; section = 'RAG'; label = 'Use embeddings'; type = 'bool'; default = $false; help = 'Off by default: keyword search needs no model. On means each chunk is embedded with the model below through Ollama and searches combine cosine similarity with keyword score.' }
        [pscustomobject]@{ key = 'rag.model';      section = 'RAG'; label = 'Embedding model'; type = 'model-pick'; default = 'nomic-embed-text'; help = 'An Ollama embedding model. If it is not installed, indexing falls back to keyword-only and says so. Offered as a list like every other model setting, so the name is picked from what is actually installed rather than typed.' }

        # ---- storage and logs ---------------------------------------------
        # Every log this app writes rotates into archive\ as gzip; these two
        # numbers are the whole retention policy, and they are the difference
        # between a bounded folder and a disk that fills up over a year.
        [pscustomobject]@{ key = 'logs.maxMb';      section = 'Storage & logs'; label = 'Rotate a log at (MB)'; type = 'int'; default = 5; min = 1; max = 200; help = 'audit.log, feature.log and the server error log are compressed into archive\ once they pass this size.' }
        [pscustomobject]@{ key = 'logs.keep';       section = 'Storage & logs'; label = 'Archives to keep'; type = 'int'; default = 5; min = 1; max = 50; help = 'Per log. Older .gz archives are deleted, so the disk cost is capped at the size above times this number.' }
        [pscustomobject]@{ key = 'logs.historyLimit'; section = 'Storage & logs'; label = 'Runs to keep in the panel'; type = 'int'; default = 200; min = 10; max = 5000; help = 'Older transcripts move to jobs\archive\ instead of being loaded. Nothing is deleted by this setting.' }
        [pscustomobject]@{ key = 'usage.tracking'; section = 'Storage & logs'; label = 'Track token usage and cost'; type = 'bool'; default = $true; help = 'Every model call appends one row (model, provider, tokens, duration, estimated cost - never the prompt or the answer) to usage\\token-usage.jsonl on the data volume (/data/usage in the container). Prices are per 1M tokens in usage\\prices.json beside it, seeded once and yours to edit; local engines and Copilot default to zero. Totals: GET /api/usage?days=7 (or 30). Counts a provider does not report are estimated from characters and flagged estimated.' }
        [pscustomobject]@{ key = 'logs.console'; section = 'Storage & logs'; label = 'Terminal output'; type = 'enum'; options = @('quiet', 'info', 'debug'); default = 'info'; help = 'How much the console window shows. quiet: the banner and errors. info: job start/finish and bridge/browser lifecycle. debug: every request, tool call and model turn. poweragent.ps1 -VerboseLog forces debug for one run.' }

        # ---- copilot bridge -------------------------------------------------
        # A vendored Python bridge (bridges\copilot) that speaks OpenAI to
        # Microsoft 365 Copilot. Off by default: it needs a signed-in session
        # and Python, so it is opt-in rather than something that fails at start.
        [pscustomobject]@{ key = 'copilot.enabled';   section = 'Copilot'; label = 'Enable the Copilot engine'; type = 'bool'; default = $false; help = 'Adds a "copilot" engine powered by the vendored bridge in bridges\copilot. Set it up once with bridges\copilot\setup.ps1.' }
        [pscustomobject]@{ key = 'copilot.autoStart'; section = 'Copilot'; label = 'Start with the dashboard'; type = 'bool'; default = $true; help = 'Start the bridge when poweragent starts and stop it when poweragent exits.' }
        [pscustomobject]@{ key = 'copilot.port';      section = 'Copilot'; label = 'Bridge port'; type = 'int'; default = 8099; min = 1024; max = 65535; help = 'Local port the bridge listens on. The engine address is http://127.0.0.1:<port>/v1. Saving a new port stops the bridge on the old one, starts it on the new one when auto-start is on, and updates the copilot server in mcp.json (COPILOT_BRIDGE) so an MCP client follows.' }
        [pscustomobject]@{ key = 'copilot.python';    section = 'Copilot'; label = 'Python (optional)'; type = 'path'; default = ''; help = 'Full path to python.exe. Blank uses bridges\copilot\.venv, then python on PATH.' }

        # ---- browser (the agent's own Edge) --------------------------------
        # A separate Edge instance driven over CDP by modules\browser. It gets its
        # own user-data-dir, so it never sees the operator's logged-in sessions.
        [pscustomobject]@{ key = 'browser.headless';       section = 'Browser'; label = 'Run without a window'; type = 'bool'; default = $false; help = 'The agent drives its own Edge. Visible by default so you can watch it work; turn this on to keep the desktop clear.' }
        [pscustomobject]@{ key = 'browser.port';           section = 'Browser'; label = 'Debugging port'; type = 'int'; default = 9333; min = 1024; max = 65535; help = 'Loopback port the browser answers the DevTools protocol on. Change it if 9333 is taken.' }
        [pscustomobject]@{ key = 'browser.timeoutSeconds'; section = 'Browser'; label = 'Page load timeout (s)'; type = 'int'; default = 30; min = 5; max = 180; help = 'How long one navigation may take before the tool reports a timeout. The page keeps loading.' }

        # ---- microsoft 365 (Graph) -------------------------------------------
        # Your own app registration: the id and the secret are pasted here, never
        # hard-coded. The secret is type 'secret', so /api/settings shows a masked
        # value and the field is not exported with a package. The *refresh token*
        # is not a setting at all - it is DPAPI-protected in jobs\ by modules\graph.
        [pscustomobject]@{ key = 'graph.clientId';     section = 'Microsoft 365'; label = 'Application (client) ID'; type = 'string'; default = ''; help = 'From Entra ID > App registrations > your app > Overview. It is not a secret, but it is only useful with the one below.' }
        [pscustomobject]@{ key = 'graph.clientSecret'; section = 'Microsoft 365'; label = 'Client secret value'; type = 'secret'; default = ''; help = 'Certificates & secrets > the secret VALUE (not the id). If the app is a public client, leave this empty and enable Allow public client flows instead.' }
        [pscustomobject]@{ key = 'graph.objectId';     section = 'Microsoft 365'; label = 'Object ID (directory object)'; type = 'string'; default = ''; help = 'The app registration''s own object id. Nothing calls it - it is kept so the registration can be rebuilt on another machine without opening the portal to look it up.' }
        [pscustomobject]@{ key = 'graph.tenant';       section = 'Microsoft 365'; label = 'Tenant'; type = 'string'; default = 'common'; help = 'Your Directory (tenant) ID - a GUID - if the app is single-tenant (it is, unless you changed it). AADSTS50059 on connect means exactly this, not a bad client id. common only works for a multi-tenant app.' }
        [pscustomobject]@{ key = 'graph.redirect';     section = 'Microsoft 365'; label = 'Redirect URI'; type = 'string'; default = ''; help = 'Must match a Redirect URI in the app registration (Authentication > Web). Empty means http://localhost:<the port this app runs on>/api/modules/graph/callback - add exactly that to the portal, or paste your own here.' }
        [pscustomobject]@{ key = 'graph.scopes';       section = 'Microsoft 365'; label = 'Scopes'; type = 'text'; default = 'offline_access User.Read Mail.ReadWrite Mail.Send Calendars.ReadWrite Files.ReadWrite.All'; help = 'Space separated and must all be consented on the app registration. Mail.ReadWrite alone cannot send - Mail.Send does that. Add Sites.Read.All only for a work tenant with SharePoint: it is meaningless on a personal account and an unconsented scope refuses the sign-in (AADSTS65001).' }

        # ---- agent comms (the agent's own email) ----------------------------
        # A second mailbox the agent sends and reads from, so it can hold
        # conversations without using the operator's address. IMAP/SMTP for any
        # provider (Gmail with an app password, Fastmail, a hosting company's
        # mail server); M365 works too but needs the agent's own Microsoft
        # account signed in on /graph, which is a separate flow.
        [pscustomobject]@{ key = 'agentcomms.address';      section = 'Agent comms'; label = 'The agent''s email address'; type = 'string'; default = ''; help = 'The address the agent sends from and receives at. It goes into the system prompt so a run knows which address is its own.' }
        [pscustomobject]@{ key = 'agentcomms.displayName'; section = 'Agent comms'; label = 'Display name'; type = 'string'; default = ''; help = 'What goes in the From header. If it is empty, the agent name from the identity section is used.' }
        [pscustomobject]@{ key = 'agentcomms.provider';    section = 'Agent comms'; label = 'Provider'; type = 'select'; default = 'imap'; options = @('imap', 'm365'); help = 'imap = any provider with IMAP and SMTP (Gmail with an app password, Fastmail, a hosting company). m365 = the agent''s own Microsoft 365 mailbox, signed in on /graph with the agent profile.' }
        [pscustomobject]@{ key = 'agentcomms.imap.host';   section = 'Agent comms'; label = 'IMAP host'; type = 'string'; default = ''; help = 'e.g. imap.gmail.com or imap.fastmail.com. Port 993 SSL.' }
        [pscustomobject]@{ key = 'agentcomms.imap.port';   section = 'Agent comms'; label = 'IMAP port'; type = 'int'; default = 993; help = '993 for SSL/TLS.' }
        [pscustomobject]@{ key = 'agentcomms.imap.user';   section = 'Agent comms'; label = 'IMAP username'; type = 'string'; default = ''; help = 'Usually the email address.' }
        [pscustomobject]@{ key = 'agentcomms.imap.pass';   section = 'Agent comms'; label = 'IMAP password'; type = 'secret'; default = ''; help = 'The password or app password. Gmail needs an app password (Google Account > Security > 2-Step Verification > App passwords), not the Google login.' }
        [pscustomobject]@{ key = 'agentcomms.smtp.host';   section = 'Agent comms'; label = 'SMTP host'; type = 'string'; default = ''; help = 'e.g. smtp.gmail.com or smtp.fastmail.com. Port 587 STARTTLS.' }
        [pscustomobject]@{ key = 'agentcomms.smtp.port';   section = 'Agent comms'; label = 'SMTP port'; type = 'int'; default = 587; help = '587 for STARTTLS, 465 for SSL.' }
        [pscustomobject]@{ key = 'agentcomms.smtp.user';   section = 'Agent comms'; label = 'SMTP username'; type = 'string'; default = ''; help = 'Usually the email address.' }
        [pscustomobject]@{ key = 'agentcomms.smtp.pass';   section = 'Agent comms'; label = 'SMTP password'; type = 'secret'; default = ''; help = 'The password or app password.' }
        [pscustomobject]@{ key = 'agentcomms.pollMinutes'; section = 'Agent comms'; label = 'Poll every (minutes)'; type = 'int'; default = 5; min = 1; max = 60; help = 'How often the agent checks its own inbox. 0 disables the poll.' }
        [pscustomobject]@{ key = 'agentcomms.maxAgeHours'; section = 'Agent comms'; label = 'Only answer mail newer than (hours)'; type = 'int'; default = 24; min = 0; max = 168; help = 'The poll never replies to mail older than this, so turning the poll on does not answer months of backlog. 0 removes the limit - it will then answer anything unanswered, oldest message included.' }
        [pscustomobject]@{ key = 'agentcomms.replyModel'; section = 'Agent comms'; label = 'Model for email replies'; type = 'model-pick'; default = ''; help = 'Which model writes the replies. Blank uses the chat seat from Models by task. A bigger model reads the message and writes a better answer; a small one tends to answer in one flat sentence. Picked from the list like every other model setting. The routine email-replies is rewritten to use this name on every settings save.' }
        [pscustomobject]@{ key = 'agentcomms.maxRepliesPerDay'; section = 'Agent comms'; label = 'Most replies a day'; type = 'int'; default = 20; min = 1; max = 200; help = 'A hard cap on automatic replies from the agent''s own address in one day. Reached, the poll stops answering until tomorrow rather than looping.' }

        # Mail in the header ticker (core\78-mailticker.ps1). Deliberately separate
        # from the "mail" trigger in schedules.json: that starts a run, this is one
        # line and no model call, so it can poll often.
        [pscustomobject]@{ key = 'mailticker.enabled'; section = 'Notifications'; label = 'Tell me about new mail in the ticker'; type = 'bool'; default = $true; help = 'One line in the header when an unread message arrives - "new mail from Jane Doe: subject". Reads every folder except Sent, Drafts, Deleted and Outbox; Junk is included on purpose, because Outlook files a new sender there. No model call and no run, so it works with the agent idle.' }
        [pscustomobject]@{ key = 'mailticker.minutes'; section = 'Notifications'; label = 'Check for new mail every (minutes)'; type = 'int'; default = 5; min = 1; max = 60; help = 'How often the mailbox is read for the ticker. 0 turns the poll off. A message is announced once, however often this runs, so a short interval costs nothing but a folder count.' }

        # The credentials a telnet world asks for. They live in the settings file
        # (git-ignored, never in a package) and never reach the browser: the
        # password field is type 'secret', so /api/settings sees "sav...s!!" and
        # the login runs inside the server, where the socket is.
        [pscustomobject]@{ key = 'mud.host';     section = 'MUD login'; label = 'Host'; type = 'string'; default = 'games.world.co.uk'; help = 'The text world to log in to. The terminal page still lets you type any host; auto-login only fires for this one.' }
        [pscustomobject]@{ key = 'mud.port';     section = 'MUD login'; label = 'Port'; type = 'int'; default = 23; min = 1; max = 65535; help = '23 is telnet, which is what most MUDs listen on.' }
        [pscustomobject]@{ key = 'mud.account';  section = 'MUD login'; label = 'Account number'; type = 'string'; default = ''; help = 'What the game asks for first: "Please enter your account number".' }
        [pscustomobject]@{ key = 'mud.password'; section = 'MUD login'; label = 'Account password'; type = 'secret'; default = ''; help = 'The password for the account number above. Shades asks for this before it asks which persona to play.' }
        [pscustomobject]@{ key = 'mud.personaId'; section = 'MUD login'; label = 'Personal id (the "Shades ID")'; type = 'string'; default = ''; help = 'The number the game asks for at "Enter your Shades ID?". It is printed when a persona is registered ("Your personal ID is 20238") and is not the persona name.' }
        [pscustomobject]@{ key = 'mud.personaPassword'; section = 'MUD login'; label = 'Persona password'; type = 'secret'; default = ''; help = 'The password you chose when the persona was registered. Answered at the second password prompt, after the Shades ID.' }
        [pscustomobject]@{ key = 'mud.player';   section = 'MUD login'; label = 'Character name'; type = 'string'; default = ''; help = 'The persona name (for example the one you typed at registration). Sent if the game asks which player or character to play, and shown here so the account is recognisable.' }
        [pscustomobject]@{ key = 'mud.autoLogin'; section = 'MUD login'; label = 'Log in when the terminal connects'; type = 'bool'; default = $false; help = 'When the terminal page connects to the host above, answer the prompts with the saved account automatically. Off means press login yourself.' }
        [pscustomobject]@{ key = 'mud.advisorModel'; section = 'MUD login'; label = 'Coach model (advice when a scripted run is stuck)'; type = 'string'; default = ''; help = 'The local Ollama model asked to look at a failed run and say what to try next. Blank picks an installed model, preferring a gemma4 tag - that is why it is blank now: a hard-coded tag became a silent 404 when Ollama renamed gemma4:12b to gemma4:latest. It only comments, so a wrong answer costs nothing. Type off to switch the coach off.' }
        [pscustomobject]@{ key = 'mud.artHost'; section = 'MUD login'; label = 'Picture service (ComfyUI address)'; type = 'string'; default = 'http://127.0.0.1:8188'; help = 'Where a local ComfyUI is listening, for the atlas page''s draw button: it sends one prompt, waits for the picture and saves it into data\shades-art\<room>.png, which the map card then shows. Blank or off means the page keeps drawing its own sketch and the draw button explains why. No cloud service is used.' }
        [pscustomobject]@{ key = 'mud.chat'; section = 'MUD login'; label = 'Let it reply to tells'; type = 'bool'; default = $false; help = 'Tells are the game''s private chat: TELL <player> <message>. On, a run may answer someone who speaks to it - briefly, and never about the account, the password or the tooling. Off, it stays quiet and only plays.' }

        # ---- apps -----------------------------------------------------------
        [pscustomobject]@{ key = 'apps.benchStudioPath'; section = 'Apps'; label = 'Bench Studio script'; type = 'path'; default = 'D:\ocg\LLmTest\Bench-Studio.ps1'; help = 'The original LLmTest WinForms benchmarker. The Apps tab launches it in its own window; the Model Lab is the built-in equivalent.' }

        # ---- engines -------------------------------------------------------
        # These three used to exist only in the /api/config endpoint and the
        # settings file, which meant the only way to change a host was a JSON
        # edit or a POST. They belong on the Settings tab like everything else.
        [pscustomobject]@{ key = 'engine.backend';      section = 'Engines'; label = 'Monitored engine'; type = 'enum'; options = @('ollama', 'lmstudio'); default = 'ollama'; help = 'Which engine the dashboard charts and the proxy follow. The agent can use any engine regardless.' }
        [pscustomobject]@{ key = 'engine.ollamaHost';   section = 'Engines'; label = 'Ollama address'; type = 'string'; default = 'http://127.0.0.1:11434'; help = 'Host and port of the Ollama server. A bare host:port gets http:// added.' }
        [pscustomobject]@{ key = 'engine.lmstudioHost'; section = 'Engines'; label = 'LM Studio address'; type = 'string'; default = 'http://127.0.0.1:1234'; help = 'Host and port of the LM Studio server.' }
        [pscustomobject]@{ key = 'engine.ollamaLog';    section = 'Engines'; label = 'Ollama server log (optional)'; type = 'path'; default = ''; help = 'Path to the Ollama server log, including a UNC share such as \\\\host\\share\\server.log. Token counts and the heartbeat rate come from it. Blank uses %LOCALAPPDATA%\\Ollama\\server.log; on a machine using a REMOTE Ollama there is no local log, so point this at that machine''s log if you want token metrics.' }
        [pscustomobject]@{ key = 'engine.autostart';    section = 'Engines'; label = 'Start Ollama if it is not running'; type = 'bool'; default = $true; help = 'When the Ollama address is on this machine, the dashboard launches `ollama serve` in the background if nothing answers. It does nothing for a remote address or when Ollama is not installed. The banner also has a start button.' }

        # ---- models by task -------------------------------------------------
        # One model per job, chosen by what the job is doing. Blank means "the model
        # already picked for this run", so an empty section changes nothing - the
        # routing is opt-in and every key can be set on its own.
        [pscustomobject]@{ key = 'model.chat';   section = 'Models by task'; label = 'Conversation and replies'; type = 'model-pick'; default = ''; help = 'The model that does the talking: it writes the reply drafts the draft-replies routine saves (WhatsApp now, email later) and any other talk-only work. The list is every model installed on any configured engine, so Colibri or a cloud model can be picked here. Blank falls back to the stack below. The prose of a reply can still come from the second model when a routine sets offload - this is the model that calls the tools and writes the draft.' }
        [pscustomobject]@{ key = 'model.tools';  section = 'Models by task'; label = 'Tool work and routines'; type = 'model-pick'; default = ''; help = 'Anything that has to call a tool and act on the answer - file work, shell, browser, and every scheduled routine that does not name its own task. This is the one to set: a model that ignores tool results makes a routine look broken. The list is every model installed on any configured engine. Blank uses the run''s model. Coding has its own setting below, so this can stay on a fast general model.' }
        [pscustomobject]@{ key = 'model.automation'; section = 'Models by task'; label = 'Scheduled work (automation)'; type = 'model-pick'; default = ''; help = 'Every routine and schedule that does not name its own task. This is the tier to keep on a LOCAL model: a timer is not performance sensitive, so a slow but free local model is the right choice, while Conversation uses a cloud model for speed. The job already runs out of hours and without anyone waiting on it. Blank falls back to the stack.' }
        [pscustomobject]@{ key = 'model.code';   section = 'Models by task'; label = 'Coding and app generation'; type = 'model-pick'; default = ''; help = 'The coding model. The App Creator writes its pages with this one by default (its own picker still wins), and the agent can hand a self-contained coding job to it with ask_coder - a page, a snippet, a fix - without switching the whole run. A schedule can name it with "task": "code". Pick qwen3-coder-30b (Colibri) here and leave tool work on a fast general model. Blank falls back to the stack.' }
        [pscustomobject]@{ key = 'model.vision'; section = 'Models by task'; label = 'Looking at images'; type = 'model-pick'; default = ''; help = 'Used by look_at. A text-only model refuses an image or, worse, guesses at it, so pick a vision model here (qwen2.5vl:7b, gemma4:12b, llava). The list shows every installed model; one the engine says cannot see is refused with a note. Blank means look_at uses the run''s own model, which is what it did before this setting existed.' }
        [pscustomobject]@{ key = 'model.image';  section = 'Models by task'; label = 'Making images'; type = 'model-pick'; default = ''; help = 'Reserved for an image generator. Nothing uses it yet - there is no image tool in this app, so setting it changes nothing today. It is here so the routing table is not half-built when one arrives.' }
        [pscustomobject]@{ key = 'model.stack'; section = 'Models by task'; label = 'Fallback order (the stack)'; type = 'string'; default = 'qwen3:8b,qwen2.5vl:7b,gemma4:12b'; help = 'A comma list, best first. When a task has no model named above, the first entry here that is actually installed is used - so a machine with only some of them still routes somewhere sensible. Names must match the engine exactly. A vision task only takes a name that looks like a vision model (vl, llava, vision, minicpm-v), because handing an image to a text model gets a confident guess rather than a refusal.' }
        [pscustomobject]@{ key = 'games.model'; section = 'Models by task'; label = 'Bot turns at the game table'; type = 'model-pick'; default = ''; help = 'The model that plays a bot seat. Blank uses Tool work and routines, which is a sane default, but naming one here keeps the game table off your main tool model (and off your token budget). The engine is chosen from whichever provider lists that model, so a cloud model plays a bot turn without a local Ollama being installed.' }
        [pscustomobject]@{ key = 'games.followLastModel'; section = 'Models by task'; label = 'Bot turns: follow the last model used'; type = 'bool'; default = $false; help = 'On: a bot turn runs on whatever model the dashboard last used, instead of the one named above. That avoids reloading a model on a small machine - switching models costs more than a slow turn - but it means the table follows your clicks, so it is a switch, not a silent default. Off: the Bot turns model (OR Tool work) decides, and the engine comes from the provider that lists it.' }
        [pscustomobject]@{ key = 'games.narrator'; section = 'Models by task'; label = 'AI host narrates each move'; type = 'bool'; default = $true; help = 'On: after every move, the table chat receives one sarcastic line from the host, written by a model. The referee never waits for it - the move is recorded first and the line arrives when the model answers - and it only runs while the host''s dashboard is open. Off: the cards'' own lines and the players'' chat are the only commentary.' }
        [pscustomobject]@{ key = 'games.narratorModel'; section = 'Models by task'; label = 'Model for the AI host'; type = 'model-pick'; default = ''; help = 'The model that writes the host''s one-line commentary. Blank uses Conversation and replies (model.chat). A small fast model is right here: it writes one sentence, and a slow one holds a narration queue rather than the game.' }
        [pscustomobject]@{ key = 'games.narratorTone'; section = 'Models by task'; label = 'AI host personality'; type = 'enum'; options = @('dry British', 'evil overlord', 'sports commentator', 'dungeon master', 'goblin accountant'); default = 'dry British'; help = 'The voice the host writes in: dry British is unimpressed, evil overlord gloats, the sports commentator shouts, the dungeon master narrates, and the goblin accountant turns every move into a transaction. Only the prompt changes; the rules never do.' }
        [pscustomobject]@{ key = 'games.narratorMemory'; section = 'Models by task'; label = 'AI host remembers past tables'; type = 'bool'; default = $true; help = 'On: the host''s commentary is given each seat''s record at this house - games finished, wins, a losing streak and the last table - so it can say "you have lost the last three" instead of starting every game from nothing. The record is kept by seat name in jobs\games.db and never leaves this machine. Off: the host sees only the current table.' }

        # ---- games ---------------------------------------------------------
        [pscustomobject]@{ key = 'games.guestUrl'; section = 'Games'; label = 'Address guests use for invites'; type = 'text'; default = ''; help = 'The address a phone can reach, used for invite links and their QR codes - https://agent.example.com, or http://192.168.1.10:7795 on a bare LAN. On the hosting desktop the page is on 127.0.0.1, which a phone cannot open, so this matters. Blank uses the TLS domain when the HTTPS proxy is on, otherwise this page''s own address.' }
        [pscustomobject]@{ key = 'games.starlanesUser'; section = 'Games'; label = 'StarLanes owner username'; type = 'text'; default = 'owner'; help = 'The game''s admin account, used by the launcher to read telemetry and to apply a password change. The bootstrap value comes from games\.env on a fresh install; after that, this setting is the one that counts - the launcher logs in and pushes it to the game when they differ. Changing the username here does not rename an existing captain.' }
        [pscustomobject]@{ key = 'games.starlanesPass'; section = 'Games'; label = 'StarLanes owner password'; type = 'secret'; default = ''; help = 'The password for the game owner above. Set it here instead of editing games\.env; the next time Apps > StarLanes runs (or the agent asks for telemetry) the launcher signs in with the old one, sets this one on the game, and keeps going. Leave it blank to keep using the password from games\.env. Stored in the settings file like the other secrets, not in the repository.' }
        [pscustomobject]@{ key = 'games.hostToken'; section = 'Games'; label = 'Host key for tablets'; type = 'secret'; default = ''; help = 'A separate key that lets the operator''s tablet act as the host of its game panes: create one in the invite panel, copy it into the tablet''s "host this tablet" switch once, and the app sets a cookie that only /api/modules/games reads. It is not the dashboard token and cannot open settings, jobs or the shell. Rotate it here or in the panel and every tablet loses host rights; clear it to switch the feature off.' }
        [pscustomobject]@{ key = 'games.guestCode'; section = 'Games'; label = 'Verify a guest with a code'; type = 'bool'; default = $true; help = 'On: an invite link names a seat but does not open it. The guest asks for a code, it goes to that seat''s phone (WhatsApp) or email, and entering it verifies the browser for the session days below. Off: an invite link opens the table directly, as it did before - fine for a table on the kitchen LAN, not for a link sent outside. A direct key link still works either way, for a test table or a tablet.' }
        [pscustomobject]@{ key = 'games.guestCodeMinutes'; section = 'Games'; label = 'A guest code lasts (minutes)'; type = 'int'; default = 10; min = 2; max = 60; help = 'How long the code texted or emailed to a guest stays usable. Ten minutes is long enough to switch apps and short enough to be uninteresting if the message is seen later. Asking for a new code replaces the old one, and five wrong tries end the code.' }
        [pscustomobject]@{ key = 'games.guestSessionDays'; section = 'Games'; label = 'Remember a verified guest browser (days)'; type = 'int'; default = 30; min = 1; max = 365; help = 'How long a verified guest stays signed in on that browser. The cookie is HttpOnly and scoped to the games API, so it plays their tables and nothing else; signing out on the guest page deletes it, and clearing every guest at once means deleting the rows in jobs\games.db (table game_guests).' }
        [pscustomobject]@{ key = 'games.signup'; section = 'Games'; label = 'Let people create a player account'; type = 'bool'; default = $false; help = 'On: /games/login offers "create an account" and anyone who can reach the games address may sign up. The email they give must be confirmed by a link before they can sign in, so an account cannot be made for a mailbox someone does not control. Off: only an operator can add a player (Settings > Game users). Leave it off unless the games address is reachable from outside your own network.' }
        [pscustomobject]@{ key = 'games.signupDomains'; section = 'Games'; label = 'Only allow these email domains'; type = 'string'; default = ''; help = 'A comma list such as gmail.com,outlook.com,proton.me. Blank accepts any address that can receive the confirmation email. Use it to keep sign-up to people you already know, or to block throwaway domains.' }
        [pscustomobject]@{ key = 'games.verifyHours'; section = 'Games'; label = 'A confirmation link lasts (hours)'; type = 'int'; default = 24; min = 1; max = 168; help = 'How long the link in the welcome email stays usable. One use only: confirming consumes it, and asking for another replaces it. A shorter window is safer if an address is mistyped; a longer one is friendlier to someone who reads mail on a different device.' }
        [pscustomobject]@{ key = 'games.hubUrl'; section = 'Games'; label = 'Address used in welcome emails'; type = 'text'; default = ''; help = 'The games address a person outside your network can open, for example https://your-name.tailnet.ts.net. It is the base of the link in the welcome email, so it must be reachable from the internet and not 127.0.0.1. Blank uses the address the sign-up request arrived on, which is right when people reach the games through a proxy.' }
        [pscustomobject]@{ key = 'games.starlanesUrl'; section = 'Games'; label = 'StarLanes address for players'; type = 'text'; default = ''; help = 'Where the player hub sends someone to play StarLanes. Blank resolves to https://lanes.<games domain>, which Caddy serves with its own certificate - fine on the kitchen network, not reachable by an invited guest on the internet. Set a public address here when the game is published there.' }
        [pscustomobject]@{ key = 'games.taptapUrl'; section = 'Games'; label = 'Tap-Tap address for players'; type = 'text'; default = ''; help = 'Where the player hub sends someone to play Tap-Tap. Blank resolves to https://ttg.<games domain> when that name is configured, and the game is left off the hub when it is not. Tap-Tap has no identity bridge yet, so a player arrives at its own login.' }
        [pscustomobject]@{ key = 'model.localOnly'; section = 'Models by task'; label = 'Keep text work on this machine'; type = 'bool'; default = $true; help = 'On: a model that is not installed anywhere reachable is reported and the run keeps its own model - nothing is sent to a cloud endpoint to fill the gap. Off: the named model is used wherever it lives. Embeddings are not routed here; they are Settings > RAG > Embedding model (rag.model), one key rather than two.' }
        [pscustomobject]@{ key = 'agent.autoModels'; section = 'Models by task'; label = 'Choose models for this machine'; type = 'bool'; default = $true; help = 'On: a task whose model is left blank is filled from what this machine can actually run - video memory first, then system memory and cores - so one settings file is right on a 3 GB laptop and on a 12 GB card. A model named for a task always wins over this. Off: a blank task uses the Fallback order exactly as written. The plan is only ever candidates; a name that is not installed is skipped.' }

        # ---- whatsapp -------------------------------------------------------
        [pscustomobject]@{ key = 'wa.port';       section = 'WhatsApp'; label = 'Bridge port'; type = 'int'; default = 8120; min = 1024; max = 65535; help = 'The local port the Python bridge listens on (loopback only). Change it if something else already uses 8120, then press start again on the WhatsApp page.' }
        [pscustomobject]@{ key = 'wa.autostart';  section = 'WhatsApp'; label = 'Start the bridge with the dashboard'; type = 'bool'; default = $true; help = 'On: the WhatsApp page (and the wa_* tools) start the bridge when it is not running. Off: nothing starts until you press start, which keeps a Python process off the machine when you are not using it.' }
        [pscustomobject]@{ key = 'wa.agentSend';  section = 'WhatsApp'; label = 'Let the agent send without asking'; type = 'bool'; default = $false; help = 'Off by default: wa_send is an ask tool, so a run stops and shows the message before it reaches a real person. On: the agent may send unattended - only turn this on if you also want scheduled routines sending messages nobody has read.' }
        [pscustomobject]@{ key = 'wa.autoSend';   section = 'Auto reply'; label = 'Allow auto-send for chats marked auto'; type = 'bool'; default = $true; help = 'Drafts are sent by the bridge, not by the model, and only for a chat with BOTH the LLM tick and its own auto tick. Never for a group, at most 3 per chat per hour, after the cancel window below that the page can stop. Every decision lands in jobs\whatsapp-auto.log and the contacts table below. Off: the ticks stay but nothing is sent automatically, including acknowledgements.' }
        [pscustomobject]@{ key = 'wa.autoGrace';  section = 'Auto reply'; label = 'Cancel window (seconds)'; type = 'int'; default = 60; min = 1; max = 3600; help = 'How long the bridge waits before it sends a draft by itself. 1 is near-instant (good when you want quick chat); 60 leaves a minute in which the page can still cancel or edit it. This is the countdown on the draft strip, not how often the draft is written - that is the draft-replies routine interval in Apps > Routines.' }
        [pscustomobject]@{ key = 'wa.ackText';    section = 'Auto reply'; label = 'Acknowledgement text'; type = 'string'; default = "Thanks, your message has been received. I'll get back to you as soon as I can."; help = 'Sent once to a chat marked **ack** instead of asking the LLM for a reply, which is what makes a non-LLM chat (a delivery number, a stranger) safe to answer. It is queued as an ordinary draft, so the 60-second cancel window, the 3/hour cap and the activity log all apply. Only fires when the chat is not in LLM scope with a reply mode; groups never.' }
        [pscustomobject]@{ key = 'wa.transcribe'; section = 'WhatsApp'; label = 'Transcribe voice notes'; type = 'bool'; default = $true; help = 'On: a voice note is downloaded, transcribed on this machine with Whisper (base.en, about 141 MB one-time download into workspace\models) and the words replace "[voice note]" - so the page, the agent and the retrieval index can read it. Off: the note is still downloaded and playable, but it stays a label. Needs faster-whisper in the bridge venv (install.ps1 -Bridge installs it).' }

        # ---- weather -------------------------------------------------------
        [pscustomobject]@{ key = 'weather.place';   section = 'Weather'; label = 'Place'; type = 'string'; default = 'Bristol'; help = 'The name shown on the Weather page and in the ticker. Changing it does not move the point - set the latitude and longitude too, or the map will call Bristol by another name.' }
        [pscustomobject]@{ key = 'weather.lat';     section = 'Weather'; label = 'Latitude'; type = 'string'; default = '51.4545'; help = 'Decimal degrees, north positive. Everything keyless: Open-Meteo for the forecast and wind grid, RainViewer for the rain radar, NASA GIBS for the satellite pass.' }
        [pscustomobject]@{ key = 'weather.lon';     section = 'Weather'; label = 'Longitude'; type = 'string'; default = '-2.5879'; help = 'Decimal degrees, east positive. The wind grid is nine by nine degrees around this point.' }
        [pscustomobject]@{ key = 'weather.units';   section = 'Weather'; label = 'Units'; type = 'enum'; options = @('metric', 'imperial'); default = 'metric'; help = 'Metric is Celsius, km/h and mm. Imperial is Fahrenheit, mph and inches. The choice goes to Open-Meteo, so it is the service doing the conversion.' }

        # ---- satellites ----------------------------------------------------
        [pscustomobject]@{ key = 'sat.group';       section = 'Satellites'; label = 'Celestrak group'; type = 'string'; default = 'weather'; help = 'What the Satellites page tracks: weather (NOAA, METOP, DMSP), stations (ISS, CSS), noaa, goes, science, gps-ops. TLEs are cached for six hours; the page propagates them locally with satellite.js.' }
        [pscustomobject]@{ key = 'sat.minElevation'; section = 'Satellites'; label = 'Minimum pass elevation'; type = 'int'; default = 10; min = 0; max = 89; help = 'A pass counts only if the satellite climbs this many degrees above the horizon. Ten degrees clears most rooftops; below five it is a lot of atmosphere to see through.' }
        [pscustomobject]@{ key = 'sat.lat';         section = 'Satellites'; label = 'Observer latitude (blank = Weather)'; type = 'string'; default = ''; help = 'Leave blank to observe from the same point as Settings > Weather. Set it when the antenna is somewhere else than the map centre.' }
        [pscustomobject]@{ key = 'sat.lon';         section = 'Satellites'; label = 'Observer longitude (blank = Weather)'; type = 'string'; default = ''; help = 'As above. Pass times are computed for this point, so a wrong longitude shifts every AOS by minutes.' }

        # ---- integrations --------------------------------------------------
        # One connector per service, read-only until a service proves it is worth the
        # write. Tokens are secret so they are masked in the page and never logged.
        [pscustomobject]@{ key = 'plex.url';      section = 'Integrations'; label = 'Plex server URL'; type = 'string'; default = ''; help = 'For example http://192.168.1.20:32400 (no trailing slash needed). The Integrations page and the plex_* tools talk to this address directly on the LAN.' }
        [pscustomobject]@{ key = 'plex.token';    section = 'Integrations'; label = 'Plex token (X-Plex-Token)'; type = 'secret'; default = ''; help = 'In Plex Web open any item, Get Info, View XML, and copy X-Plex-Token from the address bar. Read-only: libraries, recently added, on-deck and search.' }
        [pscustomobject]@{ key = 'unifi.url';     section = 'Integrations'; label = 'UniFi console URL'; type = 'string'; default = ''; help = 'The console itself, e.g. https://192.168.1.1. A self-signed certificate is accepted for this call.' }
        [pscustomobject]@{ key = 'unifi.apiKey';  section = 'Integrations'; label = 'UniFi API key'; type = 'secret'; default = ''; help = 'UniFi OS > Settings > Control Plane > Integrations > API keys. Read-only: health and the client list.' }
        [pscustomobject]@{ key = 'unifi.site';    section = 'Integrations'; label = 'UniFi site'; type = 'string'; default = 'default'; help = 'The API site name, almost always default. The console shows a display name like "Dream Machine" - that is not the API name and gets a 401, so the connector falls back to default and says so on the card.' }
        [pscustomobject]@{ key = 'spotify.clientId';     section = 'Integrations'; label = 'Spotify client id'; type = 'string'; default = ''; help = 'From developer.spotify.com > your app > Settings. Create the app with the redirect URI below registered exactly; the Connect button will not work otherwise.' }
        [pscustomobject]@{ key = 'spotify.clientSecret'; section = 'Integrations'; label = 'Spotify client secret'; type = 'secret'; default = ''; help = 'The app secret from the same page. It is only used to exchange the sign-in code and refresh the token.' }
        [pscustomobject]@{ key = 'spotify.refreshToken'; section = 'Integrations'; label = 'Spotify refresh token'; type = 'secret'; default = ''; help = 'Filled in by the Connect Spotify button, not by hand. Disconnect clears it. The redirect URI to register is http://127.0.0.1:7795/api/modules/integrations/spotify/callback' }
        [pscustomobject]@{ key = 'spotify.device';       section = 'Integrations'; label = 'Spotify device'; type = 'string'; default = ''; help = 'The player to control: a device id or part of its name (for example Kitchen). Blank uses whatever is active; start Spotify on a phone or the desktop app first, because the Web API cannot wake a sleeping speaker.' }

        # ---- web research ---------------------------------------------------
        # The HTML engines are free but break when a site changes markup or shows
        # a bot challenge. A Brave Search API key is the stable path and is used
        # first when present; the keyless engines remain the default.
        [pscustomobject]@{ key = 'web.braveKey'; section = 'Web'; label = 'Brave Search API key'; type = 'secret'; default = ''; help = 'Optional. A free key from api.search.brave.com makes web_search use the official API instead of the HTML page, which cannot break on a markup change. Blank keeps the keyless engines (Brave HTML, DuckDuckGo, Bing) and falls back to Wikipedia when they answer nothing.' }

        # ---- voice --------------------------------------------------------
        [pscustomobject]@{ key = 'voice.engine';      section = 'Voice'; label = 'Speech engine'; type = 'enum'; options = @('none', 'sapi', 'piper'); default = 'sapi'; help = 'piper is a local neural voice (Piper, 60-110 MB per voice, runs on the CPU about ten times faster than real time). sapi is the Windows one built into System.Speech - no install, no key, robotic. If piper is selected but not installed, sapi speaks instead rather than the app going silent.' }
        [pscustomobject]@{ key = 'voice.piperVoice';  section = 'Voice'; label = 'Piper voice'; type = 'voice-select'; default = ''; help = 'The default voice, used by any agent that has none of its own. The list is the voices actually installed; install more in the panel below.' }
        [pscustomobject]@{ key = 'voice.piperSpeed';  section = 'Voice'; label = 'Piper speed (%)'; type = 'int'; default = 100; min = 50; max = 200; help = '100 is the voice as trained. Lower is slower and clearer; 200 is twice as fast.' }
        [pscustomobject]@{ key = 'voice.voice';       section = 'Voice'; label = 'Windows (SAPI) voice'; type = 'string'; default = ''; help = 'Used when the engine is sapi, and as the fallback when Piper is not ready. Blank picks the system default. Install extra Windows voices in Windows Settings.' }
        [pscustomobject]@{ key = 'voice.rate';        section = 'Voice'; label = 'Windows rate'; type = 'int'; default = 0; min = -10; max = 10; help = 'SAPI only. Negative is slower.' }
        [pscustomobject]@{ key = 'voice.volume';      section = 'Voice'; label = 'Volume'; type = 'int'; default = 100; min = 0; max = 100; help = '' }
        [pscustomobject]@{ key = 'voice.speakAnswers'; section = 'Voice'; label = 'Speak finished runs'; type = 'bool'; default = $false; help = 'Read the final answer aloud when a run completes. Fun; can be noisy at 3am.' }
        [pscustomobject]@{ key = 'voice.speakChat';   section = 'Voice'; label = 'Speak chat replies'; type = 'bool'; default = $false; help = 'Read an answer aloud as it arrives in the Chat tab. The speaker button on the chat page is the same switch, so either one turns both off.' }
        [pscustomobject]@{ key = 'voice.speakWhatsApp'; section = 'Voice'; label = 'Speak new WhatsApp messages'; type = 'bool'; default = $false; help = 'Read each new incoming message aloud as it lands. Groups are left out, because a busy group would read the room out loud.' }
        [pscustomobject]@{ key = 'voice.perAgent';    section = 'Voice'; label = 'A voice per agent'; type = 'bool'; default = $true; help = 'When on, each run keeps its own voice (assigned in the panel below), so the crew do not all sound like the same person. When off, everything uses the Piper voice above.' }
        [pscustomobject]@{ key = 'voice.muteCrew';    section = 'Voice'; label = 'Mute the crew'; type = 'bool'; default = $false; help = 'Skips the spoken finished-run line for every crew member, so a busy team does not read six answers. The main agent still speaks when Speak finished runs is on. The Team page has the same switch as "mute bots".' }
        [pscustomobject]@{ key = 'voice.quietHours';  section = 'Quiet hours'; label = 'Quiet window'; type = 'string'; default = ''; help = 'A window like 23:00-07:00. Inside it nothing speaks unless it is flagged urgent (put [urgent] at the start), unattended routines are held until it ends, and a scheduled run cannot send a notification or a team message. A request you make yourself is never blocked. Blank means no quiet hours.' }
        [pscustomobject]@{ key = 'quiet.pauseRoutines'; section = 'Quiet hours'; label = 'Pause routines inside the window'; type = 'bool'; default = $true; help = 'On: a routine that comes due during quiet hours waits and runs at the first tick after it, and its last-run time is not advanced, so it is not skipped for the day. Off: routines keep running and only their messages are held.' }
        [pscustomobject]@{ key = 'quiet.holdMessages';  section = 'Quiet hours'; label = 'Hold messages from unattended runs'; type = 'bool'; default = $true; help = 'On: an unattended run cannot post to the team feed or raise a notification inside the window. notify with urgent still gets through, because that is what urgent is for. Anything you ask for in chat is unaffected.' }
        [pscustomobject]@{ key = 'crew.autonomy';     section = 'Crew'; label = 'Delegation'; type = 'enum'; options = @('off', 'advise', 'auto'); default = 'advise'; help = 'off: the foreman decides everything alone. advise: it is told which bot the routing cues point at. auto: it is told that as well, and forbidden from doing specialist work itself - it coordinates and asks. Read-only tools (mail_search, wa_* reads, invest_account) stay available in every mode; it is sends and changes that delegate.' }

        # ---- security ------------------------------------------------------
        [pscustomobject]@{ key = 'auth.panel'; section = 'Me and security'; label = 'Users and second factor'; type = 'security'; default = ''; help = 'Named users, each with a password and an authenticator app. This panel is the only place to create the first account (on this machine). A remote browser always needs an account and - with "Require an authenticator" on - a code.' }
        [pscustomobject]@{ key = 'auth.requireTotp';  section = 'Me and security'; label = 'Require an authenticator for remote sign-in'; type = 'bool'; default = $true; help = 'A remote browser must give the password and a current authenticator code. Loopback is exempt so the first account can be set up; turn this off only if you accept password-only remote access.' }
        [pscustomobject]@{ key = 'auth.localOpen';    section = 'Me and security'; label = 'This machine skips sign-in'; type = 'bool'; default = $true; help = 'A browser on this machine is the operator, so it does not have to sign in. Turn it off and loopback needs a user and password too. A remote browser - Tailscale, LAN, anything else - always needs one, whatever this says.' }
        [pscustomobject]@{ key = 'auth.sessionHours'; section = 'Me and security'; label = 'Session length (hours)'; type = 'int'; default = 12; min = 1; max = 720; help = 'How long a sign-in lasts before it asks again. The cookie is signed and carries its own expiry, so a restart does not sign you out.' }
        [pscustomobject]@{ key = 'auth.allowCidrs';   section = 'Me and security'; label = 'Allowed client addresses'; type = 'text'; default = ''; help = 'Comma-separated CIDRs for clients that may reach the app from another device, e.g. 192.168.123.0/24,100.64.0.0/10. Blank allows any client that can reach it (they still sign in). This machine is always allowed, so a bad list cannot lock the desktop out.' }
        [pscustomobject]@{ key = 'auth.denyCidrs';    section = 'Me and security'; label = 'Blocked client addresses'; type = 'text'; default = ''; help = 'Comma-separated CIDRs that are refused before the login page, even if they also match the allow list. Deny always wins. This machine is exempt.' }
        [pscustomobject]@{ key = 'auth.alertEmail';   section = 'Me and security'; label = 'Admin alert email'; type = 'text'; default = ''; help = 'Where a failed-login or new-address alert is sent, through the signed-in Microsoft 365 account (Graph mail). Blank turns email alerts off. The alert is also written to jobs\auth-alerts.log.' }
        [pscustomobject]@{ key = 'auth.alertWhatsApp'; section = 'Me and security'; label = 'Admin alert WhatsApp'; type = 'text'; default = ''; help = 'A number for the same alerts through the WhatsApp bridge, e.g. +447700900123. The bridge must be running and that chat allowed; a failure is logged, never retried in a login request.' }
        [pscustomobject]@{ key = 'auth.alertFailures'; section = 'Me and security'; label = 'Alert after N failed sign-ins'; type = 'int'; default = 5; min = 1; max = 100; help = 'One alert per 10 minutes when this many failures happen. A locked account does not spam: the alert includes the client address and the reason.' }
        [pscustomobject]@{ key = 'auth.alertOnNewIp';  section = 'Me and security'; label = 'Alert on a new client address'; type = 'bool'; default = $true; help = 'A successful sign-in from an address that has not been seen for this user sends the same alert, so a stolen password is noticed even when the second factor held.' }

        # ---- TLS and HTTPS ------------------------------------------------
        [pscustomobject]@{ key = 'tls.enabled';   section = 'TLS and HTTPS'; label = 'Run the HTTPS proxy'; type = 'bool'; default = $false; help = 'Start the Caddy-like reverse proxy at boot. It gets a Let''s Encrypt certificate for the domain below and forwards https://<domain> to the dashboard on loopback. The dashboard itself stays on 127.0.0.1:7795.' }
        [pscustomobject]@{ key = 'tls.domain';    section = 'TLS and HTTPS'; label = 'Domain name'; type = 'text'; default = ''; help = 'The public name on the certificate, e.g. agent.example.com. It must resolve (from the internet) to this machine''s public address and port 80 must reach this machine for the HTTP-01 challenge. A LAN-only name cannot get a public certificate.' }
        [pscustomobject]@{ key = 'tls.email';     section = 'TLS and HTTPS'; label = 'Let''s Encrypt account email'; type = 'text'; default = ''; help = 'Used for the ACME account and expiry notices. No password: the certificate is issued to the account key Caddy creates and stores in modules\tls\data\.' }
        [pscustomobject]@{ key = 'tls.upstream';  section = 'TLS and HTTPS'; label = 'Dashboard address to forward to'; type = 'text'; default = '127.0.0.1:7795'; help = 'The loopback address the proxy forwards to. Leave it alone unless poweragent is on another port.' }
        [pscustomobject]@{ key = 'tls.bind';      section = 'TLS and HTTPS'; label = 'Address to listen on'; type = 'text'; default = '0.0.0.0'; help = '0.0.0.0 binds every interface. Set this machine''s LAN address (e.g. 192.168.123.152) when Tailscale already holds 443 on the tailnet address - two listeners on the same port need different addresses.' }
        [pscustomobject]@{ key = 'tls.httpsPort'; section = 'TLS and HTTPS'; label = 'HTTPS port'; type = 'int'; default = 443; min = 1; max = 65535; help = 'The port the proxy serves https on. 443 is the normal choice; anything else must be typed in the browser.' }
        [pscustomobject]@{ key = 'tls.httpPort';  section = 'TLS and HTTPS'; label = 'HTTP port for the challenge'; type = 'int'; default = 80; min = 1; max = 65535; help = 'Port 80 is where Let''s Encrypt proves the domain is yours and where Caddy redirects http to https. Port forwarding must send it to this machine.' }
        [pscustomobject]@{ key = 'tls.staging';   section = 'TLS and HTTPS'; label = 'Use the Let''s Encrypt staging service'; type = 'bool'; default = $true; help = 'Staging issues an untrusted test certificate and has much looser rate limits. Leave it on until the domain and port forwarding are proven, then turn it off for the real certificate.' }
        [pscustomobject]@{ key = 'tls.autoStart'; section = 'TLS and HTTPS'; label = 'Start at boot'; type = 'bool'; default = $true; help = 'Start the proxy with the dashboard. Off means it only runs when you press start on the TLS page.' }
        [pscustomobject]@{ key = 'tls.caddyExe';  section = 'TLS and HTTPS'; label = 'Caddy executable'; type = 'text'; default = ''; help = 'Blank uses modules\tls\bin\caddy.exe, downloaded by the Install button on the TLS page. Set a full path only if Caddy is installed elsewhere.' }
        [pscustomobject]@{ key = 'tls.panel';     section = 'TLS and HTTPS'; label = 'Certificate and proxy'; type = 'tls'; default = ''; help = 'Install Caddy, start or stop the proxy, and see the certificate expiry and the last log lines.' }

        # ---- Tuya smart home ------------------------------------------------
        [pscustomobject]@{ key = 'tuya.enabled';   section = 'Tuya'; label = 'Use the Tuya cloud'; type = 'bool'; default = $false; help = 'Allow the Tuya app and its tools to call the cloud. Off means no network call, even with keys present. Commands are still limited to the allowlist below.' }
        [pscustomobject]@{ key = 'tuya.clientId';  section = 'Tuya'; label = 'Client ID'; type = 'text'; default = ''; help = 'From the Tuya IoT Development Platform project (Access ID). Twenty characters on this install.' }
        [pscustomobject]@{ key = 'tuya.secret';    section = 'Tuya'; label = 'Client secret'; type = 'secret'; default = ''; help = 'The Access Secret. Stored masked in the settings file; a blank save keeps the current one.' }
        [pscustomobject]@{ key = 'tuya.region';    section = 'Tuya'; label = 'Data centre'; type = 'enum'; options = @('eu', 'us', 'cn', 'in'); default = 'eu'; help = 'The region the project was created in: eu (Europe), us (Western America), cn (China), in (India). The wrong one answers authentication errors.' }
        [pscustomobject]@{ key = 'tuya.commands';  section = 'Tuya'; label = 'Command allowlist'; type = 'text'; default = 'switch,switch_1,switch_led,switch_usb1'; help = 'Comma-separated device codes the app may send. Anything not named here is refused, so a new device code is an explicit decision rather than a surprise. Reads and status are always allowed.' }
        [pscustomobject]@{ key = 'tuya.panel';     section = 'Tuya'; label = 'Devices and commands'; type = 'tuya'; default = ''; help = 'Open the Tuya page to list devices, read their status and send an allowed command.' }

        # ---- Trading 121 -----------------------------------------------------
        [pscustomobject]@{ key = 'invest.enabled';        section = 'Trading'; label = 'Use Trading 212'; type = 'bool'; default = $false; help = 'Allow the Trading app and its tools to read the account. Off means no network call at all, even with keys present.' }
        [pscustomobject]@{ key = 'invest.environment';    section = 'Trading'; label = 'Environment'; type = 'enum'; options = @('paper', 'live'); default = 'paper'; help = 'paper talks to demo.trading212.com and can only record paper trades; live talks to the real account. A live order additionally needs the kill switch off, a ticker allowlist, both caps set, and an approval.' }
        [pscustomobject]@{ key = 'invest.apiKey';         section = 'Trading'; label = 'API key'; type = 'text'; default = ''; help = 'The Trading 212 API key (Invest and ISA accounts only). It is the Basic-auth username; the secret is the password.' }
        [pscustomobject]@{ key = 'invest.apiSecret';      section = 'Trading'; label = 'API secret'; type = 'secret'; default = ''; help = 'The API secret that came with the key. Stored masked; a blank save keeps the current one. It is never shown to the model.' }
        [pscustomobject]@{ key = 'invest.killSwitch';     section = 'Trading'; label = 'Kill switch (blocks live orders)'; type = 'bool'; default = $true; help = 'On by default, and the last word on every live order. The Trading page can flip it without opening Settings; a run cannot turn it off.' }
        [pscustomobject]@{ key = 'invest.dailyCap';       section = 'Trading'; label = 'Daily cap (account currency)'; type = 'int'; min = 0; max = 1000000; default = 0; help = 'Most a day may buy through live orders. 0 refuses every live order: a cap that is not set is not a permission.' }
        [pscustomobject]@{ key = 'invest.maxOrder';       section = 'Trading'; label = 'Per-order cap'; type = 'int'; min = 0; max = 1000000; default = 0; help = 'Largest single live order by value, priced from the last known price. 0 refuses every live order, because the cap could not be checked.' }
        [pscustomobject]@{ key = 'invest.maxPositionPct'; section = 'Trading'; label = 'Max one holding (% of account)'; type = 'int'; min = 1; max = 100; default = 25; help = 'A live buy that would push one ticker past this share of the account total value is refused. 25 keeps any single share from becoming the portfolio.' }
        [pscustomobject]@{ key = 'invest.allowTickers';   section = 'Trading'; label = 'Ticker allowlist'; type = 'text'; default = ''; help = 'Comma-separated exact Trading 212 tickers a live order may touch, e.g. VUSA_LSE_EQ,AAPL_US_EQ. Empty means no live order at all - an allowlist is the point.' }
        [pscustomobject]@{ key = 'invest.paperCash';      section = 'Trading'; label = 'Paper starting cash'; type = 'int'; min = 1; max = 10000000; default = 10000; help = 'What the paper book starts with. The paper cash is derived from this and the recorded trades, so a reset is exact.' }
        [pscustomobject]@{ key = 'invest.checkMinutes';   section = 'Trading'; label = 'Telemetry interval (minutes)'; type = 'enum'; options = @('0', '15', '30', '60', '120', '240', '1440'); default = '60'; help = 'How often the app reads the account and records a telemetry point - total value, cash and invested - for the value-over-time chart. 60 is hourly; 15 or 30 gives a finer trend. 0 turns the routine off. The check is read-only: it never places an order, and it creates its own routine, so a new install needs no setup.' }
        [pscustomobject]@{ key = 'invest.panel';          section = 'Trading'; label = 'Portfolio and risk'; type = 'invest'; default = ''; help = 'Open the Trading page: account, positions, paper book, risk checks, the kill switch and the order forms.' }

        # ---- dependencies (special editor) --------------------------------
        [pscustomobject]@{ key = 'system.deps'; section = 'Dependencies'; label = 'This machine'; type = 'deps'; default = ''; help = 'What the app needs and what is missing, with an install button per row. The same checks deps.ps1 runs, so the panel and the installer cannot disagree.' }

        # ---- updates (special editor) -------------------------------------
        # The button lives here on purpose: updating is a deliberate press, not a
        # background puller. A pull only touches code - settings, data, jobs and
        # both bridge sessions are git-ignored, so they can never travel.
        [pscustomobject]@{ key = 'system.update'; section = 'Updates'; label = 'This checkout'; type = 'update'; default = ''; help = 'Pull the newest code from git and restart into it. A pull happens only on a clean tree, and the restart waits until no job is running, so a press cannot interrupt a turn. Private data never travels: settings, data, jobs, notes and the bridge sessions are git-ignored and were verified absent from the repository.' }

        # ---- crew (special editor) ----------------------------------------
        [pscustomobject]@{ key = 'crew.roster'; section = 'Crew'; label = 'The crew'; type = 'crew'; default = ''; help = 'The specialists the main agent delegates to. Each one has a name, a role, a personality, a voice and its own runbooks and memories. Save writes crew.json beside the settings; reset puts the starting roster back.' }

        # ---- personalities (special editor) -------------------------------
        [pscustomobject]@{ key = 'agent.personalities'; section = 'Personalities'; label = 'Personalities'; type = 'people'; default = $personalities; help = 'Each one is a name plus a prompt appended to the system prompt.' }
    )
}

function Get-ConfigField {
    param([string]$Key)
    foreach ($f in (Get-ConfigSchema)) { if ($f.key -eq $Key) { return $f } }
    return $null
}

function ConvertTo-ConfigValue {
    # Coerce a browser-supplied value to the declared type. Returns @{ ok; value }
    # so a bad value names the field instead of silently becoming $null.
    param($Field, $Raw)

    $type = [string]$Field.type
    try {
        switch ($type) {
            'int' {
                $n = [int]$Raw
                if ($null -ne $Field.min -and $n -lt [int]$Field.min) { $n = [int]$Field.min }
                if ($null -ne $Field.max -and $n -gt [int]$Field.max) { $n = [int]$Field.max }
                return @{ ok = $true; value = $n }
            }
            'bool' {
                $b = $false
                if ($Raw -is [bool]) { $b = $Raw }
                elseif ("$Raw" -match '^(?i:true|1|yes|on)$') { $b = $true }
                return @{ ok = $true; value = $b }
            }
            'enum' {
                $v = [string]$Raw
                if ($Field.options -notcontains $v) {
                    return @{ ok = $false; value = $null; error = "$($Field.key): '$v' is not one of " + ($Field.options -join ', ') }
                }
                return @{ ok = $true; value = $v }
            }
            'people' {
                $list = @()
                foreach ($p in (To-List $Raw)) {
                    if (-not $p) { continue }
                    $name = ([string]$p.name).Trim()
                    $prompt = [string]$p.prompt
                    $label = [string]$p.label
                    if (-not $name) { continue }
                    if ($name -notmatch '^[a-z0-9][a-z0-9._-]{0,30}$') {
                        return @{ ok = $false; value = $null; error = "personality name '$name' must be lowercase letters, digits, . _ or -" }
                    }
                    $list += [pscustomobject]@{
                        name   = $name
                        label  = $(if ($label) { $label } else { $name })
                        prompt = $prompt
                    }
                }
                if ($list.Count -eq 0) { return @{ ok = $false; value = $null; error = 'at least one personality is required' } }
                return @{ ok = $true; value = $list }
            }
            'people-select' {
                # Validated against the stored list at apply time, not here.
                return @{ ok = $true; value = ([string]$Raw).Trim() }
            }
            'path' {
                # A folder the agent will use as its home base. Full paths only:
                # a relative one would resolve against the server's working
                # directory, which is not a thing the person picking it can see.
                $v = ([string]$Raw).Trim()
                if (-not $v) { return @{ ok = $true; value = '' } }
                $v = [Environment]::ExpandEnvironmentVariables($v)
                if (-not [System.IO.Path]::IsPathRooted($v)) {
                    return @{ ok = $false; value = $null; error = "$($Field.key): use a full path, for example D:\work" }
                }
                try {
                    $full = [System.IO.Path]::GetFullPath($v).TrimEnd('\')
                    if (-not $full) { throw 'empty after normalising' }
                } catch {
                    return @{ ok = $false; value = $null; error = "$($Field.key): $($_.Exception.Message)" }
                }
                return @{ ok = $true; value = $full }
            }
            'secret' { return @{ ok = $true; value = [string]$Raw } }
            default  { return @{ ok = $true; value = [string]$Raw } }
        }
    } catch {
        return @{ ok = $false; value = $null; error = "$($Field.key): $($_.Exception.Message)" }
    }
}

function Get-ConfigValue {
    param($S, [string]$Key)

    $field = Get-ConfigField $Key
    if (-not $field) { return $null }
    if ($S -and $S.Config -and $S.Config.ContainsKey($Key)) { return $S.Config[$Key] }
    return $field.default
}

function Get-ConfigValues {
    # Flattened, defaults filled. Used by the backend so callers never have to
    # know which keys have never been written.
    param($S)

    $map = @{}
    foreach ($f in (Get-ConfigSchema)) { $map[$f.key] = $f.default }
    if ($S -and $S.Config) {
        foreach ($k in $S.Config.Keys) {
            if ($map.ContainsKey($k) -or (Get-ConfigField $k)) { $map[$k] = $S.Config[$k] }
        }
    }
    return $map
}

function Protect-ConfigSecret {
    param([string]$Value)

    if (-not $Value) { return '' }
    if ($Value.Length -le 8) { return '••••' }
    return ($Value.Substring(0, 4) + '...' + $Value.Substring($Value.Length - 4))
}

function Get-ConfigView {
    # What the Settings tab renders: sections in schema order, secrets masked,
    # and the personality list as-is (it is not secret).
    param($S)

    $values = Get-ConfigValues $S
    $sections = [ordered]@{}
    foreach ($f in (Get-ConfigSchema)) {
        if (-not $sections.Contains($f.section)) { $sections[$f.section] = @() }
        $value = $values[$f.key]
        $isSet = $false
        if ([string]$f.type -eq 'secret') {
            $isSet = [bool]([string]$value)
            $value = Protect-ConfigSecret ([string]$value)
        }
        $sections[$f.section] += [pscustomobject]@{
            key     = $f.key
            label   = $f.label
            type    = $f.type
            help    = $f.help
            options = $f.options
            min     = $f.min
            max     = $f.max
            value   = $value
            isSet   = $isSet
            # 'folder' or 'folders': the page shows a Browse button that opens the
            # picker from core\95-browse.ps1. Anything else (or nothing) is a plain
            # text field.
            browse  = $f.browse
            # A voice-select (or enum) whose blank value is a real choice names it
            # here, so the dropdown can show an explicit empty option instead of
            # the browser silently displaying the first entry.
            blank   = $f.blank
        }
    }

    $out = @()
    foreach ($name in $sections.Keys) {
        $out += [pscustomobject]@{ name = $name; fields = [object[]]$sections[$name] }
    }

    # The flat bag is handed to the page as well, so a secret must be masked there
    # too - a password is not less of a password for being in a second place. The
    # save path knows a masked value means "unchanged" (Set-ConfigValues).
    $safeValues = @{}
    foreach ($k in $values.Keys) {
        $f = Get-ConfigField $k
        if ($f -and [string]$f.type -eq 'secret') { $safeValues[$k] = Protect-ConfigSecret ([string]$values[$k]) }
        else { $safeValues[$k] = $values[$k] }
    }

    return [pscustomobject]@{ sections = [object[]]$out; values = $safeValues }
}

function Set-ConfigValues {
    # Apply a bag of { key: value } from the Settings tab or the API. A secret
    # sent back blank means "unchanged", the same rule providers use, so a
    # round-trip of the masked form cannot erase a stored password.
    param($S, $Bag)

    if (-not $S) { throw 'state is required' }
    if (-not $S.Config) { $S.Config = @{} }

    $applied = @()
    $errors = @()
    foreach ($key in $Bag.Keys) {
        $field = Get-ConfigField $key
        if (-not $field) { $errors += "unknown setting: $key"; continue }

        $raw = $Bag[$key]
        if ([string]$field.type -eq 'secret') {
            # Blank means "unchanged". So does the masked form the page was given,
            # because the Settings tab posts every field it rendered and a stored
            # password must not be replaced by its own mask.
            if (-not [string]$raw) { continue }
            $current = [string](Get-ConfigValue $S $key)
            if ($current -and ([string]$raw) -eq (Protect-ConfigSecret $current)) { continue }
        }

        $coerced = ConvertTo-ConfigValue $field $raw
        if (-not $coerced.ok) { $errors += $coerced.error; continue }

        # A personality must exist in the list, or the next run silently falls
        # back to no persona at all.
        if ([string]$field.type -eq 'people-select') {
            $list = @(To-List (Get-ConfigValue $S 'agent.personalities'))
            if ($coerced.value -and -not ($list | Where-Object { $_.name -eq $coerced.value })) {
                $errors += "personality '$($coerced.value)' does not exist"
                continue
            }
        }

        $S.Config[$key] = $coerced.value
        $applied += $key
    }

    # Keep the agent's copy in step so a change takes effect on the next run.
    if ($S.Agent) {
        $S.Agent.ReviewEnabled = [bool](Get-ConfigValue $S 'agent.review')
        $S.Agent.ObserveMax = [int](Get-ConfigValue $S 'agent.observeMax')
        $S.Agent.PersonaName = [string](Get-ConfigValue $S 'agent.personality')
        $engine = [string](Get-ConfigValue $S 'voice.engine')
        $S.Agent.Speak = @{
            Enabled      = ($engine -ne 'none')
            Engine       = $engine
            Voice        = [string](Get-ConfigValue $S 'voice.voice')
            Rate         = [int](Get-ConfigValue $S 'voice.rate')
            Volume       = [int](Get-ConfigValue $S 'voice.volume')
            SpeakAnswers = [bool](Get-ConfigValue $S 'voice.speakAnswers')
        }
    }

    return [pscustomobject]@{ applied = [object[]]$applied; errors = [object[]]$errors }
}

function Get-Personality {
    param($S, [string]$Name)

    $list = @(To-List (Get-ConfigValue $S 'agent.personalities'))
    $wanted = $Name
    if (-not $wanted) { $wanted = [string](Get-ConfigValue $S 'agent.personality') }
    foreach ($p in $list) { if ($p.name -eq $wanted) { return $p } }
    if ($list.Count -gt 0) { return $list[0] }
    return $null
}

function Get-AgentPersonaPrompt {
    # The text appended to a run's system prompt: personality, then the
    # always-on extra instructions. Name overrides the configured personality
    # for one run.
    param($S, [string]$Name)

    $sb = New-Object System.Text.StringBuilder
    $p = Get-Personality $S $Name
    if ($p -and $p.prompt) {
        [void]$sb.AppendLine()
        [void]$sb.AppendLine("## Voice: $($p.label)")
        [void]$sb.AppendLine([string]$p.prompt)
    }
    $extra = [string](Get-ConfigValue $S 'agent.systemExtra')
    if ($extra.Trim()) {
        [void]$sb.AppendLine()
        [void]$sb.AppendLine('## Standing instructions')
        [void]$sb.AppendLine($extra.Trim())
    }
    return $sb.ToString().TrimEnd()
}

# ---- Piper: local neural speech -------------------------------------------
#
# SAPI is a fallback, not a rival: System.Speech only sees the old SAPI5 voices,
# which sound like a phone menu. Piper is a small ONNX VITS model that runs on
# the CPU roughly ten to twenty times faster than real time on this machine, and
# a voice is one 60-110 MB file. The runtime is a Python venv at `.venv-piper`
# because piper-tts is a Python package - nothing else here needs Python, so the
# folder is optional and every path below degrades to SAPI when it is missing.
#
# Voices are `<name>.onnx` plus `<name>.onnx.json` in `media\piper-voices`, named
# the way Piper names them: `<lang>-<speaker>-<quality>`, e.g. `en_GB-cori-high`.
# That name is enough to find the download, because the upstream repo lays out
# as `en/en_GB/cori/high/en_GB-cori-high.onnx` - language prefix, language,
# speaker, quality, filename.

function Format-ProcessArgs {
    # ProcessStartInfo.ArgumentList exists only on .NET Core; Windows PowerShell
    # 5.1 has just the raw Arguments string. Building the string ourselves keeps
    # one code path for both, and this app is imported by the 5.1 self-test as
    # well as the 7.x server.
    param([string[]]$Parts)
    $out = @()
    foreach ($p in $Parts) {
        $s = [string]$p
        if ($s -eq '') { $out += '""'; continue }
        if ($s -match '[\s"]') { $out += ('"' + ($s -replace '"', '\"') + '"') }
        else { $out += $s }
    }
    return ($out -join ' ')
}

function Read-PiperVoiceMeta {
    # Read sample rate / speaker count / language out of the .onnx.json.
    # Deliberately a regex rather than ConvertFrom-Json: espeak's phoneme table
    # uses keys that differ only by case ("þO" and "þo"), and Windows PowerShell
    # refuses the whole file with "duplicated keys" because its dictionary is
    # case-insensitive. Parsing two numbers must not depend on that.
    param([string]$Path)
    $meta = [pscustomobject]@{ sampleRate = 0; speakers = 1; language = '' }
    try {
        $raw = [System.IO.File]::ReadAllText($Path)
        $m = [regex]::Match($raw, '"sample_rate"\s*:\s*(\d+)')
        if ($m.Success) { $meta.sampleRate = [int]$m.Groups[1].Value }
        $m = [regex]::Match($raw, '"num_speakers"\s*:\s*(\d+)')
        if ($m.Success) { $meta.speakers = [int]$m.Groups[1].Value }
        $m = [regex]::Match($raw, '"code"\s*:\s*"([A-Za-z_-]+)"')
        if ($m.Success) { $meta.language = $m.Groups[1].Value }
    } catch { }
    return $meta
}

function Get-PiperPaths {
    $root = $PSScriptRoot
    if (-not $root) { $root = (Get-Location).Path }
    $home = [string]$env:POWERAGENT_PIPER_HOME
    if (-not $home) { $home = $root }
    $venv = Join-Path $home '.venv-piper'
    $py = Join-Path $venv 'Scripts\python.exe'
    if (-not (Test-Path -LiteralPath $py)) {
        $alt = Join-Path $venv 'bin/python'
        if (Test-Path -LiteralPath $alt) { $py = $alt } else { $py = '' }
    }
    return [pscustomobject]@{
        Home      = $home
        Venv      = $venv
        Python    = $py
        VoicesDir = (Join-Path $home 'media\piper-voices')
        OutDir    = (Join-Path $home 'media\tts')
    }
}

function Get-PiperPython {
    $p = Get-PiperPaths
    if ($p.Python) { return $p.Python }
    $cmd = Get-Command python -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return ''
}

function ConvertTo-PiperTitle {
    param([string]$Text)
    if (-not $Text) { return '' }
    return (($Text -split ' ' | ForEach-Object {
        if ($_) { $_.Substring(0, 1).ToUpper() + $_.Substring(1) } else { $_ }
    }) -join ' ')
}

function ConvertTo-PiperLabel {
    # en_GB-cori-high -> en-GB - Cori - high
    param([string]$Id)
    $bits = @($Id -split '-')
    if ($bits.Count -lt 3) { return $Id }
    $lang = $bits[0] -replace '_', '-'
    $quality = $bits[$bits.Count - 1]
    $speaker = ConvertTo-PiperTitle ((@($bits[1..($bits.Count - 2)]) -join ' ') -replace '_', ' ')
    return ($lang + ' - ' + $speaker + ' - ' + $quality)
}

function Get-PiperVoices {
    # What is actually installed: an .onnx with a matching .onnx.json, because a
    # model without its config cannot be loaded and would look installed but
    # fail at the moment you asked it to speak.
    $p = Get-PiperPaths
    $out = @()
    if (-not (Test-Path -LiteralPath $p.VoicesDir)) { return @() }
    foreach ($f in @(Get-ChildItem -LiteralPath $p.VoicesDir -Filter '*.onnx' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
        $id = [System.IO.Path]::GetFileNameWithoutExtension($f.Name)
        $cfg = $f.FullName + '.json'
        if (-not (Test-Path -LiteralPath $cfg)) { continue }
        $meta = Read-PiperVoiceMeta $cfg
        $bits = @($id -split '-')
        $out += [pscustomobject]@{
            id         = $id
            label      = ConvertTo-PiperLabel $id
            quality    = $(if ($bits.Count -ge 3) { $bits[$bits.Count - 1] } else { '' })
            language   = $meta.language
            sampleRate = $meta.sampleRate
            speakers   = $meta.speakers
            mb         = [math]::Round($f.Length / 1MB, 1)
        }
    }
    return $out
}

function Test-PiperReady {
    # Cheap on purpose: no process is spawned. If the venv python and at least
    # one voice are on disk, speaking will work - and the Settings panel has an
    # explicit "test" button for the case where it does not.
    $p = Get-PiperPaths
    if (-not (Get-PiperPython)) { return $false }
    return (@(Get-PiperVoices).Count -gt 0)
}

function Test-PiperRuntime {
    # The honest probe: ask the interpreter to import piper and print its
    # version. Only the Settings test button and the status route call this.
    $py = Get-PiperPython
    if (-not $py) { return [pscustomobject]@{ ok = $false; note = 'no python found - create .venv-piper with: python -m venv .venv-piper; .venv-piper\Scripts\python -m pip install piper-tts' } }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $py
    $psi.Arguments = (Format-ProcessArgs @('-c', 'import piper,sys;print("python "+sys.version.split()[0]);print("piper ok")'))
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit(20000)) { try { $proc.Kill() } catch { }; return [pscustomobject]@{ ok = $false; note = 'the interpreter did not answer in 20s' } }
        $out = [string]$outTask.Result
        $err = [string]$errTask.Result
        if ($proc.ExitCode -ne 0) {
            return [pscustomobject]@{ ok = $false; note = ('piper is not importable: ' + (($err -split "`n")[0])) }
        }
        return [pscustomobject]@{ ok = $true; note = (($out -split "`n") -join ' / ') }
    } catch {
        return [pscustomobject]@{ ok = $false; note = $_.Exception.Message }
    }
}

function Clear-PiperWavs {
    # Clips are transient: the browser fetches one and it is dead, the server plays
    # one for a second. Left alone they accumulate for ever - in the writable layer
    # or, with the tmpfs mount, in RAM until a restart.
    #
    # Only files this function created are swept (`piper-<time>-<id>.wav`). A
    # training dataset or a recorded voice sample dropped into the same folder is
    # not a clip and must survive: those are the files a voice is trained from,
    # and deleting them silently would waste someone's recording session.
    param([int]$KeepMinutes = 60, [int]$KeepNewest = 200)

    $p = Get-PiperPaths
    if (-not (Test-Path -LiteralPath $p.OutDir)) { return 0 }
    $removed = 0
    try {
        $files = @(Get-ChildItem -LiteralPath $p.OutDir -Filter 'piper-*.wav' -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending)
        $cutoff = (Get-Date).AddMinutes(-$KeepMinutes)
        $i = 0
        foreach ($f in $files) {
            $i++
            if ($f.LastWriteTime -lt $cutoff -or $i -gt $KeepNewest) {
                try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop; $removed++ } catch { }
            }
        }
    } catch { }
    return $removed
}

function New-PiperWav {
    # Synthesise text to a WAV file. Returns an object rather than throwing,
    # because speech must never fail a run. $LengthScale > 1 is slower speech.
    param([string]$Text, [string]$VoiceId, [double]$LengthScale = 1.0, [string]$DefaultVoice = '')

    if (-not $Text -or -not $Text.Trim()) { return [pscustomobject]@{ ok = $false; path = ''; error = 'nothing to say' } }
    $p = Get-PiperPaths
    $py = Get-PiperPython
    if (-not $py) { return [pscustomobject]@{ ok = $false; path = ''; error = 'piper is not installed (.venv-piper is missing)' } }
    $vs = @(Get-PiperVoices)
    if (-not $vs.Count) { return [pscustomobject]@{ ok = $false; path = ''; error = ('no piper voices in ' + $p.VoicesDir) } }
    $requested = $VoiceId
    $fallback = $false
    $hit = $vs | Where-Object { $_.id -eq $VoiceId } | Select-Object -First 1
    if (-not $hit -and $DefaultVoice) {
        # A voice that was chosen and then deleted (or never installed) used to
        # fall through to the first voice on disk - on this box that was a male
        # en_GB voice while the operator's default was the ships computer. Prefer
        # the configured default before anything arbitrary.
        $hit = $vs | Where-Object { $_.id -eq $DefaultVoice } | Select-Object -First 1
        if ($hit) { $fallback = $true }
    }
    if (-not $hit) { $hit = $vs[0]; $fallback = [bool]$requested }
    $model = Join-Path $p.VoicesDir ($hit.id + '.onnx')
    $cfg = Join-Path $p.VoicesDir ($hit.id + '.onnx.json')
    if (-not (Test-Path -LiteralPath $p.OutDir)) { New-Item -ItemType Directory -Path $p.OutDir -Force | Out-Null }
    # Clips are transient: the browser fetches one and it is dead. Without a sweep
    # a chatty crew leaves a WAV every sentence for ever.
    try { [void](Clear-PiperWavs) } catch { }
    $wav = Join-Path $p.OutDir ('piper-' + (Get-Date).ToString('HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.wav')

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $py
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $psi.Arguments = (Format-ProcessArgs @('-m', 'piper', '-m', $model, '--length-scale',
        ([double]$LengthScale).ToString($inv), '-f', $wav))
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try { $proc = [System.Diagnostics.Process]::Start($psi) }
    catch { return [pscustomobject]@{ ok = $false; path = ''; error = ('could not start piper: ' + $_.Exception.Message) } }
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    try { $proc.StandardInput.Write($Text); $proc.StandardInput.Close() } catch { }
    if (-not $proc.WaitForExit(120000)) {
        try { $proc.Kill() } catch { }
        return [pscustomobject]@{ ok = $false; path = ''; error = 'piper timed out after 120s' }
    }
    $sw.Stop()
    $err = ([string]$errTask.Result).Trim()
    [void]$outTask.Result
    if ($proc.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $wav)) {
        return [pscustomobject]@{ ok = $false; path = ''; error = ('piper exited ' + $proc.ExitCode + ': ' + $err.Substring(0, [Math]::Min(200, $err.Length))) }
    }
    return [pscustomobject]@{
        ok        = $true
        path      = $wav
        voice     = $hit.id
        requested = $requested
        fallback  = $fallback
        seconds   = [math]::Round($sw.Elapsed.TotalSeconds, 2)
        bytes     = (Get-Item -LiteralPath $wav).Length
    }
}

function Play-WavFile {
    # PlaySync, not Play. Play() returns at once and the audio runs on its own
    # thread, which is fine for a long-lived process and wrong here: the request
    # handler that asked for the sound ends straight away, and the clip can be cut
    # off (or, in a pooled runspace, never finish). SAPI's Speak() was synchronous,
    # so this is the behaviour everything else already had - the request simply
    # takes as long as the sentence. Keep the reference list anyway: a preview
    # should not be collectable while it is still talking.
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $false }
    if (-not $script:VoicePlayers) { $script:VoicePlayers = [System.Collections.Generic.List[object]]::new() }
    try {
        $player = New-Object System.Media.SoundPlayer $Path
        $script:VoicePlayers.Add($player)
        while ($script:VoicePlayers.Count -gt 8) { $script:VoicePlayers.RemoveAt(0) }
        $player.PlaySync()
        return $true
    } catch {
        return $false
    }
}

function Invoke-PiperSpeech {
    param($S, [string]$Text, [string]$VoiceId = '', $Speed = $null, [switch]$NoPlay)

    if (-not $Text -or -not $Text.Trim()) { return 'nothing to say' }
    if ($Text.Length -gt 1200) { $Text = $Text.Substring(0, 1200) + '...' }
    if (-not $VoiceId) { $VoiceId = [string](Get-ConfigValue $S 'voice.piperVoice') }
    if ($null -eq $Speed -or [int]$Speed -le 0) { $Speed = [int](Get-ConfigValue $S 'voice.piperSpeed') }
    if (-not $Speed -or [int]$Speed -le 0) { $Speed = 100 }
    $scale = [math]::Round(100.0 / [double]$Speed, 2)

    $r = New-PiperWav -Text $Text -VoiceId $VoiceId -LengthScale $scale -DefaultVoice ([string](Get-ConfigValue $S 'voice.piperVoice'))
    if (-not $r.ok) { return ('speech failed: ' + $r.error) }
    if (-not $NoPlay) {
        if (-not (Play-WavFile $r.path)) { return ('synthesised with ' + $r.voice + ' but no audio device would play it: ' + $r.path) }
        # Played to the end: the clip has done its job, so drop it now rather than
        # leaving it for the sweep.
        try { Remove-Item -LiteralPath $r.path -Force -ErrorAction SilentlyContinue } catch { }
    }
    return ('spoken (' + $Text.Length + ' chars) with ' + $r.voice + ' via piper in ' + $r.seconds + 's')
}

function Install-PiperVoice {
    # Download one voice from the upstream catalogue into media\piper-voices.
    # $Id is enough: the repo path is derivable from Piper's own naming, but a
    # caller may pass -RepoPath for a voice that does not follow it, or -Url for
    # a hand-built model somewhere else entirely.
    param(
        [string]$Id,
        [string]$RepoPath = '',
        [string]$Url = '',
        [string]$BaseUrl = 'https://huggingface.co/rhasspy/piper-voices/resolve/main'
    )

    $Id = ([string]$Id).Trim()
    if (-not $Id) { return [pscustomobject]@{ ok = $false; error = 'no voice id given' } }
    if ($Id -notmatch '^[A-Za-z0-9_.-]+$') { return [pscustomobject]@{ ok = $false; error = 'a voice id may only contain letters, digits, dot, dash and underscore' } }
    $p = Get-PiperPaths
    if (-not (Test-Path -LiteralPath $p.VoicesDir)) { New-Item -ItemType Directory -Path $p.VoicesDir -Force | Out-Null }

    $onnxUrl = ''
    $jsonUrl = ''
    if ($Url) {
        if ($Url -notmatch '\.onnx(\.json)?$') { return [pscustomobject]@{ ok = $false; error = 'a direct url must end in .onnx or .onnx.json' } }
        if ($Url -match '\.onnx\.json$') { return [pscustomobject]@{ ok = $false; error = 'give the url of the .onnx file; its .onnx.json is fetched beside it' } }
        $onnxUrl = $Url
        $jsonUrl = $Url + '.json'
    } else {
        $bits = @($Id -split '-')
        if ($bits.Count -lt 3) { return [pscustomobject]@{ ok = $false; error = 'a voice id looks like en_GB-cori-high (language-speaker-quality)' } }
        if (-not $RepoPath) {
            $lang = $bits[0]
            $quality = $bits[$bits.Count - 1]
            $speaker = (@($bits[1..($bits.Count - 2)]) -join '_')
            $prefix = ($lang -split '_')[0]
            $RepoPath = ($prefix + '/' + $lang + '/' + $speaker + '/' + $quality)
        }
        $base = $BaseUrl.TrimEnd('/') + '/' + $RepoPath.Trim('/') + '/' + $Id
        $onnxUrl = $base + '.onnx'
        $jsonUrl = $base + '.onnx.json'
    }

    $destOnnx = Join-Path $p.VoicesDir ($Id + '.onnx')
    $destJson = Join-Path $p.VoicesDir ($Id + '.onnx.json')

    foreach ($pair in @(@{ url = $onnxUrl; dest = $destOnnx }, @{ url = $jsonUrl; dest = $destJson })) {
        $tmp = $pair.dest + '.part'
        try {
            & curl.exe -L --fail --silent --show-error --max-time 600 -o $tmp $pair.url 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $tmp)) {
                if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
                return [pscustomobject]@{ ok = $false; error = ('download failed (' + $LASTEXITCODE + ') for ' + $pair.url) }
            }
            Move-Item -LiteralPath $tmp -Destination $pair.dest -Force
        } catch {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
            return [pscustomobject]@{ ok = $false; error = $_.Exception.Message }
        }
    }

    # A model with no config, or a config that is not JSON, would look installed
    # and fail at speak time - so check here, where the error can be shown.
    if ((Get-Item -LiteralPath $destOnnx).Length -lt 1000000) {
        return [pscustomobject]@{ ok = $false; error = 'the downloaded model is implausibly small - the url is probably wrong' }
    }
    try { $null = Get-Content -LiteralPath $destJson -Raw | ConvertFrom-Json }
    catch { return [pscustomobject]@{ ok = $false; error = 'the downloaded config is not JSON - the url is probably wrong' } }

    return [pscustomobject]@{ ok = $true; id = $Id; path = $destOnnx }
}

function Remove-PiperVoice {
    param([string]$Id)
    $p = Get-PiperPaths
    $removed = @()
    foreach ($ext in @('.onnx', '.onnx.json')) {
        $f = Join-Path $p.VoicesDir ($Id + $ext)
        if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force; $removed += $ext }
    }
    return $removed
}

function Get-PiperCatalog {
    # Every voice upstream publishes, so "add a voice" is a list rather than a
    # string you have to guess. The catalogue is one JSON file in the same repo
    # (voices.json: 183 entries with language, quality, speaker count and the
    # byte size of each file). It is cached for a day: it changes when upstream
    # adds voices, which is not worth re-fetching on every visit to Settings.
    param([switch]$Refresh)

    $p = Get-PiperPaths
    $cache = Join-Path $p.VoicesDir 'catalog.json'
    $maxAge = 86400
    $fresh = $false
    if ((Test-Path -LiteralPath $cache) -and -not $Refresh) {
        try { $age = ((Get-Date) - (Get-Item -LiteralPath $cache).LastWriteTime).TotalSeconds; $fresh = ($age -lt $maxAge) } catch { }
    }
    if (-not $fresh) {
        if (-not (Test-Path -LiteralPath $p.VoicesDir)) { New-Item -ItemType Directory -Path $p.VoicesDir -Force | Out-Null }
        $tmp = $cache + '.part'
        try {
            & curl.exe -L --fail --silent --show-error --max-time 60 -o $tmp 'https://huggingface.co/rhasspy/piper-voices/resolve/main/voices.json' 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $tmp)) { Move-Item -LiteralPath $tmp -Destination $cache -Force }
        } catch { }
    }
    if (-not (Test-Path -LiteralPath $cache)) { return @() }

    $installed = @{}
    foreach ($v in @(Get-PiperVoices)) { $installed[$v.id] = $true }

    $out = @()
    try {
        $raw = Get-Content -LiteralPath $cache -Raw -ErrorAction Stop | ConvertFrom-Json
        foreach ($prop in $raw.PSObject.Properties) {
            $id = [string]$prop.Name
            $e = $prop.Value
            $size = 0
            try {
                if ($e.files) {
                    $f = $e.files.PSObject.Properties | Where-Object { $_.Name -like '*.onnx' } | Select-Object -First 1
                    if ($f -and $f.Value.size_bytes) { $size = [int64]$f.Value.size_bytes }
                }
            } catch { }
            $out += [pscustomobject]@{
                id          = $id
                label       = (ConvertTo-PiperLabel $id)
                language    = $(if ($e.language -and $e.language.code) { [string]$e.language.code } else { '' })
                english     = $(if ($e.language -and $e.language.name_english) { [string]$e.language.name_english } else { '' })
                quality     = [string]$e.quality
                numSpeakers = [int]$e.num_speakers
                mb          = [math]::Round($size / 1MB, 1)
                installed   = [bool]$installed[$id]
            }
        }
    } catch { }
    return @($out | Sort-Object language, quality, id)
}

function Test-PiperDataset {
    # What a Piper voice needs before it can be trained: a folder of mono WAVs
    # plus metadata.csv whose lines are `file.wav|text` (pipe-delimited - NOT
    # LJSpeech's `id||text|text`), and 22050 Hz audio in practice. This checks
    # those three things and says what is wrong, because the trainer's own
    # errors are a stack trace.
    param([string]$Path)

    $r = [pscustomobject]@{
        ok = $false; path = $Path; clips = 0; seconds = 0; csv = ''
        issues = @(); sampleRate = 0; multiSpeaker = $false
    }
    if (-not $Path) { $r.issues += 'no folder given'; return $r }
    if (-not (Test-Path -LiteralPath $Path)) { $r.issues += 'that folder does not exist'; return $r }

    $csv = Join-Path $Path 'metadata.csv'
    if (-not (Test-Path -LiteralPath $csv)) {
        $r.issues += 'metadata.csv is missing (lines must read: file.wav|the words spoken)'
        return $r
    }
    $r.csv = $csv
    $lines = @(Get-Content -LiteralPath $csv -ErrorAction SilentlyContinue | Where-Object { $_.Trim() })
    $wavs = @{}
    foreach ($f in @(Get-ChildItem -LiteralPath $Path -Filter '*.wav' -File -ErrorAction SilentlyContinue)) {
        $wavs[$f.Name.ToLowerInvariant()] = $f
    }
    $missing = 0
    $columns = @{}
    foreach ($line in $lines) {
        $bits = $line -split '\|'
        $columns[$bits.Count] = $true
        $name = ([string]$bits[0]).Trim()
        if ($bits.Count -ge 3) { $r.multiSpeaker = $true }
        if (-not $name) { continue }
        if ($wavs.ContainsKey($name.ToLowerInvariant())) { $r.clips++ } else { $missing++ }
    }
    if ($missing -gt 0) { $r.issues += ($missing.ToString() + ' line(s) name a wav that is not in the folder') }
    if ($r.clips -eq 0) { $r.issues += 'no usable lines: each must start with a wav file name' }
    if ($columns.Count -gt 1) { $r.issues += 'rows disagree on the number of |-separated columns' }

    # Duration and sample rate of the first clip, which is enough to warn about
    # a 44.1kHz dataset - the usual reason training sounds wrong.
    if ($r.clips -gt 0) {
        foreach ($f in $wavs.Values) {
            try {
                $fs = [System.IO.File]::OpenRead($f.FullName)
                $br = New-Object System.IO.BinaryReader($fs)
                $riff = [System.Text.Encoding]::ASCII.GetString($br.ReadBytes(4))
                [void]$br.ReadInt32()
                $wave = [System.Text.Encoding]::ASCII.GetString($br.ReadBytes(4))
                if ($riff -eq 'RIFF' -and $wave -eq 'WAVE') {
                    while ($fs.Position -lt ($fs.Length - 8)) {
                        $id = [System.Text.Encoding]::ASCII.GetString($br.ReadBytes(4))
                        $sz = $br.ReadInt32()
                        if ($id -eq 'fmt ') {
                            [void]$br.ReadInt16()                 # audio format
                            [void]$br.ReadInt16()                 # channels
                            $r.sampleRate = $br.ReadInt32()
                            break
                        }
                        $fs.Position += $sz
                    }
                }
                $br.Dispose(); $fs.Dispose()
            } catch { }
            break
        }
        if ($r.sampleRate -and $r.sampleRate -ne 22050) {
            $r.issues += ('audio is ' + $r.sampleRate + ' Hz; resample to 22050 Hz or the voice will train badly')
        }
    }
    $r.ok = ($r.clips -gt 0 -and $missing -eq 0 -and $r.issues.Count -eq 0)
    return $r
}

function Get-PiperTrainCommand {
    # The exact command, so the panel can show it rather than hiding a failure
    # behind a button. Training is documented for Linux and needs a build step
    # (build_monotonic_align.sh, which moves a .so - there is no Windows path),
    # so on this machine this is information, not a promise.
    param([string]$Dataset, [string]$VoiceName = 'myvoice', [int]$SampleRate = 22050, [string]$Checkpoint = '')

    $p = Get-PiperPaths
    $py = Get-PiperPython
    if (-not $py) { $py = 'python' }
    $cache = Join-Path $p.Home 'media\piper-train-cache'
    $parts = @($py, '-m', 'piper.train', 'fit',
        '--data.voice_name', $VoiceName,
        '--data.csv_path', (Join-Path $Dataset 'metadata.csv'),
        '--data.audio_dir', $Dataset,
        '--data.espeak_voice', 'en-gb',
        '--data.cache_dir', $cache,
        '--data.batch_size', '16',
        '--model.sample_rate', [string]$SampleRate)
    if ($Checkpoint) { $parts += @('--ckpt_path', $Checkpoint) }
    return ($parts | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }) -join ' '
}

function Get-AgentVoiceMap {
    # Which voice a given agent speaks with. Kept beside the settings rather than
    # in them because it is a map, not a scalar, and the settings store is flat
    # dotted keys. The key is the agent's name (teamName in ui.html derives it
    # from the run id), so a name that recurs keeps its voice; a run that never
    # earns one takes the next unused voice, which is what makes the crew sound
    # like different people without anybody assigning parts by hand.
    param([switch]$Rebuild)

    $p = Get-PiperPaths
    $file = Join-Path $p.Home 'voice-agents.json'
    $map = @{}
    if (-not $Rebuild -and (Test-Path -LiteralPath $file)) {
        try {
            $raw = Get-Content -LiteralPath $file -Raw -ErrorAction Stop | ConvertFrom-Json
            foreach ($prop in $raw.PSObject.Properties) { $map[$prop.Name] = [string]$prop.Value }
        } catch { }
    }
    return $map
}

function Set-AgentVoiceMap {
    param($Map)
    $p = Get-PiperPaths
    $file = Join-Path $p.Home 'voice-agents.json'
    $obj = [ordered]@{}
    foreach ($k in @($Map.Keys)) { $obj[[string]$k] = [string]$Map[$k] }
    try {
        ($obj | ConvertTo-Json -Depth 3) | Set-Content -LiteralPath $file -Encoding UTF8
        return $true
    } catch { return $false }
}

function Get-AgentVoice {
    # Resolve (and remember) the voice for one agent. With voice.perAgent off, or
    # no voices installed, this is just the configured default - so callers never
    # have to check.
    param($S, [string]$Agent)

    $voices = @(Get-PiperVoices)
    if (-not $voices.Count) { return '' }
    $default = [string](Get-ConfigValue $S 'voice.piperVoice')
    if (-not ($voices | Where-Object { $_.id -eq $default })) { $default = $voices[0].id }

    $perAgent = $false
    try { $perAgent = [bool](Get-ConfigValue $S 'voice.perAgent') } catch { }
    if (-not $perAgent -or -not $Agent) { return $default }

    $map = Get-AgentVoiceMap
    if ($map.ContainsKey($Agent) -and ($voices | Where-Object { $_.id -eq $map[$Agent] })) { return $map[$Agent] }

    # Give a new name the least-used voice, so a crew of six spreads across six
    # voices before anybody repeats. Stable for that name from then on.
    $counts = @{}
    foreach ($v in $voices) { $counts[$v.id] = 0 }
    foreach ($k in @($map.Keys)) { if ($counts.ContainsKey([string]$map[$k])) { $counts[[string]$map[$k]] = $counts[[string]$map[$k]] + 1 } }
    $pick = ($voices | Sort-Object @{ Expression = { $counts[$_.id] } }, id | Select-Object -First 1).id
    $map[$Agent] = $pick
    [void](Set-AgentVoiceMap $map)
    return $pick
}

function New-PiperVoiceNote {
    # A WhatsApp push-to-talk note is OGG/Opus, mono, 48kHz. Piper gives a 22050Hz
    # mono WAV, so it is converted rather than sent: the phone will not play a WAV
    # as a voice note at all. Nothing is sent from here - this produces the file -
    # because choosing a contact is the operator's decision, not a dashboard's.
    param([string]$Text, [string]$VoiceId = '', [double]$LengthScale = 1.0)

    $wav = New-PiperWav -Text $Text -VoiceId $VoiceId -LengthScale $LengthScale
    if (-not $wav.ok) { return [pscustomobject]@{ ok = $false; path = ''; error = $wav.error } }

    $ff = (Get-Command ffmpeg -ErrorAction SilentlyContinue)
    if (-not $ff) { return [pscustomobject]@{ ok = $false; path = ''; error = 'ffmpeg is not on PATH, so the WAV cannot become an Opus voice note' } }

    $ogg = [System.IO.Path]::ChangeExtension($wav.path, '.ogg')
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ff.Source
    $psi.Arguments = (Format-ProcessArgs @('-y', '-hide_banner', '-loglevel', 'error',
        '-i', $wav.path, '-ac', '1', '-ar', '48000', '-c:a', 'libopus', '-b:a', '32k',
        '-application', 'voip', $ogg))
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
        $errTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit(120000)) { try { $proc.Kill() } catch { }; return [pscustomobject]@{ ok = $false; path = ''; error = 'ffmpeg timed out' } }
        $err = ([string]$errTask.Result).Trim()
        if ($proc.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $ogg)) {
            return [pscustomobject]@{ ok = $false; path = ''; error = ('ffmpeg failed: ' + $err.Substring(0, [Math]::Min(200, $err.Length))) }
        }
    } catch {
        return [pscustomobject]@{ ok = $false; path = ''; error = $_.Exception.Message }
    }
    return [pscustomobject]@{
        ok    = $true
        path  = $ogg
        wav   = $wav.path
        voice = $wav.voice
        bytes = (Get-Item -LiteralPath $ogg).Length
    }
}

function New-TestTone {
    # A 440Hz beep, generated here rather than borrowed from Windows, so "test
    # sound" tests exactly one thing: whether this process can make the speakers
    # move. If the beep is silent too, Piper is not the problem and no amount of
    # voice fixing will help.
    param([double]$Seconds = -1.4, [int]$Frequency = 440)
    $p = Get-PiperPaths
    if (-not (Test-Path -LiteralPath $p.OutDir)) { New-Item -ItemType Directory -Path $p.OutDir -Force | Out-Null }
    $path = Join-Path $p.OutDir 'test-tone.wav'
    $rate = 22050
    $count = [int]([math]::Abs($Seconds) * $rate)
    $dataBytes = $count * 2
    $ms = New-Object System.IO.MemoryStream
    $bw = New-Object System.IO.BinaryWriter($ms)
    $bw.Write([System.Text.Encoding]::ASCII.GetBytes('RIFF'))
    $bw.Write([int](36 + $dataBytes))
    $bw.Write([System.Text.Encoding]::ASCII.GetBytes('WAVE'))
    $bw.Write([System.Text.Encoding]::ASCII.GetBytes('fmt '))
    $bw.Write([int]16); $bw.Write([int16]1); $bw.Write([int16]1)
    $bw.Write([int]$rate); $bw.Write([int]($rate * 2)); $bw.Write([int16]2); $bw.Write([int16]16)
    $bw.Write([System.Text.Encoding]::ASCII.GetBytes('data'))
    $bw.Write([int]$dataBytes)
    for ($i = 0; $i -lt $count; $i++) {
        # Fade in and out over 40ms so the beep does not click, and halve the
        # amplitude because a full-scale sine is unpleasant at close range.
        $t = $i / [double]$rate
        $env = 1.0
        $edge = 0.04 * $rate
        if ($i -lt $edge) { $env = $i / $edge }
        elseif (($count - $i) -lt $edge) { $env = ($count - $i) / $edge }
        $v = [int]([math]::Sin(2 * [math]::PI * $Frequency * $t) * 12000 * $env)
        $bw.Write([int16]$v)
    }
    $bw.Flush()
    [System.IO.File]::WriteAllBytes($path, $ms.ToArray())
    $bw.Dispose(); $ms.Dispose()
    return $path
}

function Invoke-TestSound {
    # Returns a sentence, never throws: this exists to answer one question.
    param()
    try {
        $path = New-TestTone
        if (-not (Play-WavFile $path)) { return 'the beep could not be played - no audio device accepted it' }
        return ('played a 440Hz beep through the default output device (' + $path + '). If you did not hear that, the problem is the machine - speakers, volume or the app''s own level in the Windows volume mixer - not Piper.')
    } catch {
        return ('the beep failed: ' + $_.Exception.Message)
    }
}

function Get-SapiVoices {
    try {
        Add-Type -AssemblyName System.Speech -ErrorAction Stop
        $syn = [System.Speech.Synthesis.SpeechSynthesizer]::new()
        $names = @()
        foreach ($v in $syn.GetInstalledVoices()) {
            if ($v.Enabled) { $names += $v.VoiceInfo.Name }
        }
        $syn.Dispose()
        return $names
    } catch {
        return @()
    }
}

function Invoke-Speech {
    # Speak text with the configured engine. Returns a note rather than
    # throwing, because speech is decoration: it must never fail a run.
    #
    # -Voice / -Rate / -Volume / -Speed override the saved settings, which is
    # what the Settings tab's preview buttons need: you must be able to hear a
    # voice before committing it.
    #
    # `piper` is the local neural engine (see the block above); `sapi` is the
    # Windows one built into System.Speech. The two take different knobs: rate
    # is SAPI's -10..10, speed is Piper's percentage of the voice's own pace.
    param($S, [string]$Text, [string]$Voice = '', $Rate = $null, $Volume = $null, $Speed = $null)

    if (-not $Text -or -not $Text.Trim()) { return 'nothing to say' }
    $engine = [string](Get-ConfigValue $S 'voice.engine')

    if ($engine -eq 'piper') {
        # A silent fallback rather than a refusal: if Piper is gone (a fresh
        # machine, a deleted venv) the machine should still be able to talk.
        if (Test-PiperReady) {
            return (Invoke-PiperSpeech -S $S -Text $Text -VoiceId $Voice -Speed $Speed)
        }
        $note = Invoke-Speech -S $S -Text $Text -Voice ([string](Get-ConfigValue $S 'voice.voice')) -Rate $Rate -Volume $Volume
        return ('piper is not ready, so sapi spoke instead: ' + $note)
    }

    if ($engine -ne 'sapi') { return "speech is off (voice.engine = '$engine')" }

    if ($Text.Length -gt 1200) { $Text = $Text.Substring(0, 1200) + '...' }

    if (-not $Voice) { $Voice = [string](Get-ConfigValue $S 'voice.voice') }
    $rateValue = $(if ($null -ne $Rate) { [int]$Rate } else { [int](Get-ConfigValue $S 'voice.rate') })
    $volumeValue = $(if ($null -ne $Volume) { [int]$Volume } else { [int](Get-ConfigValue $S 'voice.volume') })

    try {
        Add-Type -AssemblyName System.Speech -ErrorAction Stop
        $syn = [System.Speech.Synthesis.SpeechSynthesizer]::new()
        if ($Voice) {
            try { $syn.SelectVoice($Voice) } catch { }
        }
        $syn.Rate = $rateValue
        $syn.Volume = $volumeValue
        $syn.Speak($Text)
        $syn.Dispose()
        return ("spoken ($($Text.Length) chars) with " + $(if ($Voice) { $Voice } else { 'the default voice' }))
    } catch {
        return ('speech failed: ' + $_.Exception.Message)
    }
}

Export-ModuleMember -Function @(
    'Get-ConfigSchema', 'Get-ConfigField', 'Get-ConfigValue', 'Get-ConfigValues',
    'Get-ConfigView', 'Set-ConfigValues', 'Protect-ConfigSecret', 'Get-Personality',
    'Get-AgentPersonaPrompt', 'Get-SapiVoices', 'Invoke-Speech', 'ConvertTo-ConfigValue',
    'Get-PersonalityPacks', 'Get-BuiltInPersonalities', 'Reset-PersonalityPackCache', 'Update-PersonalityPacks',
    'Remove-PersonalityPackEntries',
    'Get-PiperPaths', 'Get-PiperPython', 'Get-PiperVoices', 'Get-PiperCatalog',
    'Test-PiperReady', 'Test-PiperRuntime', 'New-PiperWav', 'Play-WavFile',
    'Clear-PiperWavs',
    'Invoke-PiperSpeech', 'Install-PiperVoice', 'Remove-PiperVoice',
    'Get-AgentVoice', 'Get-AgentVoiceMap', 'Set-AgentVoiceMap',
    'Test-PiperDataset', 'Get-PiperTrainCommand', 'New-PiperVoiceNote',
    'New-TestTone', 'Invoke-TestSound'
)
