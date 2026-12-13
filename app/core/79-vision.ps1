# core\79-vision.ps1
#
# One image in, one short description out. The agent's look_at tool has its own
# copy of this for a run (it may use the run's model); this one is for the host,
# so a route - and through it an app like WhatsApp - can ask "what is in this
# picture?" without a job.
#
# The seat is Settings > Models by task > Looking at images when it is set. When it
# is not, an installed vision model is used if there is one (qwen2.5vl, llava,
# moondream, a gemma4 multimodal build); otherwise the chat model, which may
# refuse - and a refusal is reported rather than guessed at.

function Get-VisionSeat {
    param($S)

    $engine = [string]$S.Backend
    if (-not $S.Engines.ContainsKey($engine)) { $engine = 'ollama' }
    $model = ''
    try { $model = [string](Get-ConfigValue $S 'model.vision') } catch { }
    if (-not $model.Trim()) {
        # No seat chosen: take an installed model that can actually see, so image
        # description works on a fresh install instead of failing quietly.
        $pattern = 'vl|vision|llava|moondream|minicpm-v|gemma4'
        foreach ($k in @($S.Engines.Keys)) {
            $hit = @(Snapshot $S.Engines[$k].installed | Where-Object { [string]$_.name -match $pattern } |
                ForEach-Object { [string]$_.name })
            if ($hit.Count) { $model = $hit[0]; $engine = [string]$k; break }
        }
    }
    if (-not $model.Trim()) {
        try { $model = [string](Get-ConfigValue $S 'model.chat') } catch { }
        if (-not $model.Trim()) { try { $model = [string](Get-ConfigValue $S 'model.tools') } catch { } }
    }
    $host_ = ''
    $kind = 'ollama'
    try { $host_ = [string]$S.Engines[$engine].host } catch { }
    try { $kind = [string]$S.Engines[$engine].kind } catch { }
    return [pscustomobject]@{ model = $model; engine = $engine; host = $host_; kind = $kind }
}

function Invoke-VisionFile {
    # Returns { ok, text, model, error }. Never throws: a missing model or an
    # unreadable file is an answer, not a crash.
    param($S, [string]$Path, [string]$Question = '', [int]$MaxTokens = 400)

    $fail = { param($m) [pscustomobject]@{ ok = $false; text = ''; model = ''; error = [string]$m } }

    if (-not ([string]$Path).Trim()) { return (& $fail 'no path given') }
    $full = [string]$Path
    if (-not [System.IO.Path]::IsPathRooted($full)) { $full = Join-Path ([string]$S.Root) $full }
    try { $full = [System.IO.Path]::GetFullPath($full) } catch { return (& $fail 'that path cannot be resolved') }
    # The route is reachable by anything with the dashboard's auth, so keep it to the
    # app's own tree (workspace\media is inside it) rather than "any file on disk".
    $rootOk = $false
    foreach ($base in @([string]$S.Root, $(if ($S.Agent) { [string]$S.Agent.Workspace } else { '' }))) {
        if (-not $base) { continue }
        $b = ([System.IO.Path]::GetFullPath($base)).TrimEnd('\')
        if ($full.ToLowerInvariant().StartsWith($b.ToLowerInvariant() + '\')) { $rootOk = $true; break }
    }
    if (-not $rootOk) { return (& $fail 'that file is outside the app folder') }
    if (-not (Test-Path -LiteralPath $full)) { return (& $fail 'no such file') }
    $item = Get-Item -LiteralPath $full
    if ($item.PSIsContainer) { return (& $fail 'that is a folder, not an image') }
    $ext = $item.Extension.ToLowerInvariant()
    if ($ext -notin @('.png', '.jpg', '.jpeg', '.webp', '.gif', '.bmp')) { return (& $fail ('not an image (' + $ext + ')')) }
    if ($item.Length -gt 8MB) { return (& $fail 'the image is larger than 8 MB') }

    if (-not ([string]$Question).Trim()) {
        $Question = 'Describe this image in two sentences, for someone deciding how to reply to the message it came with: what it is, any text visible in it, and anything that needs attention.'
    }

    $seat = Get-VisionSeat $S
    if (-not $seat.host) { return (& $fail ('no host for engine ' + $seat.engine)) }
    if (-not $seat.model) { return (& $fail 'no vision or chat model is available') }

    $b64 = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($full))
    $mime = 'image/png'
    switch ($ext) {
        '.jpg'  { $mime = 'image/jpeg' }
        '.jpeg' { $mime = 'image/jpeg' }
        '.webp' { $mime = 'image/webp' }
        '.gif'  { $mime = 'image/gif' }
        '.bmp'  { $mime = 'image/bmp' }
    }

    $base = $seat.host.TrimEnd('/')
    if ($seat.kind -eq 'ollama' -and $base -notmatch '/v1$') {
        $url = $base + '/api/chat'
        $body = [ordered]@{
            model    = $seat.model
            messages = @(@{ role = 'user'; content = $Question; images = @($b64) })
            stream   = $false
            think    = $false
            options  = @{ temperature = 0.2; num_predict = $MaxTokens }
        }
    } else {
        $url = $(if ($base -match '/v1$') { $base + '/chat/completions' } else { $base + '/v1/chat/completions' })
        $body = [ordered]@{
            model       = $seat.model
            stream      = $false
            max_tokens  = $MaxTokens
            temperature = 0.2
            messages    = @(@{
                role    = 'user'
                content = @(
                    @{ type = 'text'; text = $Question },
                    @{ type = 'image_url'; image_url = @{ url = ('data:' + $mime + ';base64,' + $b64) } }
                )
            })
        }
    }

    $client = $null
    $visionSw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromSeconds(180)
        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, $url)
        $req.Content = [System.Net.Http.StringContent]::new((ConvertTo-Json -InputObject $body -Depth 10 -Compress), [System.Text.Encoding]::UTF8, 'application/json')
        $resp = $client.SendAsync($req).GetAwaiter().GetResult()
        $raw = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $code = [int]$resp.StatusCode
        try { $resp.Dispose() } catch { }

        $visionSw.Stop()
        if ($code -ge 400) {
            try { [void](Write-TokenUsage -Model $seat.model -Provider $seat.engine -Source 'vision' -PromptChars $Question.Length -DurationMs $visionSw.ElapsedMilliseconds -Ok $false) } catch { }
            return (& $fail ($seat.model + ' could not read the image (HTTP ' + $code + '): ' + (Clip-Text $raw 300)))
        }
        $o = $null
        try { $o = $raw | ConvertFrom-Json } catch { }
        $text = ''
        if ($o) {
            if ($o.message -and $o.message.content) { $text = [string]$o.message.content }
            elseif ($o.choices -and $o.choices.Count -gt 0) { $text = [string]$o.choices[0].message.content }
        }
        $vu = Get-ModelUsageFields $o
        try {
            [void](Write-TokenUsage -Model $seat.model -Provider $seat.engine -Source 'vision' `
                -PromptTokens $vu.prompt_tokens -CompletionTokens $vu.completion_tokens -CachedTokens $vu.cached_tokens `
                -PromptChars $Question.Length -CompletionChars $text.Length `
                -DurationMs $visionSw.ElapsedMilliseconds -Ok ([bool]$text.Trim()))
        } catch { }
        $text = (($text -replace '\s+', ' ').Trim())
        if (-not $text) { return (& $fail ($seat.model + ' returned nothing for that image')) }
        return [pscustomobject]@{ ok = $true; text = $text; model = $seat.model; error = '' }
    } catch {
        return (& $fail $_.Exception.Message)
    } finally {
        if ($client) { try { $client.Dispose() } catch { } }
    }
}
