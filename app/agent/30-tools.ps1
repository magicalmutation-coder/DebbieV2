# agent\30-tools.ps1
#
# The tool registry: names, policies, JSON schemas.
#
# Dot-sourced into agent-core.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

# --------------------------------------------------------------------------
# tool registry
# --------------------------------------------------------------------------

function Import-AgentPlugins {
    # plugins\<name>\{plugin.json, plugin.psm1}. The manifest names a function that
    # returns tool descriptors; each descriptor names a handler function. Both live
    # in the plugin's own module, so the core does not grow with every addon.
    param($A)

    $tools = @()
    $errors = @()
    $dir = Join-Path $A.Root 'plugins'

    if (Test-Path -LiteralPath $dir) {
        foreach ($folder in @(Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
            $manifestPath = Join-Path $folder.FullName 'plugin.json'
            $modulePath = Join-Path $folder.FullName 'plugin.psm1'
            if (-not (Test-Path -LiteralPath $modulePath)) { continue }

            try {
                $toolsFunction = ''
                if (Test-Path -LiteralPath $manifestPath) {
                    $manifest = Get-Content -LiteralPath $manifestPath -Raw -ErrorAction Stop | ConvertFrom-Json
                    $toolsFunction = [string]$manifest.toolsFunction
                }
                if (-not $toolsFunction) { continue }

                Import-Module $modulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
                if (-not (Get-Command $toolsFunction -CommandType Function -ErrorAction SilentlyContinue)) { continue }

                $found = & (Get-Command $toolsFunction)
                foreach ($t in (To-Array $found)) {
                    if (-not $t.name) { continue }
                    $tools += [pscustomobject]@{
                        name        = [string]$t.name
                        policy      = $(if ($t.policy) { [string]$t.policy } else { 'ask' })
                        description = [string]$t.description
                        parameters  = $t.parameters
                        handler     = [string]$t.handler
                        plugin      = $folder.Name
                    }
                }
            } catch {
                $errors += [pscustomobject]@{ plugin = $folder.Name; error = $_.Exception.Message }
            }
        }
    }

    $A.Plugins = @{ tools = $tools; errors = $errors; at = (Now-Unix) }
    return $tools
}

function Get-PluginTools {
    param($A)
    if (-not $A -or -not $A.Plugins) { return @() }
    return (To-Array $A.Plugins.tools)
}

function Invoke-PluginTool {
    param($A, $Job, $Tool, $ArgsObj)

    if (-not $Tool.handler) { return "plugin tool $($Tool.name) has no handler" }
    $cmd = Get-Command $Tool.handler -CommandType Function -ErrorAction SilentlyContinue
    if ($cmd) { return (& $cmd $A $Job $ArgsObj) }

    # Not in this session state: a feature module's functions live in the module's
    # own scope, and the host (the routine scheduler calling a tool directly, for
    # instance) has never imported it. Import it once and run the handler inside
    # it, which is what a job runspace does with Initialize-FeatureModules.
    $mod = $null
    try { $mod = Get-Module -Name ([string]$Tool.module) -ErrorAction SilentlyContinue | Select-Object -Last 1 } catch { }
    if (-not $mod -and $Tool.module) {
        try {
            $man = @(Get-FeatureManifests | Where-Object { $_.name -eq [string]$Tool.module } | Select-Object -First 1)
            if ($man.Count -and $man[0].modulePath) {
                Import-Module $man[0].modulePath -DisableNameChecking -WarningAction SilentlyContinue
                $mod = Get-Module -Name ([string]$Tool.module) -ErrorAction SilentlyContinue | Select-Object -Last 1
            }
        } catch { }
    }
    if ($mod) {
        $h = [string]$Tool.handler
        try {
            # Never name this parameter $Args: that is PowerShell's automatic
            # variable, so it binds as an empty Object[] and every argument is
            # silently lost (plugin tools then see no arguments at all - e.g.
            # curiosity_api rejected every call with "method must be GET, POST
            # or DELETE" because http_method never arrived).
            return (& $mod {
                param($State, $J, $ArgsObj, $Handler)
                $c = Get-Command $Handler -CommandType Function -ErrorAction Stop
                return (& $c $State $J $ArgsObj)
            } $A $Job $ArgsObj $h)
        } catch {
            return ('plugin handler ' + $h + ' failed: ' + $_.Exception.Message)
        }
    }
    return "plugin handler $($Tool.handler) is not available"
}

function Get-ToolConfigNote {
    # Why a tool cannot work yet, or '' when it can. Cheap and offline on purpose:
    # file presence and saved values only, because this runs for every tool on
    # every turn. Families not listed here are assumed ready - a wrong "not
    # configured" is worse than none, because it teaches the model to avoid a tool
    # that would have worked.
    param($A, [string]$Name)

    $n = ([string]$Name).Trim().ToLowerInvariant()
    if (-not $n) { return '' }

    $cfg = $null
    try { $cfg = $A.Settings.Config } catch { }
    $get = {
        param($Key)
        try { if ($cfg -and $cfg.Contains($Key)) { return [string]$cfg[$Key] } } catch { }
        return ''
    }
    $root = ''
    try { $root = [string]$A.Root } catch { }
    if (-not $root) { $root = '/app' }
    $jobs = Join-Path $root 'jobs'

    # The agent's own mailbox: either IMAP configured, or its M365 account linked.
    if ($n -like 'agentmail_*') {
        $imap = (& $get 'agentcomms.imap_host') -and (& $get 'agentcomms.imap_pass')
        if ($imap) { return '' }
        if (Test-Path -LiteralPath (Join-Path $jobs 'graph-tokens-agent.json')) { return '' }
        return 'no IMAP host or Microsoft 365 account - use mail_list for the operator''s mailbox, or configure Settings > Agent comms'
    }

    # The operator's mailbox: needs the Microsoft 365 sign-in.
    if ($n -like 'mail_*' -or $n -like 'graph_*') {
        if (Test-Path -LiteralPath (Join-Path $jobs 'graph-tokens.json')) { return '' }
        return 'Microsoft 365 is not signed in (Settings > Microsoft 365)'
    }

    # WhatsApp: a linked device's session has to exist.
    if ($n -like 'wa_*') {
        foreach ($p in @((Join-Path $jobs 'whatsapp-session'), (Join-Path $root 'whatsapp-session'))) {
            try {
                if ((Test-Path -LiteralPath $p) -and @(Get-ChildItem -LiteralPath $p -Force -ErrorAction SilentlyContinue).Count -gt 0) { return '' }
            } catch { }
        }
        return 'WhatsApp is not linked (Settings > WhatsApp, scan the QR)'
    }

    if ($n -like 'tuya_*') {
        if ((& $get 'tuya.clientId') -and (& $get 'tuya.secret')) { return '' }
        return 'Tuya is not configured (Settings > Tuya)'
    }
    if ($n -like 'unifi_*') {
        if (& $get 'unifi.url') { return '' }
        return 'no UniFi controller address (Settings > Integrations)'
    }
    if ($n -like 'plex_*') {
        if ((& $get 'plex.url') -and (& $get 'plex.token')) { return '' }
        return 'Plex is not configured (Settings > Integrations)'
    }

    return ''
}

function Get-AgentTools {
    # policy: allow = run silently, ask = block for approval, deny = refuse.
    # Descriptions are what the model reads, so they say when to use the tool.
    #
    # A "minimal" profile exists for small models: 153 tools is a lot to choose
    # between, and a 4B picks better from ten. app_create/app_list are in it on
    # purpose: "build me a page app" is a realistic small-model task, and it
    # needs no more than files plus the scaffold.
    param($A, [string]$Profile = 'full')

    # The discovery pair is in the minimal set on purpose: with tools_search +
    # tools_run every other tool is still reachable, so a small window no longer
    # means lost capability (and no budget warning is needed).
    $minimal = @('fs_list', 'fs_read', 'fs_write', 'fs_patch', 'shell', 'sysinfo', 'time',
        'run_skill', 'app_list', 'app_create', 'tools_search', 'tools_run', 'ask_copilot')
    $all = @(
        [pscustomobject]@{
            name    = 'fs_list'
            policy  = 'allow'
            description = 'List files and folders under a path. Relative paths start in workspace\; use ..\ or an absolute path inside the poweragent folder to inspect your own source, config and docs.'
            parameters = @{
                type = 'object'
                properties = @{ path = @{ type = 'string'; description = 'Relative path; omit for the workspace root' } }
                required = @()
            }
        }
        [pscustomobject]@{
            name    = 'fs_read'
            policy  = 'allow'
            description = 'Read a UTF-8 text file. Paths are relative to workspace\; ..\ reaches the poweragent folder, so you can read your own source, mcp.json, settings and docs. Returns at most 64 KB.'
            parameters = @{
                type = 'object'
                properties = @{
                    path = @{ type = 'string'; description = 'Relative path to the file' }
                    max_bytes = @{ type = 'integer'; description = 'Optional cap, default 65536' }
                }
                required = @('path')
            }
        }
        [pscustomobject]@{
            name    = 'fs_write'
            policy  = 'ask'
            description = 'Create or overwrite a text file. Relative paths are workspace\; ..\ and absolute paths let you edit your own source and config. Parent folders are created, and the previous version is kept in the trash.'
            parameters = @{
                type = 'object'
                properties = @{
                    path = @{ type = 'string'; description = 'Relative path to write' }
                    content = @{ type = 'string'; description = 'Full file content' }
                }
                required = @('path', 'content')
            }
        }
        [pscustomobject]@{
            name    = 'fs_patch'
            policy  = 'ask'
            description = 'Edit an existing text file with SEARCH/REPLACE blocks. Prefer this over fs_write: it cannot lose the rest of the file. `search` must match the file exactly and appear exactly once - include 2-3 unchanged lines around the change to make it unique. If it does not match, the error shows the closest lines so you can correct it. Pass `edits` for several changes to one file.'
            parameters = @{
                type = 'object'
                properties = @{
                    path   = @{ type = 'string'; description = 'File to edit (relative paths start in workspace)' }
                    search = @{ type = 'string'; description = 'Exact text to replace, copied from fs_read, unique in the file' }
                    replace = @{ type = 'string'; description = 'Text to put in its place; empty string deletes the block' }
                    edits  = @{
                        type = 'array'
                        description = 'Several edits at once: [{search, replace}, ...]'
                        items = @{
                            type = 'object'
                            properties = @{
                                search  = @{ type = 'string' }
                                replace = @{ type = 'string' }
                            }
                            required = @('search', 'replace')
                        }
                    }
                }
                required = @('path')
            }
        }
        [pscustomobject]@{
            name    = 'fs_mkdir'
            policy  = 'allow'
            description = 'Create a directory, and any missing parents, in the agent workspace.'
            parameters = @{
                type = 'object'
                properties = @{ path = @{ type = 'string'; description = 'Relative path of the directory' } }
                required = @('path')
            }
        }
        [pscustomobject]@{
            name    = 'fs_move'
            policy  = 'ask'
            description = 'Move or rename a file or directory inside the agent workspace. The destination must not already exist.'
            parameters = @{
                type = 'object'
                properties = @{
                    path = @{ type = 'string'; description = 'Existing relative path' }
                    to   = @{ type = 'string'; description = 'New relative path' }
                }
                required = @('path', 'to')
            }
        }
        [pscustomobject]@{
            name    = 'fs_delete'
            policy  = 'ask'
            description = 'Delete a file, or a directory with recursive=true. Anything deleted goes to the trash and can be restored. The audit log and the two root folders are protected.'
            parameters = @{
                type = 'object'
                properties = @{
                    path = @{ type = 'string'; description = 'Relative path to delete' }
                    recursive = @{ type = 'boolean'; description = 'Required to delete a directory that is not empty' }
                }
                required = @('path')
            }
        }
        [pscustomobject]@{
            name    = 'project_recall'
            policy  = 'allow'
            description = 'Search the earlier runs of this project for words and return matching excerpts (tool results and answers). Use it when the task depends on what was already decided or tried in this project.'
            parameters = @{
                type = 'object'
                properties = @{
                    query   = @{ type = 'string'; description = 'Words to look for in earlier transcripts' }
                    project = @{ type = 'string'; description = 'Project to search; defaults to this run' }
                    limit   = @{ type = 'integer'; description = 'How many excerpts, default 6, max 15' }
                }
                required = @('query')
            }
        }
        [pscustomobject]@{
            name    = 'skill_save'
            policy  = 'allow'
            description = 'Save a skill: a reusable procedure at skills\<name>.md that run_skill can run later. Use it when you work out how to do something reliably, or when the operator asks you to remember a procedure. Write the steps, the tools to call, and how to prove it worked.'
            parameters  = @{
                type = 'object'
                properties = @{
                    name = @{ type = 'string'; description = 'Short file name, e.g. daily-report or fix-wifi' }
                    text = @{ type = 'string'; description = 'The whole markdown file: a # heading, the steps, the tools, and the check' }
                }
                required = @('name', 'text')
            }
        }
        [pscustomobject]@{
            name    = 'routine_save'
            policy  = 'allow'
            description = 'Create or update a routine: a saved task the scheduler runs on a timer, or that can be started from the Routines page. Use it when the operator asks for "every morning summarise my mail", "a team meeting at 9", "check the weather at 7". Name and objective are required.'
            parameters = @{
                type = 'object'
                properties = @{
                    name          = @{ type = 'string'; description = 'Short unique name, e.g. morning-mail' }
                    objective     = @{ type = 'string'; description = 'The task, self-contained, as if you were told it' }
                    every_minutes = @{ type = 'integer'; description = 'How often to run, in minutes (60 hourly, 1440 daily)' }
                    enabled       = @{ type = 'boolean'; description = 'Start it on the timer now (default false)' }
                    matrix        = @{ type = 'boolean'; description = 'Show its last result in the matrix bar' }
                    category      = @{ type = 'string'; description = 'The kind of work, e.g. Coding, Mail, Research. Pick from the crew roles when you can.' }
                    agent         = @{ type = 'string'; description = 'The specialist bot slug that should do it, from crew_list.' }
                    trigger       = @{
                        type = 'object'
                        description = 'Optional event trigger instead of a timer: kind is whatsapp, mail or calendar. from matches a chat/sender, contains matches the message or subject, within is minutes ahead for a calendar reminder.'
                        properties = @{
                            kind     = @{ type = 'string'; description = 'whatsapp, mail or calendar' }
                            from     = @{ type = 'string'; description = 'chat or sender name to match' }
                            contains = @{ type = 'string'; description = 'text the message or subject must contain' }
                            within   = @{ type = 'integer'; description = 'calendar only: how many minutes ahead counts as "soon"' }
                        }
                        required = @('kind')
                    }
                }
                required = @('name', 'objective')
            }
        }
        [pscustomobject]@{
            name    = 'memory_save'
            policy  = 'allow'
            description = 'Save one durable fact for later runs: a decision, a gotcha, a path, how something is configured. Search it with memory_search. Keep it to one or two sentences, with the reason, not a diary entry.'
            parameters = @{
                type = 'object'
                properties = @{
                    text    = @{ type = 'string'; description = 'The fact, self-contained' }
                    project = @{ type = 'string'; description = 'Project it belongs to; defaults to this run' }
                    kind    = @{ type = 'string'; description = 'note, decision, gotcha, or todo' }
                    tags    = @{ type = 'string'; description = 'Space-separated keywords' }
                }
                required = @('text')
            }
        }
        [pscustomobject]@{
            name    = 'memory_search'
            policy  = 'allow'
            description = 'Search what earlier runs saved. Do this when a task looks like something you have done before, or before re-deriving a decision. Searches this run''s project only; pass project "*" to search every project (rarely what you want).'
            parameters = @{
                type = 'object'
                properties = @{
                    query   = @{ type = 'string'; description = 'Words to look for' }
                    project = @{ type = 'string'; description = 'Project to search; defaults to this run, "*" for all' }
                    limit   = @{ type = 'integer'; description = 'How many, default 8, max 30' }
                }
                required = @('query')
            }
        }
        [pscustomobject]@{
            name    = 'memory_list'
            policy  = 'allow'
            description = 'The most recent saved memories for this run''s project, newest first. Use it to see what exists before saving a duplicate. Pass project "*" to list every project.'
            parameters = @{
                type = 'object'
                properties = @{
                    limit   = @{ type = 'integer'; description = 'How many, default 15, max 50' }
                    project = @{ type = 'string'; description = 'Project to list; defaults to this run, "*" for all' }
                }
                required = @()
            }
        }
        [pscustomobject]@{
            name    = 'memory_forget'
            policy  = 'ask'
            description = 'Delete one saved memory by id. Use memory_list or memory_search to find the id first; this cannot be undone.'
            parameters = @{
                type = 'object'
                properties = @{ id = @{ type = 'integer'; description = 'Memory id' } }
                required = @('id')
            }
        }
        [pscustomobject]@{
            name    = 'memory_merge'
            policy  = 'ask'
            description = 'Fold near-duplicate memories into one: keep one id, union the tags into it and delete the others. Use memory_list with duplicates in mind, or the Library panel, to find the ids; this cannot be undone.'
            parameters = @{
                type = 'object'
                properties = @{
                    keep = @{ type = 'integer'; description = 'Memory id to keep (its text is not rewritten)' }
                    drop = @{ type = 'array'; items = @{ type = 'integer' }; description = 'Memory ids to fold in and delete' }
                }
                required = @('keep', 'drop')
            }
        }
        [pscustomobject]@{
            name    = 'crew_list'
            policy  = 'allow'
            description = 'Who is on the crew: each specialist, its role and what it is for, with its slug. Call this before delegating if you are unsure who owns a job.'
            parameters = @{ type = 'object'; properties = @{}; required = @() }
        }
        [pscustomobject]@{
            name    = 'ask_agent'
            policy  = 'allow'
            description = 'Give one crew specialist one job and wait for the answer. Use it instead of doing specialist work yourself: mail and WhatsApp go to comms, code to coder, the diary to organiser, research to recon, scans to pentest, weather to weather, machine work to ops. The specialist has its own persona, voice, runbooks and memories; it cannot see this conversation, so the task must be self-contained.'
            parameters = @{
                type = 'object'
                properties = @{
                    agent     = @{ type = 'string'; description = 'Crew slug or name, e.g. coder, comms, or "Sprocket Cogspanner"' }
                    task      = @{ type = 'string'; description = 'The job, self-contained: what to do and what to report back' }
                    max_steps = @{ type = 'integer'; description = 'Step budget for the specialist, default 6, max 12' }
                }
                required = @('agent', 'task')
            }
        }
        [pscustomobject]@{
            name    = 'route_findings'
            policy  = 'allow'
            description = 'What the route monitor has noticed about your own delegation: cues that point at one bot while another did the work, objectives that matched nobody, and bots doing nothing. Read it before deciding who to ask; the fix is usually that bot''s handles in Settings, not a different choice today.'
            parameters = @{
                type = 'object'
                properties = @{
                    days = @{ type = 'integer'; description = 'How far back to look, default 7, max 30' }
                }
                required = @()
            }
        }
        [pscustomobject]@{
            name    = 'ask_helper'
            policy  = 'allow'
            description = 'Only a crew member can call this: spin up a temporary helper for one self-contained piece of your own job, and wait for its answer. The helper is gone when your job finishes, and what it learns is saved under your own memory tag. Two helpers per job.'
            parameters = @{
                type = 'object'
                properties = @{
                    task      = @{ type = 'string'; description = 'The one job for the helper, self-contained' }
                    max_steps = @{ type = 'integer'; description = 'Step budget for the helper, default 4, max 8' }
                }
                required = @('task')
            }
        }
        [pscustomobject]@{
            name    = 'crew_meeting'
            policy  = 'ask'
            description = 'Hold a short meeting: several crew members answer the same topic in turn, each seeing what the others said, and every line goes into the team feed. Use it when a decision needs more than one speciality - "what should we do about X" - then act on the result yourself. This is discussion, not execution.'
            parameters = @{
                type = 'object'
                properties = @{
                    topic   = @{ type = 'string'; description = 'What the meeting is about, phrased as a question if you can' }
                    agents  = @{ type = 'array'; items = @{ type = 'string' }; description = 'Optional slugs or names; omit for the whole crew (max 6)' }
                    rounds  = @{ type = 'integer'; description = '1 or 2 rounds, default 1' }
                }
                required = @('topic')
            }
        }
        [pscustomobject]@{
            name    = 'spawn_agent'
            policy  = 'ask'
            description = 'Hand a self-contained task to a child agent and wait for its final answer. Use it to keep a long, unrelated investigation out of this conversation. The child has the same tools and working directory but cannot spawn further agents.'
            parameters = @{
                type = 'object'
                properties = @{
                    objective = @{ type = 'string'; description = 'What the child should accomplish, self-contained' }
                    model     = @{ type = 'string'; description = 'Model for the child; defaults to yours' }
                    engine    = @{ type = 'string'; description = 'Engine for the child (ollama, lmstudio, copilot); defaults to yours' }
                    max_steps = @{ type = 'integer'; description = 'Step budget for the child, default 8, max 12' }
                }
                required = @('objective')
            }
        }
        [pscustomobject]@{
            name    = 'spawn_agents'
            policy  = 'ask'
            description = 'Fan out two or three self-contained tasks at once: each runs as its own job in parallel and this call returns all the answers together. Use it when several independent things can be investigated at the same time. Children cannot spawn further agents, share this run''s 3-child budget, and appear in the run list.'
            parameters = @{
                type = 'object'
                properties = @{
                    objectives = @{ type = 'array'; items = @{ type = 'string' }; description = 'Two or three self-contained task strings' }
                    model      = @{ type = 'string'; description = 'Model for the children; defaults to yours' }
                    engine     = @{ type = 'string'; description = 'Engine for the children (ollama, lmstudio, copilot); defaults to yours' }
                    max_steps  = @{ type = 'integer'; description = 'Per-child step budget, default 8, max 12' }
                }
                required = @('objectives')
            }
        }
        [pscustomobject]@{
            name    = 'trash_list'
            policy  = 'allow'
            description = 'List files and folders this agent recently deleted or overwrote. Everything listed can be brought back with trash_restore.'
            parameters = @{ type = 'object'; properties = @{}; required = @() }
        }
        [pscustomobject]@{
            name    = 'trash_restore'
            policy  = 'allow'
            description = 'Restore a trashed file or folder to where it came from. Use trash_list first to see the path.'
            parameters = @{
                type = 'object'
                properties = @{ path = @{ type = 'string'; description = 'Original relative path, the part after the job id in trash_list' } }
                required = @('path')
            }
        }
        [pscustomobject]@{
            name    = 'shell'
            policy  = 'ask'
            description = 'Run a PowerShell command in the agent workspace and return its output. Use for anything the file tools cannot do.'
            parameters = @{
                type = 'object'
                properties = @{
                    command = @{ type = 'string'; description = 'PowerShell command line' }
                    timeout_s = @{ type = 'integer'; description = 'Seconds before the process is killed, default 60, max 300' }
                }
                required = @('command')
            }
        }
        [pscustomobject]@{
            name    = 'shell_sandbox'
            policy  = 'ask'
            description = 'Run a POSIX sh command inside a throwaway Linux container: only the workspace is mounted (at /work), the network is off unless the setting or the network argument allows it, all capabilities are dropped, and memory/CPU/pids are capped. Use it for untrusted or destructive commands. This is not PowerShell: Windows paths, cmdlets and .exe files will not work - use shell for those.'
            parameters = @{
                type = 'object'
                properties = @{
                    command = @{ type = 'string'; description = 'POSIX sh command line, e.g. "ls -la; df -h"' }
                    timeout_s = @{ type = 'integer'; description = 'Seconds before the container is killed, default 60, max 300' }
                    network = @{ type = 'boolean'; description = 'Allow network access for this call (default: the shell.sandboxNetwork setting, off)' }
                }
                required = @('command')
            }
        }
        [pscustomobject]@{
            name    = 'shell_winbox'
            policy  = 'ask'
            description = 'Run a PowerShell command inside Windows Sandbox: a disposable Windows VM with the workspace mapped read-write at C:\work and no host filesystem beyond that. This IS PowerShell (5.1), unlike shell_sandbox (Linux). It boots in 15-40 seconds and opens a window, so use it when a command must not touch the real machine - not for ordinary work.'
            parameters = @{
                type = 'object'
                properties = @{
                    command = @{ type = 'string'; description = 'PowerShell command line, run with C:\work as the current folder' }
                    timeout_s = @{ type = 'integer'; description = 'Seconds before the sandbox is closed, default 180, max 600' }
                    network = @{ type = 'boolean'; description = 'Allow network access for this call (default: the shell.winboxNetwork setting, off)' }
                }
                required = @('command')
            }
        }
        [pscustomobject]@{
            name    = 'http_request'
            policy  = 'ask'
            description = 'Send an HTTP request and return the response body as text. GET, POST, PUT, PATCH, DELETE or HEAD. Whatever you send leaves the machine.'
            parameters = @{
                type = 'object'
                properties = @{
                    url          = @{ type = 'string'; description = 'Absolute http(s) URL' }
                    method       = @{ type = 'string'; description = 'GET (default), POST, PUT, PATCH, DELETE, HEAD' }
                    body         = @{ type = 'string'; description = 'Request body, max 100 KB' }
                    content_type = @{ type = 'string'; description = 'Content-Type for the body, default application/json' }
                    headers      = @{ type = 'object'; description = 'Extra headers as name/value pairs' }
                }
                required = @('url')
            }
        }
        [pscustomobject]@{
            name    = 'sysinfo'
            policy  = 'allow'
            description = 'Report this machine''s resources: CPU, memory, disks, GPU, the busiest processes and the size of the agent workspace. Use it before assuming what the hardware can do.'
            parameters = @{ type = 'object'; properties = @{}; required = @() }
        }
        [pscustomobject]@{
            name    = 'net_info'
            policy  = 'allow'
            description = 'Show this machine''s network: interfaces and addresses, gateways, DNS servers, ARP neighbours, local SMB shares, mapped drives and the public IP.'
            parameters = @{
                type = 'object'
                properties = @{ public = @{ type = 'boolean'; description = 'Set false to skip the public-IP lookup' } }
                required = @()
            }
        }
        [pscustomobject]@{
            name    = 'net_scan'
            policy  = 'allow'
            description = 'Ping-sweep a /24 on the LAN and list the hosts that answer. Omit subnet to use the primary interface.'
            parameters = @{
                type = 'object'
                properties = @{ subnet = @{ type = 'string'; description = 'First three octets, e.g. 192.168.1' } }
                required = @()
            }
        }
        [pscustomobject]@{
            name    = 'net_probe'
            policy  = 'allow'
            description = 'Resolve a DNS name, and/or test whether TCP ports are open on a host. Use it to check whether a service or share is reachable before trying to use it.'
            parameters = @{
                type = 'object'
                properties = @{
                    dns   = @{ type = 'string'; description = 'Hostname to resolve' }
                    host  = @{ type = 'string'; description = 'Hostname or IP to test ports on' }
                    ports = @{ type = 'array'; description = 'Port numbers to test, default 443 and 80' }
                }
                required = @()
            }
        }
        [pscustomobject]@{
            name    = 'ssh_exec'
            policy  = 'ask'
            description = 'Run a command on a remote machine over SSH and return its output. Accepts an ssh config alias (like a hostname you already use) or user@host. Non-interactive: it cannot answer a password prompt, so the host must accept a key.'
            parameters = @{
                type = 'object'
                properties = @{
                    host      = @{ type = 'string'; description = 'ssh alias or hostname, optionally user@host' }
                    command   = @{ type = 'string'; description = 'Command line to run on the remote host' }
                    port      = @{ type = 'integer'; description = 'SSH port, default 22' }
                    key       = @{ type = 'string'; description = 'Path to a private key file' }
                    user      = @{ type = 'string'; description = 'Remote user' }
                    timeout_s = @{ type = 'integer'; description = 'Seconds before the connection is killed, default 60' }
                }
                required = @('host', 'command')
            }
        }
        [pscustomobject]@{
            name    = 'scp_send'
            policy  = 'ask'
            description = 'Copy one local file to a remote host over SCP (uses the Windows OpenSSH client; a key is required, it cannot answer a password). Paths may be absolute or in the workspace.'
            parameters  = @{
                type = 'object'
                properties = @{
                    host   = @{ type = 'string'; description = 'Hostname or IP' }
                    user   = @{ type = 'string'; description = 'Remote user' }
                    local  = @{ type = 'string'; description = 'Local file to send' }
                    remote = @{ type = 'string'; description = 'Destination path on the remote host' }
                    key    = @{ type = 'string'; description = 'Private key file, optional' }
                    port   = @{ type = 'integer'; description = 'SSH port, default 22' }
                }
                required = @('host', 'local', 'remote')
            }
        }
        [pscustomobject]@{
            name    = 'scp_fetch'
            policy  = 'ask'
            description = 'Copy one remote file to this machine over SCP. Same key-only rule as scp_send.'
            parameters  = @{
                type = 'object'
                properties = @{
                    host   = @{ type = 'string'; description = 'Hostname or IP' }
                    user   = @{ type = 'string'; description = 'Remote user' }
                    remote = @{ type = 'string'; description = 'File on the remote host' }
                    local  = @{ type = 'string'; description = 'Where to save it locally' }
                    key    = @{ type = 'string'; description = 'Private key file, optional' }
                    port   = @{ type = 'integer'; description = 'SSH port, default 22' }
                }
                required = @('host', 'remote', 'local')
            }
        }
        [pscustomobject]@{
            name    = 'ftp_send'
            policy  = 'ask'
            description = 'Upload one file to an FTP or FTPS server (passive mode). Settings > FTP can supply host, user, password and TLS, so the normal call is just {local, remote} and no credential ever appears in a tool argument. Relative local paths start in the workspace.'
            parameters  = @{
                type = 'object'
                properties = @{
                    local    = @{ type = 'string'; description = 'Local file to upload, relative to workspace\' }
                    remote   = @{ type = 'string'; description = 'Destination path on the server, e.g. public_html/index.html' }
                    host     = @{ type = 'string'; description = 'FTP host (blank uses Settings > FTP)' }
                    user     = @{ type = 'string'; description = 'User name (blank uses Settings > FTP, else anonymous)' }
                    password = @{ type = 'string'; description = 'Password - prefer Settings > FTP; anything passed here is redacted from the transcript and audit but still visible to you' }
                    tls      = @{ type = 'boolean'; description = 'Explicit FTPS (AUTH TLS); blank uses Settings > FTP' }
                }
                required = @('local', 'remote')
            }
        }
        [pscustomobject]@{
            name    = 'ftp_fetch'
            policy  = 'ask'
            description = 'Download one file from an FTP or FTPS server (passive mode). Settings > FTP can supply host, user, password and TLS.'
            parameters  = @{
                type = 'object'
                properties = @{
                    remote   = @{ type = 'string'; description = 'File on the server' }
                    local    = @{ type = 'string'; description = 'Where to save it, relative to workspace\' }
                    host     = @{ type = 'string'; description = 'FTP host (blank uses Settings > FTP)' }
                    user     = @{ type = 'string'; description = 'User name (blank uses Settings > FTP, else anonymous)' }
                    password = @{ type = 'string'; description = 'Password - prefer Settings > FTP' }
                    tls      = @{ type = 'boolean'; description = 'Explicit FTPS (AUTH TLS); blank uses Settings > FTP' }
                }
                required = @('remote', 'local')
            }
        }
        [pscustomobject]@{
            name    = 'mud_open'
            policy  = 'ask'
            description = 'Open a PRIVATE raw TCP session to a MUD, BBS or other text service and return whatever it says first. Telnet negotiation is stripped, so this works where the telnet client is not installed. Prefer term_list / term_read / term_send when a shared terminal session is open - that is the one the operator is watching - and this call refuses to open a second socket to a host:port that already has one.'
            parameters  = @{
                type = 'object'
                properties = @{
                    host = @{ type = 'string'; description = 'Hostname or IP' }
                    port = @{ type = 'integer'; description = 'Port, e.g. 4000' }
                }
                required = @('host')
            }
        }
        [pscustomobject]@{
            name    = 'mud_send'
            policy  = 'ask'
            description = 'Send a line to the private MUD session opened with mud_open and return what comes back. For the shared session the operator is watching, use term_send instead. One line per call.'
            parameters  = @{
                type = 'object'
                properties = @{ text = @{ type = 'string'; description = 'The line to send' } }
                required = @('text')
            }
        }
        [pscustomobject]@{
            name    = 'mud_read'
            policy  = 'allow'
            description = 'Read whatever the private MUD session (mud_open) has to say in the next window (default 1.5 s). For the shared terminal session use term_read.'
            parameters  = @{
                type = 'object'
                properties = @{ milliseconds = @{ type = 'integer'; description = 'How long to listen, 200-8000, default 1500' } }
                required = @()
            }
        }
        [pscustomobject]@{
            name    = 'mud_close'
            policy  = 'allow'
            description = 'Close the MUD session. The connection also dies with the run, but saying so is tidier.'
            parameters  = @{ type = 'object'; properties = @{}; required = @() }
        }
        [pscustomobject]@{
            name    = 'web_fetch'
            policy  = 'ask'
            description = 'Fetch a web page and return it as readable text with the HTML stripped. Prefer this over http_request when you want to read a page rather than see raw markup.'
            parameters = @{
                type = 'object'
                properties = @{ url = @{ type = 'string'; description = 'Absolute http(s) URL' } }
                required = @('url')
            }
        }
        [pscustomobject]@{
            name    = 'run_skill'
            policy  = 'allow'
            description = 'Load a written procedure (a skill) and follow it. Use it when the task matches a skill name you were told about.'
            parameters = @{
                type = 'object'
                properties = @{ name = @{ type = 'string'; description = 'Skill name, e.g. workspace-review' } }
                required = @('name')
            }
        }
        [pscustomobject]@{
            name    = 'plan'
            policy  = 'allow'
            description = 'Record or update a short checklist for this task so you can keep track across steps. Pass the whole list each time; done is how many are finished.'
            parameters = @{
                type = 'object'
                properties = @{
                    items = @{ type = 'array'; description = 'Task lines, in order' }
                    done  = @{ type = 'integer'; description = 'How many leading items are complete' }
                }
                required = @('items')
            }
        }
        [pscustomobject]@{
            name    = 'web_search'
            policy  = 'allow'
            description = 'Search the web and get titles, URLs and snippets. Use it to find pages when you do not know the address, then web_fetch the ones worth reading. No API key needed: Brave first, DuckDuckGo HTML when Brave has nothing, Bing as the last fallback.'
            parameters = @{
                type = 'object'
                properties = @{
                    query = @{ type = 'string'; description = 'What to search for' }
                    limit = @{ type = 'integer'; description = 'How many results (default 6, max 15)' }
                }
                required = @('query')
            }
        }
        [pscustomobject]@{
            name    = 'screenshot'
            policy  = 'allow'
            description = 'Render a web page or a local HTML file with headless Edge/Chrome and save a PNG in the run folder. Use it to check a layout, or to give a vision model an image of a page.'
            parameters = @{
                type = 'object'
                properties = @{
                    url    = @{ type = 'string'; description = 'http/https address to render' }
                    path   = @{ type = 'string'; description = 'Local file instead of a URL (relative paths start in the workspace)' }
                    width  = @{ type = 'integer'; description = 'Viewport width (default 1280)' }
                    height = @{ type = 'integer'; description = 'Viewport height (default 800)' }
                }
                required = @()
            }
        }
        [pscustomobject]@{
            name    = 'look_at'
            policy  = 'allow'
            description = 'Send an image to the model doing this run and get back what it sees: use it after screenshot to check a page really renders, or to read any PNG/JPG the run can reach. Needs a vision-capable model; a text-only one answers with an error that says so.'
            parameters = @{
                type = 'object'
                properties = @{
                    path     = @{ type = 'string'; description = 'Image file (relative paths start in the run folder)' }
                    question = @{ type = 'string'; description = 'What to ask about it (default: describe it and point out anything wrong)' }
                }
                required = @('path')
            }
        }
        [pscustomobject]@{
            name    = 'ask_copilot'
            policy  = 'allow'
            description = 'Hand a self-contained piece of work to the second model and get its answer back as text. Use it when the work needs no files or tools - drafting a paragraph, explaining something, writing a code snippet, summarising. It costs nothing locally. The result is prefixed with [written by <model>]; pass it on as the work, do not pretend you wrote it. It cannot touch the machine, so you still do anything that reads or writes files.'
            parameters = @{
                type = 'object'
                properties = @{
                    prompt    = @{ type = 'string'; description = 'The complete request; the other model cannot see this conversation' }
                    system    = @{ type = 'string'; description = 'Optional instruction for how to answer' }
                    maxTokens = @{ type = 'integer'; description = 'Answer length cap (default 700)' }
                }
                required = @('prompt')
            }
        }
        [pscustomobject]@{
            name    = 'ask_coder'
            policy  = 'allow'
            description = 'Hand a self-contained coding job to the coding model (Settings > Models by task > Coding and app generation) and get the code back as text. Use it for a page, a snippet, or a fix that needs no files - then save the result yourself with fs_write or app_create. The result is prefixed with [written by <model> via ask_coder]; pass it on as the work. It cannot touch the machine.'
            parameters = @{
                type = 'object'
                properties = @{
                    prompt    = @{ type = 'string'; description = 'The complete coding request; the coding model cannot see this conversation' }
                    system    = @{ type = 'string'; description = 'Optional instruction for how to answer' }
                    maxTokens = @{ type = 'integer'; description = 'Answer length cap (default 1800)' }
                }
                required = @('prompt')
            }
        }
        [pscustomobject]@{
            name    = 'team_say'
            policy  = 'allow'
            description = 'Say one short line to the other agents on this run''s team (its parent and siblings in a spawn_agents family) and to the Team room. Use it to hand over a finding, ask a sibling a question, or say what you are doing. It is chat, not a command: nobody is obliged to act on it. Text only, 400 characters.'
            parameters = @{
                type = 'object'
                properties = @{
                    text = @{ type = 'string'; description = 'One line, as if speaking to a colleague' }
                    to   = @{ type = 'string'; description = 'Optional: a teammate''s job id or name' }
                }
                required = @('text')
            }
        }
        [pscustomobject]@{
            name    = 'team_read'
            policy  = 'allow'
            description = 'Read recent lines from this run''s team chat (parent, siblings, children). Use it before answering a question a teammate asked you, or when you need to know what the others found.'
            parameters = @{
                type = 'object'
                properties = @{
                    minutes = @{ type = 'integer'; description = 'How far back, default 30' }
                    limit   = @{ type = 'integer'; description = 'How many lines, default 20' }
                }
                required = @()
            }
        }
        [pscustomobject]@{
            name    = 'propose'
            policy  = 'allow'
            description = 'File an improvement idea for the operator to decide on. Use it when you notice something genuinely worth changing - a tool that is missing a parameter, a page that hides what matters, a repeated failure with a cause you understand - instead of only mentioning it in chat. It is recorded and appears in the crew feed; **you do not implement it** and must not change files because of it. One line for the title, then the reasoning and the smallest change that would fix it. Three open proposals per bot.'
            parameters = @{
                type = 'object'
                properties = @{
                    title  = @{ type = 'string'; description = 'One line: what to change (max 120 chars)' }
                    body   = @{ type = 'string'; description = 'Why it matters and the smallest fix, with the file or app named when you know it' }
                    kind   = @{ type = 'string'; description = 'improvement | bug | app | doc (default improvement)' }
                    target = @{ type = 'string'; description = 'Optional: the app name or file path this concerns, e.g. "modules\\tank" or "Home"' }
                }
                required = @('title')
            }
        }
        [pscustomobject]@{
            name    = 'second_opinion'
            policy  = 'allow'
            description = 'Ask the second model configured for this run to check your work. Pass the answer you are about to give. It replies with VERDICT (pass/partial/fail), ISSUES and a FINAL answer. If the verdict is partial or fail, fix what ISSUES names before answering the operator. Use it once, at the end, not after every step.'
            parameters = @{
                type = 'object'
                properties = @{
                    answer = @{ type = 'string'; description = 'The answer or result you want checked; blank uses your last message' }
                }
                required = @()
            }
        }
        [pscustomobject]@{
            name    = 'verify'
            policy  = 'ask'
            description = 'Check your own work. mode=syntax parses every .ps1/.psm1 in the app and lists the errors; mode=selftest runs test-agent.ps1 (about a minute, starts a scratch instance) and reports pass/fail. Use syntax after editing PowerShell; use selftest after changing core behaviour.'
            parameters = @{
                type = 'object'
                properties = @{
                    mode = @{ type = 'string'; description = 'syntax (default) or selftest' }
                }
                required = @()
            }
        }
        [pscustomobject]@{
            name    = 'rewind'
            policy  = 'ask'
            description = 'Put files back to how they were before a step of a run. Call it with no step to list the checkpoints, then with step=<n> to restore. Before each fs_write/fs_patch/fs_move/fs_delete the files it touches are copied, so this is a real undo - a file the run created is removed, an edited one is restored (the current version is kept in the trash).'
            parameters = @{
                type = 'object'
                properties = @{
                    step = @{ type = 'integer'; description = 'Restore the files as they were before this step; omit to list checkpoints' }
                    job  = @{ type = 'string'; description = 'Job id; defaults to the current run' }
                }
                required = @()
            }
        }
        [pscustomobject]@{
            name    = 'repo_map'
            policy  = 'allow'
            description = 'Skeleton of a folder: every source file it holds, with the functions in each and their line numbers, without reading the files. Use it first when you need to find where something lives in an unfamiliar folder, then fs_read only the file you need. Pass function_name to get every call site of one function instead - the check before renaming or changing its signature.'
            parameters = @{
                type = 'object'
                properties = @{
                    path          = @{ type = 'string'; description = 'Folder to map (relative paths start in workspace; ..\ is the poweragent folder)' }
                    max_files     = @{ type = 'integer'; description = 'Cap on files listed (default 150)' }
                    function_name = @{ type = 'string'; description = 'Optional: list every call site and the definition of this function' }
                }
                required = @()
            }
        }
        [pscustomobject]@{
            name    = 'install_tool'
            policy  = 'ask'
            description = 'Install a package the task needs, with winget, choco, scoop, npm or pip. Afterwards verify with shell: where <exe> or <exe> --version.'
            parameters = @{
                type = 'object'
                properties = @{
                    package = @{ type = 'string'; description = 'Package id or name, e.g. Insecure.Nmap' }
                    manager = @{ type = 'string'; description = 'winget (default), choco, scoop, npm or pip' }
                }
                required = @('package')
            }
        }
        [pscustomobject]@{
            name    = 'time'
            policy  = 'allow'
            description = 'Current local date, time and time zone.'
            parameters = @{ type = 'object'; properties = @{}; required = @() }
        }
        [pscustomobject]@{
            name    = 'session_list'
            policy  = 'allow'
            description = 'List earlier runs (their id, status, step count, project and objective), newest first. Use it to find a past run before session_read. This is a database query, so filter freely: query="beer labels" finds runs whose objective mentions it.'
            parameters = @{
                type = 'object'
                properties = @{
                    project = @{ type = 'string'; description = 'Only runs in this project, optional' }
                    status  = @{ type = 'string'; description = 'Only runs with this status (done, stopped, failed, cancelled)' }
                    query   = @{ type = 'string'; description = 'Only runs whose objective, id or model contains this text' }
                    limit   = @{ type = 'integer'; description = 'How many to show, default 15, max 60' }
                }
                required = @()
            }
        }
        [pscustomobject]@{
            name    = 'session_read'
            policy  = 'allow'
            description = 'Read a previous run transcript: objective, plan, every tool call with its result, and the final answer. Accepts a full id or an unambiguous suffix.'
            parameters = @{
                type = 'object'
                properties = @{
                    id   = @{ type = 'string'; description = 'Session id from session_list' }
                    full = @{ type = 'boolean'; description = 'Keep up to 2000 chars per tool result instead of 400' }
                }
                required = @('id')
            }
        }
        [pscustomobject]@{
            name    = 'session_tag'
            policy  = 'allow'
            description = 'File a session into a project and/or add a short note, so past work can be found again. Project names are free text.'
            parameters = @{
                type = 'object'
                properties = @{
                    id      = @{ type = 'string'; description = 'Session id' }
                    project = @{ type = 'string'; description = 'Project / library name' }
                    note    = @{ type = 'string'; description = 'One line about what this run did' }
                    tags    = @{ type = 'array'; description = 'Optional tags' }
                }
                required = @('id')
            }
        }
        [pscustomobject]@{
            name    = 'speak'
            policy  = 'allow'
            description = 'Say something out loud through the Windows speech engine. Use it sparingly, when a person asked to be told something.'
            parameters = @{
                type = 'object'
                properties = @{ text = @{ type = 'string'; description = 'What to say' } }
                required = @('text')
            }
        }
        [pscustomobject]@{
            name    = 'notify'
            policy  = 'allow'
            description = 'Raise a notification in the dashboard (a toast, bottom right) and on the desktop when the window is behind another app. Use it when a long task is finished, when something needs the operator, or when they asked to be told. Keep the title short. Set urgent only for something that must not wait until morning: it is spoken aloud even inside quiet hours, and the toast stays until dismissed.'
            parameters = @{
                type = 'object'
                properties = @{
                    title   = @{ type = 'string'; description = 'Short heading, e.g. "Tests passed"' }
                    message = @{ type = 'string'; description = 'One or two sentences of detail' }
                    kind    = @{ type = 'string'; enum = @('info', 'good', 'bad'); description = 'Colour: good for success, bad for a failure' }
                    urgent  = @{ type = 'boolean'; description = 'An emergency: bypasses quiet hours by speaking aloud, and the toast does not auto-dismiss. Do not use it for ordinary progress.' }
                }
                required = @('title')
            }
        }
        [pscustomobject]@{
            name    = 'tools_search'
            policy  = 'allow'
            description = 'Find a tool by plain words when the one you need is not in the current set. Returns matching tool names, their policy and a one-line description; then call tools_run with that name.'
            parameters = @{
                type = 'object'
                properties = @{
                    query = @{ type = 'string'; description = 'Words to match, e.g. "mail calendar" or "github issue"' }
                    limit = @{ type = 'integer'; description = 'Maximum results (default 20)' }
                }
                required = @('query')
            }
        }
        [pscustomobject]@{
            name    = 'tools_run'
            policy  = 'allow'
            description = 'Run a tool found with tools_search, by name, with its arguments. Only tools whose policy is allow can be run this way; if the answer says it needs the operator, put that in your reply instead of retrying.'
            parameters = @{
                type = 'object'
                properties = @{
                    name = @{ type = 'string'; description = 'Exact tool name from tools_search' }
                    args = @{ type = 'object'; description = 'Arguments for that tool' }
                }
                required = @('name')
            }
        }
    )

    $all += @(Get-MudTools)
    # The app store: list/create feature apps, list/save/remove MCP servers.
    # They are the same operations Settings performs, as tools, so "add an app
    # that ..." is an instruction (agent\32-appstore.ps1, docs\ADDING_APPS.md).
    $all += @(Get-AppStoreTools)

    if ($Profile -eq 'minimal') {
        return @($all | Where-Object { $minimal -contains $_.name })
    }

    # Plugin tools are only offered in the full profile.
    foreach ($pt in (Get-PluginTools $A)) {
        $all += [pscustomobject]@{
            name        = $pt.name
            policy      = $pt.policy
            description = $pt.description
            parameters  = $pt.parameters
            handler     = $pt.handler
            plugin      = $pt.plugin
        }
    }

    # Feature modules contribute tools in exactly the plugin shape, so the
    # dispatcher and the policy gate need no special case for them.
    if ($A -and $A.FeatureTools) {
        foreach ($ft in (To-Array $A.FeatureTools)) { $all += $ft }
    }

    # Tell the model which of these cannot actually work yet. A tool that exists
    # but has no credentials is a trap: a small model asked to "list my mail" with
    # mail_list and agentmail_check in the list chose agentmail_check (an IMAP
    # tool with no IMAP host configured) and answered with a settings error.
    foreach ($t in $all) {
        $why = Get-ToolConfigNote -A $A -Name ([string]$t.name)
        if (-not $why) { continue }
        $d = [string]$t.description
        # Not -like: a wildcard pattern starting with '[' is a character class and
        # throws ("The specified wildcard character pattern is not valid").
        if ($d.StartsWith('[not configured')) { continue }
        $t | Add-Member -NotePropertyName description -NotePropertyValue ('[not configured: ' + $why + '] ' + $d) -Force
    }

    # 'email' is the email-replies routine's seat: the mail tools and nothing else.
    # It MUST sit after the FeatureTools block above - agentmail_* arrives with
    # $A.FeatureTools, and a profile that returns earlier sees only the built-ins.
    # That is not a cosmetic slip: with one tool left the tools array serialises as
    # an object, and the engine answers 400 "cannot unmarshal object into ... []Tool".
    # No filesystem tools either - a model offered fs_list/fs_read beside the mail
    # tools spent the run listing the workspace and reading `..\inbox` as if that
    # were the mailbox.
    if ($Profile -eq 'email') {
        $comms = @(
            'agentmail_inbox', 'agentmail_reply', 'agentmail_check', 'agentmail_send',
            'agentmail_contacts', 'agentmail_contact_set',
            'mail_read', 'mail_list', 'mail_send', 'time'
        )
        return @($all | Where-Object { $comms -contains $_.name })
    }

    # 'mud' is what a text-world player needs and nothing else. This is not just
    # tidiness: every tool schema is prompt tokens on every single call, and 82 of
    # them is why a 12B model spent ten minutes on one step before timing out.
    if ($Profile -eq 'mud') {
        $mudSet = @(
            'term_list', 'term_read', 'term_send', 'term_walk', 'term_login', 'term_close', 'term_advice',
            'mud_recall', 'mud_map', 'mud_note',
            'atlas_route', 'atlas_search', 'atlas_room',
            'plan', 'time'
        )
        return @($all | Where-Object { $mudSet -contains $_.name })
    }

    # 'replies' is what the draft-replies routine needs and nothing else: it reads a
    # conversation, writes a reply and stops. It does not browse, run shell or send.
    # Six schemas fit a 16k window with room for the conversation; the full set is
    # 25k tokens of built-ins plus 44k of MCP, which the server truncated - and a
    # model whose tools have been cut off calls whatever is left, which is how a
    # reply routine ended up searching for papers about WhatsApp.
    if ($Profile -eq 'replies') {
        $replySet = @('wa_reply_candidates', 'wa_reply_context', 'wa_draft_save', 'notify', 'ask_copilot', 'time')
        return @($all | Where-Object { $replySet -contains $_.name })
    }

    return $all
}

function Get-AgentToolSchema {
    # OpenAI-compatible tools array: built-ins plus whatever the MCP servers
    # advertised when they were started. The profile decides how many of them
    # are offered; execution stays permissive so a restored job's remembered
    # tool still works.
    #
    # -ToolProfile overrides the run's profile for one call, and -NoMcp leaves the
    # MCP tools out: Invoke-ModelTurn uses both to fit a small model's window.
    # NB the internal choice must not be called $profile: PowerShell is
    # case-insensitive, so `$profile` IS `$Profile`, and assigning it wiped the
    # parameter before it was read - the override silently did nothing.
    param($A, [string]$ToolProfile = '', [switch]$NoMcp, [string]$Privacy = 'any', [string[]]$Groups = @())

    $choice = 'full'
    if ($A -and $A.Profile) { $choice = [string]$A.Profile }
    if ($ToolProfile) { $choice = $ToolProfile }

    $out = @()
    foreach ($t in (Get-AgentTools -A $A -Profile $choice)) {
        $out += [pscustomobject]@{
            type     = 'function'
            function = [pscustomobject]@{
                name        = $t.name
                description = $t.description
                parameters  = $t.parameters
            }
        }
    }
    # MCP tools belong to the full set only. Every narrow profile exists because a
    # model's window is small or its choice is narrow; appending 97 MCP schemas to
    # it defeats both (the reply routine got its six tools plus 44k of MCP and had
    # to be trimmed again on every turn).
    if ($choice -eq 'full' -and -not $NoMcp) {
        foreach ($t in (Get-McpToolDefinitions $A)) {
            $out += [pscustomobject]@{
                type     = 'function'
                function = [pscustomobject]@{
                    name        = $t.name
                    description = $t.description
                    parameters  = $t.parameters
                }
            }
        }
    }
    # A routed turn offers one family instead of everything. -Groups is set by the
    # router in Invoke-ModelTurn; empty means no routing, which is what an explicit
    # -ToolProfile run still wants.
    #
    # tools_search/tools_run always survive the filter. They are how any tool not in
    # the chosen family is still reachable, so a wrong guess costs one search call
    # rather than a capability: "preserve all functionality" is a property of this
    # line, not of the router being right.
    if (@($Groups).Count) {
        $want = @{}
        foreach ($g in @($Groups)) { $want[([string]$g).ToLowerInvariant()] = $true }
        $keep = @('tools_search', 'tools_run')
        $out = @($out | Where-Object {
                $n = [string]$_.function.name
                ($keep -contains $n) -or $want.ContainsKey((Get-ToolGroup $n))
            })
    }

    # A private run must not be offered a tool that reaches another provider.
    # Leaving it in the list only costs a step: the model calls ask_copilot, the
    # guard refuses, and on a 3 GB card that wasted call is about 100 seconds -
    # and the refusal text tempts a small model into echoing "[written by
    # ask_copilot]" in its answer. The dispatch guard still enforces the rule if
    # something calls anyway; this only stops the pointless attempt.
    if ($Privacy -ne 'any') {
        $out = @($out | Where-Object { [string]$_.function.name -ne 'ask_copilot' })
    }
    return $out
}

function Get-FocusedToolSchema {
    # The minimal set, plus the tools whose name or description best matches the
    # objective. This is the answer to a request the router could not place: the
    # model gets the core tools and the discovery pair, not the whole registry.
    # Deterministic and cheap; tools_search/tools_run are in the minimal set, so
    # every other tool is still one search away.
    param($A, [string]$Objective, [string]$Privacy = 'any', [int]$Extra = 6)

    $small = @(Get-AgentToolSchema -A $A -ToolProfile 'minimal' -Privacy $Privacy)
    $have = @{}
    foreach ($t in $small) { $have[[string]$t.function.name] = $true }

    $stop = @('with', 'that', 'this', 'from', 'have', 'what', 'your', 'about', 'please', 'check', 'list',
        'look', 'into', 'them', 'they', 'then', 'than', 'task', 'will', 'would', 'could', 'should', 'give',
        'make', 'take', 'some', 'over', 'last', 'next', 'the', 'and', 'for', 'you', 'can', 'any', 'all',
        'out', 'get', 'got', 'just', 'also', 'more', 'most', 'very', 'much', 'many', 'like', 'want',
        'need', 'let', 'its', 'use', 'using', 'find', 'me', 'my', 'i', 'a', 'an', 'to', 'of', 'in', 'on',
        'is', 'are', 'was', 'were', 'be', 'been', 'being', 'do', 'does', 'did', 'it', 'we', 'us', 'our',
        'he', 'she', 'his', 'her', 'there', 'here', 'where', 'when', 'why', 'how', 'new', 'one')
    $words = @(([string]$Objective).ToLowerInvariant() -split '[^a-z0-9]+' |
        Where-Object { $_.Length -ge 3 -and $stop -notcontains $_ } |
        ForEach-Object { Get-ToolStem $_ } | Select-Object -Unique | Select-Object -First 32)
    $syn = @{
        email = @('mail', 'mailbox', 'inbox'); mail = @('email', 'mailbox', 'inbox')
        appointment = @('calendar', 'event'); appointments = @('calendar', 'event')
        calendar = @('event', 'appointment'); meeting = @('calendar', 'event')
        meetings = @('calendar', 'event'); schedule = @('calendar', 'event')
        file = @('folder', 'path'); files = @('folder', 'path')
        image = @('picture', 'media', 'photo'); images = @('picture', 'media', 'photo')
        photo = @('image', 'media'); weather = @('forecast', 'temperature', 'rain', 'wind')
        forecast = @('weather'); buy = @('shop', 'price', 'store', 'web', 'search')
        shop = @('buy', 'price', 'store', 'web', 'search'); shopping = @('shop', 'buy', 'price', 'web', 'search')
        sock = @('shop', 'buy', 'clothes', 'web', 'search'); socks = @('sock')
        clothes = @('shop', 'buy', 'web'); near = @('web', 'search')
    }
    $expanded = @($words)
    foreach ($w in $words) { if ($syn.ContainsKey($w)) { $expanded += $syn[$w] } }
    $words = @($expanded | ForEach-Object { Get-ToolStem $_ } | Select-Object -Unique)
    if (-not $words.Count) { return $small }

    $ranked = @()
    foreach ($t in @(Get-AgentTools -A $A -Profile 'full')) {
        $n = [string]$t.name
        if (-not $n -or $have.ContainsKey($n)) { continue }
        $hay = ($n + ' ' + [string]$t.description).ToLowerInvariant()
        $score = 0
        foreach ($w in $words) { if ($hay.Contains($w)) { $score++ } }
        if ($score -lt 1) { continue }
        $ranked += [pscustomobject]@{ name = $n; score = $score; tool = $t }
    }
    $top = @($ranked | Sort-Object -Property @{ Expression = { $_.score }; Descending = $true }, @{ Expression = { $_.name } } |
            Select-Object -First $Extra)
    foreach ($r in $top) {
        $small += [pscustomobject]@{
            type     = 'function'
            function = [pscustomobject]@{ name = $r.name; description = $r.tool.description; parameters = $r.tool.parameters }
        }
    }
    return @($small)
}

function Get-ToolByName {
    param([string]$Name)
    foreach ($t in (Get-AgentTools)) { if ($t.name -eq $Name) { return $t } }
    return $null
}

