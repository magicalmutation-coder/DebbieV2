# modules\vm\vm.psm1
#
# Isolated environments for the agent: throwaway containers and sessions.
# The work happens in the host sandbox service (scripts/sandbox-service.py);
# this container has no Docker socket, so the agent can run code without
# holding root-equivalent control of the machine.

$script:DefaultUrl = 'http://host.docker.internal:7799'

function Invoke-SandboxService {
    param([string]$Method, [string]$Path, $Payload = $null)

    $base = [string]$env:PA_SANDBOX_URL
    if (-not $base) { $base = $script:DefaultUrl }
    $token = [string]$env:PA_SANDBOX_TOKEN
    if (-not $token) {
        return [pscustomobject]@{ ok = $false; error = 'the sandbox service is not configured (PA_SANDBOX_TOKEN)' }
    }

    $client = $null
    try {
        $client = [System.Net.Http.HttpClient]::new()
        # A run may legitimately take several minutes; the service enforces the
        # real timeout, this is only the transport ceiling.
        $client.Timeout = [TimeSpan]::FromSeconds(640)
        $req = [System.Net.Http.HttpRequestMessage]::new(
            [System.Net.Http.HttpMethod]::new($Method), ($base.TrimEnd('/') + $Path))
        [void]$req.Headers.TryAddWithoutValidation('X-Sandbox-Token', $token)
        if ($null -ne $Payload) {
            $json = $Payload | ConvertTo-Json -Compress -Depth 8
            $req.Content = [System.Net.Http.StringContent]::new($json, [System.Text.Encoding]::UTF8, 'application/json')
        }
        $resp = $client.SendAsync($req).GetAwaiter().GetResult()
        $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        try { return ($text | ConvertFrom-Json) } catch {
            return [pscustomobject]@{ ok = $false; error = ('sandbox service answered HTTP ' + [int]$resp.StatusCode) }
        }
    } catch {
        return [pscustomobject]@{ ok = $false; error = [string]$_.Exception.Message }
    } finally {
        if ($client) { try { $client.Dispose() } catch { } }
    }
}

function Format-SandboxRun {
    param($r)
    if (-not $r.ok) { return ('Sandbox failed: ' + [string]$r.error) }
    $parts = @()
    $parts += ('exit ' + [int]$r.exit + $(if ($r.timed_out) { ' (timed out)' } else { '' }))
    $out = [string]$r.stdout
    $err = [string]$r.stderr
    if ($out.Trim()) { $parts += ("--- stdout ---`n" + $out.TrimEnd()) }
    if ($err.Trim()) { $parts += ("--- stderr ---`n" + $err.TrimEnd()) }
    if (-not $out.Trim() -and -not $err.Trim()) { $parts += '(no output)' }
    return ($parts -join "`n")
}

function Invoke-VmImagesTool {
    param($A, $Job, $ArgsObj)
    $r = Invoke-SandboxService 'GET' '/images'
    if (-not $r.ok) { return ('Sandbox unavailable: ' + [string]$r.error) }
    $state = $(if ($r.docker) { 'Docker is running on the host.' } else { 'Docker is NOT running on the host.' })
    return ($state + "`nAllowed images: " + (@($r.images) -join ', '))
}

function Invoke-VmRunTool {
    param($A, $Job, $ArgsObj)

    $image = [string]$ArgsObj.image
    $cmd = [string]$ArgsObj.cmd
    if (-not $cmd) { return 'vm_run needs a cmd.' }
    if (-not $image) { $image = 'alpine:3.20' }

    $payload = [ordered]@{ image = $image; cmd = $cmd }
    if ($ArgsObj.files) { $payload.files = $ArgsObj.files }
    if ($null -ne $ArgsObj.network) { $payload.network = [bool]$ArgsObj.network }
    if ($ArgsObj.timeout) { $payload.timeout = [int]$ArgsObj.timeout }
    if ($ArgsObj.memoryMb) { $payload.memory_mb = [int]$ArgsObj.memoryMb }
    if ($ArgsObj.cpus) { $payload.cpus = [double]$ArgsObj.cpus }

    $r = Invoke-SandboxService 'POST' '/run' $payload
    return (Format-SandboxRun $r)
}

function Invoke-VmSessionTool {
    param($A, $Job, $ArgsObj)

    $image = [string]$ArgsObj.image
    if (-not $image) { $image = 'alpine:3.20' }
    $payload = [ordered]@{ image = $image }
    if ($null -ne $ArgsObj.network) { $payload.network = [bool]$ArgsObj.network }
    if ($ArgsObj.memoryMb) { $payload.memory_mb = [int]$ArgsObj.memoryMb }
    if ($ArgsObj.cpus) { $payload.cpus = [double]$ArgsObj.cpus }

    $r = Invoke-SandboxService 'POST' '/session' $payload
    if (-not $r.ok) { return ('Could not start a session: ' + [string]$r.error) }
    return ('Session ' + [string]$r.id + ' is up (' + $image + '). Use vm_exec with that id; /work is its working directory.')
}

function Invoke-VmExecTool {
    param($A, $Job, $ArgsObj)

    $id = [string]$ArgsObj.id
    $cmd = [string]$ArgsObj.cmd
    if (-not $id) { return 'vm_exec needs a session id (vm_list shows them).' }
    if (-not $cmd) { return 'vm_exec needs a cmd.' }
    $payload = [ordered]@{ id = $id; cmd = $cmd }
    if ($ArgsObj.files) { $payload.files = $ArgsObj.files }
    if ($ArgsObj.timeout) { $payload.timeout = [int]$ArgsObj.timeout }
    $r = Invoke-SandboxService 'POST' '/exec' $payload
    return (Format-SandboxRun $r)
}

function Invoke-VmStopTool {
    param($A, $Job, $ArgsObj)
    $id = [string]$ArgsObj.id
    if (-not $id) { return 'vm_stop needs a session id.' }
    $r = Invoke-SandboxService 'DELETE' ('/session/' + [uri]::EscapeDataString($id))
    if (-not $r.ok) { return ('Could not stop ' + $id + ': ' + [string]$r.error) }
    return ('Stopped ' + $id + '.')
}

function Invoke-VmListTool {
    param($A, $Job, $ArgsObj)
    $r = Invoke-SandboxService 'GET' '/sessions'
    if (-not $r.ok) { return ('Sandbox unavailable: ' + [string]$r.error) }
    $s = @($r.sessions)
    if (-not $s.Count) { return 'No sessions.' }
    return (($s | ForEach-Object { [string]$_.id + '  ' + [string]$_.image + '  ' + [int]$_.age_s + 's' }) -join "`n")
}

function Get-VmTools {
    @(
        [pscustomobject]@{
            name        = 'vm_images'
            policy      = 'allow'
            description = 'List the runtimes the host sandbox service allows (alpine, python, node, debian, dotnet, go, rust, ...) and whether Docker is answering. Read-only.'
            parameters  = @{ type = 'object'; properties = @{}; required = @() }
            handler     = 'Invoke-VmImagesTool'
        },
        [pscustomobject]@{
            name        = 'vm_run'
            policy      = 'allow'
            description = 'Run a shell command in a throwaway unprivileged container. Files are copied into /work first; the container is removed afterwards. No network unless network=true; memory and CPU are capped. Returns stdout, stderr and the exit code. Use it to compile or test code without touching the machine.'
            parameters  = @{
                type       = 'object'
                properties = @{
                    image    = @{ type = 'string'; description = 'Allowed image, e.g. python:3.12-slim (default alpine:3.20)' }
                    cmd      = @{ type = 'string'; description = 'POSIX sh command to run in /work' }
                    files    = @{ type = 'object'; description = 'Optional {relative path: text} copied into /work' }
                    network  = @{ type = 'boolean'; description = 'Give the container network access (default false)' }
                    timeout  = @{ type = 'integer'; description = 'Seconds before the command is killed (default 120, max 600)' }
                    memoryMb = @{ type = 'integer'; description = 'Memory limit in MB (default 512, max 16384)' }
                    cpus     = @{ type = 'number'; description = 'CPU limit (default 1, max 8)' }
                }
                required   = @('cmd')
            }
            handler     = 'Invoke-VmRunTool'
        },
        [pscustomobject]@{
            name        = 'vm_session'
            policy      = 'allow'
            description = 'Start a long-lived unprivileged container with /work, for a build or a test loop that needs several commands. Returns a session id for vm_exec.'
            parameters  = @{
                type       = 'object'
                properties = @{
                    image    = @{ type = 'string'; description = 'Allowed image (default alpine:3.20)' }
                    network  = @{ type = 'boolean'; description = 'Give the container network access (default false)' }
                    memoryMb = @{ type = 'integer'; description = 'Memory limit in MB (default 512)' }
                    cpus     = @{ type = 'number'; description = 'CPU limit (default 1)' }
                }
                required   = @()
            }
            handler     = 'Invoke-VmSessionTool'
        },
        [pscustomobject]@{
            name        = 'vm_exec'
            policy      = 'allow'
            description = 'Run a command in an existing session, optionally copying more files into /work first. Returns stdout, stderr and the exit code.'
            parameters  = @{
                type       = 'object'
                properties = @{
                    id      = @{ type = 'string'; description = 'Session id from vm_session or vm_list' }
                    cmd     = @{ type = 'string'; description = 'POSIX sh command to run in /work' }
                    files   = @{ type = 'object'; description = 'Optional {relative path: text} copied into /work' }
                    timeout = @{ type = 'integer'; description = 'Seconds before the command is killed (default 120)' }
                }
                required   = @('id', 'cmd')
            }
            handler     = 'Invoke-VmExecTool'
        },
        [pscustomobject]@{
            name        = 'vm_list'
            policy      = 'allow'
            description = 'List running sandbox sessions with their image and age.'
            parameters  = @{ type = 'object'; properties = @{}; required = @() }
            handler     = 'Invoke-VmListTool'
        },
        [pscustomobject]@{
            name        = 'vm_stop'
            policy      = 'allow'
            description = 'Stop a sandbox session and delete its container and files.'
            parameters  = @{
                type       = 'object'
                properties = @{ id = @{ type = 'string'; description = 'Session id' } }
                required   = @('id')
            }
            handler     = 'Invoke-VmStopTool'
        }
    )
}

Export-ModuleMember -Function @(
    'Get-VmTools', 'Invoke-VmImagesTool', 'Invoke-VmRunTool', 'Invoke-VmSessionTool',
    'Invoke-VmExecTool', 'Invoke-VmStopTool', 'Invoke-VmListTool'
)
