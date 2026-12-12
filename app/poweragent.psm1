# poweragent.psm1
#
# Loader only. The monitor and router live in core\ as dot-sourced files, so
# this file stays short enough to read in one go: if you are looking for a
# function, open the matching core\ file (docs\FUNCTION_INDEX.md has the map).
#
# Why dot-source instead of Import-Module: these files are one module. They
# share $script: state and call each other freely, which separate modules
# would turn into an import cycle.

$script:AppRoot = $PSScriptRoot

foreach ($part in @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'core') -Filter '*.ps1' -File | Sort-Object Name)) {
    . $part.FullName
}

function Get-RequestIdentity {
    # The one door a feature module can knock on to learn who is asking. Modules
    # get the host module's exports but not the host script's own functions, so
    # calling Test-RequestAuth from a module quietly fails as command-not-found.
    param($Ctx, $S)
    try { return [string](Test-RequestAuth $Ctx $S) } catch { return '' }
}

Export-ModuleMember -Function @(
    'ConvertTo-OllamaHost', 'Get-DefaultLogPath', 'New-MonitorState',
    'Update-OllamaVersion', 'Update-OllamaTags', 'Update-OllamaPs',
    'Get-NvidiaSample', 'Start-SamplerLoop', 'Start-LogTailLoop',
    'Invoke-HttpRequest',
    'Import-MonitorSettings', 'Save-MonitorSettings',
    'Apply-EngineConfig', 'Apply-CopilotConfig', 'Apply-AgentConfig',
    'Get-ConfigValue', 'Get-ConfigValues', 'Get-ConfigView', 'Set-ConfigValues',
    'Get-Personality', 'Get-AgentPersonaPrompt', 'Invoke-Speech', 'Get-SapiVoices',
    # A store app's syncFunction merges its personality pack into the live list;
    # these three must be visible outside this module or the install looks like
    # it did nothing until the next restart.
    'Get-PersonalityPacks', 'Reset-PersonalityPackCache', 'Update-PersonalityPacks',
    'Remove-PersonalityPackEntries',
    'Get-FeatureView', 'Import-EnabledFeatures', 'Set-FeatureEnabled', 'Get-FeatureManifests',
    # poweragent.ps1 is outside this module: without these the boot loops fail as
    # a silent command-not-found inside a try/catch, which is how the TLS proxy
    # and this sync would never start. Get-FeatureEnabled was the missing one:
    # the startFunction loop died on it, so no boot hook (AgentLink discovery,
    # Curiosity watcher, TLS proxy, UniFi poller) ever ran.
    'Invoke-FeatureSync', 'Get-FeatureEnabled',
    'Get-CopilotBridgeState', 'Start-CopilotBridge', 'Stop-CopilotBridge',
    # Python apps live in their own module, and poweragent.ps1 is outside this
    # one: without these two it cannot start them at boot or stop them on exit,
    # and the failure is a silent command-not-found inside a try/catch.
    'Start-EnabledPythonApps', 'Stop-EnabledPythonApps', 'Get-PyAppState',
    'Invoke-RoutineSaveTool', 'Invoke-SkillSaveTool', 'Get-RoutineView', 'Add-MatrixItem',
    # Who is asking on this request: 'local' for the desktop, 'token' for the
    # shared token, a signed-in user's name, or ''. Feature modules cannot see
    # core\90-auth.ps1 (dot-sourced into the host script, not exported), so a
    # module that must know its caller - the Game House binding seats to people,
    # WhatsApp mapping a phone to a seat - knocks here.
    'Get-RequestIdentity'
)
