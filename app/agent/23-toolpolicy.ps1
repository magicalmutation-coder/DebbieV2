# agent\23-toolpolicy.ps1
#
# Per-tool policy, set by a person in the Tools page: allow, ask or deny.
#
# It lives in data\tool-policy.json rather than the settings schema because the
# keys are open-ended (one per tool) and a schema is a fixed list. The dispatcher
# reads it on every call, so an override takes effect without a restart.

function Get-ToolPolicyPath {
    param($A)
    $root = ''
    try { $root = [string]$A.Root } catch { }
    if (-not $root) { return '' }
    return (Join-Path (Join-Path $root 'data') 'tool-policy.json')
}

function Get-ToolPolicyTable {
    param($A)

    $path = Get-ToolPolicyPath $A
    if (-not $path) { return @{} }
    $table = @{}
    try {
        if (Test-Path -LiteralPath $path) {
            $doc = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json
            foreach ($p in $doc.PSObject.Properties) {
                $v = ([string]$p.Value).Trim().ToLowerInvariant()
                if ($v -in @('allow', 'ask', 'deny')) { $table[[string]$p.Name] = $v }
            }
        }
    } catch { }
    return $table
}

function Get-EffectiveToolPolicy {
    # The policy the dispatcher must obey: an explicit override wins, otherwise
    # the tool's own declaration.
    param($A, [string]$Name, [string]$Declared = 'allow')

    $table = Get-ToolPolicyTable $A
    $key = ([string]$Name).Trim()
    if ($key -and $table.ContainsKey($key)) { return [string]$table[$key] }
    return $Declared
}
