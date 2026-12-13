# core\70-proxy.ps1
#
# SSE stream and the transparent /api and /v1 proxy.
#
# Dot-sourced into poweragent.psm1 - same scope, same $script: variables.
# Do not Import-Module this file; it has no exports of its own.

# --------------------------------------------------------------------------
# HTTP responses
# --------------------------------------------------------------------------

function Send-Sse {
    param($Stream, $Object)
    $json = ConvertTo-Json -InputObject $Object -Depth 12 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes("data: $json`n`n")
    $Stream.Write($bytes, 0, $bytes.Length)
    $Stream.Flush()
}

function Get-UiNotices {
    # Notices newer than $Since, oldest first. The stream keeps the cursor, so
    # each open page sees a notice exactly once instead of every 600 ms.
    param([double]$Since = 0)

    try {
        $path = Join-Path $script:AppRoot 'jobs\notices.json'
        if (-not (Test-Path -LiteralPath $path)) { return @() }
        $list = @(Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json)
        return @($list | Where-Object { $_.id -and ([double]$_.id -gt $Since) } | Sort-Object { [double]$_.id })
    } catch { return @() }
}

function Get-AgentStateSignature {
    # A cheap fingerprint of the run list: count plus each run's id/status/step.
    # Used to decide whether a tick needs to carry the whole agent block.
    param($State)

    try {
        if (-not $State -or -not $State.agent) { return '' }
        $jobs = @($State.agent.jobs)
        $parts = @()
        foreach ($j in $jobs) { $parts += ([string]$j.id + '=' + [string]$j.status + '/' + [string]$j.step) }
        return ([string]$jobs.Count + ':' + ($parts -join ','))
    } catch {
        return ''
    }
}

function Get-EngineStateSignature {
    # The engine block was the largest constant in every tick - ten kilobytes of
    # model lists that change when a settings page is saved, not when a token is
    # generated. Fingerprint the parts that matter and omit the block otherwise.
    param($State)

    try {
        if (-not $State) { return '' }
        $parts = @()
        $engines = $State.engines
        if ($engines) {
            foreach ($name in @($engines.PSObject.Properties.Name)) {
                $en = $engines.$name
                if ($null -eq $en) { continue }
                $parts += ('{0}={1}/{2}/{3}/{4}/{5}' -f $name, [string]$en.host, [string]$en.ok,
                    [string]$en.error, @($en.models).Count, @($en.installed).Count)
            }
        }
        $parts += ('models=' + (@($State.models | ForEach-Object { [string]$_.name }) -join ','))
        # The active engine decides which model list the pickers show. Switching it
        # must reach the page even though no host changed.
        $parts += ('backend=' + [string]$State.backend)
        return ($parts -join '|')
    } catch {
        return ''
    }
}

function Invoke-EventStream {
    param($Ctx, $S)

    try {
        $Ctx.Response.StatusCode = 200
        $Ctx.Response.ContentType = 'text/event-stream; charset=utf-8'
        $Ctx.Response.SendChunked = $true
        $Ctx.Response.KeepAlive = $false
        if (-not $Ctx.Response.Headers['Cache-Control']) {
            $Ctx.Response.Headers.Add('Cache-Control', 'no-cache, no-transform')
        }
        $out = $Ctx.Response.OutputStream

        $payload = Get-InitPayload $S
        $lastS = 0
        if (@($payload.history).Count -gt 0) { $lastS = @($payload.history)[-1].i }
        $lastE = 0
        if (@($payload.events).Count -gt 0) { $lastE = @($payload.events)[-1].i }
        $lastR = 0
        if (@($payload.requests).Count -gt 0) { $lastR = @($payload.requests)[-1].i }
        Send-Sse $out $payload

        # The agent block carries a summary per run. With a hundred runs that is
        # most of every tick, and it only changes when a run moves - so send it on
        # change and let the page keep the last one (it does).
        $lastAgentSig = Get-AgentStateSignature $payload.state
        $lastEngSig = Get-EngineStateSignature $payload.state

        # Notices are rare and tiny, and they are the one thing that has to reach
        # the page between ticks. Start from the newest existing id so opening the
        # dashboard does not replay yesterday's notifications.
        $lastN = 0
        try {
            $existingNotices = @(Get-UiNotices 0)
            if ($existingNotices.Count) { $lastN = [double]($existingNotices[$existingNotices.Count - 1].id) }
        } catch { }

        while ($true) {
            Start-Sleep -Milliseconds 800
            $state = Get-MonitorState $S
            $sig = Get-AgentStateSignature $state
            if ($sig -eq $lastAgentSig) {
                try { $state.agent = $null } catch { }
            } else {
                $lastAgentSig = $sig
            }
            $engSig = Get-EngineStateSignature $state
            if ($engSig -eq $lastEngSig) {
                # Two thirds of every frame was this block. The page keeps the
                # last one it saw, and reloads the whole state on a settings save.
                try { $state.engines = $null } catch { }
                try { $state.models = $null } catch { }
            } else {
                $lastEngSig = $engSig
            }
            $notices = @()
            try {
                $notices = @(Get-UiNotices $lastN)
                if ($notices.Count -gt 0) { $lastN = [double]($notices[$notices.Count - 1].id) }
            } catch { }
            $delta = Get-StateDelta $S $lastS $lastE $lastR
            if (@($delta.samples).Count -gt 0) { $lastS = @($delta.samples)[-1].i }
            if (@($delta.events).Count -gt 0) { $lastE = @($delta.events)[-1].i }
            if (@($delta.requests).Count -gt 0) { $lastR = @($delta.requests)[-1].i }
            Send-Sse $out ([pscustomobject]@{
                kind     = 'tick'
                state    = $state
                samples  = @($delta.samples)
                events   = @($delta.events)
                requests = @($delta.requests)
                notices  = @($notices)
            })
        }
    } catch {
        # A stream that opens 200 and sends nothing looks like "server not
        # reachable" in the page, with no clue why. Record it.
        try {
            [System.IO.File]::AppendAllText('/tmp/stream-errors.log',
                ((Get-Date).ToString('s') + '  ' + $_.Exception.Message + "`n" +
                 [string]$_.ScriptStackTrace + "`n"))
        } catch { }
        return
    } finally {
        try { $Ctx.Response.Close() } catch { }
    }
}

# --------------------------------------------------------------------------
# transparent proxy: /api/* and /v1/* -> the real ollama server
# --------------------------------------------------------------------------

function Invoke-Proxy {
    param($Ctx, $S)

    $method = $Ctx.Request.HttpMethod
    # OpenAI-compatible engines have no native /api/chat: translate the dashboard's
    # native call onto the OpenAI path so the prompt bar works against them too.
    $engine = Get-ActiveEngine $S
    $targetPath = $Ctx.Request.RawUrl
    if ([string]$engine.kind -eq 'openai' -and $Ctx.Request.Url.AbsolutePath -eq '/api/chat') {
        $q = $Ctx.Request.Url.Query
        # The stored base usually already ends in /v1 (https://api.openai.com/v1),
        # so do not add it twice.
        $suffix = if ([string]$engine.host -match '/v1$') { '/chat/completions' } else { '/v1/chat/completions' }
        $targetPath = $suffix + $(if ($q) { $q } else { '' })
    }
    $target = $engine.host + $targetPath

    $body = $null
    if ($Ctx.Request.HasEntityBody) {
        try {
            $ms = New-Object System.IO.MemoryStream
            $Ctx.Request.InputStream.CopyTo($ms)
            $body = $ms.ToArray()
            $ms.Dispose()
        } catch { $body = $null }
    }

    $exch = $null
    if ($method -eq 'POST' -and $body -and $body.Length -gt 0) {
        $parsed = $null
        try {
            $parsed = [System.Text.Encoding]::UTF8.GetString($body) | ConvertFrom-Json
        } catch { $parsed = $null }
        if ($parsed) {
            $exch = Start-Exchange $S $Ctx.Request.Url.AbsolutePath $parsed
            if ($exch) { try { $exch['provider'] = [string]$S.Backend } catch { } }
        }
    }

    $req = [System.Net.HttpWebRequest]::Create($target)
    $req.Method = $method
    $req.Proxy = $null
    $req.KeepAlive = $false
    $req.Timeout = 3600000
    $req.ReadWriteTimeout = 3600000

    $skip = @('host', 'connection', 'content-length', 'accept-encoding', 'keep-alive', 'transfer-encoding', 'expect')
    foreach ($key in $Ctx.Request.Headers.AllKeys) {
        $lk = $key.ToLowerInvariant()
        if ($skip -contains $lk) { continue }
        $v = $Ctx.Request.Headers[$key]
        try {
            switch ($lk) {
                'content-type' { $req.ContentType = $v }
                'accept'       { $req.Accept = $v }
                'user-agent'   { $req.UserAgent = $v }
                'referer'      { $req.Referer = $v }
                default        { $req.Headers[$key] = $v }
            }
        } catch { }
    }
    try { $req.Headers['Accept-Encoding'] = 'identity' } catch { }

    # A remote provider needs its own credential on every proxied call. The
    # browser never sees it and never sends it.
    if ($engine.apiKey) {
        try { $req.Headers['Authorization'] = 'Bearer ' + [string]$engine.apiKey } catch { }
    }

    if ($body -and $body.Length -gt 0) {
        try {
            $req.ContentLength = $body.Length
            $rs = $req.GetRequestStream()
            $rs.Write($body, 0, $body.Length)
            $rs.Close()
        } catch {
            if ($exch) { Complete-Exchange $S $exch ("proxy error: " + $_.Exception.Message) }
            Send-JsonResponse $Ctx ([pscustomobject]@{ error = "cannot reach ollama at $($S.OllamaHost): $($_.Exception.Message)" }) 502
            return
        }
    }

    $resp = $null
    try {
        $resp = $req.GetResponse()
    } catch [System.Net.WebException] {
        if ($_.Exception.Response) {
            $resp = $_.Exception.Response
        } else {
            if ($exch) { Complete-Exchange $S $exch ("proxy error: " + $_.Exception.Message) }
            Send-JsonResponse $Ctx ([pscustomobject]@{
                error = "ollama unreachable at $($S.OllamaHost): $($_.Exception.Message)"
            }) 502
            return
        }
    }

    try {
        $Ctx.Response.StatusCode = [int]$resp.StatusCode
        $Ctx.Response.SendChunked = $true
        $Ctx.Response.KeepAlive = $false
        $ctype = $resp.ContentType
        if ($ctype) { $Ctx.Response.ContentType = $ctype }

        foreach ($key in $resp.Headers.AllKeys) {
            $lk = $key.ToLowerInvariant()
            if ($lk -in @('transfer-encoding', 'connection', 'content-length', 'keep-alive', 'content-type')) { continue }
            try { $Ctx.Response.Headers.Add($key, $resp.Headers[$key]) } catch { }
        }

        $out = $Ctx.Response.OutputStream
        $in = $resp.GetResponseStream()
        $parser = $null
        if ($exch) { $parser = New-StreamParser $S $exch $ctype }

        $buf = New-Object byte[] 4096
        while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
            $out.Write($buf, 0, $n)
            $out.Flush()
            if ($parser) { Add-StreamBytes $parser $buf $n }
        }
        if ($parser) { Flush-StreamParser $parser }
    } catch {
        if ($exch) { Complete-Exchange $S $exch ("stream error: " + $_.Exception.Message) }
    } finally {
        try { $resp.Close() } catch { }
        if ($exch) { Complete-Exchange $S $exch }
        try { $Ctx.Response.Close() } catch { }
    }
}

