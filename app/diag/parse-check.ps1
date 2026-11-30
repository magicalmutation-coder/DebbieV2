$files = @('python-apps.psm1','features.psm1','core\00-bootstrap.ps1','core\80-router.ps1','core\90-auth.ps1','poweragent.ps1')
foreach ($f in $files) {
    $errs = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $f), [ref]$null, [ref]$errs)
    if ($errs -and $errs.Count) {
        Write-Output ($f + ':')
        foreach ($e in $errs) { Write-Output ('  ' + $e.Extent.StartLineNumber + ' ' + $e.Message) }
    } else {
        Write-Output ($f + ' ok')
    }
}
