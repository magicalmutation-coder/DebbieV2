# modules\theme\theme.psm1
#
# The dashboard's look, as data instead of CSS edits.
#
# A theme is one entry in themes.json: a set of CSS custom properties, an
# optional body background, optional extra rules, and two switches for the
# flourishes that need DOM (CRT lines, mutant tubes). Adding a theme is editing
# that file; the picker and the stylesheet both read it, so they cannot disagree.
#
# Two routes matter:
#   GET  /api/modules/theme/theme.css   the active theme, emitted as CSS. It is
#        linked *after* ui.html's own <style>, so it wins without !important and
#        without touching the 700 KB page per theme.
#   GET  /api/modules/theme/state       what is active, and the list, for the
#        picker and for assets\mutants.js (which reads "mutants"/"crt" to decide
#        whether to hang tubes down the edges).
#
# assets\theme.css @imports theme.css, so a feature page that already links the
# shared stylesheet follows the theme's colour tokens with no edit of its own.

$script:AppRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$script:HttpModule = Join-Path $script:AppRoot 'http.psm1'
if (Test-Path -LiteralPath $script:HttpModule) {
    Import-Module $script:HttpModule -Force -DisableNameChecking -WarningAction SilentlyContinue
}

function Get-ThemeFallback {
    return [pscustomobject]@{
        id          = 'midnight'
        label       = 'Midnight'
        description = 'The dashboard as it shipped.'
        swatch      = @('#070a11', '#22d3ee', '#a78bfa')
        vars        = $null
        body        = ''
        css         = ''
        mutants     = $false
        crt         = $false
    }
}

function Get-ThemeList {
    # Read every call: it is a small file, and "add a theme by editing themes.json
    # then reloading the page" is the whole point of it being data. A broken file
    # must not take the dashboard's look with it, so a parse failure falls back to
    # the built-in entry rather than throwing.
    $path = Join-Path $PSScriptRoot 'themes.json'
    $out = @()
    try {
        $raw = Get-Content -LiteralPath $path -Raw -ErrorAction Stop
        foreach ($t in @($raw | ConvertFrom-Json)) {
            if (-not $t -or -not $t.id) { continue }
            $out += [pscustomobject]@{
                id          = [string]$t.id
                label       = [string]$t.label
                description = [string]$t.description
                swatch      = [object[]]@($t.swatch)
                vars        = $t.vars
                body        = [string]$t.body
                css         = [string]$t.css
                mutants     = [bool]$t.mutants
                crt         = $t.crt
            }
        }
    } catch { }
    if (-not $out.Count) { $out = @(Get-ThemeFallback) }
    return ,$out
}

function Get-ThemeActive {
    # An unknown or blank setting is not an error: it means "the first theme",
    # which is the one that changes nothing. That way deleting a theme from
    # themes.json cannot leave the dashboard unskinned or broken.
    param($S)

    $list = Get-ThemeList
    $want = ''
    try { $want = [string](Get-ConfigValue $S 'ui.theme') } catch { }
    if ($want) {
        foreach ($t in $list) { if ($t.id -eq $want) { return $t } }
    }
    return $list[0]
}

function Get-ThemeCss {
    param($S)

    $t = Get-ThemeActive $S
    $sb = New-Object System.Text.StringBuilder
    # The flourishes live in assets\mutants.css, so the theme that asks for them
    # has to bring the stylesheet - ui.html links only this file. An @import has to
    # come before any rule, so it is the first line. Without it the tubes are
    # unstyled SVG: full size, stacked in normal flow at the bottom of the page.
    if ($t.mutants -or $t.crt) {
        [void]$sb.AppendLine('@import url("/assets/mutants.css");')
    }
    [void]$sb.AppendLine('/* theme: ' + $t.id + ' - built from modules/theme/themes.json */')

    $vars = @{}
    if ($t.vars) {
        foreach ($p in $t.vars.PSObject.Properties) {
            $vars[$p.Name] = ([string]$p.Value) -replace '[\r\n]+', ' '
        }
    }
    if ($vars.Count) {
        [void]$sb.AppendLine(':root{')
        foreach ($k in $vars.Keys) { [void]$sb.AppendLine('  ' + $k + ':' + $vars[$k] + ';') }
        [void]$sb.AppendLine('}')
    }
    if ($t.body) {
        # No !important: a page that sets its own background should keep it. This
        # rule wins where it needs to because the link is later in the head.
        [void]$sb.AppendLine('body{background:' + ($t.body -replace '[\r\n]+', ' ') + ';background-attachment:fixed}')
    }
    if ($t.css) { [void]$sb.AppendLine($t.css) }
    return $sb.ToString()
}

function Invoke-ModuleRoute {
    param($S, $Ctx, [string]$Path, [string]$Method, $Body = $null)

    if ($Path -notlike '/api/modules/theme/*') { return $false }
    $action = $Path.Substring('/api/modules/theme/'.Length).Trim('/').ToLowerInvariant()

    try {
        if ($Method -eq 'GET' -and $action -eq 'state') {
            $a = Get-ThemeActive $S
            # Assign first, then loop. Get-ThemeList returns the whole array as one
            # object (",$out"), so piping it into ForEach-Object hands the *array*
            # to the script block and every field comes back as a list of one - the
            # picker then sees a single theme whose id is an array.
            $all = Get-ThemeList
            $list = @()
            foreach ($t in $all) {
                $list += [pscustomobject]@{
                    id          = $t.id
                    label       = $t.label
                    description = $t.description
                    swatch      = [object[]]$t.swatch
                    mutants     = [bool]$t.mutants
                    crt         = $t.crt
                    # Sent as well, so the picker can try a theme on this very page
                    # before saving it. It is the operator's own settings and the
                    # same values theme.css would emit.
                    vars        = $t.vars
                    body        = $t.body
                    css         = $t.css
                }
            }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; active = $a; themes = [object[]]$list })
            return $true
        }

        if ($Method -eq 'GET' -and $action -eq 'theme.css') {
            $css = Get-ThemeCss $S
            # A theme change must reach the browser on the next reload, so this is
            # never cached. It is a few hundred bytes.
            try { $Ctx.Response.Headers.Add('Cache-Control', 'no-store') } catch { }
            Send-TextResponse $Ctx 200 'text/css; charset=utf-8' $css
            return $true
        }

        if ($Method -eq 'POST' -and $action -eq 'set') {
            $id = ([string]$Body.id).Trim()
            $known = $false
            foreach ($t in (Get-ThemeList)) { if ($t.id -eq $id) { $known = $true; break } }
            if (-not $known) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = ('there is no theme called "' + $id + '"') }) 400
                return $true
            }
            $r = Set-ConfigValues $S @{ 'ui.theme' = $id }
            try { Save-MonitorSettings $S } catch { }
            Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok      = [bool](@($r.errors).Count -eq 0)
                    applied = [object[]]$r.applied
                    errors  = [object[]]$r.errors
                    active  = (Get-ThemeActive $S)
                })
            return $true
        }

        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'unknown theme action' }) 404
        return $true
    } catch {
        try { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 500 } catch { }
        return $true
    }
}

Export-ModuleMember -Function @('Invoke-ModuleRoute', 'Get-ThemeList', 'Get-ThemeActive', 'Get-ThemeCss')
