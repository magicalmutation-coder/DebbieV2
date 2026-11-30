# plugins\weather\plugin.psm1
# Fun plugin: wttr.in serves plain text, so no API key and no JSON parsing.

function Get-WeatherTools {
    @(
        [pscustomobject]@{
            name        = 'weather'
            policy      = 'allow'
            description = 'Current conditions and a short forecast for a place, e.g. "Bristol" or "Oslo". Uses wttr.in, which needs no key.'
            parameters  = @{
                type = 'object'
                properties = @{
                    place   = @{ type = 'string'; description = 'Town, city or postcode' }
                    days    = @{ type = 'integer'; description = 'Forecast days, 0 for current only (default 1)' }
                }
                required = @('place')
            }
            handler     = 'Invoke-Weather'
        }
    )
}

function Invoke-Weather {
    param($A, $Job, $ArgsObj)

    $place = [string]$ArgsObj.place
    if (-not $place) { return 'place is required' }
    $place = $place.Trim()

    $days = 1
    if ($null -ne $ArgsObj.days) { $days = [math]::Min(3, [math]::Max(0, [int]$ArgsObj.days)) }

    $url = 'https://wttr.in/' + [System.Uri]::EscapeDataString($place) + '?format=3'
    if ($days -gt 0) {
        $url = 'https://wttr.in/' + [System.Uri]::EscapeDataString($place) + '?0&T'
    }

    $client = [System.Net.Http.HttpClient]::new()
    $client.Timeout = [TimeSpan]::FromSeconds(12)
    try { $client.DefaultRequestHeaders.UserAgent.ParseAdd('curl/8 (poweragent)') } catch { }

    try {
        $resp = $client.GetAsync($url).GetAwaiter().GetResult()
        if (-not $resp.IsSuccessStatusCode) { return "weather service returned HTTP $([int]$resp.StatusCode)" }
        $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        # wttr.in returns plain text; strip the ANSI colouring it adds with &T
        $text = [regex]::Replace($text, '\x1b\[[0-9;]*m', '')
        $text = [regex]::Replace($text, '(\r?\n\s*){2,}', "`n")
        return (Clip-Text ("Weather for " + $place + ":`n" + $text.Trim()))
    } catch {
        return ('weather lookup failed: ' + $_.Exception.Message)
    } finally {
        try { $client.Dispose() } catch { }
    }
}

Export-ModuleMember -Function @('Get-WeatherTools', 'Invoke-Weather')
