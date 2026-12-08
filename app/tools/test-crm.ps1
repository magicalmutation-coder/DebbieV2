# tools\test-crm.ps1
#
# Pure CRM functions: duplicate grouping, the auto-consolidate guard, merge
# folding and relationship mining. No app, no database, no network.
#
#   pwsh -NoProfile -File app/tools/test-crm.ps1
#
# Exits 1 on failure, so it can gate a change.

$ErrorActionPreference = 'Stop'
$here = Split-Path $PSScriptRoot -Parent
. (Join-Path (Join-Path (Join-Path $here 'modules') 'contacts') 'crm.ps1')

$fail = 0
function Check($label, $actual, $expected) {
    if ("$actual" -eq "$expected") { "  ok    $label = $actual"; return }
    "  FAIL  $label = '$actual', expected '$expected'"
    $script:fail++
}

function C($key, $name, $phone, $email, $updated) {
    [pscustomobject]@{
        key = $key; name = $name; phones = @($phone); emails = @($email)
        jid = ''; graphId = ''; sources = @(); updated = $updated
        emergency = $false; tags = @(); relationships = @()
    }
}

"== names =="
Check 'one edit, long words' (Get-CrmNamesEquivalent 'Ben Elman' 'Ben Ellman') $true
Check 'same name'            (Get-CrmNamesEquivalent 'Ian Batt' 'ian batt') $true
Check 'different names'      (Get-CrmNamesEquivalent 'Ian Batt' 'Sam') $false
Check 'short words are not fuzzy' (Get-CrmNamesEquivalent 'Al Li' 'Al Lo') $false
Check 'different token count' (Get-CrmNamesEquivalent 'Ben Elman' 'Ben') $false

"== duplicates =="
$list = @(
    (C 'a' 'Ben Elman'   '07700 900123' '' '2026-12-01')
    (C 'b' 'Ben Ellman'  '+44 7700 900123' '' '2026-12-02')
    (C 'c' 'Ian Batt'    '07700 900999' '' '2026-12-01')
    (C 'd' 'Ian Batt'    '07700 900888' '' '2026-12-01')
    (C 'e' '07700 900777' '07700 900777' '' '2026-12-01')
    (C 'f' 'Alice'       '07700 900777' '' '2026-12-01')
    (C 'g' 'Carol'       '07700 900555' '' '2026-12-01')
    (C 'h' 'Carol'       '07700 900555' '' '2026-12-01')
    (C 'i' 'Carol'       '07700 900555' '' '2026-12-01')
)
$groups = Get-CrmDuplicates -List $list
Check 'strong groups (phone/email)' @($groups.strong).Count 3
Check 'weak groups (name only)'     @($groups.weak).Count 2

"== auto-consolidate guard =="
$auto = Get-CrmAutoConsolidate -List $list
Check 'merged only unambiguous pairs' @($auto.merged).Count 2
Check 'three-member group left alone' @($auto.skipped).Count 1
Check 'list shrunk by two'             @($auto.list).Count 7
$keptAb = @($auto.merged | Where-Object { @('a', 'b') -contains $_.removedId -or @('a', 'b') -contains $_.keptId })
Check 'a/b was consolidated' @($keptAb).Count 1
$keptEf = @($auto.merged | Where-Object { @('e', 'f') -contains $_.removedId -or @('e', 'f') -contains $_.keptId })
Check 'number-only stub folded into the named record' @($keptEf.keptId) 'f'

"== manual merge folds =="
$m = Merge-CrmContactPair -List $list -PrimaryKey 'b' -DuplicateKey 'a'
Check 'merge removed one' @($m.list).Count 8
$b = @($m.list | Where-Object { $_.key -eq 'b' })[0]
Check 'merge kept both numbers' @($b.phones).Count 2

"== relationships =="
$facts = @(Get-CrmRelationshipFacts -Text 'My wife Emma said our son Tom is coming. Tom is my brother, and the boss Priya knows.')
Check 'wife Emma'   @($facts | Where-Object { $_.relation -eq 'wife' -and $_.name -eq 'Emma' }).Count 1
Check 'son Tom'     @($facts | Where-Object { $_.relation -eq 'son' -and $_.name -eq 'Tom' }).Count 1
Check 'brother Tom' @($facts | Where-Object { $_.relation -eq 'brother' -and $_.name -eq 'Tom' }).Count 1
Check 'boss Priya'  @($facts | Where-Object { $_.relation -eq 'boss' -and $_.name -eq 'Priya' }).Count 1
Check 'a friend is not a relation' @(Get-CrmRelationshipFacts -Text 'my friend Bob').Count 0

""
if ($fail -gt 0) { "FAILED: $fail check(s)"; exit 1 }
"all checks passed"
