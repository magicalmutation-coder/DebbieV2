# diag-events.ps1 - how long until the first tick, and how big the payloads are.
$base = 'http://127.0.0.1:7796'
$handler = [System.Net.Http.HttpClientHandler]::new()
$client = [System.Net.Http.HttpClient]::new($handler)
$client.Timeout = [TimeSpan]::FromSeconds(30)

$sw = [System.Diagnostics.Stopwatch]::StartNew()
$req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, "$base/events")
$resp = $client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
$stream = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()

$buf = New-Object byte[] 8192
$text = ''
$firstInit = 0
$firstTick = 0
$tickAt = 0
while ($sw.Elapsed.TotalSeconds -lt 20) {
    $cts = [System.Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(6))
    try { $n = $stream.ReadAsync($buf, 0, $buf.Length, $cts.Token).GetAwaiter().GetResult() }
    catch { break }
    finally { try { $cts.Dispose() } catch { } }
    if ($n -le 0) { break }
    $text += [System.Text.Encoding]::UTF8.GetString($buf, 0, $n)
    if (-not $firstInit -and $text.Contains('"kind":"init"')) { $firstInit = [Math]::Round($sw.Elapsed.TotalSeconds, 2) }
    if (-not $firstTick -and $text.Contains('"kind":"tick"')) { $firstTick = [Math]::Round($sw.Elapsed.TotalSeconds, 2); $tickAt = $text.Length }
    if ($firstTick -and $text.Length -gt $tickAt + 20000) { break }
}
$sw.Stop()
"init at: $firstInit s   tick at: $firstTick s   bytes: $($text.Length)   total: $([Math]::Round($sw.Elapsed.TotalSeconds,1)) s"
$i = $text.IndexOf('"kind":"tick"')
if ($i -gt 0) { "tick message starts at byte $i, and the next tick is " + ($text.IndexOf('"kind":"tick"', $i + 10)) }
try { $stream.Dispose(); $resp.Dispose(); $client.Dispose() } catch { }
