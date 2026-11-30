# mud-autoplay.ps1
#
# Leave the local model playing Shades on its own: N consecutive agent runs against
# the terminal session the operator is already using. Each round is a normal job, so
# the step and time budgets of the app apply.
#
#   pwsh -File .\mud-autoplay.ps1                                   # 4 rounds, 20 steps
#   pwsh -File .\mud-autoplay.ps1 -Rounds 8 -Steps 30 -Seconds 600  # a longer session
#   pwsh -File .\mud-autoplay.ps1 -Model 'qwen3.5:9b'               # a different local model
#
# Watch it live in another window:
#   Get-Content .\jobs\mud-play.log -Wait -Tail 30
#
# Each round writes one line to jobs\mud-lessons.log (score before -> after, steps,
# how it finished, walks, single sends) and the next round starts with the last six
# of them in its objective. That is the only sense in which a run "learns" - the
# weights never change, but a run that knows run 4 banked nothing typing directions
# can avoid repeating it.
#
# Two things this script does for the model that the app cannot:
#   * sets the "mud" tool profile (13 tools, not 82 - see REFERENCE 8.77);
#   * warms the model at 8k context, because Ollama otherwise loads it at its
#     trained 262k and every step takes minutes (see REFERENCE 8.78).
param(
    [string]$Base = 'http://127.0.0.1:7796',
    [string]$World = 'games.world.co.uk:23',
    [string]$Model = 'gemma4:12b',
    [int]$Rounds = 4,
    [int]$Steps = 20,
    [int]$Seconds = 600,
    [int]$WaitSeconds = 900,
    [int]$NumCtx = 8192,
    [string]$OllamaHost = 'http://127.0.0.1:11434',
    [string]$LogPath = '',
    [string]$LessonsPath = ''
)
$ErrorActionPreference = 'Stop'
if (-not $LogPath) { $LogPath = Join-Path $PSScriptRoot 'jobs\mud-play.log' }
if (-not $LessonsPath) { $LessonsPath = Join-Path $PSScriptRoot 'jobs\mud-lessons.log' }

function Post($url, $obj) {
    return (Invoke-WebRequest $url -Method Post -Body ($obj | ConvertTo-Json -Compress -Depth 6) `
        -ContentType 'application/json' -SkipHttpErrorCheck -TimeoutSec 120).Content
}
function GetJson($url) {
    return (Invoke-WebRequest $url -SkipHttpErrorCheck -TimeoutSec 30).Content | ConvertFrom-Json
}

function Clip-Text {
    param([string]$Text, [int]$Max = 800)
    if (-not $Text) { return '' }
    $t = $Text -replace '\s+', ' '
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max) + '...' }
    return $t
}

function Write-PlayLog {
    # One file, appended, so the operator can watch it with
    #   Get-Content D:\ocg\poweragent\jobs\mud-play.log -Wait -Tail 40
    param([string]$Text)
    $stamp = (Get-Date).ToString('HH:mm:ss')
    try { [System.IO.File]::AppendAllText($script:LogPath, ($stamp + '  ' + $Text + "`r`n")) } catch { }
}

# The runner owns its requirement: the mud tool set (13 tools instead of 82) is what
# makes a 12B model step in seconds, so set it here and put the old value back at the
# end rather than leaving the whole dashboard narrowed.
$prevProfile = 'full'
$CHAT = $false
try {
    $set0 = GetJson "$Base/api/settings"
    $CHAT = [bool]($set0.values.'mud.chat')
} catch { }
try {
    $set = (GetJson "$Base/api/settings")
    $f = @($set.sections | Where-Object { $_.name -eq 'Agent defaults' } | Select-Object -First 1)
    if ($f.Count) {
        $pf = @($f[0].fields | Where-Object { $_.key -eq 'agent.profile' } | Select-Object -First 1)
        if ($pf.Count -and $pf[0].value) { $prevProfile = [string]$pf[0].value }
    }
} catch { }
Write-Host ('tool set: mud (was ' + $prevProfile + ')')
try { $null = Post "$Base/api/settings" @{ values = @{ 'agent.profile' = 'mud' } } } catch { }

# --- make sure a session exists and is logged in ------------------------------
$sessions = @((GetJson "$Base/api/modules/terminal/list").sessions)
$mine = @($sessions | Where-Object { $_ -and ([string]$_.host + ':' + [string]$_.port) -eq $World } | Select-Object -First 1)
if (-not $mine.Count) {
    Write-Host 'no session for the world; opening and logging in'
    $open = (Post "$Base/api/modules/terminal/open" @{ host = ($World -split ':')[0]; port = [int](($World -split ':')[1]) }) | ConvertFrom-Json
    if (-not $open.ok) { Write-Host ('could not open: ' + $open.error); exit 1 }
    $login = (Post "$Base/api/modules/terminal/login" @{ id = $open.id }) | ConvertFrom-Json
    Write-Host ('login ok=' + $login.ok + ' steps=' + (@($login.steps) -join ', '))
    $sid = [string]$open.id
} else {
    $sid = [string]$mine[0].id
    Write-Host ('using session ' + $sid + ' (' + $mine[0].bytes + ' bytes so far)')
}

# --- rounds -------------------------------------------------------------------
for ($round = 1; $round -le $Rounds; $round++) {
    Write-Host ''
    Write-Host ('=== round {0} of {1}  {2}' -f $round, $Rounds, (Get-Date).ToString('HH:mm:ss'))

    # Ollama loads a model with its TRAINED context unless told otherwise - 262144
    # for gemma4:12b, which makes every step minutes long. One tiny native call with
    # num_ctx reloads it sane, and the OpenAI-style calls the agent makes inherit it.
    try {
        $warm = @{
            model    = $Model
            messages = @(@{ role = 'user'; content = 'ok' })
            stream   = $false
            think    = $false
            options  = @{ num_ctx = $NumCtx; num_predict = 1 }
        } | ConvertTo-Json -Depth 6 -Compress
        $null = Invoke-WebRequest ($OllamaHost.TrimEnd('/') + '/api/chat') -Method Post -Body $warm `
            -ContentType 'application/json' -TimeoutSec 180
        Write-Host ('  model warmed at ctx=' + $NumCtx)
    } catch { Write-Host ('  warm-up failed: ' + $_.Exception.Message) }

    # What the last few rounds achieved, so the model does not repeat the ones that
    # achieved nothing. It cannot learn - the weights never change - but the run can.
    $scoreBefore = -1
    try {
        $sc = GetJson "$Base/api/modules/terminal/score"
        if ($sc.ok -and $sc.score -ge 0) { $scoreBefore = [int]$sc.score }
    } catch { }
    $lessons = @()
    if (Test-Path -LiteralPath $LessonsPath) {
        try { $lessons = @(Get-Content -LiteralPath $LessonsPath -Tail 6 | Where-Object { $_.Trim() }) } catch { }
    }
    $lessonText = ''
    if ($lessons.Count) {
        $lessonText = 'What recent runs achieved (oldest first): ' + ($lessons -join ' || ') + '. Copy what worked and do not repeat what did not.'
    }

    $objective = @(
        'You are playing the MUD Shades as the character Omon, through the terminal session that is already open.',
        'THE GOAL OF THIS RUN: bank treasure in MAd Kings Room so your score rises. Carrying treasure is worth nothing until it is dropped there.',
        'Start with term_read to see where you are. Do not spend more than two steps looking things up - the map and these notes already say enough.',
        'Act: GET T for treasure in the room, then travel to MAd Kings Room, then DROP T, then SC. Repeat that loop as many times as the run allows.',
        'Use atlas_search only if you do not know which room to head for.',
        'Then atlas_route to "MAd Kings Room" and walk the steps it gives, one direction per term_send, checking the room name after each one.',
        'To travel, put the directions in ONE call: term_send with one direction per line, e.g. "n\nw\nnw" - each line is typed in order.',
        'term_walk(to) also works if you would rather the atlas pick the route; it stops by itself if a step goes wrong.',
        'The castle drawbridge is raised: if you cannot cross, find the machinery with the cranked bar in the room south of it and crank it.',
        'In MAd Kings Room type DROP T, then SC. The score must go up - that is the only measure of success this run.',
        'Do not call term_open or mud_open. Only call term_login if a read says THE GAME CLOSED THE CONNECTION.',
        'If a command fails twice, do not send it a third time. Record what worked with mud_note and report.',
        $(if ($CHAT) {
            'If someone TELLs you, answer briefly with TELL <player> <message>. Never mention the account, the password or that you are an AI.'
        } else { '' }),
        $lessonText
    ) | Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.Trim() }
    $objective = ($objective -join ' ')

    $job = (Post "$Base/api/agent/jobs" @{
        objective   = $objective
        model       = $Model
        engine      = 'ollama'
        maxSteps    = $Steps
        maxSeconds  = $Seconds
        autoApprove = $true
        project     = 'mud:' + $World
    }) | ConvertFrom-Json
    if (-not $job.ok) { Write-Host ('could not start: ' + $job.error); break }
    $id = [string]$job.id
    Write-Host ('job ' + $id)
    Write-PlayLog ('=== round {0}: job {1} (model {2}, steps {3})' -f $round, $id, $Model, $Steps)
    Write-PlayLog ('  goal: ' + $objective)

    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    $last = ''
    $seen = 0
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 4
        $j = $null
        try { $j = GetJson "$Base/api/agent/jobs/$id" } catch { continue }
        if (-not $j -or -not $j.ok) { continue }
        $line = ('  status={0} step={1}' -f $j.job.status, $j.job.step)
        if ($line -ne $last) { Write-Host $line; $last = $line }

        # Live transcript: what the model saw, what it decided, what it typed.
        # A player watching this can see the mistake at the moment it happens
        # instead of reading a summary afterwards.
        $allSteps = @($j.job.steps)
        while ($seen -lt $allSteps.Count) {
            $s = $allSteps[$seen]
            $seen++
            if ($s.kind -eq 'tool') {
                Write-PlayLog ('  -> ' + [string]$s.tool + ' ' + (Clip-Text ([string]$s.args) 200))
                Write-PlayLog ('     ' + (Clip-Text ([string]$s.result) 900))
            } elseif ($s.kind -eq 'assistant') {
                if ([string]$s.think) { Write-PlayLog ('  think: ' + (Clip-Text ([string]$s.think) 500)) }
                if ([string]$s.text) { Write-PlayLog ('  say:   ' + (Clip-Text ([string]$s.text) 500)) }
            } elseif ($s.kind -eq 'note') {
                Write-PlayLog ('  note:  ' + (Clip-Text ([string]$s.text) 200))
            }
        }

        if ($j.job.status -notin @('queued', 'running', 'waiting_approval')) { break }
    }

    $final = GetJson "$Base/api/agent/jobs/$id"
    Write-Host ('  -> {0}, {1} steps, why: {2}' -f $final.job.status, $final.job.step, $final.job.finishWhy)
    # Only the names: the arguments are what made this log expensive to read, and a
    # list of 20 tool names says as much about what happened as 20 JSON blobs.
    $tools = @($final.job.steps | Where-Object { $_.kind -eq 'tool' } | ForEach-Object { [string]$_.tool })
    if ($tools.Count) { Write-Host ('     ' + ($tools -join ' ')) }
    # Lessons file: the model's round is over, so bank whatever it collected - the
    # walk, the crank and the drop need no model, and a round that found treasure
    # then loses it in a reset is a round wasted.
    $banked = $null
    try {
        $bankRaw = Post "$Base/api/modules/terminal/bank" @{}
        $banked = $bankRaw | ConvertFrom-Json
        if ($banked.ok) { Write-Host ('     banked: score ' + $banked.score) }
        else { Write-Host ('     bank skipped: ' + [string]$banked.error) }
    } catch { }
    $scoreAfter = $scoreBefore
    if ($banked -and $banked.ok -and $null -ne $banked.score) { $scoreAfter = [int]$banked.score }
    try {
        if (-not ($banked -and $banked.ok)) {
            $sc2 = GetJson "$Base/api/modules/terminal/score"
            if ($sc2.ok -and $sc2.score -ge 0) { $scoreAfter = [int]$sc2.score }
        }
    } catch { }
    $delta = 'unknown'
    if ($scoreBefore -ge 0 -and $scoreAfter -ge 0) {
        $delta = ('{0} -> {1} ({2})' -f $scoreBefore, $scoreAfter, ('{0:+#;-#;0}' -f ($scoreAfter - $scoreBefore)))
    }
    $walks = @($tools | Where-Object { $_ -eq 'term_walk' }).Count
    $sends = @($tools | Where-Object { $_ -eq 'term_send' }).Count
    $lessonLine = ('{0} round {1}: score {2}, {3} steps, {4}, walks={5} sends={6}' -f `
        (Get-Date).ToString('MM-dd HH:mm'), $round, $delta, $final.job.step, $final.job.finishWhy, $walks, $sends)
    try { [System.IO.File]::AppendAllText($LessonsPath, ($lessonLine + "`r`n")) } catch { }
    Write-Host ('     lesson: ' + $lessonLine)

    # The game's own score line, if the model asked for it.
    $sc = @($final.job.steps | Where-Object { $_.kind -eq 'tool' -and $_.tool -eq 'term_send' -and ([string]$_.args) -match '"SC"' })
    if ($sc.Count) {
        $txt = [string]$sc[-1].result
        $score = ([regex]::Match($txt, '(?i)current score:\s*(\d+)')).Groups[1].Value
        $stam = ([regex]::Match($txt, '(?i)stamina:\s*(\d+)')).Groups[1].Value
        $load = ([regex]::Match($txt, '(?i)current value:\s*(\d+)')).Groups[1].Value
        Write-Host ('     SC: score=' + $score + ' stamina=' + $stam + ' value=' + $load)
    }
}

Write-Host ''
Write-Host '=== final screen (last 900 chars)'
$o = (Invoke-WebRequest "$Base/api/modules/terminal/output?id=$sid&tail=1&chars=900" -SkipHttpErrorCheck).Content | ConvertFrom-Json
if ($o.text) { Write-Host ([string]$o.text) }

Write-Host '=== rooms'
$exe = Join-Path $PSScriptRoot 'vendor\sqlite\sqlite3.exe'
if (-not (Test-Path -LiteralPath $exe)) {
    $c = Get-Command 'sqlite3' -ErrorAction SilentlyContinue
    if ($c) { $exe = $c.Source }
}
$db = Join-Path $PSScriptRoot 'jobs\memories.db'
if ((Test-Path $exe) -and (Test-Path $db)) {
    ("SELECT COUNT(*) FROM mud_rooms WHERE world = '$World';") | & $exe $db 2>&1 | ForEach-Object { Write-Host ('  total: ' + $_) }
}

# put the tool set back
try { $null = Post "$Base/api/settings" @{ values = @{ 'agent.profile' = $prevProfile } } } catch { }
Write-Host ('tool set restored to ' + $prevProfile)
