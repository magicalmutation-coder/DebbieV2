# diag-numctx.ps1 - is a huge loaded context what makes a 26k-token prompt crawl?
#
# Ollama had gemma4:12b loaded with ctx=262144. The same prompt is timed with no
# options (whatever the server has) and with an explicit num_ctx, so the answer is
# a number rather than a theory.
$Host_ = 'http://127.0.0.1:11434'
$model = 'gemma4:12b'

$filler = ('Beer labels usually carry the name, the style, the ABV and a picture. ' * 340)
"prompt chars: $($filler.Length)"

function Time-Call {
    param([string]$Label, $Options)

    $body = [ordered]@{
        model    = $model
        messages = @(
            @{ role = 'user'; content = $filler + "`n`nIn one sentence: what is on a beer label?" }
        )
        stream   = $false
        think    = $false
        options  = @{ num_predict = 40 }
    }
    if ($Options) { foreach ($k in $Options.Keys) { $body.options[$k] = $Options[$k] } }

    $json = ConvertTo-Json -InputObject $body -Depth 8 -Compress
    $client = [System.Net.Http.HttpClient]::new()
    $client.Timeout = [TimeSpan]::FromSeconds(600)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $content = [System.Net.Http.StringContent]::new($json, [System.Text.Encoding]::UTF8, 'application/json')
        $resp = $client.PostAsync($Host_ + '/api/chat', $content).GetAwaiter().GetResult()
        $raw = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $sw.Stop()
        $o = $null
        try { $o = $raw | ConvertFrom-Json } catch { }
        $pt = ''
        $ct = ''
        if ($o) { $pt = [string]$o.prompt_eval_count; $ct = [string]$o.eval_count }
        "$Label : $([int]$sw.Elapsed.TotalSeconds)s  prompt_tokens=$pt  out_tokens=$ct"
        if ($o -and $o.message) { "   reply: " + ([string]$o.message.content).Substring(0, [Math]::Min(80, ([string]$o.message.content).Length)) }
    } catch {
        $sw.Stop()
        "$Label : FAILED after $([int]$sw.Elapsed.TotalSeconds)s - " + $_.Exception.Message
    } finally {
        try { $client.Dispose() } catch { }
    }
}

$ps = (Invoke-RestMethod ($Host_ + '/api/ps') -TimeoutSec 10).models | Where-Object { $_.name -eq $model }
if ($ps) { "resident ctx: $($ps.context_length)" }

Time-Call 'no options (server default)' $null
Time-Call 'num_ctx=8192' @{ num_ctx = 8192 }
Time-Call 'num_ctx=8192 again (warm)' @{ num_ctx = 8192 }
