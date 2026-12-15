# agent-core.psm1
#
# Loader only. The agent lives in agent\ as dot-sourced files; this file is
# the module boundary and the export list. docs\FUNCTION_INDEX.md maps every
# function to its file.
#
# One module, many files: the pieces share $script: state and call each other
# in both directions, which separate modules would make impossible.

if (-not $script:AppRoot) { $script:AppRoot = $PSScriptRoot }

foreach ($part in @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'agent') -Filter '*.ps1' -File | Sort-Object Name)) {
    . $part.FullName
}

Export-ModuleMember -Function @(
    'New-AgentState', 'New-AgentJob', 'Get-AgentJob', 'Save-AgentJob', 'Add-AgentJobTurn',
    'Get-EffectiveToolPolicy', 'Get-ToolPolicyTable', 'Get-ToolConfigNote',
    'Get-AgentJobView', 'Get-AgentSummary', 'Get-AgentTools', 'Get-ToolByName',
    'Get-AgentToolSchema', 'Invoke-AgentTool', 'Invoke-AgentLoop',
    # The router in core\80-router.ps1 is outside this module, so the scope
    # helpers it calls have to be exported. They were not, and a try/catch in that
    # route swallowed "term not recognised" - the picker appeared to work and did
    # nothing at all.
    'Get-ToolScope', 'Resolve-ToolScope', 'Get-ToolScopeDefault',
    'Get-ToolGroup', 'Get-ToolTreeData', 'ConvertTo-ToolGroupList',
    'Get-ChatToolScope', 'Set-ChatToolScope', 'Write-ToolRouteLog',
    'Request-Approval', 'Clip-Text',
    'Get-AgentJobFile', 'ConvertFrom-AgentJobFile',
    'Get-SqliteExe', 'Get-RunStorePath', 'Invoke-Sqlite', 'Initialize-RunStore',
    'ConvertTo-RedactedArgs', 'Get-RedactedJsonText',
    'ConvertTo-SqlText', 'ConvertTo-JobIndexEntry', 'Set-JobIndexEntry', 'Get-JobIndex',
    'Get-JobIndexFromTranscripts', 'Remove-JobIndexEntry', 'Repair-JobIndex', 'Get-RunStoreStatus',
    'Get-TeamName', 'Get-TeamRoot', 'Add-TeamMessage', 'Get-TeamMessages', 'Get-TeamChannels',
    'Add-CrewRouteLog', 'Get-CrewRouteLog',
    'Invoke-TrashList', 'Invoke-TrashRestore', 'Get-TrashRoot', 'Get-TrashEntries',
    'Get-ModelCaps', 'Get-TaskModel', 'Test-EngineOffDevice', 'Get-LocalModelPlan', 'Get-LocalCapacity', 'Get-TokenEstimate', 'Get-AgentSkills', 'Get-AgentSkillText',
    'Import-AgentPlugins', 'Get-PluginTools', 'Invoke-AgentReview',
    'Get-PlanProgress', 'Get-JobLibrary', 'Get-JobLibraryPath', 'Save-JobLibrary',
    'Set-JobLibraryEntry', 'Set-AgentJobProject', 'Get-JobProjects', 'Find-SessionFile',
    'Invoke-SessionList', 'Invoke-SessionRead', 'Invoke-SessionTag',
    'Invoke-SpeakTool', 'Clip-Observation',
    'Apply-AgentConfig', 'Move-OldJobFiles',
    'Invoke-ShellTool', 'Invoke-SandboxShellTool', 'Invoke-WinboxShellTool', 'Get-SandboxShellSetting',
    'Resolve-AgentPath', 'Get-AgentRelPath', 'Save-ToTrash',
    'Invoke-FsPatch', 'Get-FileSyntaxNote', 'Invoke-FsWrite', 'Test-AgentWriteAllowed',
    'Save-Checkpoint', 'Get-Checkpoints', 'Invoke-Rewind',
    'Invoke-ContextCompaction',
    'Invoke-SecondOpinion', 'Remove-AgentJobs', 'Clear-AgentTrash',
    'Add-BridgeActivity', 'Get-BridgeActivity', 'Invoke-DelegateText',
    'Add-UiNotice', 'Invoke-UiNotify',
    'Get-MemoryStorePath', 'Invoke-MemorySql', 'Initialize-MemoryStore',
    'Save-AgentMemory', 'Find-AgentMemory', 'List-AgentMemory', 'Remove-AgentMemory',
    'Get-MemoryCount', 'Add-MemoryContext', 'Save-RunMemories', 'Invoke-MemorySave',
    'Invoke-MemorySearch', 'Invoke-MemoryList', 'Invoke-MemoryForget',
    'Get-MemoryWords', 'Get-MemorySignature', 'Get-MemorySimilarity',
    'Get-MemoryDuplicates', 'Merge-AgentMemories', 'Invoke-MemoryMerge', 'Get-MemoryHygieneNote',
    'Get-ProjectTranscriptContext', 'Add-ProjectContext', 'Invoke-ProjectRecall',
    'Add-LinksContext', 'Invoke-ScpTool', 'Invoke-FtpTool', 'Invoke-MudTool', 'Read-MudText',
    'Get-MudTools', 'Invoke-MudRecall', 'Invoke-MudMap', 'Invoke-MudNote',
    'Save-MudRoom', 'Get-MudRooms', 'Initialize-MudStore', 'Get-MudWorldKey',
    'Get-Crew', 'Save-Crew', 'Refresh-ModuleCrewBots', 'New-DefaultCrew', 'Get-CrewMember', 'Get-CrewMemberBySlug',
    'Get-CrewRosterText', 'Add-CrewContext', 'Get-CrewJobSystem', 'Invoke-CrewAgent',
    'Invoke-CrewMeeting', 'Invoke-CrewListTool', 'Invoke-AskAgentTool', 'Invoke-CrewMeetingTool',
    'Invoke-CrewHelper', 'Invoke-CrewHelperTool', 'Clear-CrewHelpers',
    'Rename-Crew', 'New-CrewName', 'Get-CrewHelperName',
    'Get-CrewThemes', 'Get-CrewTheme', 'Get-DefaultThemeFor', 'Save-CrewLesson',
    'Get-CrewRoute', 'Get-CrewRouteLine', 'Get-CrewAutonomy', 'Test-CrewQuietHours',
    'Get-CrewHealth', 'Get-OperatorBrief', 'Get-RouteFindings', 'Get-RouteFindingsText',
    # The crew feed (agent\64-team.ps1). Exported because core\*.ps1 answers the
    # routes and lives in the other module's scope: without these the feed is a
    # page calling commands that do not exist in its caller.
    'Get-CrewFeedState', 'Send-CrewFeedLine', 'Split-TeamAddress', 'Stop-CrewRuns',
    'Get-CrewFeedMessages', 'Get-CrewChannelKind', 'Initialize-TeamExtras',
    'Get-TeamKudos', 'Add-TeamKudos', 'Get-TeamBoards', 'New-TeamBoard', 'Add-OperatorLine',
    # Proposals (agent\65-proposals.ps1): the operator-approved improvement loop.
    'Initialize-Proposals', 'Get-Proposals', 'Get-ProposalCount', 'Save-Proposal',
    'Set-ProposalStatus', 'Invoke-ProposeTool', 'Get-ProposalTargetBot', 'Get-ProposalKinds',
    'Find-ProposalCandidates', 'Import-ProposalCandidates', 'Get-ProposalTitleFromBody',
    'Repair-ProposalTitles', 'Update-ProposalOutcome', 'Update-Proposal'
)
