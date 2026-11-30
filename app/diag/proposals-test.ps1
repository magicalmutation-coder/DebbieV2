Import-Module .\agent-core.psm1 -Force -DisableNameChecking -WarningAction SilentlyContinue
$A = New-AgentState -Root $PWD -Workspace (Join-Path $PWD 'workspace')
$job = [pscustomobject]@{ id = 'job_proptest'; crew = 'coder'; crewName = 'Nathan Osei' }

Write-Output ('before: ' + (Get-ProposalCount -A $A -Status 'open'))
$one = Save-Proposal -A $A -Job $job -Kind 'improvement' -Title 'Proposal test idea' -Body 'a body' -Target 'modules\tank'
Write-Output ('created id=' + $one.id + ' duplicate=' + $one.duplicate + ' bot=' + $one.bot)
$dup = Save-Proposal -A $A -Job $job -Kind 'improvement' -Title '  proposal   TEST idea ' -Body 'again' -Target ''
Write-Output ('dedupe -> id=' + $dup.id + ' duplicate=' + $dup.duplicate)
$two = Save-Proposal -A $A -Job $job -Kind 'bug' -Title 'Proposal test two' -Body '' -Target ''
$three = Save-Proposal -A $A -Job $job -Kind 'doc' -Title 'Proposal test three' -Body '' -Target ''
try {
    $four = Save-Proposal -A $A -Job $job -Kind 'app' -Title 'Proposal test four' -Body '' -Target ''
    Write-Output 'CAP FAILED - fourth was accepted'
} catch {
    Write-Output ('cap ok: ' + $_.Exception.Message)
}
Write-Output ('open now: ' + (Get-ProposalCount -A $A -Status 'open'))
$r = Set-ProposalStatus -A $A -Id $one.id -Status 'rejected'
Write-Output ('rejected #' + $r.id + ' -> ' + $r.status + ', open now ' + (Get-ProposalCount -A $A -Status 'open'))
try {
    [void](Set-ProposalStatus -A $A -Id 99999 -Status 'rejected')
    Write-Output 'MISSING-ID FAILED - no throw'
} catch {
    Write-Output ('missing id ok: ' + $_.Exception.Message)
}
$tool = Invoke-ProposeTool -A $A -Job $job -ArgsObj ([pscustomobject]@{ title = 'Proposal from the tool'; body = 'x' })
Write-Output ('tool: ' + $tool)

# Clean up every row this test made so the operator's queue stays honest.
$all = @(Get-Proposals -A $A -Status '' -Limit 500)
$ids = @($all | Where-Object { ([string]$_.title) -like 'Proposal test*' -or ([string]$_.title) -eq 'Proposal from the tool' } | ForEach-Object { [int]$_.id })
foreach ($id in $ids) { [void](Invoke-Sqlite $A ('DELETE FROM proposals WHERE id=' + $id + ';')) }
Write-Output ('cleaned ' + $ids.Count + ' test row(s); open now ' + (Get-ProposalCount -A $A -Status 'open'))
