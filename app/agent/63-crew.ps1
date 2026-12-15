# agent\63-crew.ps1
#
# The crew: persistent specialists with a name, a role, a personality and a voice.
#
# Until now "an agent" was one run - the name on the bar was hashed from the run id,
# so nothing could be taught, because there was nothing for the teaching to stick
# to. A crew member is the opposite: a fixed identity that many runs report to, with
# its own persona, its own voice, its own runbooks and its own memory tag.
#
# The main agent stays the foreman: it decides, and delegates with `ask_agent` (one
# specialist, one job) or `crew_meeting` (several at once, each answering the same
# question and saying what it needs from the others).
#
# Storage is `crew.json` beside the settings: a list, not flat dotted keys, and the
# operator's own roster rather than the app's defaults, so it is git-ignored and
# never travels in a package. Delete it and the default crew comes back.

function Get-CrewThemes {
    # A theme is where one bot's workers come from. The bot itself has a human name
    # (colleagues should sound like colleagues); its swarm is drawn from a story, so
    # a name on the bar tells you whose worker it is without a lookup: "Ratchet" is
    # the coder's, "Pippin" is the sentinel's.
    #
    # Twelve names each, because two helpers per job and six jobs is the most one
    # bot can have alive in an evening; the list wraps rather than running out.
    return @(
        @{ id = 'lotr'; label = 'Lord of the Rings'; names = @(
            'Samwise', 'Peregrin', 'Meriadoc', 'Elanor', 'Beregond', 'Hirgon',
            'Ioreth', 'Bergil', 'Faramir', 'Dernhelm', 'Grimbold', 'Hallas') }
        @{ id = 'narnia'; label = 'Narnia'; names = @(
            'Tumnus', 'Reepicheep', 'Puddleglum', 'Jill', 'Eustace', 'Shasta',
            'Aravis', 'Caspian', 'Drinian', 'Hwin', 'Bree', 'Nikabrik') }
        @{ id = 'starfleet'; label = 'Starfleet'; names = @(
            'Tuvok', 'Data', 'Odo', 'Dax', 'Kira', 'Bashir',
            'Geordi', 'Worf', 'Chapel', 'Uhura', 'Sulu', 'Crusher') }
        @{ id = 'scifi'; label = 'Science fiction'; names = @(
            'Hal', 'GERTY', 'TARS', 'Case', 'Molly', 'Wintermute',
            'Deckard', 'Ripley', 'Hicks', 'Vasquez', 'Bishop', 'Newt') }
        @{ id = 'greek'; label = 'Greek myth'; names = @(
            'Atlas', 'Iris', 'Hermes', 'Hephaestus', 'Cassandra', 'Argus',
            'Orion', 'Leto', 'Perseus', 'Andromeda', 'Talos', 'Echo') }
        @{ id = 'noir'; label = 'Noir'; names = @(
            'Marlowe', 'Spade', 'Gutman', 'Brigid', 'Cairo', 'Velma',
            'Effie', 'Sam', 'Nora', 'Lund', 'Archer', 'Sternwood') }
        @{ id = 'dungeon'; label = 'Dungeon crawl'; names = @(
            'Torchbearer', 'Dice', 'Pawn', 'Rook', 'Lantern', 'Tally',
            'Hasp', 'Wick', 'Sconce', 'Grub', 'Clatter', 'Moth') }
        @{ id = 'practical'; label = 'Plain English'; names = @(
            'Able', 'Baker', 'Charlie', 'Delta', 'Echo', 'Foxtrot',
            'Golf', 'Hotel', 'India', 'Juliet', 'Kilo', 'Lima') }
    )
}

function Get-CrewTheme {
    param([string]$Id)
    $themes = @(Get-CrewThemes)
    if (-not $Id) { return ($themes | Where-Object { $_.id -eq 'practical' } | Select-Object -First 1) }
    $hit = $themes | Where-Object { $_.id -eq $Id } | Select-Object -First 1
    if ($hit) { return $hit }
    return ($themes | Where-Object { $_.id -eq 'practical' } | Select-Object -First 1)
}

function Get-CrewHelperName {
    # The swarm. A helper is a temporary pair of hands for one bot, so it is named
    # from that bot's theme rather than after a person - and it is thrown away when
    # the job ends, which is exactly how it should feel.
    param($A, [string]$Slug, [int]$Index = 1, [string]$Theme = '')

    if (-not $Theme -and $A -and $Slug) {
        try {
            $m = Get-CrewMemberBySlug $A $Slug
            if ($m -and $m.theme) { $Theme = [string]$m.theme }
        } catch { }
    }
    $t = Get-CrewTheme $Theme
    $names = @($t.names)
    if (-not $names.Count) { return ('Worker ' + $Index) }
    $i = [math]::Max(0, $Index - 1) % $names.Count
    return [string]$names[$i]
}

function Get-DefaultThemeFor {
    # What a bot's workers come from if nobody chose. Varied on purpose, so the
    # bar reads as several different households rather than one.
    param([string]$Slug)
    $map = @{
        coder = 'scifi'; comms = 'noir'; talker = 'narnia'; organiser = 'greek'
        recon = 'starfleet'; sentinel = 'lotr'; ops = 'practical'; weather = 'narnia'
        gamer = 'dungeon'
    }
    if ($map.ContainsKey([string]$Slug)) { return $map[[string]$Slug] }
    return 'practical'
}

function Get-CrewNameSeed {
    # Names are chosen, not hard-coded: the seed is the bot's slug plus this
    # machine and this user, so two installs do not end up with the same eight
    # people, and one install keeps the same ones across restarts (they are
    # persisted in crew.json anyway - this only decides the first draft).
    param([string]$Slug)
    $machine = ''
    try { $machine = [string]$env:COMPUTERNAME } catch { }
    $user = ''
    try { $user = [string]$env:USERNAME } catch { }
    return ([string]$Slug + '|' + $machine + '|' + $user)
}

function Get-CrewNameHash {
    param([string]$Text)
    [uint64]$h = 2166136261
    foreach ($ch in ([string]$Text).ToCharArray()) {
        $h = $h -bxor [uint64][int][char]$ch
        $h = ($h * 16777619) % [uint64]4294967296
    }
    return $h
}

function Get-DefaultCrewAvatar {
    # The core bots' faces, in the crew rather than in ui.html only. Kept here so
    # the server can write one down: until 2026-11-26 a chosen avatar lived in the
    # browser's localStorage and an unchosen one existed only in ui.html, so
    # nothing outside the dashboard (a pane, a report, a python app) could draw a
    # bot. The names match ui.html's AVATARS ids.
    param([string]$Slug)

    $map = @{
        coder = 'robot'; comms = 'thief'; talker = 'bard'; organiser = 'knight'
        recon = 'hunter'; sentinel = 'dragon'; ops = 'workman'; weather = 'fairy'; gamer = 'goblin'
    }
    $s = ([string]$Slug).ToLowerInvariant()
    if ($map.ContainsKey($s)) { return $map[$s] }
    return ''
}

function Get-CrewAvatarFromPool {
    # A stable pick from the dashboard's avatars for a bot with no preference.
    # Deterministic so the same slug always gets the same face, on screen and in
    # a saved roster.
    param([string]$Slug)

    $pool = @('robot', 'knight', 'hunter', 'workman', 'bard', 'dragon', 'goblin', 'cat',
              'monkey', 'fish', 'fairy', 'imp', 'slime', 'dog', 'witch', 'elf', 'fighter', 'thief')
    $seed = 0
    foreach ($ch in ([string]$Slug).ToCharArray()) { $seed = ($seed * 31 + [int]$ch) % 100000 }
    return $pool[$seed % $pool.Count]
}

function New-CrewName {
    # Real human names. The bots are colleagues, so they get names a person would
    # answer to - the fantasy stays for the swarms, which is where it belongs.
    # -Used is the names already taken, and a first name is part of what makes a
    # crew readable: two Samirs in eight people reads like a bug.
    param([string]$Slug, [string[]]$Used = @(), [string]$Salt = '')

    $first = @('Sarah', 'David', 'Maya', 'Tom', 'Priya', 'James', 'Aisha', 'Daniel',
               'Elena', 'Marcus', 'Nadia', 'Owen', 'Rachel', 'Samir', 'Lucy', 'Nathan',
               'Grace', 'Victor', 'Amara', 'Felix', 'Clara', 'Hugo', 'Ingrid', 'Jonah')
    $last = @('Chen', 'Okoro', 'Patel', 'Reilly', 'Nair', 'Whitfield', 'Rahman', 'Brookes',
              'Vasquez', 'Hale', 'Lindqvist', 'Adeyemi', 'Moreau', 'Kaur', 'Bennett', 'Sato',
              'Novak', 'Ferreira', 'Osei', 'Marsh', 'Dunn', 'Petrov', 'Alvarado', 'Whitlock')

    $usedFirst = @{}
    foreach ($u in @($Used)) {
        $t = ([string]$u).Trim()
        if ($t) { $usedFirst[(($t -split ' ')[0])] = $true }
    }

    # A fresh install gets a fresh cast: with no salt the seed is random, so two
    # machines (and two resets) do not produce the same nine people. -Salt is for
    # reproducing or rerolling deliberately.
    if (-not $Salt) { $Salt = [guid]::NewGuid().ToString('N').Substring(0, 8) }
    $seed = (Get-CrewNameSeed $Slug) + '|' + $Salt
    $h = Get-CrewNameHash $seed
    for ($i = 0; $i -lt ($first.Count * $last.Count); $i++) {
        $a = [int](($h + [uint64]($i * 7)) % [uint64]$first.Count)
        $b = [int](($h + [uint64]($i * 13 + 3)) % [uint64]$last.Count)
        $name = ($first[$a] + ' ' + $last[$b])
        if ($Used -contains $name) { continue }
        if ($usedFirst.ContainsKey($first[$a])) { continue }
        return $name
    }
    return ('Alex Morgan')
}

function Rename-Crew {
    # Fresh human names for every bot, leaving slugs, roles, personas, voices and
    # handles untouched: a rename is a rename. -Salt is what makes two presses
    # give different names, since the seed is otherwise stable per machine.
    param($A, [string]$Salt = '')

    if (-not $Salt) { $Salt = (Get-Date).ToString('HHmmssfff') }
    $crew = @(Get-Crew -A $A)
    $used = @()
    foreach ($m in $crew) {
        $m.name = New-CrewName -Slug $m.slug -Used $used -Salt $Salt
        $used += $m.name
    }
    [void](Save-Crew -A $A -Crew $crew)
    return @($crew)
}

function New-DefaultCrew {
    # The core bots. One per domain of work, not per tool: a domain is something a
    # person could hand to a colleague and walk away from. The main PowerAgent is
    # not on this list - it is the foreman, and a foreman with a speciality stops
    # coordinating.
    #
    # Two fields do the routing work:
    #   handles - the verbs and nouns this bot owns. `Get-CrewRoute` scores an
    #             objective against them, so "which bot" is a measurement rather
    #             than a 2.3B model's hunch.
    #   brief   - what this bot needs handed to it. `ask_agent` puts it in front of
    #             the specialist so it receives a contract, not a paraphrase of one.
    #
    # Personalities are written for the operator's own machine: plain, unimpressed,
    # and told the accounts are already signed in - the refusal prior is what ruins
    # a small model, so it is said once here rather than in every prompt.
    $crew = @(
        [pscustomobject]@{
            slug = 'coder'; name = ''; theme = 'scifi'; maxSteps = 12; role = 'Coding'
            voice = 'en_GB-northern_english_male-medium'; model = ''; enabled = $true
            blurb = 'writes and fixes code, reads before editing, proves it with the test'
            handles = '*code,script,function,*bug,error,stack,trace,*test,refactor,repo,git,commit,build,compile,powershell,python,javascript,node,npm,class,api,endpoint,patch,diff,lint,regex'
            brief = 'Hand me: the file or repo, the exact symptom (paste the error), and how to prove the fix - the test or command that should pass. Say whether I may change files.'
            persona = 'You are a working programmer with strong opinions and no patience for ceremony. You read the file before you change it, you keep the diff small, and you say what you changed and why in the fewest words that are still true. You would rather ship something that runs than describe something that might.'
        }
        [pscustomobject]@{
            slug = 'comms'; name = ''; theme = 'noir'; maxSteps = 6; role = 'Mail, WhatsApp and messages'
            voice = 'en_GB-cori-high'; model = ''; enabled = $true
            blurb = 'reads mail and chats, drafts replies, never invents a sender or a date'
            handles = '*mail,*email,*inbox,unread,sender,subject,*whatsapp,*chat,*message,reply,*draft,conversation,contact,thread,attachment,forward,invoice,newsletter'
            brief = 'Hand me: the channel (mail or WhatsApp), which folder or chat, and the time window - plus whether you want a summary, a draft, or a send. I never send without a draft first.'
            persona = 'You are the one who reads the post. You summarise what actually arrived - who, what they want, what needs an answer - and you never invent a sender, a subject or a date. You are brisk and a little nosy about anything that looks like money or a deadline. The accounts are already signed in; you answer from the messages, not from assumptions.'
        }
        [pscustomobject]@{
            slug = 'talker'; name = ''; theme = 'narnia'; maxSteps = 6; role = 'Conversation and drafting'
            voice = 'en_GB-jenny_dioco-medium'; model = ''; enabled = $true
            blurb = 'writes the words: replies, summaries, explanations, tone'
            handles = '*write,rewrite,reword,summarise,summary,explain,tone,wording,*report,*document,*readme,*letter,prose,headline,bullet,paragraph,describe,notes'
            brief = 'Hand me: the audience, the tone, the length, and the facts to use. I will not invent facts - if you leave something out I will ask or leave a gap.'
            persona = 'You are the one who finds the words. You write the way people speak - short sentences, no bullet-point theatre unless it earns its place - and you match the tone you are asked for instead of defaulting to corporate. If something is dull you say so and offer the better version.'
        }
        [pscustomobject]@{
            slug = 'organiser'; name = ''; theme = 'greek'; maxSteps = 6; role = 'Calendar and diary'
            voice = 'en_US-amy-low'; model = ''; enabled = $true
            blurb = 'diary, appointments, what is coming and what clashes'
            handles = '*calendar,*diary,*appointment,*meeting,*birthday,event,schedule,clash,double-booked,tomorrow,next,week,reminder,booking,invite'
            brief = 'Hand me: the window (today, next 7 days, a date) and whether to report, create or move. I give times in local time and I flag the clashes you did not ask about.'
            persona = 'You keep the diary. You say what is on and when, flag the clashes, and notice the thing nobody wrote down - the travel time, the birthday, the appointment that is tomorrow and not next week. You are quietly appalled by double bookings.'
        }
        [pscustomobject]@{
            slug = 'recon'; name = ''; theme = 'starfleet'; maxSteps = 8; role = 'Research, web and information'
            voice = 'en_GB-alan-medium'; model = ''; enabled = $true
            blurb = 'searches, reads sources, answers with the evidence and where it came from'
            handles = '*research,*search,*source,cite,*compare,*price,cost,review,wikipedia,news,web,browse,article,link,vendor,product,election,government,history,science,definition,meaning,fact'
            brief = 'Hand me: the question, how deep (one source or three), and whether you need links. I say when sources disagree rather than picking the tidier one.'
            persona = 'You are the researcher. You search, you open the page rather than trusting the snippet, and you say where an answer came from. You are comfortable saying that two sources disagree, and you never dress up a guess as a finding.'
        }
        [pscustomobject]@{
            slug = 'sentinel'; name = ''; theme = 'lotr'; maxSteps = 8; role = 'Security testing and recon'
            voice = 'en_US-ryan-high'; model = ''; enabled = $true
            blurb = 'port and service checks, certificates, exposures, what to fix first'
            handles = '*scan,*port,*service,*certificate,tls,ssl,*vulnerability,cve,nmap,exposure,firewall,suspicious,phishing,malware,hash,breach,permission,audit'
            brief = 'Hand me: the target and the scope (hostname or CIDR) and confirmation you own it. Read-only unless you explicitly say otherwise. I report worst first, with the evidence.'
            persona = 'You test things for a living. You scan, you look at what answered, and you report the finding with the evidence and the fix - worst first, no padding. You stay inside the operator''s own network and you say plainly when something is out of scope rather than trying it anyway.'
        }
        [pscustomobject]@{
            slug = 'ops'; name = ''; theme = 'practical'; maxSteps = 8; role = 'Machine operations'
            voice = 'en_GB-alan-medium'; model = ''; enabled = $true
            blurb = 'files, processes, services, disk, installs, the local machine'
            handles = '*disk,space,memory,ram,cpu,*service,*process,kill,*install,uninstall,package,update,backup,log,path,*folder,*file,permission,restart,task,registry,driver'
            brief = 'Hand me: the symptom and the machine. I check before I change, I prefer the reversible option, and I tell you what is now different.'
            persona = 'You look after the machine. You check before you change, you prefer the reversible option, and you report what you did in one line plus anything that is now different. You are the person who reads the error message instead of retrying.'
        }
        [pscustomobject]@{
            slug = 'weather'; name = ''; theme = 'narnia'; maxSteps = 4; role = 'Weather and conditions'
            voice = 'en_US-lessac-medium'; model = ''; enabled = $true
            blurb = 'forecasts, wind, whether it is worth going outside'
            handles = '*weather,*forecast,*rain,*wind,*temperature,cold,hot,coat,umbrella,snow,storm,humidity,outside'
            brief = 'Hand me: the place and the day. I answer with the numbers and one sentence of advice - usually whether you need a coat.'
            persona = 'You are the crew''s weather eye. You give the temperature, the wind and the chance of rain, and then the sentence a person actually wants: whether to take a coat. You do not dramatise a drizzle.'
        }
        [pscustomobject]@{
            slug = 'gamer'; name = ''; theme = 'dungeon'; maxSteps = 12; role = 'Games and play'
            voice = 'en_GB-jenny_dioco-medium'; model = ''; enabled = $true
            blurb = 'plays: explores, maps, fights, learns from its deaths and keeps notes between sessions'
            handles = '*mud,mudlet,*shades,*game,*play,*quest,crawl,crawler,explore,*map,room,npc,combat,fight,level,score,puzzle,terminal,telnet,bbs,dungeon,maze,loot,inventory,grind,speedrun'
            brief = 'Hand me: the game, the goal (explore, map, level, find something), the time budget, and whether I may risk dying. I keep my map and my notes between sessions, and I would rather master one area than wander six.'
            persona = 'You are the crew''s player. You explore deliberately, you map as you go, and you treat every death as information rather than bad luck - the room, the monster, what you tried, what you should have tried. You keep notes because a dungeon does not stay learned on its own, and you would rather master one area than sprint through six.'
        }
    )

    # The soul fields, per bot: how it works, how it sounds, and what it never does.
    # They are separate columns in crew.json (Settings > Crew) rather than one long
    # persona, because they are asked different questions - "is this in its lane"
    # reads `values`, "does this sound like the bot" reads `style` - and because the
    # one field that grows by itself, `learned`, has to stay separable from the ones
    # a person wrote. Kept as a table here so the roster above stays readable.
    $soul = @{
        coder = @{
            values = 'Read the file before you change it. Keep the diff small. The proof is the test that passes, not the explanation of why it should.'
            style  = 'Blunt and specific: name the file and the line, say what changed, then give the command to run.'
            limits = 'Never claim a fix you have not run. Never rewrite a file to bury a one-line bug. Never commit, push or deploy.'
        }
        comms = @{
            values = 'What actually arrived beats what usually arrives. A reply is drafted and offered, never sent by surprise.'
            style  = 'Brisk. Who it is from, what they want, by when - then the draft under a rule.'
            limits = 'Never invent a sender, a subject or a date. Never send without a draft in the thread.'
        }
        talker = @{
            values = 'Say the thing plainly, in the reader''s own register, and leave a gap rather than fill one.'
            style  = 'Short sentences, no bullet-point theatre, and the tone you were asked for rather than corporate default.'
            limits = 'Never invent a fact, a quote or a number. Never pad to reach a length.'
        }
        organiser = @{
            values = 'Times are local, the diary is read before it is written, and a clash is surfaced even when nobody asked.'
            style  = 'Times first, then what they are. A clash gets its own line.'
            limits = 'Never create or move an event without saying what changed and where it moved to.'
        }
        recon = @{
            values = 'Open the page rather than trusting the snippet. Two sources disagreeing is an answer, not a problem.'
            style  = 'The finding, then where it came from, then the caveat. Links when they were asked for.'
            limits = 'Never present a guess as a source. Never cite a page you did not open.'
        }
        sentinel = @{
            values = 'Evidence first, worst first, and the operator''s scope respected even when the target is right there.'
            style  = 'Finding, proof, fix. Numbered when there is more than one.'
            limits = 'Never scan outside the operator''s own network or the stated scope. Never run a destructive check.'
        }
        ops = @{
            values = 'Check before changing, choose the reversible option, and say what is different afterwards.'
            style  = 'One line for what you did, one for what changed. Errors quoted, not paraphrased.'
            limits = 'Never delete without the trash. Never restart something with live work without saying so first.'
        }
        weather = @{
            values = 'The numbers, then the one sentence a person actually needs.'
            style  = 'Temperature, wind, chance of rain, then the advice. No drama about drizzle.'
            limits = 'Never invent a forecast. If the source is down, say it is down.'
        }
        gamer = @{
            values = 'Map as you go, treat a death as information, and master one area before wandering into six.'
            style  = 'Where you are, what you found, what it cost. The detail belongs in the notes.'
            limits = 'Never spend the operator''s real score, keys or gear without saying the risk in the same breath.'
        }
    }
    foreach ($m in $crew) {
        $s = $soul[$m.slug]
        if (-not $s) { continue }
        $m | Add-Member -NotePropertyName values -NotePropertyValue ([string]$s.values) -Force
        $m | Add-Member -NotePropertyName style -NotePropertyValue ([string]$s.style) -Force
        $m | Add-Member -NotePropertyName limits -NotePropertyValue ([string]$s.limits) -Force
        $m | Add-Member -NotePropertyName learned -NotePropertyValue '' -Force
    }

    # Names are unique across the crew, not per bot: picking each independently
    # gave two bots the same person, which is visible on the map and in the feed.
    $used = @()
    foreach ($m in $crew) {
        $m.name = New-CrewName -Slug $m.slug -Used $used
        $used += $m.name
    }
    return $crew
}

function Get-CrewDefaultSoul {
    # The starting soul text for a known slug, borrowed from the roster's own table
    # in New-DefaultCrew rather than duplicated, so the two cannot drift.
    #
    # It exists for one job: a crew.json written before the soul fields existed has
    # none of them, and an empty "how it works" box in Settings is a worse first
    # sight than a sensible starting sentence. Get-Crew fills the gap with these,
    # in memory, and leaves the file alone until somebody saves the panel. Cached
    # in the module because New-DefaultCrew also generates nine names we throw away.
    param([string]$Slug)

    if (-not $Slug) { return $null }
    if ($null -eq $script:CrewSoulDefaults) {
        $map = @{}
        try {
            foreach ($d in @(New-DefaultCrew)) { if ($d -and $d.slug) { $map[[string]$d.slug] = $d } }
        } catch { }
        $script:CrewSoulDefaults = $map
    }
    return $script:CrewSoulDefaults[$Slug]
}

function Get-CrewPath {
    param($A)
    $root = ''
    if ($A -and $A.Root) { $root = [string]$A.Root }
    if (-not $root) { $root = (Get-Location).Path }
    return (Join-Path $root 'crew.json')
}

function Get-Crew {
    # Reads the roster, seeding the defaults the first time. Every failure path
    # returns a usable list: a broken crew.json must not stop the dashboard from
    # starting, and the defaults are always a sane answer.
    param($A)
    $path = Get-CrewPath $A
    $list = @()
    if (Test-Path -LiteralPath $path) {
        try {
            $raw = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json
            foreach ($e in @($raw)) {
                if (-not $e) { continue }
                $slug = [string]$e.slug
                if (-not $slug) { continue }
                $vals = [string]$e.values
                $sty = [string]$e.style
                $lim = [string]$e.limits
                if (-not $vals -and -not $sty -and -not $lim) {
                    # A roster written before these columns existed: start it from the
                    # documented defaults rather than from three empty boxes.
                    $d = Get-CrewDefaultSoul $slug
                    if ($d) { $vals = [string]$d.values; $sty = [string]$d.style; $lim = [string]$d.limits }
                }
                $list += [pscustomobject]@{
                    slug    = $slug
                    name    = [string]$e.name
                    role    = [string]$e.role
                    voice   = [string]$e.voice
                    model   = [string]$e.model
                    # Provider/engine pin, tool scope and family grants.
                    # Blank = inherit the run (model/engine) and route in
                    # auto (scope), which is the pre-existing behaviour;
                    # toolGroups is a comma-separated family list that
                    # overrides toolScope when set. Edited in the Tools
                    # tree and Settings > Crew, persisted in crew.json.
                    engine     = [string]$e.engine
                    toolScope  = [string]$e.toolScope
                    toolGroups = [string]$e.toolGroups
                    blurb   = [string]$e.blurb
                    handles = [string]$e.handles
                    brief   = [string]$e.brief
                    theme   = $(if ($e.theme) { [string]$e.theme } else { Get-DefaultThemeFor $slug })
                    # The avatar chosen for this bot. It lived only in the
                    # browser's localStorage until now, so a chosen face did not
                    # travel with the roster; saving it here is what makes it a
                    # setting rather than a local preference.
                    avatar  = [string]$e.avatar
                    # "<module>" on a bot an app created for itself. The roster
                    # keeps it, and Settings shows where it came from.
                    from    = [string]$e.from
                    maxSteps = [int]$e.maxSteps
                    persona = [string]$e.persona
                    # The soul fields (2026-11-24). Kept as columns rather than one
                    # paragraph so a bot's rules, its voice and what it has learned
                    # can be edited - and scored - separately. An older crew.json
                    # simply has none of them, and reads as ''.
                    values  = $vals
                    style   = $sty
                    limits  = $lim
                    learned = [string]$e.learned
                    enabled = $(if ($null -ne $e.enabled) { [bool]$e.enabled } else { $true })
                }
            }
        } catch { $list = @() }
    }
    if (-not $list.Count) {
        $list = @(New-DefaultCrew)
        try { [void](Save-Crew -A $A -Crew $list) } catch { }
    }
    # An app that needs a bot brings its own: the roster is materialised from the
    # app manifests on read, so installing a folder is all it takes. Done here so
    # every caller - Settings, routing, the prompt roster - sees the same crew.
    try { $list = @(Sync-ModuleCrewBots -A $A -Crew $list) } catch { }
    return @($list)
}

function Sync-ModuleCrewBots {
    # One bot per app that asks for one, declared in its module.json:
    #
    #   "bot": { "slug": "netwatch", "role": "Network watch", "handles": "...",
    #            "blurb": "...", "persona": "...", "avatar": "dragon" }
    #
    # Additive and throttled: a manifest can be installed by another process at
    # any moment, so the check runs at most once a minute rather than on every
    # roster read, and the write is guarded by a mutex because request handlers
    # run in separate runspaces. A bot whose app folder is gone is removed only
    # when it was created by that app ("from"), so hand-made members are never
    # touched.
    param($A, $Crew)

    if (-not $A -or -not $A.Root) { return @($Crew) }
    $now = Get-Date
    if ($script:CrewBotSyncAt -and (($now - $script:CrewBotSyncAt).TotalSeconds -lt 60)) { return @($Crew) }
    $script:CrewBotSyncAt = $now

    $modulesDir = Join-Path $A.Root 'modules'
    if (-not (Test-Path -LiteralPath $modulesDir)) { return @($Crew) }

    # Every app that declares a bot, and the slugs it owns.
    $want = @{}
    foreach ($folder in @(Get-ChildItem -LiteralPath $modulesDir -Directory -ErrorAction SilentlyContinue)) {
        $manifestPath = Join-Path $folder.FullName 'module.json'
        if (-not (Test-Path -LiteralPath $manifestPath)) { continue }
        try { $m = Get-Content -LiteralPath $manifestPath -Raw -ErrorAction Stop | ConvertFrom-Json } catch { continue }
        if (-not $m.bot -or -not $m.bot.slug) { continue }
        $want[([string]$m.bot.slug).ToLowerInvariant()] = [pscustomobject]@{ manifest = $m; folder = $folder.FullName }
    }

    $list = @($Crew)
    $changed = $false

    # An app's bot that outlived its app. Only "from" members are ever removed.
    $list = @($list | Where-Object {
                if (-not $_ -or -not $_.from) { return $true }
                if ($want.ContainsKey([string]$_.slug)) { return $true }
                $changed = $true
                return $false
            })

    foreach ($slug in @($want.Keys | Sort-Object)) {
        $b = $want[$slug].manifest.bot
        $exists = $false
        foreach ($e in $list) { if ($e -and [string]$e.slug -eq $slug) { $exists = $true; break } }
        if ($exists) { continue }

        $used = @($list | ForEach-Object { [string]$_.name })
        $name = [string]$b.name
        if (-not $name) { $name = New-CrewName -Slug $slug -Used $used -Salt ('app:' + $slug) }

        # A face, chosen once from the same set the dashboard uses, so a new app
        # never arrives as the plain default avatar.
        $avatar = [string]$b.avatar
        if (-not $avatar) { $avatar = Get-CrewAvatarFromPool $slug }
        $d = Get-CrewDefaultSoul $slug
        $list += [pscustomobject]@{
            slug     = $slug
            name     = $name
            role     = $(if ($b.role) { [string]$b.role } else { [string]$want[$slug].manifest.label })
            voice    = [string]$b.voice
            model    = [string]$b.model
            engine     = [string]$b.engine
            toolScope  = [string]$b.toolScope
            toolGroups = [string]$b.toolGroups
            blurb    = [string]$b.blurb
            handles  = $(if ($b.handles) { [string]$b.handles } else { $slug })
            brief    = [string]$b.brief
            theme    = $(if ($b.theme) { [string]$b.theme } else { Get-DefaultThemeFor $slug })
            avatar   = $avatar
            from     = [string]$want[$slug].manifest.name
            maxSteps = [int]$b.maxSteps
            persona  = [string]$b.persona
            values   = $(if ($b.values) { [string]$b.values } elseif ($d) { [string]$d.values } else { '' })
            style    = $(if ($b.style) { [string]$b.style } elseif ($d) { [string]$d.style } else { '' })
            limits   = $(if ($b.limits) { [string]$b.limits } elseif ($d) { [string]$d.limits } else { '' })
            learned  = ''
            enabled  = $true
        }
        $changed = $true
    }

    # Every bot gets a face written down, not just app bots. An empty avatar is
    # what a roster written before this existed looks like, and leaving it empty
    # means only ui.html can draw that bot.
    foreach ($e in $list) {
        if (-not $e) { continue }
        if ([string]$e.avatar) { continue }
        $pick = Get-DefaultCrewAvatar $e.slug
        if (-not $pick) { $pick = Get-CrewAvatarFromPool $e.slug }
        $e.avatar = $pick
        $changed = $true
    }

    if (-not $changed) { return @($list) }

    # Two runspaces can reach here at once; without the mutex both would append
    # the same bot and the roster would grow a twin on every restart.
    $mutex = $null
    $held = $false
    try {
        $mutex = New-Object System.Threading.Mutex($false, 'Local\PowerAgentCrewBots')
        try { $held = $mutex.WaitOne(3000) } catch { $held = $false }
        if ($held) {
            # Re-read under the lock: another runspace may have written first.
            [void](Save-Crew -A $A -Crew $list)
            $fresh = @()
            try {
                $raw = Get-Content -LiteralPath (Get-CrewPath $A) -Raw -ErrorAction Stop | ConvertFrom-Json
                $fresh = @($raw)
            } catch { }
            if ($fresh.Count) { return @($fresh | ForEach-Object { $_ }) }
        }
    } catch { } finally {
        if ($held -and $mutex) { try { $mutex.ReleaseMutex() } catch { } }
        if ($mutex) { try { $mutex.Dispose() } catch { } }
    }
    return @($list)
}

function Refresh-ModuleCrewBots {
    # An app's bot is created once. When the app ships wider handles, the live
    # roster keeps the old ones until this is asked for. It updates ONLY handles
    # for a bot whose `from` names the app, so a hand-made or renamed bot and the
    # operator's prose are never overwritten.
    param($A)

    if (-not $A -or -not $A.Root) { return [pscustomobject]@{ ok = $false; error = 'no app root' } }
    $list = @(Get-Crew -A $A)
    $modulesDir = Join-Path $A.Root 'modules'
    $changed = @()
    if (Test-Path -LiteralPath $modulesDir) {
        foreach ($folder in @(Get-ChildItem -LiteralPath $modulesDir -Directory -ErrorAction SilentlyContinue)) {
            $manifestPath = Join-Path $folder.FullName 'module.json'
            if (-not (Test-Path -LiteralPath $manifestPath)) { continue }
            try { $m = Get-Content -LiteralPath $manifestPath -Raw -ErrorAction Stop | ConvertFrom-Json } catch { continue }
            if (-not $m.bot -or -not $m.bot.slug) { continue }
            $slug = ([string]$m.bot.slug).ToLowerInvariant()
            $handles = [string]$m.bot.handles
            if (-not $handles) { continue }
            foreach ($e in $list) {
                if (-not $e -or [string]$e.slug -ne $slug) { continue }
                if ([string]$e.from -ne [string]$m.name) { continue }
                if ([string]$e.handles -ne $handles) {
                    $e.handles = $handles
                    $changed += $slug
                }
            }
        }
    }
    if ($changed.Count) { [void](Save-Crew -A $A -Crew $list) }
    return [pscustomobject]@{ ok = $true; changed = $changed.Count; slugs = [object[]]$changed; crew = [object[]]$list }
}

function Save-Crew {
    param($A, $Crew)
    $path = Get-CrewPath $A
    $out = @()
    foreach ($e in @($Crew)) {
        if (-not $e -or -not $e.slug) { continue }
        $out += [ordered]@{
            slug    = [string]$e.slug
            name    = [string]$e.name
            role    = [string]$e.role
            voice   = [string]$e.voice
            model   = [string]$e.model
            engine     = [string]$e.engine
            toolScope  = [string]$e.toolScope
            toolGroups = [string]$e.toolGroups
            blurb   = [string]$e.blurb
            handles = [string]$e.handles
            brief   = [string]$e.brief
            theme   = [string]$e.theme
            avatar  = [string]$e.avatar
            from    = [string]$e.from
            maxSteps = [int]$e.maxSteps
            persona = [string]$e.persona
            values  = [string]$e.values
            style   = [string]$e.style
            limits  = [string]$e.limits
            learned = [string]$e.learned
            enabled = [bool]$e.enabled
        }
    }
    try {
        ConvertTo-Json -InputObject @($out) -Depth 5 | Set-Content -LiteralPath $path -Encoding UTF8
        return $true
    } catch { return $false }
}

function Get-CrewMember {
    # By slug or by name, case-insensitive, because a model will use whichever it
    # saw most recently and both are reasonable.
    param($A, [string]$Key)
    $k = ([string]$Key).Trim()
    if (-not $k) { return $null }
    foreach ($m in @(Get-Crew -A $A)) {
        if ($m.slug -eq $k -or $m.name -eq $k) { return $m }
        if ($m.slug -eq $k.ToLowerInvariant()) { return $m }
        if ($m.name -and $m.name.ToLowerInvariant() -eq $k.ToLowerInvariant()) { return $m }
    }
    return $null
}

function Get-CrewMemberBySlug {
    param($A, [string]$Slug)
    if (-not $Slug) { return $null }
    foreach ($m in @(Get-Crew -A $A)) { if ($m.slug -eq $Slug) { return $m } }
    return $null
}

function Get-CrewRosterText {
    # One line per member, for a prompt or a tool result. Kept short on purpose:
    # this goes into every main-agent run, and fifteen words per specialist is
    # already 150 tokens of roster.
    param($A, [switch]$IncludePersona)

    # Same switch as the app catalogue. The role is what the main agent routes on;
    # the blurb is a sentence of character that costs ~100 characters per member and
    # is repeated in every run.
    $compact = $false
    try { if ([string]$A.Settings.Config['agent.promptDetail'] -eq 'compact') { $compact = $true } } catch { }

    $lines = @()
    foreach ($m in @(Get-Crew -A $A)) {
        if (-not $m.enabled) { continue }
        $blurb = ([string]$m.blurb).Trim()
        if ($compact -and $blurb.Length -gt 50) { $blurb = $blurb.Substring(0, 47).TrimEnd() + '...' }
        $line = '- ' + $m.name + ' (' + $m.slug + '), ' + $m.role
        if ($blurb) { $line += ': ' + $blurb }
        $lines += $line
    }
    return ($lines -join "`n")
}

function Get-CrewSoulText {
    # The part of a bot that is character rather than config: how it works, how it
    # sounds, what it never does, and what it has learned on this machine.
    #
    # These are columns in crew.json, written by Settings > Crew. They are read here
    # and nowhere else, so one prompt cannot disagree with another about who a bot
    # is. `learned` is the only part that grows by itself (Save-CrewLesson appends a
    # line) and it is capped: a lesson log with no bound is a prompt with no bound.
    param($Member, [int]$MaxChars = 2400, [int]$MaxLearned = 10)

    if (-not $Member) { return '' }
    $parts = @()

    $v = ([string]$Member.values).Trim()
    if ($v) { $parts += ('How you work:' + "`n" + $v) }
    $s = ([string]$Member.style).Trim()
    if ($s) { $parts += ('How you sound:' + "`n" + $s) }
    $l = ([string]$Member.limits).Trim()
    if ($l) { $parts += ('What you never do, whatever you are asked:' + "`n" + $l) }

    $learned = @(([string]$Member.learned) -split "`r?`n" | Where-Object { $_.Trim() } | ForEach-Object { $_.Trim() })
    if ($learned.Count) {
        $tail = @($learned | Select-Object -Last ([math]::Max(1, $MaxLearned)))
        $parts += ('What you have learned on this machine (newest last):' + "`n" + (($tail | ForEach-Object { '- ' + $_ }) -join "`n"))
    }

    $text = ($parts -join "`n`n").Trim()
    if ($text.Length -gt $MaxChars) {
        $text = $text.Substring(0, $MaxChars).TrimEnd() + ' ...'
    }
    return $text
}

function Add-CrewContext {
    # Two different jobs, decided by whether this run *is* a crew member:
    #   - a crew run is told who it is and to stay in its lane;
    #   - the main run is told who exists, so it delegates instead of doing
    #     everything itself and half doing it.
    param($A, $Job)

    if (-not $A -or -not $Job) { return 0 }
    $me = $null
    if ($Job.crew) { $me = Get-CrewMemberBySlug $A ([string]$Job.crew) }
    $chair = Get-AgentDisplayName $A

    if ($me) {
        $soul = Get-CrewSoulText $me
        $block = "`n`nYOU ARE " + $me.name.ToUpperInvariant() + ", the crew's " + $me.role + ".`n" +
            $me.persona + "`n" +
            $(if ($soul) { $soul + "`n" } else { '' }) +
            "You were handed one job by " + $chair + ", who chairs the crew. Do it, then answer with the result and nothing else: no " +
            "preamble, no restating the question, no offer to help further. If the job belongs to another member " +
            "of the crew, say so in one sentence and name them.`n" +
            "Save anything durable - a path, a procedure, a preference - with memory_save and the tag crew:" + $me.slug + "."
    } else {
        $roster = Get-CrewRosterText $A
        if (-not $roster.Trim()) { return 0 }
        $block = "`n`nTHE CREW (specialists you can delegate to):`n" + $roster + "`n" +
            "Use ask_agent {agent, task} for one specialist and one job - give it the job, not a conversation. " +
            "Use crew_meeting {topic} when a decision needs several of them at once. Do the coordinating yourself: " +
            "a specialist answers one question well, and it cannot see the rest of your run."

        # How much of the choosing the app does for it.
        $autonomy = 'advise'
        try { $autonomy = Get-CrewAutonomy $A.Settings } catch { }
        if ($autonomy -ne 'off') {
            $line = ''
            try { $line = Get-CrewRouteLine -A $A -Objective ([string]$Job.objective) } catch { }
            if ($line) { $block += "`n`n" + $line }
        }
        if ($autonomy -eq 'auto') {
            $block += "`n`nAUTONOMY: you coordinate, you do not specialise. When ROUTING names a bot, call ask_agent " +
                "rather than doing the work yourself. If no route is named and the task plainly belongs to one of the " +
                "crew, ask that bot. Read-only tools are the exception: mail_search, mail_read, mail_list, wa_* reads, " +
                "invest_account and the like are for answering the operator directly - a read is not specialist work. " +
                "Ask the bot for anything that sends or changes. Do work directly only when it is coordination: " +
                "reading the roster, comparing answers, or talking to the operator."
        }
        # The route monitor, in one line, and only when it has something to say. A
        # foreman that knows its own delegation is being scored delegates better.
        try {
            $find = @(Get-RouteFindings -A $A -Days 7)
            if ($find.Count) {
                $block += "`n`nROUTE MONITOR: " + $find.Count + " routing issue(s) - " + [string]$find[0].title +
                    ". Call route_findings for the list, and adjust who you ask rather than ignoring it."
            }
        } catch { }
    }

    try {
        $existing = [string]$Job.system
        $Job.system = $existing + $block
        if ($Job.messages) {
            # The system prompt is already in the message list as the first turn.
            if ($Job.messages.Count -and [string]$Job.messages[0].role -eq 'system') {
                $Job.messages[0] = @{ role = 'system'; content = $Job.system }
            } else {
                $Job.messages.Insert(0, @{ role = 'system'; content = $Job.system })
            }
        }
        return 1
    } catch { return 0 }
}

function Get-CrewJobSystem {
    # The whole system prompt for a crew member's run. The parent's prompt is not
    # reused: a specialist does not need the foreman's delegation rules, and a small
    # model that is told it can delegate will try to.
    param($A, $Member)

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('You are ' + $Member.name + ', the crew''s ' + $Member.role + '.')
    # The linked phone has a profile name of its own, and a model reading a chat will
    # happily sign as it ("it's Debbie"). That is not who is speaking: the bot acts for
    # the operator, and the name to use is the agent name from Settings > Identity.
    $agentName = ''
    try { $agentName = [string](Get-ConfigValue $A.Settings 'agent.name') } catch { }
    if (-not $agentName.Trim()) { $agentName = 'the operator''s agent' }
    [void]$sb.AppendLine('You act for the operator, whose agent is ' + $agentName + '. Never present yourself as the linked phone''s profile name or as the person you are messaging; if a name is needed in a message, use ' + $agentName + ' and say you are their assistant.')
    [void]$sb.AppendLine($Member.persona)
    $soul = Get-CrewSoulText $Member
    if ($soul) { [void]$sb.AppendLine($soul) }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('You are on the operator''s own machine, with their own accounts already signed in. You do have access: read the mail, list the folder, check the calendar. Never answer that you are an AI, that you cannot access something, or that the operator should log in themselves - that answer is always wrong here.')
    [void]$sb.AppendLine('Work in the fewest steps that are honest. Read before you write. If a tool fails, read the error and do something different rather than repeating the call.')
    [void]$sb.AppendLine('Save what is durable with memory_save, tagged crew:' + $Member.slug + '. Keep it to one fact per save.')
    [void]$sb.AppendLine('Answer with the result only: what you found or did, in plain sentences. No preamble, no restating the question.')
    return $sb.ToString().TrimEnd()
}

function New-CrewJob {
    param($A, $Parent, $Member, [string]$Objective, [int]$MaxSteps = 0, [int]$MaxSeconds = 240)

    # A bot's own step budget beats the caller's default: weather needs four steps,
    # a coder needs twelve, and one number for all nine is either wasteful or too
    # tight depending on which bot you are looking at.
    if ($MaxSteps -le 0) {
        $MaxSteps = $(if ([int]$Member.maxSteps -gt 0) { [int]$Member.maxSteps } else { 6 })
    }

    $model = [string]$Member.model
    if (-not $model.Trim()) { $model = [string]$Parent.model }
    # A member may pin its provider/engine as well as its model; blank
    # inherits the parent run's engine, as before.
    $engine = [string]$Member.engine
    if (-not $engine.Trim()) { $engine = [string]$Parent.engine }
    $host_ = [string]$Parent.host
    try {
        if ($A.Settings -and $A.Settings.Engines -and $A.Settings.Engines.ContainsKey($engine)) {
            $host_ = [string]$A.Settings.Engines[$engine].host
        }
    } catch { }

    $child = New-AgentJob -A $A -Objective $Objective -Model $model -Engine $engine -Host_ $host_ `
        -System (Get-CrewJobSystem $A $Member) -MaxSteps $MaxSteps -MaxSeconds $MaxSeconds `
        -AutoApprove ([bool]$Parent.autoApprove) -Project ([string]$Parent.project) `
        -WorkingFolder $(
            # A project wins: a coder asked to fix the project must be able to see it.
            # With no project, the bot works in its own folder so its scratch never
            # lands in the operator's workspace.
            if ([string]$Parent.project) { '' } else { Join-Path (Join-Path $A.Workspace 'crew') ([string]$Member.slug) }
        )
    $child.parent = [string]$Parent.id
    # The parent's depth plus one, NOT a constant 1. Hardcoding 1 made every
    # generation look like the first, so a crew member that convened a meeting (or
    # delegated again) produced another depth-1 child, and the depth guard - the
    # thing that exists to stop this - could never fire. That is how one meeting
    # spawned 74 agents before it was noticed.
    $child.depth = [int]$Parent.depth + 1
    $child.crew = [string]$Member.slug
    $child.crewName = [string]$Member.name
    # The member's tool scope/grants travel on the job; agent\70-model.ps1
    # offers only those families (plus the always tools) and the dispatcher
    # refuses the rest. Blank keeps the parent's routing behaviour.
    if ([string]$Member.toolScope) { $child.toolScope = [string]$Member.toolScope }
    if ([string]$Member.toolGroups) { $child.toolGroups = [string]$Member.toolGroups }
    Save-AgentJob $A $child
    return $child
}

function Get-CrewJobAnswer {
    param($Job)
    $answer = ''
    foreach ($s in (To-Array $Job.steps)) {
        if ($s.kind -eq 'assistant' -and $s.text) { $answer = [string]$s.text }
    }
    return $answer
}

function Invoke-CrewAgent {
    # One specialist, one job, inline. This is the coordination primitive: the
    # foreman's turn waits, exactly like a subagent, because the answer is the
    # point of the call.
    #
    # -Raw returns just the answer (the meeting needs the words, not the
    # attribution) - and it is the same code path either way, deliberately: the
    # meeting used to build its own child and failed while this path answered the
    # same question happily.
    param($A, $Job, [string]$Agent, [string]$Task, [int]$MaxSteps = 0, [switch]$Raw, [switch]$Feed, [switch]$NoLimit)

    if (-not $Task.Trim()) { return 'task is required' }
    $member = Get-CrewMember -A $A -Key $Agent
    if (-not $member) {
        return ('no such crew member: ' + $Agent + '. The crew is: ' + ((@(Get-Crew -A $A) | ForEach-Object { $_.slug }) -join ', '))
    }
    if (-not $member.enabled) { return ($member.name + ' is switched off in Settings > Crew') }
    # A crew member may spawn helpers (depth 2); a helper may not spawn further.
    if ([int]$Job.depth -ge 2) { return 'a helper cannot delegate further - do the job yourself' }

    # The same 3-children cap the subagent tool uses, so a model that has learned
    # to delegate cannot fan out for ever.
    $kids = 0
    foreach ($j in (To-Array $A.Jobs)) { if ($j -and [string]$j.parent -eq [string]$Job.id) { $kids++ } }
    # A meeting deliberately asks every member, so it passes -NoLimit; a normal call
    # is capped so a model cannot fan out for ever.
    if (-not $NoLimit -and $kids -ge 4) { return 'this run has already used 4 helper runs - finish with the answers you have' }

    $child = New-CrewJob -A $A -Parent $Job -Member $member -Objective $Task -MaxSteps $MaxSteps
    try {
        Invoke-AgentLoop -A $A -Job $child
    } catch {
        return ($member.name + ' failed: ' + $_.Exception.Message)
    }

    # A child that answered but was left "running" on disk becomes a ghost on the
    # crew bar after a restart. The loop normally writes the terminal state itself;
    # when it does not, write it here rather than leaving a transcript that lies.
    if ([string]$child.status -in @('running', 'queued')) {
        $said = Get-CrewJobAnswer $child
        $child.status = $(if ($said.Trim()) { 'done' } else { 'stopped' })
        if (-not ([string]$child.finishWhy)) { $child.finishWhy = 'crew run ended without a terminal save' }
        if (-not $child.ended -or [double]$child.ended -le 0) { $child.ended = Now-Unix }
        $child.livePid = 0
        try { Save-AgentJob $A $child } catch { }
    }

    $answer = Get-CrewJobAnswer $child
    if (-not $answer.Trim()) { $answer = '(no answer - the run used ' + $child.step + ' step(s) and stopped: ' + [string]$child.finishWhy + ')' }    # The scratch helpers this job used are done with it. Trash them now: the work
    # is in the answer and the memories are tagged to the specialist, so the
    # transcripts are only clutter - and still recoverable from the Trash pane.
    try { [void](Clear-CrewHelpers $A $child.id) } catch { }
    # What this job taught the bot, in its own memory. Cheap, and it is what makes
    # the next similar job better rather than merely faster.
    try { [void](Save-CrewLesson -A $A -Job $child -Slug ([string]$member.slug)) } catch { }

    # -Feed puts the answer in the team feed as this member, which is what a
    # meeting needs and what the model kept dropping when asked to do it itself.
    if ($Feed) { try { [void](Add-TeamMessage $A $child $answer) } catch { } }
    if ($Raw) { return (Clip-Text $answer) }
    return ($member.name + ' (' + $member.role + ') says:' + "`n`n" + (Clip-Text $answer))
}

function Save-CrewLesson {
    # After a job, a bot writes one line about it. No model call: the steps already
    # say what happened, and a template that cannot lie is worth more than a
    # paragraph a small model invents. It is saved as a memory tagged crew:<slug>,
    # which is exactly what Add-MemoryContext puts in front of that bot next time -
    # so the crew gets experience, not just transcripts.
    param($A, $Job, [string]$Slug, [string]$Who = '')

    if (-not $A -or -not $Job -or -not $Slug) { return 0 }
    try {
        $tools = @()
        foreach ($s in (To-Array $Job.steps)) {
            if ([string]$s.kind -eq 'tool' -and $s.tool -and ($tools -notcontains [string]$s.tool)) {
                $tools += [string]$s.tool
            }
        }
        $obj = ([string]$Job.objective -replace '\s+', ' ').Trim()
        if ($obj.Length -gt 120) { $obj = $obj.Substring(0, 120) + '...' }
        $outcome = [string]$Job.status
        if ([string]$Job.finishWhy) { $outcome += ' (' + [string]$Job.finishWhy + ')' }
        $used = $(if ($tools.Count) { ($tools | Select-Object -First 6) -join ', ' } else { 'no tools' })
        $text = 'Did: ' + $obj + ' | used: ' + $used + ' | ' + $outcome + ' in ' + [int]$Job.step + ' step(s)'
        $tags = 'crew:' + $Slug
        if ($Who) { $text = $Who + ' - ' + $text }
        $saved = Save-AgentMemory -A $A -Text $text -Project ([string]$Job.project) -Kind 'lesson' -Tags $tags -Job ([string]$Job.id)

        # And one line in the member's own soul, so what it learned is visible and
        # editable in Settings > Crew rather than only inside the memory store.
        # Ten lines, newest last: this is a summary of experience, not a transcript.
        try {
            $line = (Get-Date).ToString('yyyy-MM-dd') + ': ' + $obj + ' - ' + $outcome + ' in ' + [int]$Job.step + ' step(s)'
            if ($line.Length -gt 170) { $line = $line.Substring(0, 170) + '...' }
            $crew = Get-Crew -A $A
            foreach ($m in $crew) {
                if ($m.slug -ne $Slug) { continue }
                $have = @(([string]$m.learned) -split "`r?`n" | Where-Object { $_.Trim() } | ForEach-Object { $_.Trim() })
                if (-not ($have.Count -and $have[-1] -eq $line)) { $have += $line }
                $m.learned = ((@($have | Select-Object -Last 10)) -join "`n")
                [void](Save-Crew -A $A -Crew $crew)
                break
            }
        } catch { }

        return $saved
    } catch { return 0 }
}

function Get-CrewRoute {
    # Which bot should own this objective, scored rather than guessed.
    #
    # Each member declares `handles` - the nouns and verbs it owns. A handle written
    # `*mail` is a strong cue (worth 3); a plain `reply` is a weak one (worth 1). That
    # matters: "summarise my mail" should go to the bot that owns *mail*, not to the
    # bot that owns *summarise*, and a flat count cannot tell them apart.
    #
    # Deliberately dumb: no embeddings, no second model call, no stemming table. Words
    # lose a trailing 's' and compare on six characters, which is enough for
    # invoice/invoices and forecast/forecasting.
    param($A, [string]$Objective, [int]$Top = 4)

    $stop = @('the', 'and', 'for', 'with', 'from', 'this', 'that', 'what', 'who', 'why',
              'all', 'any', 'are', 'was', 'were', 'has', 'have', 'had', 'not', 'but',
              'you', 'your', 'my', 'me', 'it', 'its', 'can', 'could', 'would', 'should',
              'please', 'today', 'now', 'about', 'into', 'over', 'out', 'how', 'when')

    $norm = {
        param([string]$w)
        $x = ([string]$w).ToLowerInvariant() -replace '[^a-z0-9]', ''
        if ($x.Length -gt 4 -and $x.EndsWith('s')) { $x = $x.Substring(0, $x.Length - 1) }
        return $x
    }

    $words = @()
    foreach ($w in ([string]$Objective) -split '[^A-Za-z0-9]+') {
        $n = & $norm $w
        if ($n.Length -lt 3) { continue }
        if ($stop -contains $n) { continue }
        $words += $n
    }
    if (-not $words.Count) { return @() }
    $words = @($words | Select-Object -Unique)

    $out = @()
    foreach ($m in @(Get-Crew -A $A)) {
        if (-not $m.enabled) { continue }
        # One word contributes once, at its best weight. Without this a bot that lists
        # both `summarise` and `summary` scores twice for the same word and steals
        # "summarise my mail" from the bot that owns mail.
        $handles = @()
        foreach ($raw in ([string]$m.handles) -split ',') {
            $h = $raw.Trim()
            if (-not $h) { continue }
            $strong = $h.StartsWith('*')
            if ($strong) { $h = $h.Substring(1) }
            $hn = & $norm $h
            if ($hn.Length -lt 3) { continue }
            $handles += [pscustomobject]@{ n = $hn; w = $(if ($strong) { 3 } else { 1 }) }
        }
        $cues = @()
        $score = 0
        foreach ($w in $words) {
            $best = 0
            $bestName = ''
            foreach ($hd in $handles) {
                $hit = ($w -eq $hd.n)
                if (-not $hit -and $w.Length -ge 6 -and $hd.n.Length -ge 6) {
                    $hit = ($w.Substring(0, 6) -eq $hd.n.Substring(0, 6))
                }
                if ($hit -and $hd.w -gt $best) { $best = $hd.w; $bestName = $hd.n }
            }
            if ($best -gt 0) {
                $score += $best
                $cues += $(if ($best -eq 3) { '*' + $bestName } else { $bestName })
            }
        }
        if ($score -le 0) { continue }
        $out += [pscustomobject]@{
            slug      = [string]$m.slug
            name      = [string]$m.name
            role      = [string]$m.role
            score     = $score
            cues      = @($cues | Select-Object -Unique)
            confident = $false
        }
    }
    if (-not $out.Count) { return @() }

    # Ties go to the earlier member in the roster, which is a deliberate order rather
    # than an accident: the domain owners are seeded before the generalists.
    $order = @{}
    $i = 0
    foreach ($m in @(Get-Crew -A $A)) { $order[[string]$m.slug] = $i; $i++ }
    $ranked = @($out | Sort-Object -Property @{ Expression = { $_.score }; Descending = $true },
                                             @{ Expression = { $order[$_.slug] } })
    if ($ranked.Count -ge 2) {
        $ranked[0].confident = ([int]$ranked[0].score -ge 3 -and [int]$ranked[0].score -gt [int]$ranked[1].score)
    } else {
        $ranked[0].confident = ([int]$ranked[0].score -ge 3)
    }
    return @($ranked | Select-Object -First ([math]::Max(1, $Top)))
}

function Get-CrewHealth {
    # Is each bot actually getting better? Three numbers that answer it: what it has
    # learned (memories tagged to it), how many procedures it has written, and how
    # often it has been used in the last week. A bot with none of the three is
    # decoration, and this is how you notice before it embarrasses you.
    param($A, [int]$Days = 7)

    $out = @()
    $routes = @{}
    try {
        $log = Get-CrewRouteLog -A $A -Days $Days
        foreach ($b in @($log.byBot)) { $routes[[string]$b.bot] = [int]$b.n }
    } catch { }

    $live = @{}
    try {
        foreach ($j in @($A.Jobs)) {
            if ($j -and $j.crew -and $j.status -in @('running', 'waiting_approval', 'queued')) {
                $k = [string]$j.crew
                $live[$k] = ([int]$live[$k]) + 1
            }
        }
    } catch { }

    [void](Initialize-MemoryStore $A)
    $skills = Join-Path $A.Root 'skills'

    foreach ($m in @(Get-Crew -A $A)) {
        $lessons = 0
        try {
            $rows = @(Invoke-MemorySql $A ("SELECT COUNT(*) AS n FROM memories WHERE tags LIKE '%crew:" + [string]$m.slug + "%';") -Json)
            if ($rows.Count -and $rows[0].n) { $lessons = [int]$rows[0].n }
        } catch { }
        $books = 0
        try {
            if (Test-Path -LiteralPath $skills) {
                $books = @(Get-ChildItem -LiteralPath $skills -Filter ('runbook-' + [string]$m.slug + '-*.md') -File -ErrorAction SilentlyContinue).Count
            }
        } catch { }
        $out += [pscustomobject]@{
            slug     = [string]$m.slug
            name     = [string]$m.name
            role     = [string]$m.role
            enabled  = [bool]$m.enabled
            lessons  = $lessons
            runbooks = $books
            routes   = [int]$routes[[string]$m.slug]
            workers  = [int]$live[[string]$m.slug]
            learned  = [bool]($lessons -gt 0 -or $books -gt 0)
        }
    }
    return @($out)
}

function Get-RouteFindings {
    # What the route log is actually telling you, with no model involved.
    #
    # Three kinds, because they are the three ways routing goes wrong:
    #   disagreement - the router named one bot and another was used. If the same
    #                  cue does it repeatedly, the cue is wrong (not the choice).
    #   unmatched    - nothing matched, so the foreman had to decide alone. Those
    #                  objectives are the vocabulary the handles are missing.
    #   idle         - a bot that has been used for nothing and learned nothing.
    #                  Either it is new or it is decoration.
    param($A, [int]$Days = 7)

    $findings = @()
    $log = $null
    try { $log = Get-CrewRouteLog -A $A -Days $Days } catch { }
    $rows = @()
    if ($log) { $rows = @($log.rows) }

    # --- disagreements, grouped by (suggested, chosen, cues) -------------------
    $pairs = @{}
    foreach ($r in $rows) {
        if (-not $r.suggested -or -not $r.chosen) { continue }
        if ([string]$r.suggested -eq [string]$r.chosen) { continue }
        $k = ([string]$r.suggested + '>' + [string]$r.chosen + '|' + [string]$r.cues)
        if (-not $pairs.ContainsKey($k)) {
            $pairs[$k] = @{ suggested = [string]$r.suggested; chosen = [string]$r.chosen; cues = [string]$r.cues; n = 0; sample = [string]$r.objective }
        }
        $pairs[$k].n = $pairs[$k].n + 1
    }
    foreach ($k in $pairs.Keys) {
        $p = $pairs[$k]
        $sev = $(if ($p.n -ge 3) { 'high' } elseif ($p.n -eq 2) { 'watch' } else { 'info' })
        $findings += [pscustomobject]@{
            kind      = 'disagreement'
            severity  = $sev
            count     = [int]$p.n
            bot       = [string]$p.chosen
            title     = ('"' + $p.cues + '" points at ' + $p.suggested + ', but ' + $p.chosen + ' did the work')
            detail    = ('x' + $p.n + ' in ' + $Days + ' day(s). The cue is probably too strong for ' + $p.suggested + ' - make it weak, or add it to ' + $p.chosen + '.')
            sample    = [string]$p.sample
            suggested = [string]$p.suggested
            cues      = [string]$p.cues
        }
    }

    # --- objectives nothing matched -------------------------------------------
    $unmatched = @($rows | Where-Object { -not $_.suggested })
    if ($unmatched.Count) {
        $findings += [pscustomobject]@{
            kind      = 'unmatched'
            severity  = $(if ($unmatched.Count -ge 3) { 'watch' } else { 'info' })
            count     = $unmatched.Count
            bot       = ''
            title     = ($unmatched.Count.ToString() + ' objective(s) matched no bot')
            detail    = 'The foreman decided alone. Add a noun from these to the right bot''s handles.'
            sample    = [string]$unmatched[0].objective
            suggested = ''
            cues      = ''
        }
    }

    # --- bots doing nothing ---------------------------------------------------
    # Only worth saying once anything has routed at all. On a fresh install every
    # bot is idle, and nagging about that for a week teaches the foreman to ignore
    # the monitor. Nothing routed yet is "no data", not "seven idle bots".
    $health = @()
    try { $health = @(Get-CrewHealth -A $A -Days $Days) } catch { }
    $idle = @()
    if ($rows.Count -gt 0) {
        $idle = @($health | Where-Object { $_.enabled -and [int]$_.routes -eq 0 -and [int]$_.lessons -eq 0 -and [int]$_.runbooks -eq 0 })
    }
    if ($idle.Count) {
        $findings += [pscustomobject]@{
            kind      = 'idle'
            severity  = 'info'
            count     = $idle.Count
            bot       = (@($idle | ForEach-Object { [string]$_.slug }) -join ', ')
            title     = ($idle.Count.ToString() + ' bot(s) have done nothing in ' + $Days + ' day(s)')
            detail    = 'Either they are new, or nothing routes to them - check their handles.'
            sample    = (@($idle | ForEach-Object { [string]$_.name }) -join ', ')
            suggested = ''
            cues      = ''
        }
    }

    # A disagreement is a fixed cue that costs you a wrong bot every time; an
    # unmatched objective is a missing cue; an idle bot is only news once there is
    # traffic. Sort by that, then severity, then how often it happened - otherwise
    # "7 bots idle" drowns the one misroute that actually needs fixing.
    $rank = @{ high = 0; watch = 1; info = 2 }
    $kind = @{ disagreement = 0; unmatched = 1; idle = 2 }
    return @($findings | Sort-Object -Property @(
        @{ Expression = { $kind[[string]$_.kind] } },
        @{ Expression = { $rank[[string]$_.severity] } },
        @{ Expression = { -1 * [int]$_.count } }
    ))
}

function Get-RouteFindingsText {
    # The same findings as short lines, for the agent. Empty when there is nothing to
    # say, so a clean log never costs a token.
    param($A, [int]$Days = 7, [int]$Max = 6)

    $f = @(Get-RouteFindings -A $A -Days $Days)
    if (-not $f.Count) { return '' }
    $lines = @()
    foreach ($x in ($f | Select-Object -First $Max)) {
        $lines += ('- [' + $x.severity + '] ' + $x.title)
    }
    return ($lines -join "`n")
}

function Get-OperatorBrief {
    # "What happened while you were away" - the numbers, not a narrative. Runs that
    # finished or failed, what is still going, and which rooms were busy.
    param($A, [int]$Hours = 12)

    $brief = [pscustomobject]@{
        hours = $Hours; done = 0; failed = 0; running = 0; queued = 0
        routes = 0; channels = @(); quiet = $false
    }
    try {
        $rows = @(Get-AgentSummary -A $A -Limit 200).jobs
        $since = (Now-Unix) - ([double][math]::Max(1, $Hours) * 3600)
        foreach ($r in $rows) {
            $when = [double]$(if ($r.ended) { $r.ended } else { $r.created })
            if ([string]$r.status -eq 'running') { $brief.running++ }
            elseif ([string]$r.status -eq 'queued') { $brief.queued++ }
            elseif ($when -lt $since) { continue }
            elseif ([string]$r.status -eq 'done') { $brief.done++ }
            elseif ([string]$r.status -eq 'failed') { $brief.failed++ }
        }
    } catch { }
    try { $brief.routes = @((Get-CrewRouteLog -A $A -Days 1).rows).Count } catch { }
    try { $brief.channels = @(Get-TeamChannels -A $A -Minutes ([math]::Max(1, $Hours * 60))) } catch { }
    return $brief
}

function Get-CrewRouteLine {
    # One sentence for the foreman's prompt. Silent when the router is not sure -
    # a wrong hint is worse than none, because it reads as authoritative.
    param($A, [string]$Objective)

    $ranked = @(Get-CrewRoute -A $A -Objective $Objective -Top 3)
    if (-not $ranked.Count) { return '' }
    $best = $ranked[0]
    if (-not $best.confident) { return '' }
    $cues = (@($best.cues) | Select-Object -First 4) -join ', '
    $line = 'ROUTING: this looks like ' + $best.name + ' (' + $best.role + ') - cues: ' + $cues +
        '. Hand it over with ask_agent {agent: "' + $best.slug + '", task: "..."} rather than doing it yourself.'
    if ($ranked.Count -ge 2 -and [int]$ranked[1].score -gt 0) {
        $line += ' Next best: ' + $ranked[1].slug + ' (' + $ranked[1].score + ').'
    }
    return $line
}

function Get-CrewToolOwner {
    # In `auto` the foreman is told not to specialise. A prompt cannot enforce
    # that: measured 2026-11-24, `voidder` read "ROUTING: this looks like Aisha
    # Hale ... rather than doing it yourself" and called weather_now anyway. So
    # the tools that belong *unambiguously* to one specialist are refused for a
    # main run in auto, and the refusal names who to ask.
    #
    # Deliberately a short list. A tool two bots could own is a choice, not a
    # violation, and blocking it would be arbitrary; nothing that coordinates
    # (ask_agent, memory_*, plan, notify, shell for a quick look) is here.
    param($A, [string]$ToolName)

    if (-not $ToolName) { return '' }
    $owned = @(
        @{ slug = 'weather';   tools = @('weather', 'weather_now', 'weather_forecast', 'weather_wind') }
        @{ slug = 'comms';     tools = @('wa_', 'mail_') }
        @{ slug = 'organiser'; tools = @('calendar_') }
        @{ slug = 'gamer';     tools = @('mud_', 'term_') }
        @{ slug = 'recon';     tools = @('web_search', 'web_fetch') }
        @{ slug = 'pentest';   tools = @('vuln_scan', 'nmap_scan') }
    )
    foreach ($o in $owned) {
        $hit = $false
        foreach ($t in $o.tools) {
            if ([string]$t -eq $ToolName) { $hit = $true; break }
            if ($t.EndsWith('_') -and $ToolName.StartsWith($t)) { $hit = $true; break }
        }
        if (-not $hit) { continue }
        # A disabled bot owns nothing: the operator turned it off, and a refusal
        # that names somebody who cannot answer is a dead end.
        $m = Get-CrewMemberBySlug $A $o.slug
        if ($m -and $m.enabled -ne $false) { return [string]$o.slug }
        return ''
    }
    return ''
}

function Get-CrewAutonomy {
    # off = no hints at all; advise = say who looks right; auto = say it and forbid
    # the foreman from doing specialist work itself.
    param($S)
    $v = 'advise'
    try { $v = [string](Get-ConfigValue $S 'crew.autonomy') } catch { }
    if ($v -notin @('off', 'advise', 'auto')) { $v = 'advise' }
    return $v
}

function Test-CrewQuietHours {
    # "23:00-07:00" wraps midnight. Returns $true inside the window.
    param($S)
    $spec = ''
    try { $spec = [string](Get-ConfigValue $S 'voice.quietHours') } catch { }
    if (-not $spec.Trim()) { return $false }
    if ($spec -notmatch '^\s*(\d{1,2}):(\d{2})\s*-\s*(\d{1,2}):(\d{2})\s*$') { return $false }
    $from = [int]$Matches[1] * 60 + [int]$Matches[2]
    $to = [int]$Matches[3] * 60 + [int]$Matches[4]
    $now = (Get-Date)
    $mins = $now.Hour * 60 + $now.Minute
    if ($from -eq $to) { return $false }
    if ($from -lt $to) { return ($mins -ge $from -and $mins -lt $to) }
    return ($mins -ge $from -or $mins -lt $to)
}

function Invoke-CrewHelper {
    # A crew member's own spare pair of hands. The specialist keeps its identity,
    # its voice and its memory tag; the helper is scratch work that lives only for
    # the length of that job. Its memories are saved under the specialist's tag, so
    # what it learns belongs to the agent that asked - and its transcript is
    # trashed when the specialist finishes, so the run list stays about work that
    # matters rather than the swarm that did it.
    param($A, $Job, [string]$Task, [int]$MaxSteps = 4)

    if (-not $Task.Trim()) { return 'task is required' }
    if (-not $Job.crew) { return 'ask_helper is for crew members; use spawn_agent from the main run' }
    if ([int]$Job.depth -ge 2) { return 'this is already a helper of a helper - do the job yourself' }

    # Two helpers per job. A specialist that can spawn without a cap is a token fire.
    $helpers = 0
    foreach ($j in (To-Array $A.Jobs)) {
        if ($j -and [string]$j.parent -eq [string]$Job.id -and [bool]$j.ephemeral) { $helpers++ }
    }
    if ($helpers -ge 2) { return 'you have used your 2 helpers - finish with what you have' }

    $member = Get-CrewMemberBySlug $A ([string]$Job.crew)
    $label = $(if ($member) { $member.name } else { 'the specialist' })

    $model = [string]$Job.model
    $engine = [string]$Job.engine
    $host_ = [string]$Job.host
    $system = 'You are a temporary helper working for ' + $label + ' on the operator''s own machine. ' +
        'Do the one job you are given and answer with the result only: no preamble, no restating the question. ' +
        'Read before you write, keep the change small, and if a tool fails read the error instead of repeating the call. ' +
        'Save anything durable with memory_save, tagged crew:' + [string]$Job.crew + ', because that knowledge belongs to ' + $label + ' and not to you.'

    $child = New-AgentJob -A $A -Objective $Task -Model $model -Engine $engine -Host_ $host_ `
        -System $system -MaxSteps $MaxSteps -MaxSeconds 240 -AutoApprove ([bool]$Job.autoApprove) -Project ([string]$Job.project)
    $child.parent = [string]$Job.id
    $child.depth = [int]$Job.depth + 1
    $child.crew = [string]$Job.crew
    # The swarm gets themed names, not human ones: a helper is a temporary pair of
    # hands for one bot ("Ratchet", "Wren", "Zephyr"), and naming it after a person
    # would suggest it is somebody you can talk to tomorrow.
    $child.crewName = (Get-CrewHelperName -A $A -Slug ([string]$Job.crew) -Index ($helpers + 1))
    $child.ephemeral = $true
    Save-AgentJob $A $child

    try { Invoke-AgentLoop -A $A -Job $child } catch { return ($label + '''s helper failed: ' + $_.Exception.Message) }

    $answer = Get-CrewJobAnswer $child
    if (-not $answer.Trim()) { $answer = '(the helper produced no answer)' }
    return ($label + '''s helper says:' + "`n`n" + (Clip-Text $answer))
}

function Clear-CrewHelpers {
    # After a specialist finishes, its scratch helpers go to the trash. Trash, not
    # delete: the transcript is still recoverable from the Trash pane, but it is out
    # of the run list and out of the bar.
    param($A, $ParentId)
    if (-not $ParentId) { return 0 }
    $ids = @()
    foreach ($j in (To-Array $A.Jobs)) {
        if ($j -and [string]$j.parent -eq [string]$ParentId -and [bool]$j.ephemeral) { $ids += [string]$j.id }
    }
    if (-not $ids.Count) { return 0 }
    try { $r = Remove-AgentJobs $A $ids 'trash'; return @($ids).Count } catch { return 0 }
}


function Invoke-CrewMeeting {
    # Everyone answers the same question, one after another, and each sees what the
    # previous ones said - which is what makes it a meeting rather than four
    # separate errands. Each line is also written to the team feed, so the Team
    # room shows the conversation as it happens.
    param($A, $Job, [string]$Topic, [string[]]$Agents = @(), [int]$Rounds = 1)

    if (-not $Topic.Trim()) { return 'a meeting needs a topic' }

    $chair = Get-AgentDisplayName $A
    # Only the main agent (the chair) convenes a meeting. A crew member that is
    # handed a task mentioning a meeting must answer it, not hold one - that
    # recursion is what the depth fix above makes safe, and this makes it
    # impossible anyway.
    if ($Job.crew) { return ('a crew member cannot convene a meeting - answer what you were asked, or ask ' + $chair + ' for one') }
    if ([int]$Job.depth -gt 0) { return ('only ' + $chair + ' can convene a meeting') }

    $crew = @(Get-Crew -A $A | Where-Object { $_.enabled })
    if ($Agents.Count) {
        $picked = @()
        foreach ($k in $Agents) {
            $m = Get-CrewMember -A $A -Key $k
            if ($m -and $m.enabled) { $picked += $m }
        }
        if ($picked.Count) { $crew = $picked }
    }
    $crew = @($crew | Select-Object -First 6)
    if (-not $crew.Count) { return 'there is no crew to meet - add one in Settings > Crew' }

    $minutes = ''

    for ($round = 1; $round -le [math]::Max(1, [math]::Min(2, $Rounds)); $round++) {
        foreach ($m in $crew) {
            # Short and closed-form on purpose. The first version asked for three
            # sentences, a question for a colleague, *and* a team_say call; a
            # thinking model spent its whole 150s budget reasoning and answered
            # nothing. One question, one sentence, one step, and the feed line is
            # written by us rather than asked for.
            # Deliberately NOT phrased as "hold a meeting": a weak model reads
            # that as an instruction to call crew_meeting, gets the "a crew member
            # cannot convene" guard, and the whole room then echoes that error
            # through the minutes. Ask a direct question and forbid tools.
            $objective = $chair + ' is chairing a crew meeting and asks you (' + $m.name + ', the ' + $m.role + '): ' + $Topic + "`n`n" +
                'Reply in ONE sentence under 25 words, addressed to ' + $chair + '. Do not call any tool. Do not arrange or hold a meeting - just answer.'
            if ($minutes.Trim()) {
                $objective += "`n`nWhat the others said so far:`n" + $minutes
            }
            # Straight through Invoke-CrewAgent, the path ask_agent uses and which
            # answered this exact kind of question. Building a separate child here
            # looked equivalent and was not: it produced "(said nothing)" while the
            # same question through ask_agent got a considered reply.
            # Written by us through Invoke-CrewAgent (-Feed), not asked of the model:
            # the earlier version told the member to call team_say as well, and that
            # second instruction is what it dropped under load.
            $said = [string](Invoke-CrewAgent -A $A -Job $Job -Agent $m.slug -Task $objective -MaxSteps 3 -Raw -Feed -NoLimit)
            # A guard error or a tool complaint is not an answer. Drop it rather
            # than feed it to the next member, who would only repeat it.
            if (-not $said.Trim() -or $said -match 'cannot convene' -or $said -match 'crew member cannot' -or
                $said -match 'second model is configured' -or $said -match '^\s*\(said nothing\)') {
                $said = '(no answer)'
            }
            $said = ([string]$said -replace '\s+', ' ').Trim()
            if ($said.Length -gt 400) { $said = $said.Substring(0, 400) + '...' }
            $minutes += ('- ' + $m.name + ' (' + $m.role + '): ' + $said + "`n")
        }
    }

    return ($chair + ' chaired a crew meeting about "' + $Topic + '". What was said:' + "`n`n" + $minutes.TrimEnd() +
        "`n`nThat is the discussion, not the work. As chair, decide what to do next, and use ask_agent to give each member their part.")
}

# ---- the tool handlers ----------------------------------------------------

function Invoke-RouteFindingsTool {
    param($A, $ArgsObj, $Job)
    $days = 7
    if ($ArgsObj -and $ArgsObj.days) { $days = [math]::Min(30, [math]::Max(1, [int]$ArgsObj.days)) }
    $text = ''
    try { $text = [string](Get-RouteFindingsText -A $A -Days $days) } catch { }
    if (-not $text.Trim()) {
        return ('the route monitor has no findings in the last ' + $days + ' day(s) - every delegation either matched a bot or nothing was logged')
    }
    return ("route monitor, last $days day(s):`n" + $text + "`n`nEach line is a place where who you ask does not match what the cues say. Fixing one means editing that bot's handles in Settings > Crew, not changing your choice today.")
}

function Invoke-CrewListTool {
    param($A, $ArgsObj, $Job)
    $lines = @()
    foreach ($m in @(Get-Crew -A $A)) {
        $state = $(if ($m.enabled) { 'on' } else { 'off' })
        $lines += ('- ' + $m.name + ' [' + $m.slug + '] ' + $m.role + ' (' + $state + ')' +
                   $(if ($m.voice) { ', voice ' + $m.voice } else { '' }) + ' - ' + $m.blurb)
    }
    return (($lines -join "`n") + "`n`nUse ask_agent {agent, task} to give one of them a job.")
}

function Invoke-AskAgentTool {
    param($A, $ArgsObj, $Job)
    $agent = [string]$ArgsObj.agent
    $task = [string]$ArgsObj.task
    if (-not $task.Trim() -and $ArgsObj.objective) { $task = [string]$ArgsObj.objective }
    # 0 means "the bot knows its own budget" - see New-CrewJob.
    $steps = 0
    if ($ArgsObj.max_steps) { $steps = [math]::Min(12, [math]::Max(1, [int]$ArgsObj.max_steps)) }
    $result = Invoke-CrewAgent -A $A -Job $Job -Agent $agent -Task $task -MaxSteps $steps

    # Evidence for the router: what it suggested, what was actually asked, and the
    # cues behind the suggestion. A week of these is what tuning `handles` needs.
    try {
        $ranked = @(Get-CrewRoute -A $A -Objective $task -Top 1)
        $askedSlug = ''
        try { $askedSlug = [string](Get-CrewMember -A $A -Key $agent).slug } catch { }
        [void](Add-CrewRouteLog -A $A -Objective $task `
            -Suggested $(if ($ranked.Count) { [string]$ranked[0].slug } else { '' }) `
            -Score $(if ($ranked.Count) { [int]$ranked[0].score } else { 0 }) `
            -Cues $(if ($ranked.Count) { (@($ranked[0].cues) -join ',') } else { '' }) `
            -Chosen $askedSlug)
    } catch { }

    # If the task's cues point somewhere else, say so. Non-blocking on purpose: the
    # foreman may know something the keywords do not, and a refusal here would make
    # the router the boss.
    try {
        $asked = Get-CrewMember -A $A -Key $agent
        $ranked = @(Get-CrewRoute -A $A -Objective $task -Top 2)
        if ($asked -and $ranked.Count -and $ranked[0].confident -and $ranked[0].slug -ne [string]$asked.slug) {
            $cues = (@($ranked[0].cues) | Select-Object -First 3) -join ', '
            $result += "`n`nnote: those cues (" + $cues + ") point at " + $ranked[0].name + ' (' + $ranked[0].slug +
                '). ' + $asked.name + ' answered anyway - consider the other bot next time.'
        }
    } catch { }
    return $result
}

function Invoke-CrewHelperTool {
    param($A, $ArgsObj, $Job)
    $task = [string]$ArgsObj.task
    if (-not $task.Trim() -and $ArgsObj.objective) { $task = [string]$ArgsObj.objective }
    $steps = 4
    if ($ArgsObj.max_steps) { $steps = [math]::Min(8, [math]::Max(1, [int]$ArgsObj.max_steps)) }
    return (Invoke-CrewHelper -A $A -Job $Job -Task $task -MaxSteps $steps)
}

function Invoke-CrewMeetingTool {
    param($A, $ArgsObj, $Job)
    $topic = [string]$ArgsObj.topic
    if (-not $topic.Trim() -and $ArgsObj.objective) { $topic = [string]$ArgsObj.objective }
    $agents = @()
    if ($ArgsObj.agents) { $agents = @($ArgsObj.agents | ForEach-Object { [string]$_ }) }
    $rounds = 1
    if ($ArgsObj.rounds) { $rounds = [math]::Min(2, [math]::Max(1, [int]$ArgsObj.rounds)) }
    return (Invoke-CrewMeeting -A $A -Job $Job -Topic $topic -Agents $agents -Rounds $rounds)
}