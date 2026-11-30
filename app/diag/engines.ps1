# diag-engines.ps1 - which keyless search engine actually answers the query.
# Bing's HTML page is not a search: without cookies it sometimes returns an
# unrelated generic page, which is worse than no results at all.
$q = 'homebrew beer label design'
$ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120 Safari/537.36'

$targets = @(
    @{ name = 'mojeek';   url = 'https://www.mojeek.com/search?q=' + [uri]::EscapeDataString($q) },
    @{ name = 'marginalia'; url = 'https://search.marginalia.nu/search?query=' + [uri]::EscapeDataString($q) },
    @{ name = 'ddg-html'; url = 'https://html.duckduckgo.com/html/?q=' + [uri]::EscapeDataString($q) },
    @{ name = 'ecosia';   url = 'https://www.ecosia.org/search?q=' + [uri]::EscapeDataString($q) },
    @{ name = 'searx-be'; url = 'https://searx.be/search?q=' + [uri]::EscapeDataString($q) },
    @{ name = 'brave';    url = 'https://search.brave.com/search?q=' + [uri]::EscapeDataString($q) }
)

foreach ($t in $targets) {
    try {
        $r = Invoke-WebRequest $t.url -UseBasicParsing -TimeoutSec 20 -UserAgent $ua
        $html = [string]$r.Content
        # crude: how many distinct external links, and do the words appear?
        $links = [regex]::Matches($html, 'href="(https?://[^"]+)"') | ForEach-Object { $_.Groups[1].Value } |
            Where-Object { $_ -notmatch '(google|bing|mojeek|duckduckgo|ecosia|brave|searx|w3\.org|schema\.org)' } |
            Select-Object -Unique
        $hit = ($html -match '(?i)label')
        "$($t.name): $($r.StatusCode) $($html.Length) bytes, $($links.Count) external links, mentions 'label'=$hit"
        ($links | Select-Object -First 3) | ForEach-Object { "    $_" }
    } catch {
        "$($t.name): FAILED - " + $_.Exception.Message
    }
}
