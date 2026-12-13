# agent\67-research.ps1
#
# Looking things up, and looking at things.
#
#   web_search  - a search engine, results as titles/URLs/snippets. Without this
#                 an agent cannot "research": web_fetch only opens a URL you
#                 already know.
#   screenshot  - render a page (or a local file) with headless Edge/Chrome and
#                 save a PNG. That is "see the site" for a vision model, and for
#                 the operator when a layout is wrong.
#
# Both are deliberately simple: no API keys, no accounts, no services to install.

# When Brave answers HTTP 429, every run backs off for five minutes. The state
# lives in jobs\search-state.json because each job runspace has its own copy of
# this module: an in-memory flag would let run N+1 walk into the same 429.
function Get-BraveBlockedUntil {
    $path = Join-Path (Join-Path $script:AppRoot 'jobs') 'search-state.json'
    try {
        if (Test-Path -LiteralPath $path) {
            $o = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            if ($o -and $null -ne $o.braveBlockedUntil) { return [double]$o.braveBlockedUntil }
        }
    } catch { }
    return 0
}

function Set-BraveBlockedUntil {
    param([double]$Until)
    $path = Join-Path (Join-Path $script:AppRoot 'jobs') 'search-state.json'
    try {
        [pscustomobject]@{ braveBlockedUntil = $Until; at = (Now-Unix) } |
            ConvertTo-Json -Compress | Set-Content -LiteralPath $path -Encoding utf8 -ErrorAction Stop
    } catch { }
}

function Get-SearchPage {
    # One HTML page from a search engine, decompressed, with a reason when it
    # does not arrive. Automatic decompression is not optional: a gzipped body
    # arrives as binary, every regex finds nothing, and that looks exactly like
    # "the results page changed shape".
    param([string]$Url, [int]$TimeoutSec = 20)

    try {
        $handler = [System.Net.Http.HttpClientHandler]::new()
        $handler.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
        $client = [System.Net.Http.HttpClient]::new($handler)
        $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSec)
        try { $client.DefaultRequestHeaders.UserAgent.ParseAdd('Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120 Safari/537.36') } catch { }
        try { $client.DefaultRequestHeaders.Add('Accept-Language', 'en-GB,en;q=0.9') } catch { }
        $resp = $client.GetAsync($Url).GetAwaiter().GetResult()
        $html = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $code = [int]$resp.StatusCode
        try { $resp.Dispose() } catch { }
        try { $client.Dispose() } catch { }
        if ($code -ge 400) {
            return [pscustomobject]@{ ok = $false; html = ''; reason = "HTTP $code from the search engine" }
        }
        if (-not $html) {
            return [pscustomobject]@{ ok = $false; html = ''; reason = 'the search engine returned an empty page' }
        }
        return [pscustomobject]@{ ok = $true; html = $html; reason = '' }
    } catch {
        return [pscustomobject]@{ ok = $false; html = ''; reason = ('could not reach the search engine: ' + $_.Exception.Message) }
    }
}

function Resolve-SearchUrl {
    # Bing wraps results in /ck/a?...&u=a1<base64url> - unwrap it so the model
    # gets a URL it can open with web_fetch. If it cannot be unwrapped, return
    # the redirect itself: web_fetch follows it, which is better than dropping
    # the result.
    param([string]$Href)

    if (-not $Href) { return '' }
    $h = [System.Net.WebUtility]::HtmlDecode($Href)
    # DuckDuckGo wraps results in //duckduckgo.com/l/?uddg=<encoded>
    if ($h -match '[?&]uddg=([^&]+)') { return [System.Uri]::UnescapeDataString($Matches[1]) }
    if ($h.StartsWith('//')) { return 'https:' + $h }
    if ($h -match '[?&]u=a1([^&]+)') {
        $b64 = $Matches[1].Replace('-', '+').Replace('_', '/')
        while ($b64.Length % 4) { $b64 += '=' }
        try {
            $url = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64))
            if ($url -match '^https?://') { return $url }
        } catch { }
    }
    if ($h -match '^https?://') { return $h }
    return ''
}

function ConvertTo-SearchText {
    param([string]$Html)

    $text = [regex]::Replace($Html, '(?is)<(script|style)[^>]*>.*?</\1>', ' ')
    $text = [System.Net.WebUtility]::HtmlDecode([regex]::Replace($text, '(?s)<[^>]+>', ' '))
    $text = [regex]::Replace($text, '[ \t\u00a0]+', ' ')
    return $text.Trim()
}

function Search-Brave {
    # Brave's HTML. Preferred because it answers the query: Bing's page without
    # cookies sometimes returns a generic page of unrelated links, which is worse
    # than no results at all (one run was handed porn links for a beer question).
    # Markup: each result is <div class="title">TITLE</div> ... <div class="content">
    # SNIPPET</div> ... <a href="URL">, so splitting on the title div is enough.
    param([string]$Query, [int]$Limit)

    $page = Get-SearchPage ('https://search.brave.com/search?q=' + [uri]::EscapeDataString($Query))
    if (-not $page.ok) {
        # 429 means "too many searches from this machine": stop asking for a few
        # minutes rather than spending every run on a rejection.
        if ($page.reason -match '429') { Set-BraveBlockedUntil ((Now-Unix) + 300) }
        return [pscustomobject]@{ ok = $false; rows = @(); reason = $page.reason }
    }

    $rows = @()
    $seen = @{}
    $parts = [regex]::Split($page.html, '(?s)<div class="title[^"]*">')
    for ($i = 1; $i -lt $parts.Count -and $rows.Count -lt $Limit; $i++) {
        $chunk = $parts[$i]
        if ($chunk.Length -gt 6000) { $chunk = $chunk.Substring(0, 6000) }

        $title = ConvertTo-SearchText (($chunk -split '</div>', 2)[0])
        if (-not $title) { continue }

        $href = ''
        $m = [regex]::Match($chunk, 'href="(https?://[^"]+)"')
        if ($m.Success) { $href = [System.Net.WebUtility]::HtmlDecode($m.Groups[1].Value) }
        if (-not $href) { continue }
        if ($href -match '(?i)imgs\.search\.brave|^https?://(www\.)?brave\.com/') { continue }
        if ($seen.ContainsKey($href)) { continue }
        $seen[$href] = $true

        $snippet = ''
        $ms = [regex]::Match($chunk, '(?s)<div class="content[^"]*">(.*?)</div>')
        if ($ms.Success) { $snippet = ConvertTo-SearchText $ms.Groups[1].Value }
        if ($snippet.Length -gt 160) { $snippet = $snippet.Substring(0, 160) + '...' }

        $rows += [pscustomobject]@{ title = $title; url = $href; snippet = $snippet }
    }

    return [pscustomobject]@{ ok = $true; rows = $rows; reason = $(if ($rows.Count) { '' } else { 'no results parsed' }) }
}

function Search-Bing {
    # Bing's HTML page: the fallback. It needs the /ck/a unwrapping and its
    # relevance is erratic, but it still answers when Brave rate-limits us.
    param([string]$Query, [int]$Limit)

    $page = Get-SearchPage ('https://www.bing.com/search?q=' + [uri]::EscapeDataString($Query) + '&count=' + $Limit)
    if (-not $page.ok) { return [pscustomobject]@{ ok = $false; rows = @(); reason = $page.reason } }

    $html = $page.html
    $rows = @()
    # Split on the result marker rather than regex-matching <li>...</li>: Bing
    # nests lists inside a result, so a non-greedy </li> truncates the block
    # before the title and every result looks empty.
    $parts = [regex]::Split($html, '<li class="b_algo"')
    for ($i = 1; $i -lt $parts.Count -and $rows.Count -lt $Limit; $i++) {
        $chunk = $parts[$i]
        if ($chunk.Length -gt 20000) { $chunk = $chunk.Substring(0, 20000) }

        $title = ''
        $href = ''
        $m = [regex]::Match($chunk, '(?is)<h2[^>]*>.*?<a[^>]*href="([^"]+)"[^>]*>(.*?)</a>')
        if ($m.Success) {
            $href = Resolve-SearchUrl $m.Groups[1].Value
            $title = ConvertTo-SearchText $m.Groups[2].Value
        }
        if (-not $href) {
            $m2 = [regex]::Match($chunk, '(?is)<a[^>]*href="(https?://[^"]+)"')
            if ($m2.Success) { $href = Resolve-SearchUrl $m2.Groups[1].Value }
        }
        if (-not $href) { continue }

        $snippet = ''
        $ms = [regex]::Match($chunk, '(?is)<p[^>]*>(.*?)</p>')
        if ($ms.Success) { $snippet = ConvertTo-SearchText $ms.Groups[1].Value }
        if (-not $snippet) {
            $ms2 = [regex]::Match($chunk, '(?is)<div class="b_caption".*?>(.*?)</div>')
            if ($ms2.Success) { $snippet = ConvertTo-SearchText $ms2.Groups[1].Value }
        }
        if ($snippet.Length -gt 160) { $snippet = $snippet.Substring(0, 160) + '...' }

        $rows += [pscustomobject]@{ title = $title; url = $href; snippet = $snippet }
    }

    return [pscustomobject]@{ ok = $true; rows = $rows; reason = $(if ($rows.Count) { '' } else { 'no results parsed' }) }
}

function Get-SearchTermHits {
    # How many of the query's own words a result actually contains. Used twice:
    # to refuse a set that has nothing to do with the query, and to put the rows
    # that do mention it first - Bing's own order had Wikipedia's Beer article
    # above every page about beer labels.
    param($Row, $Terms)

    $hay = ('' + $Row.title + ' ' + $Row.snippet + ' ' + $Row.url).ToLowerInvariant()
    $n = 0
    foreach ($t in (To-Array $Terms)) {
        if ($t -and $hay.Contains([string]$t)) { $n++ }
    }
    return $n
}

function Get-SearchTerms {
    param([string]$Query)
    $terms = @()
    foreach ($t in ($Query -split '\s+')) {
        $w = $t.Trim().ToLowerInvariant()
        if ($w.Length -ge 3 -and $w -notin @('for', 'the', 'and', 'with', 'how')) { $terms += $w }
    }
    return ,$terms
}

function Test-SearchRelevance {
    # Bing sometimes answers a query with a page of unrelated links (no cookies,
    # bot heuristics). A set where none of the query's words appear anywhere is
    # not a result set - say so, rather than handing the model property listings
    # for a beer question.
    param($Rows, [string]$Query)

    $terms = Get-SearchTerms $Query
    if ($terms.Count -eq 0) { return $true }

    $rows = To-Array $Rows
    if (-not $rows.Count) { return $false }

    # One shared word is not relevance: "craft beer label design" matched a page
    # about Craft, the note-taking app, and "beer" alone matched Wikipedia's Beer
    # article. Require two of the query's words in the same result - one such
    # result is enough to make the set worth showing, and Sort-SearchRows puts it
    # first. A set with none is refused.
    $need = [Math]::Min(2, $terms.Count)
    $hits = 0
    foreach ($r in $rows) {
        if ((Get-SearchTermHits $r $terms) -ge $need) { $hits++ }
    }
    return ($hits -ge 1)
}

function Sort-SearchRows {
    # Best match first, engine order as the tie-break (Sort-Object is stable in
    # PowerShell 7). Only worth doing for the Bing fallback, whose ranking is
    # indifferent to the query; Brave's own order is already good.
    param($Rows, [string]$Query)

    $terms = Get-SearchTerms $Query
    if ($terms.Count -eq 0) { return ,(To-Array $Rows) }
    $scored = @()
    foreach ($r in (To-Array $Rows)) {
        $scored += [pscustomobject]@{ hit = (Get-SearchTermHits $r $terms); row = $r }
    }
    $sorted = @($scored | Sort-Object -Property hit -Descending | ForEach-Object { $_.row })
    return ,$sorted
}

function Search-DuckDuckGo {
    # The HTML endpoint is the keyless one. It wants a real browser User-Agent;
    # with a bare "Mozilla/5.0" it answers a challenge page instead of results.
    param([string]$Query, [int]$Limit)

    $page = Get-SearchPage ('https://html.duckduckgo.com/html/?q=' + [uri]::EscapeDataString($Query))
    if (-not $page.ok) { return [pscustomobject]@{ ok = $false; rows = @(); reason = $page.reason } }

    $rows = @()
    $seen = @{}
    foreach ($m in [regex]::Matches($page.html, '(?is)<a\s([^>]*)>(.*?)</a>')) {
        $attrs = $m.Groups[1].Value
        if ($attrs -notmatch 'result__a') { continue }
        $hm = [regex]::Match($attrs, '(?is)href\s*=\s*"([^"]+)"')
        if (-not $hm.Success) { continue }
        $url = Resolve-SearchUrl $hm.Groups[1].Value
        if (-not $url -or $url -notmatch '^https?://') { continue }
        if ($seen.ContainsKey($url)) { continue }
        $seen[$url] = $true
        $title = ConvertTo-SearchText $m.Groups[2].Value
        if (-not $title) { continue }
        $rows += [pscustomobject]@{ title = $title; url = $url; snippet = '' }
        if ($rows.Count -ge $Limit) { break }
    }

    # Snippets come in the same order as the result anchors, so pair by index.
    $snips = @()
    foreach ($m in [regex]::Matches($page.html, '(?is)<a[^>]*class="[^"]*result__snippet[^"]*"[^>]*>(.*?)</a>')) {
        $snips += (ConvertTo-SearchText $m.Groups[1].Value)
    }
    for ($i = 0; $i -lt $rows.Count -and $i -lt $snips.Count; $i++) {
        $s = [string]$snips[$i]
        if ($s.Length -gt 160) { $s = $s.Substring(0, 160) + '...' }
        $rows[$i].snippet = $s
    }

    return [pscustomobject]@{ ok = $true; rows = $rows; reason = $(if ($rows.Count) { '' } else { 'no results parsed' }) }
}

function Get-SearchSetting {
    param($A, [string]$Key, [string]$Default = '')

    if ($env:BRAVE_API_KEY -and $Key -eq 'web.braveKey') { return [string]$env:BRAVE_API_KEY }
    try {
        $cfg = $A.Settings.Config
        if ($cfg -and $cfg.Contains($Key)) {
            $v = [string]$cfg[$Key]
            if ($v) { return $v }
        }
    } catch { }
    return $Default
}

function Search-BraveApi {
    # The official API, used only when a key is configured. It is the stable
    # path: no markup to break and no rate-limit-by-IP games. Free keys come
    # from api.search.brave.com; the setting lives in Settings > Web.
    param([string]$Query, [int]$Limit, [string]$Key)

    if (-not $Key) { return [pscustomobject]@{ ok = $false; rows = @(); reason = 'no API key set' } }
    try {
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromSeconds(15)
        $client.DefaultRequestHeaders.Add('X-Subscription-Token', $Key)
        $client.DefaultRequestHeaders.Add('Accept', 'application/json')
        $url = 'https://api.search.brave.com/res/v1/web/search?count=' + [math]::Min(20, $Limit) + '&q=' + [uri]::EscapeDataString($Query)
        $json = $client.GetStringAsync($url).GetAwaiter().GetResult()
        $client.Dispose()
        $o = $json | ConvertFrom-Json
        $rows = @()
        foreach ($r in @($o.web.results)) {
            if (-not $r.url) { continue }
            $snippet = [string]$r.description
            if ($snippet.Length -gt 160) { $snippet = $snippet.Substring(0, 160) + '...' }
            $rows += [pscustomobject]@{ title = [string]$r.title; url = [string]$r.url; snippet = (ConvertTo-SearchText $snippet) }
            if ($rows.Count -ge $Limit) { break }
        }
        return [pscustomobject]@{ ok = $true; rows = $rows; reason = $(if ($rows.Count) { '' } else { 'the API returned no results' }) }
    } catch {
        return [pscustomobject]@{ ok = $false; rows = @(); reason = ('API call failed: ' + $_.Exception.Message) }
    }
}

function Search-Wikipedia {
    # Last resort, and only for encyclopedic wording: the MediaWiki search API
    # needs no key and does not care that we are a program. It is not a general
    # web index, so it runs only when the real engines came back empty.
    param([string]$Query, [int]$Limit)

    try {
        $url = 'https://en.wikipedia.org/w/api.php?action=query&list=search&format=json&srlimit=' + [math]::Min(10, $Limit) + '&srsearch=' + [uri]::EscapeDataString($Query)
        $o = Invoke-RestMethod -Uri $url -TimeoutSec 15 -Headers @{ 'User-Agent' = 'poweragent/1.0 (search fallback)' }
        $rows = @()
        foreach ($r in @($o.query.search)) {
            $title = [string]$r.title
            $snippet = ConvertTo-SearchText ([string]$r.snippet)
            if ($snippet.Length -gt 160) { $snippet = $snippet.Substring(0, 160) + '...' }
            $rows += [pscustomobject]@{ title = ($title + ' - Wikipedia'); url = ('https://en.wikipedia.org/wiki/' + ([uri]::EscapeDataString($title) -replace '%20', '_')); snippet = $snippet }
            if ($rows.Count -ge $Limit) { break }
        }
        return [pscustomobject]@{ ok = $true; rows = $rows; reason = $(if ($rows.Count) { '' } else { 'no Wikipedia articles matched' }) }
    } catch {
        return [pscustomobject]@{ ok = $false; rows = @(); reason = ('Wikipedia search failed: ' + $_.Exception.Message) }
    }
}

function Invoke-WebSearch {
    # web_search {query, limit?} - two keyless engines, best first, and the reason
    # named when neither has anything. Six results is a menu to choose from; the
    # page itself is what web_fetch is for, so this output stays small.
    param($A, $ArgsObj)

    $q = [string]$ArgsObj.query
    if (-not $q.Trim()) { return 'query is required' }
    $limit = 6
    if ($ArgsObj.limit) { $limit = [Math]::Min(15, [Math]::Max(1, [int]$ArgsObj.limit)) }

    $tried = @()
    $rows = @()
    $used = ''

    # 1. The official API when a key is configured: the only path that cannot be
    # broken by a markup change or a bot challenge.
    $key = Get-SearchSetting $A 'web.braveKey' ''
    if ($key) {
        $api = Search-BraveApi $q $limit $key
        if ($api.ok -and $api.rows.Count) {
            $rows = $api.rows; $used = 'brave api'
        } else {
            $tried += ('brave api: ' + $api.reason)
        }
    }

    # 2. The keyless HTML engines, in order of how well they answer.
    if (-not $rows.Count) {
        $brave = [pscustomobject]@{ ok = $false; rows = @(); reason = 'cooling down after HTTP 429' }
        if ((Now-Unix) -ge (Get-BraveBlockedUntil)) { $brave = Search-Brave $q $limit }
        if ($brave.ok -and $brave.rows.Count -ge 2) {
            $rows = $brave.rows
            $used = 'brave'
        } else {
            $tried += ('brave: ' + $(if ($brave.ok) { 'no usable results (the page shape may have changed)' } else { $brave.reason }))
        }
    }

    if (-not $rows.Count) {
        $ddg = Search-DuckDuckGo $q $limit
        if ($ddg.ok -and $ddg.rows.Count -and (Test-SearchRelevance $ddg.rows $q)) {
            $rows = $ddg.rows
            $used = 'duckduckgo'
        } else {
            $tried += ('duckduckgo: ' + $(if (-not $ddg.ok) { $ddg.reason } elseif (-not $ddg.rows.Count) { 'no results parsed (usually a bot challenge)' } else { 'results did not match the query' }))
        }
    }

    if (-not $rows.Count) {
        $bing = Search-Bing $q $limit
        if ($bing.ok -and $bing.rows.Count -and (Test-SearchRelevance $bing.rows $q)) {
            $rows = Sort-SearchRows $bing.rows $q
            $used = 'bing'
        } else {
            $tried += ('bing: ' + $(if (-not $bing.ok) { $bing.reason } elseif (-not $bing.rows.Count) { 'no results parsed' } else { 'results did not match the query' }))
        }
    }

    # 3. Wikipedia, only when the web indexes gave nothing: it answers the
    # "what/who is X" question that the others happen to be failing today.
    if (-not $rows.Count) {
        $wiki = Search-Wikipedia $q $limit
        if ($wiki.ok -and $wiki.rows.Count) {
            $rows = $wiki.rows
            $used = 'wikipedia'
        } else {
            $tried += ('wikipedia: ' + $wiki.reason)
        }
    }

    if (-not $rows.Count) {
        return ("no results for '$q'. " + ($tried -join ' | ') +
                ". Try a different wording, or open a URL you already know with web_fetch.")
    }

    $lines = @("search: $q  [$used]")
    $n = 0
    foreach ($r in $rows) {
        $n++
        $lines += ("{0}. {1}`n   {2}" -f $n, $r.title, $r.url)
        if ($r.snippet) { $lines += ('   ' + $r.snippet) }
    }
    $lines += ''
    $lines += 'read one with web_fetch {url}'
    return (Clip-Text ($lines -join "`n") 3000)
}

function Invoke-LookAt {
    # look_at {path, question?} - hand an image to the model doing this run.
    # screenshot makes the picture; this is how the agent actually looks at it.
    # Ollama takes base64 in `images`; the OpenAI shape takes a data: URI part.
    # It is the job's own model, so a text-only model will refuse - that is
    # reported, not guessed at.
    param($A, $Job, $ArgsObj)

    $raw = [string]$ArgsObj.path
    if (-not $raw) { return 'path is required (a PNG or JPG the run can reach)' }
    if (-not $Job) { return 'no job context: look_at needs a run' }

    $baseDir = ''
    if ($Job.workDir) { $baseDir = [string]$Job.workDir }
    $full = ''
    try { $full = Resolve-AgentPath $A $raw -FallbackToRoot -Base $baseDir } catch { return ('cannot use that path: ' + $_.Exception.Message) }
    if (-not (Test-Path -LiteralPath $full)) { return "no such file: $raw" }

    $item = Get-Item -LiteralPath $full
    if ($item.PSIsContainer) { return "$raw is a folder, not an image" }
    $ext = $item.Extension.ToLowerInvariant()
    if ($ext -notin @('.png', '.jpg', '.jpeg', '.webp', '.gif', '.bmp')) {
        return ("$raw is not an image this can send (" + $ext + "). Use screenshot to make a PNG first.")
    }
    if ($item.Length -gt 8MB) {
        return ('that image is too big to send (' + [math]::Round($item.Length / 1MB, 1) + ' MB; 8 MB is the limit)')
    }

    $question = [string]$ArgsObj.question
    if (-not $question.Trim()) {
        $question = 'Describe what this image shows, and point out anything that looks wrong, broken or unfinished.'
    }

    $b64 = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($full))
    $mime = 'image/png'
    switch ($ext) {
        '.jpg'  { $mime = 'image/jpeg' }
        '.jpeg' { $mime = 'image/jpeg' }
        '.webp' { $mime = 'image/webp' }
        '.gif'  { $mime = 'image/gif' }
        '.bmp'  { $mime = 'image/bmp' }
    }

    $engine = [string]$Job.engine
    $model = [string]$Job.model
    $host_ = [string]$Job.host
    $kind = 'openai'
    $routed = $null
    # A text-only model refuses an image or guesses at it, so Settings > Models by task
    # can name the model that looks at pictures. Unset, this is the old behaviour: the
    # run's own model, and a refusal is reported rather than hidden.
    try { $routed = Get-TaskModel -A $A -Task 'vision' -FallbackModel $model -FallbackEngine $engine -FallbackHost $host_ } catch { }
    if ($routed -and $routed.source -eq 'setting' -and $routed.model) {
        $engine = [string]$routed.engine
        $model = [string]$routed.model
        $host_ = [string]$routed.host
        $kind = [string]$routed.kind
    }
    try {
        if ($engine -and $A.Settings -and $A.Settings.Engines -and $A.Settings.Engines.ContainsKey($engine)) {
            $host_ = [string]$A.Settings.Engines[$engine].host
            $kind = [string]$A.Settings.Engines[$engine].kind
        }
    } catch { }
    if (-not $host_) { return "no host for engine '$engine'" }

    $base = $host_.TrimEnd('/')
    if ($kind -eq 'ollama' -and $base -notmatch '/v1$') {
        $url = $base + '/api/chat'
        $body = [ordered]@{
            model    = $model
            messages = @(@{ role = 'user'; content = $question; images = @($b64) })
            stream   = $false
            think    = $false
            options  = @{ temperature = 0.2; num_predict = 700 }
        }
    } else {
        $url = $(if ($base -match '/v1$') { $base + '/chat/completions' } else { $base + '/v1/chat/completions' })
        $body = [ordered]@{
            model    = $model
            stream   = $false
            max_tokens = 700
            temperature = 0.2
            messages = @(@{
                role    = 'user'
                content = @(
                    @{ type = 'text'; text = $question },
                    @{ type = 'image_url'; image_url = @{ url = ('data:' + $mime + ';base64,' + $b64) } }
                )
            })
        }
    }

    $client = $null
    $lookSw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromSeconds(180)
        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, $url)
        $req.Content = [System.Net.Http.StringContent]::new((ConvertTo-Json -InputObject $body -Depth 10 -Compress), [System.Text.Encoding]::UTF8, 'application/json')
        $resp = $client.SendAsync($req).GetAwaiter().GetResult()
        $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $code = [int]$resp.StatusCode
        try { $resp.Dispose() } catch { }

        $lookSw.Stop()
        if ($code -ge 400) {
            Write-JobTokenUsage -A $A -Job $Job -Model $model -Provider $engine -Source 'vision' `
                -PromptChars $question.Length -DurationMs $lookSw.ElapsedMilliseconds -Ok $false
            return ("$model could not read the image (HTTP $code): " + (Clip-Text $text 300) +
                    ". If it says the model has no vision, pick a vision model for the run.")
        }

        $o = $null
        try { $o = $text | ConvertFrom-Json } catch { }
        $answer = ''
        if ($o) {
            if ($o.message -and $o.message.content) { $answer = [string]$o.message.content }
            elseif ($o.choices -and $o.choices.Count -gt 0) { $answer = [string]$o.choices[0].message.content }
        }
        $lu = Get-ModelUsageFields $o
        Write-JobTokenUsage -A $A -Job $Job -Model $model -Provider $engine -Source 'vision' `
            -PromptTokens $lu.prompt_tokens -CompletionTokens $lu.completion_tokens -CachedTokens $lu.cached_tokens `
            -PromptChars $question.Length -CompletionChars $answer.Length `
            -DurationMs $lookSw.ElapsedMilliseconds -Ok ([bool]$answer.Trim())
        if (-not $answer.Trim()) { return "$model returned nothing for that image" }

        $rel = $raw
        try { $rel = Get-AgentRelPath $A $full } catch { }
        return ("what $model sees in $rel`n`n" + (Clip-Text $answer 4000))
    } catch {
        return ('looking at the image failed: ' + $_.Exception.Message)
    } finally {
        if ($client) { try { $client.Dispose() } catch { } }
    }
}

function Invoke-Screenshot {
    # screenshot {url | path, width?, height?} - headless Edge or Chrome writes a
    # PNG into the run's folder. A vision model can then be given the file; the
    # operator can open it.
    param($A, $Job, $ArgsObj)

    $target = [string]$ArgsObj.url
    if (-not $target) { $target = [string]$ArgsObj.path }
    if (-not $target) { return 'url (http/https) or path is required' }

    $isUrl = $target -match '^https?://'
    if (-not $isUrl) {
        try {
            $baseDir = $(if ($Job -and $Job.workDir) { [string]$Job.workDir } else { '' })
            $target = 'file:///' + ((Resolve-AgentPath $A $target -FallbackToRoot -Base $baseDir) -replace '\\', '/')
        } catch { return ('cannot use that path: ' + $_.Exception.Message) }
    }

    # V2: a browser on PATH first (Chromium in the container), Windows paths after.
    $edge = @('chromium', 'chromium-browser', 'google-chrome', 'msedge') |
        ForEach-Object { Get-Command $_ -ErrorAction SilentlyContinue } |
        ForEach-Object { $_.Source } |
        Select-Object -First 1
    if (-not $edge) {
        $edge = @(
            'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe',
            'C:\Program Files\Microsoft\Edge\Application\msedge.exe',
            'C:\Program Files\Google\Chrome\Application\chrome.exe',
            'C:\Program Files (x86)\Google\Chrome\Application\chrome.exe'
        ) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    }
    if (-not $edge) { return 'no headless browser found (Edge or Chrome) to take a screenshot with' }

    $w = 1280; $h = 800
    if ($ArgsObj.width) { $w = [Math]::Min(2400, [Math]::Max(320, [int]$ArgsObj.width)) }
    if ($ArgsObj.height) { $h = [Math]::Min(2000, [Math]::Max(240, [int]$ArgsObj.height)) }

    $dir = $(if ($Job -and $Job.workDir) { [string]$Job.workDir } else { $A.Workspace })
    $name = 'shot-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.png'
    $out = Join-Path $dir $name
    $profile = Join-Path $env:TEMP ('pa-shot-' + [guid]::NewGuid().ToString('N'))

    $shotArgs = @(
        '--headless=new', '--disable-gpu', '--hide-scrollbars',
        "--user-data-dir=$profile",
        "--window-size=$w,$h",
        "--screenshot=$out",
        $target
    )
    try {
        $p = Start-Process -FilePath $edge -ArgumentList $shotArgs -PassThru -WindowStyle Hidden
        if (-not $p.WaitForExit(45000)) { try { $p.Kill() } catch { } }
    } catch {
        return ('screenshot failed: ' + $_.Exception.Message)
    } finally {
        Remove-Item $profile -Recurse -Force -ErrorAction SilentlyContinue
    }

    if (-not (Test-Path -LiteralPath $out)) { return 'the browser produced no image (page may have failed to load)' }
    $kb = [math]::Round((Get-Item -LiteralPath $out).Length / 1KB, 1)
    $rel = $name
    try { $rel = Get-AgentRelPath $A $out } catch { }
    return "screenshot saved: $rel ($kb KB). Attach it to a vision model, or open it to check the layout."
}
