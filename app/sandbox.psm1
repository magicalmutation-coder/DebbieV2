# sandbox.psm1
# Runs a child process inside a Windows job object.
#
# What this actually gives you, stated plainly:
#   * a hard cap on how much memory the command and all its descendants may use
#   * a cap on how many processes it may create
#   * kill-on-close, so background children cannot outlive their command
#
# What it does NOT give you: filesystem or network isolation. The command still
# runs as you and can still write anywhere you can. Real filesystem isolation
# needs a container, Windows Sandbox, or a restricted token, none of which are
# usable here without installing something or running elevated.
#
# Two entry points: Start-CappedProcess runs any executable with those caps,
# and Start-SandboxedProcess wraps a PowerShell command line in the same caps
# with a scrubbed environment.

$script:SandboxReady = $false
$script:SandboxError = ''

function Initialize-Sandbox {
    if ($script:SandboxReady) { return $true }
    if ($script:SandboxError) { return $false }

    try {
        # Add-Type compiles with Roslyn, and every runspace imports this module
        # separately, so without the guard each new runspace paid a multi-second
        # compile - which is what made /api/agent occasionally time out. The type
        # is AppDomain-wide: once one runspace has it, all of them do.
        if (-not ('PowerAgent.Job' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace PowerAgent {
    public static class Job {
        [StructLayout(LayoutKind.Sequential)]
        public struct IO_COUNTERS {
            public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount;
            public ulong ReadTransferCount, WriteTransferCount, OtherTransferCount;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct BASIC_LIMIT {
            public long PerProcessUserTimeLimit;
            public long PerJobUserTimeLimit;
            public uint LimitFlags;
            public UIntPtr MinimumWorkingSetSize;
            public UIntPtr MaximumWorkingSetSize;
            public uint ActiveProcessLimit;
            public UIntPtr Affinity;
            public uint PriorityClass;
            public uint SchedulingClass;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct EXTENDED_LIMIT {
            public BASIC_LIMIT BasicLimitInformation;
            public IO_COUNTERS IoInfo;
            public UIntPtr ProcessMemoryLimit;
            public UIntPtr JobMemoryLimit;
            public UIntPtr PeakProcessMemoryUsed;
            public UIntPtr PeakJobMemoryUsed;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        private static extern IntPtr CreateJobObject(IntPtr attributes, string name);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetInformationJobObject(IntPtr job, int infoClass, IntPtr info, int length);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr handle);

        private const int ExtendedLimitInformation = 9;
        private const uint FlagKillOnClose = 0x2000;
        private const uint FlagProcessMemory = 0x100;
        private const uint FlagJobMemory = 0x200;
        private const uint FlagActiveProcess = 0x8;

        public static IntPtr Create(ulong memoryBytes, uint maxProcesses) {
            IntPtr job = CreateJobObject(IntPtr.Zero, null);
            if (job == IntPtr.Zero) { return IntPtr.Zero; }

            EXTENDED_LIMIT limits = new EXTENDED_LIMIT();
            limits.BasicLimitInformation.LimitFlags =
                FlagKillOnClose | FlagProcessMemory | FlagJobMemory | FlagActiveProcess;
            limits.ProcessMemoryLimit = (UIntPtr)memoryBytes;
            limits.JobMemoryLimit = (UIntPtr)(memoryBytes * 2);
            limits.BasicLimitInformation.ActiveProcessLimit = maxProcesses;

            int size = Marshal.SizeOf(typeof(EXTENDED_LIMIT));
            IntPtr buffer = Marshal.AllocHGlobal(size);
            try {
                Marshal.StructureToPtr(limits, buffer, false);
                if (!SetInformationJobObject(job, ExtendedLimitInformation, buffer, size)) {
                    CloseHandle(job);
                    return IntPtr.Zero;
                }
            } finally {
                Marshal.FreeHGlobal(buffer);
            }
            return job;
        }

        public static bool Assign(IntPtr job, IntPtr process) {
            return AssignProcessToJobObject(job, process);
        }

        public static void Release(IntPtr job) {
            if (job != IntPtr.Zero) { CloseHandle(job); }
        }
    }
}
'@ -ErrorAction Stop
        }
        $script:SandboxReady = $true
        return $true
    } catch {
        $script:SandboxError = $_.Exception.Message
        return $false
    }
}

function Get-SandboxStatus {
    $ok = Initialize-Sandbox
    return [pscustomobject]@{
        available = $ok
        mode      = $(if ($ok) { 'job-object' } else { 'none' })
        error     = $script:SandboxError
    }
}

function Start-CappedProcess {
    # The general case: any executable, with resource caps and a hard timeout.
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [string]$WorkingDirectory,
        [int]$TimeoutSec = 60,
        [int]$MemoryMB = 2048,
        [int]$MaxProcesses = 32,
        [switch]$ScrubEnvironment
    )

    $haveSandbox = Initialize-Sandbox

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $FilePath
    foreach ($a in $Arguments) { $psi.ArgumentList.Add([string]$a) }
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $false
    $psi.CreateNoWindow = $true

    if ($ScrubEnvironment) {
        # PATHEXT is not optional on Windows - without it a bare command name
        # cannot be resolved at all. APPDATA/LOCALAPPDATA stay because git, npm
        # and python keep their configuration there.
        $psi.Environment.Clear()
        foreach ($keep in @('PATH', 'PATHEXT', 'ComSpec', 'SystemRoot', 'SystemDrive',
                            'TEMP', 'TMP', 'USERPROFILE', 'APPDATA', 'LOCALAPPDATA',
                            'ProgramFiles', 'ProgramFiles(x86)', 'ProgramData', 'WINDIR')) {
            $v = [Environment]::GetEnvironmentVariable($keep)
            if ($v) { $psi.Environment[$keep] = $v }
        }
    }

    $proc = [System.Diagnostics.Process]::Start($psi)

    $job = [IntPtr]::Zero
    if ($haveSandbox) {
        try {
            $job = [PowerAgent.Job]::Create([uint64]$MemoryMB * 1MB, [uint32]$MaxProcesses)
            if ($job -ne [IntPtr]::Zero) {
                # Nested jobs are allowed on Windows 8+, so a failure here is
                # not fatal: the command runs, just without the caps.
                [void][PowerAgent.Job]::Assign($job, $proc.Handle)
            }
        } catch { $job = [IntPtr]::Zero }
    }

    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $exited = $proc.WaitForExit($TimeoutSec * 1000)

    $timedOut = $false
    if (-not $exited) {
        $timedOut = $true
        try { $proc.Kill($true) } catch { }
    }

    $stdout = ''
    $stderr = ''
    try { $stdout = $outTask.GetAwaiter().GetResult() } catch { }
    try { $stderr = $errTask.GetAwaiter().GetResult() } catch { }

    $code = $null
    try { if ($proc.HasExited) { $code = $proc.ExitCode } } catch { }

    # Closing the job kills anything the command left running.
    if ($job -ne [IntPtr]::Zero) { try { [PowerAgent.Job]::Release($job) } catch { } }

    return [pscustomobject]@{
        stdout    = $stdout
        stderr    = $stderr
        exit      = $code
        timedOut  = $timedOut
        sandboxed = ($job -ne [IntPtr]::Zero)
    }
}

function Start-SandboxedProcess {
    # The PowerShell case: a command line, scrubbed environment, same caps.
    param(
        [Parameter(Mandatory)][string]$Command,
        [string]$WorkingDirectory,
        [int]$TimeoutSec = 60,
        [int]$MemoryMB = 2048,
        [int]$MaxProcesses = 32,
        [string]$Executable
    )

    $exe = $Executable
    if (-not $exe) { $exe = (Get-Process -Id $PID).Path }
    if (-not $exe) { $exe = 'pwsh.exe' }

    # PowerShell colourises some cmdlet output when it thinks it has a console,
    # which lands as escape codes in the text the model reads.
    $wrapped = '$ProgressPreference="SilentlyContinue"; $PSStyle.OutputRendering="PlainText"; ' + $Command

    return Start-CappedProcess -FilePath $exe `
        -Arguments @('-NoProfile', '-NonInteractive', '-Command', $wrapped) `
        -WorkingDirectory $WorkingDirectory -TimeoutSec $TimeoutSec `
        -MemoryMB $MemoryMB -MaxProcesses $MaxProcesses -ScrubEnvironment
}

Export-ModuleMember -Function @(
    'Initialize-Sandbox', 'Get-SandboxStatus',
    'Start-CappedProcess', 'Start-SandboxedProcess'
)
