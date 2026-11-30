# diag-events2.ps1 - sizes of successive ticks, and whether they carry the run list.
$base = 'http://127.0.0.1:7796'
$client = [System.Net.Http.HttpClient]::new()
$client.Timeout = [TimeSpan]::FromSeconds(30)
$req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, "$base/events")
$resp = $client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
$stream = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()

$buf = New-Object byte[] 16384
$text = ''
$sw = [System.Diagnostics.Stopwatch]::StartNew()
while ($sw.Elapsed.TotalSeconds -lt 6) {
    $cts = [System.Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(3))
    try { $n = $stream.ReadAsync($buf, 0, $buf.Length, $cts.Token).GetAwaiter().GetResult() }
    catch { break }
    finally { try { $cts.Dispose() } catch { } }
    if ($n -le 0) { break }
    $text += [System.Text.Encoding]::UTF8.GetString($buf, 0, $n)
}
$sw.Stop()
try { $stream.Dispose(); $resp.Dispose(); $client.Dispose() } catch { }

$chunks = $text -split 'data: '
"messages: $($chunks.Count - 1)   bytes: $($text.Length)"
$i = 0
foreach ($c in $chunks) {
    if (-not $c.Trim()) { continue }
    $i++
    if ($i -gt 8) { break }
    $kind = ''
    if ($c -match '"kind":"([a-z]+)"') { $kind = $Matches[1] }
    $hasAgent = $c.Contains('"agent":null')
    "  #$i kind=$kind  bytes=$($c.Length)  agent=$hasAgent"
}
