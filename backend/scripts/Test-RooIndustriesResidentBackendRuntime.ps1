param([string]$DotNetPath = $env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
if (-not $DotNetPath) { $DotNetPath = (Get-Command dotnet.exe -ErrorAction Stop).Source }

$repoRoot = Resolve-Path (Join-Path $PSScriptRoot '..\..')
. (Join-Path $PSScriptRoot 'ResidentSessionHost.Common.ps1')
$failures = New-Object System.Collections.Generic.List[string]
$passes = New-Object System.Collections.Generic.List[string]

function Add-Pass {
    param([string]$Message)
    $passes.Add($Message) | Out-Null
    Write-Host "PASS $Message"
}

function Add-Failure {
    param([string]$Message)
    $failures.Add($Message) | Out-Null
    Write-Host ("FAIL $Message" + [RooIndustriesJobChild]::Report())
}

function Test-RequiredFile {
    param([string]$RelativePath)
    $path = Join-Path $repoRoot $RelativePath
    if (Test-Path -LiteralPath $path) {
        Add-Pass "Required file exists: $RelativePath"
    } else {
        Add-Failure "Required file missing: $RelativePath"
    }
}

function Get-FrontendProcessIds {
    $names = @('RooIndustries.OptimizationSuite.App','RooIndustriesOptimizationSuite.App','RooIndustries.OptimizationSuite','RooIndustriesOptimizationSuite')
    $items = New-Object System.Collections.Generic.List[int]
    foreach ($proc in @(Get-Process -ErrorAction SilentlyContinue)) {
        if ($names -contains [string]$proc.ProcessName -or [string]$proc.ProcessName -like 'RooIndustries.OptimizationSuite*') {
            $items.Add([int]$proc.Id) | Out-Null
        }
    }
    return @($items.ToArray())
}

function Get-BackendScriptHostProcesses {
    $items = New-Object System.Collections.Generic.List[object]
    foreach ($proc in @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)) {
        $commandLine = [string]$proc.CommandLine
        if ([string]::IsNullOrWhiteSpace($commandLine)) { continue }
        if ([int]$proc.ProcessId -eq $PID) { continue }
        if ($commandLine -like '*LeanClientOptimizer*backend*scripts*' -or $commandLine -like '*PerformanceVertexUtility*backend*scripts*') {
            $items.Add([pscustomobject]@{
                processId = [int]$proc.ProcessId
                name = [string]$proc.Name
                commandLine = $commandLine
            }) | Out-Null
        }
    }
    return @($items.ToArray())
}

function Test-BudgetEvaluation {
    param(
        [object]$Evaluation,
        [string]$Label
    )
    if ($null -eq $Evaluation) {
        Add-Failure "$Label did not include budget evaluation"
        return
    }
    if ($Evaluation.withinBudget -eq $true -and $Evaluation.idleCpuWithinBudget -eq $true -and $Evaluation.privateBytesWithinBudget -eq $true -and $Evaluation.stateEntryCountWithinBudget -eq $true -and $Evaluation.persistentUiRequirementWithinBudget -eq $true) {
        Add-Pass "$Label stayed within overall, idle CPU, memory, state, and no-UI budgets"
    } else {
        Add-Failure "$Label exceeded budget: overall=$($Evaluation.withinBudget), idleCpu=$($Evaluation.idleCpuWithinBudget), memory=$($Evaluation.privateBytesWithinBudget), state=$($Evaluation.stateEntryCountWithinBudget), noUi=$($Evaluation.persistentUiRequirementWithinBudget)"
    }
}

function Invoke-GovernorWorker {
    param([string]$Action)
    $worker = Join-Path $PSScriptRoot 'Invoke-ProcessPolicyWorker.ps1'
    $text = @(& $worker -Action $Action -PolicyRoot $policyRoot -DotNetPath $DotNetPath `
        -HostDirectory $hostDirectory -ConfirmApply) -join "`n"
    return $text | ConvertFrom-Json
}

function Remove-GovernorMarker {
    $markerKey = 'HKLM:\SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots'
    $markers = Get-Item -LiteralPath $markerKey -ErrorAction SilentlyContinue
    if (-not $markers) { return }
    $leaf = '*\' + (Split-Path $tempRoot -Leaf).ToUpperInvariant() + '\*'
    foreach ($name in @($markers.GetValueNames() | Where-Object { $_ -like $leaf })) {
        Remove-ItemProperty -LiteralPath $markers.PSPath -Name $name
    }
}

function Get-FixtureTaskName {
    $owner = Get-RooIndustriesOperationOwner
    $text = $owner.userSid + '|' + [IO.Path]::GetFullPath($policyRoot).ToUpperInvariant()
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $digest = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text)) } finally { $sha.Dispose() }
    $suffix = ([BitConverter]::ToString($digest)).Replace('-', '').Substring(0, 20)
    return 'RooIndustriesOptimizationSuite.ProcessRules.' + $suffix
}

function Start-Governor {
    $script:governorStarted = $true
    $sync = Invoke-GovernorWorker 'Sync'
    $reported = $sync.data.worker.state.host
    $script:governor = $null
    $named = [string]::Equals([string]$sync.data.taskName, (Get-FixtureTaskName), [StringComparison]::Ordinal)
    $running = $sync.status -eq 'completed' -and $sync.data.registered -and $sync.data.worker.hostRunning -eq $true
    if ($running -and $named -and $reported) {
        $id = [int]$reported.processId
        $created = [string]$reported.creationTimeFileTimeUtc
        try { $script:governor = Open-RooIndustriesResidentGovernor $policyRoot $id $created $hostExe }
        catch { Write-Host "Open: $_" }
    }
    return [pscustomobject]@{ sync = $sync; started = ($null -ne $script:governor) }
}

function Assert-GovernorStarted {
    param([object]$Start, [string]$Label)
    if ($Start.started) {
        $id = $script:governor.ProcessId
        Add-Pass "Saving a rule started the resident governor $Label the way the app does: pid=$id"
    } else {
        $reason = @($Start.sync.errors | ForEach-Object { $_.message }) -join '; '
        Add-Failure "The resident governor did not start ${Label}: $reason"
    }
}

function Invoke-Footprint {
    param(
        [string]$Root, [int]$ProcessId, [int]$Seconds,
        [string]$Created = '', [string]$Ready = '', [string]$Program = $hostExe
    )
    $arguments = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
        (Join-Path $PSScriptRoot 'Measure-RooIndustriesBackendFootprint.ps1'),
        '-PolicyRoot', $Root, '-ProcessId', [string]$ProcessId, '-SampleDurationSeconds', [string]$Seconds,
        '-CreationFileTime', $Created, '-HostExecutable', $Program, '-ReadyPath', $Ready,
        '-PollIntervalMilliseconds', '1000', '-BudgetProfilePath', $budgetProfilePath
    )
    $arguments = Join-RooIndustriesWindowsArguments $arguments
    $sampler = [Diagnostics.ProcessStartInfo]@{ FileName = 'powershell.exe'; RedirectStandardOutput = $true
        RedirectStandardError = $true; Arguments = $arguments }
    $proc = [RooIndustriesJobChild]::Start($sampler)
    try {
        $readySeen = $Ready -and (Wait-Ready $Ready $proc.Process)
        if ($readySeen -and $script:onReady) { & $script:onReady }
        $proc.Finish(($Seconds + 120) * 1000, 'The footprint sampler')
    } finally { $proc.Dispose() }
    $footprint = $proc.Output | ConvertFrom-Json
    $missing = @($footprintRequired | Where-Object { $footprint.PSObject.Properties.Name -notcontains $_ })
    if ($missing.Count -eq 0) {
        Add-Pass "A $($footprint.status) footprint result carries every field the contract requires"
    } else {
        Add-Failure "A $($footprint.status) footprint result is missing required fields: $($missing -join ', ')"
    }
    return [pscustomobject]@{ exitCode = $proc.ExitCode; result = $footprint; readySeen = $readySeen; said = $proc.Output + $proc.Error }
}

function Wait-Ready {
    param([string]$Path, [System.Diagnostics.Process]$Sampler)
    $deadline = [DateTime]::UtcNow.AddSeconds(60)
    while (-not (Test-Path -LiteralPath $Path) -and -not $Sampler.HasExited -and [DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 100
    }
    return Test-Path -LiteralPath $Path
}

function Measure-Governor {
    param([string]$Label)
    if ($null -eq $script:governor) { return 'refused' }
    $id = $script:governor.ProcessId
    $run = Invoke-Footprint $policyRoot $id $window ([string]$script:governor.CreationFileTime)
    $footprint = $run.result
    if ($run.exitCode -ne 0) {
        $errorText = $run.said
        Add-Failure "Footprint measurement host exited with code $($run.exitCode): $errorText"
    }
    $measured = $footprint.residentProcess
    $elapsed = $footprint.elapsedRuntimeSeconds
    $covered = $footprint.status -eq 'completed' -and $measured.processId -eq $id -and $elapsed -ge $window
    if ($footprint.actionId -eq 'backend.measureFootprint' -and $covered -and -not $script:governor.Exited) {
        $cpu = "$($measured.cpuTimeDeltaSeconds)s ($($measured.averageCpuPercent)%)"
        Add-Pass "$Label measured for ${elapsed}s: private $($measured.privateBytes), CPU $cpu"
    } else {
        $seen = "measured=$($measured.processId) governor=$id exited=$($script:governor.Exited) elapsed=$elapsed"
        Add-Failure "$Label was not measured for the whole window: $seen"
    }
    Test-BudgetEvaluation $footprint.budgetEvaluation $Label
    return 'measured'
}

function Assert-Measured {
    param([string]$Label)
    if ((Measure-Governor $Label) -eq 'refused') { Add-Failure "${Label}: there is no verified governor to measure" }
}

function Start-ManualGovernor {
    $start = [Diagnostics.ProcessStartInfo]::new($hostExe, $fixtureArguments)
    $job = [RooIndustriesJobChild]::Start($start)
    $manualJobs.Add($job)
    $manual = $job.Process
    $script:governorStarted = $true
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    do {
        $status = Invoke-GovernorWorker 'Status'
        $worker = $status.data.worker
        $running = [int]$worker.state.host.processId -eq $manual.Id -and $worker.hostRunning -eq $true
        if (-not $running) { Start-Sleep -Milliseconds 200 }
    } while (-not $running -and -not $manual.HasExited -and [DateTime]::UtcNow -lt $deadline)
    if (-not $running) { throw "The governor started by hand did not run: exited=$($manual.HasExited)" }
    return $manual
}

function Get-FixtureTask {
    $name = Get-FixtureTaskName
    $tasks = @(Get-ScheduledTask -ErrorAction Stop)
    return @($tasks | Where-Object { [string]::Equals($_.TaskName, $name, [StringComparison]::Ordinal) })
}

function Remove-Governor {
    $removed = $null
    $problems = New-Object System.Collections.Generic.List[string]
    try { $removed = Invoke-GovernorWorker 'Remove' } catch { Write-Host "Removal: $($_.Exception.Message)" }
    try {
        if (@(Get-FixtureTask).Count -gt 0) {
            $null = Disable-ScheduledTask -TaskName (Get-FixtureTaskName) -ErrorAction Stop
            Stop-ScheduledTask -TaskName (Get-FixtureTaskName) -ErrorAction Stop
            Unregister-ScheduledTask -TaskName (Get-FixtureTaskName) -Confirm:$false -ErrorAction Stop
        }
    } catch { $problems.Add("task: $($_.Exception.Message)") }
    try {
        $inventory = Get-RooIndustriesResidentGovernors $policyRoot $hostExe -Terminate
        foreach ($problem in $inventory.errors) { $problems.Add($problem) }
        foreach ($found in $inventory.governors) {
            try {
                $owned = $script:governor -and $found.ProcessId -eq $script:governor.ProcessId -and
                    $found.CreationFileTime -eq $script:governor.CreationFileTime
                foreach ($job in $manualJobs) {
                    if (-not $job.HasExited -and $found.ProcessId -eq $job.Id) { $owned = $true }
                }
                foreach ($item in $suspended) {
                    if ($found.ProcessId -eq $item.Id -and -not $item.Exited) { $owned = $true }
                }
                if (-not $owned) { $problems.Add("Unowned governor PID $($found.ProcessId) retained"); continue }
                if (-not $found.Terminate()) { $problems.Add("governor $($found.ProcessId) did not end") }
            } catch {
                $problems.Add("governor $($found.ProcessId): $($_.Exception.Message)")
            } finally { $found.Dispose() }
        }
    } catch { $problems.Add("governors: $($_.Exception.Message)") }
    try {
        $tasksLeft = @(Get-FixtureTask).Count
        $after = Get-RooIndustriesResidentGovernors $policyRoot $hostExe
        foreach ($found in $after.governors) { $found.Dispose() }
        foreach ($problem in $after.errors) { $problems.Add("check: $problem") }
        $left = @($after.governors).Count
        if ($tasksLeft -gt 0 -or $left -gt 0) { $problems.Add("still present: tasks=$tasksLeft governors=$left") }
    } catch { $problems.Add("check: $($_.Exception.Message)") }
    $clean = $problems.Count -eq 0
    if ($clean) {
        $script:governorStarted = $false
        if ($script:governor) { $script:governor.Dispose() }
        $script:governor = $null
    }
    return [pscustomobject]@{ removed = $removed; clean = $clean; problems = @($problems.ToArray()) }
}

function Assert-Clean {
    param([object]$Cleanup)
    if ($Cleanup.clean) {
        Add-Pass 'A fresh query shows the rules task unregistered and no governor of these rules running'
    } else {
        Add-Failure "Cleanup could not show the rules task and its governor gone: $($Cleanup.problems -join '; ')"
    }
}

$requiredFiles = @(
    'backend\profiles\lightweight-governor-budget.profile.json',
    'backend\scripts\ResidentSessionHost.Common.ps1',
    'backend\scripts\Measure-RooIndustriesBackendFootprint.ps1',
    'backend\scripts\Start-RooIndustriesResidentSessionHost.ps1',
    'backend\scripts\Get-RooIndustriesResidentHostStatus.ps1',
    'backend\samples\backend-footprint-result.sample.json',
    'backend\samples\lightweight-governor-budget.sample.json',
    'backend\samples\resident-host-status.sample.json',
    'backend\samples\all-control-policy-validation-result.sample.json'
)
foreach ($relative in $requiredFiles) {
    Test-RequiredFile $relative
}

try {
    $utilitiesManifest = Read-RooIndustriesJsonFile (Join-Path $repoRoot 'modules\utilities_manifest.json')
    $externalGovernor = @($utilitiesManifest.tools | Where-Object { $_.id -eq 'process-lasso' }) | Select-Object -First 1
    if ($externalGovernor -and $externalGovernor.autoRunAllowed -eq $false -and [string]$externalGovernor.appRole -eq 'optional-manual-reference') {
        Add-Pass 'Utility manifest marks Process Lasso as optional and not autorun-required for backend operation'
    } else {
        Add-Failure 'Utility manifest does not prove Process Lasso is optional for backend operation'
    }
} catch {
    Add-Failure "Utility manifest dependency check failed: $($_.Exception.Message)"
}

$frontendBefore = @(Get-FrontendProcessIds)
$backendBefore = @(Get-BackendScriptHostProcesses)
$stateBefore = Get-RooIndustriesBackendStateEntryCount $repoRoot.Path
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) "roo-industries-resident-backend-runtime-$([guid]::NewGuid().ToString('N'))"
$governorStarted = $false
$governor = $null
$probe = $null
$decoys = New-Object System.Collections.Generic.List[System.Diagnostics.Process]
$manualJobs = New-Object System.Collections.Generic.List[object]
$suspended = New-Object System.Collections.Generic.List[object]
$onReady = $null
if (-not ('RooIndustriesSuspendedProcess' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
public sealed class RooIndustriesSuspendedProcess : IDisposable {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct StartupInfo {
        public int cb; public string reserved, desktop, title;
        public int x, y, width, height, columns, rows, fill, flags;
        public short show, reserved2; public IntPtr reserved3, input, output, error;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct ProcessInfo { public IntPtr process, thread; public int processId, threadId; }
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CreateProcess(string application, System.Text.StringBuilder line, IntPtr processAttributes,
        IntPtr threadAttributes, bool inherit, uint flags, IntPtr environment, string directory,
        ref StartupInfo startup, out ProcessInfo info);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool TerminateProcess(IntPtr handle, uint code);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);
    [DllImport("kernel32.dll")] static extern IntPtr LocalFree(IntPtr memory);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool ConvertStringSecurityDescriptorToSecurityDescriptor(
        string sddl, int revision, out IntPtr descriptor, IntPtr size);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool SetKernelObjectSecurity(IntPtr handle, int information, IntPtr descriptor);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool LookupPrivilegeValue(string system, string name, out long luid);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool AdjustTokenPrivileges(IntPtr token, bool disableAll, ref TokenPrivilege state, int length,
        IntPtr previous, IntPtr returned);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool GetTokenInformation(IntPtr token, int kind, IntPtr information, int length, out int needed);
    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    struct TokenPrivilege { public int count; public long luid; public int attributes; }
    public static int DebugPrivilegeAttributes() {
        IntPtr token;
        if (!OpenProcessToken(new IntPtr(-1), 0x8, out token)) throw new Win32Exception();
        try {
            long luid;
            if (!LookupPrivilegeValue(null, "SeDebugPrivilege", out luid)) throw new Win32Exception();
            int needed;
            GetTokenInformation(token, 3, IntPtr.Zero, 0, out needed);
            var buffer = Marshal.AllocHGlobal(needed);
            try {
                if (!GetTokenInformation(token, 3, buffer, needed, out needed)) throw new Win32Exception();
                var count = Marshal.ReadInt32(buffer);
                for (var i = 0; i < count; i++)
                    if (Marshal.ReadInt64(buffer, 4 + i * 12) == luid) return Marshal.ReadInt32(buffer, 12 + i * 12);
                return -1;
            } finally { Marshal.FreeHGlobal(buffer); }
        } finally { CloseHandle(token); }
    }
    public static void SetDebugPrivilege(int attributes) {
        IntPtr token;
        if (!OpenProcessToken(new IntPtr(-1), 0x28, out token)) throw new Win32Exception();
        try {
            var privilege = new TokenPrivilege { count = 1, attributes = attributes };
            if (!LookupPrivilegeValue(null, "SeDebugPrivilege", out privilege.luid)) throw new Win32Exception();
            if (!AdjustTokenPrivileges(token, false, ref privilege, 0, IntPtr.Zero, IntPtr.Zero)) throw new Win32Exception();
        } finally { CloseHandle(token); }
    }
    IntPtr process;
    public readonly int Id;
    public RooIndustriesSuspendedProcess(string executable, string arguments) {
        var startup = new StartupInfo();
        startup.cb = Marshal.SizeOf(startup);
        ProcessInfo info;
        var line = new System.Text.StringBuilder("\"" + executable + "\" " + arguments);
        var created = CreateProcess(executable, line, IntPtr.Zero, IntPtr.Zero, false, 0x08000004, IntPtr.Zero, null,
            ref startup, out info);
        if (!created)
            throw new Win32Exception();
        CloseHandle(info.thread);
        process = info.process;
        Id = info.processId;
    }
    public void Deny(uint access) {
        IntPtr descriptor;
        var deny = "D:(D;;0x" + access.ToString("X") + ";;;WD)(A;;0x1FFFFF;;;OW)(A;;0x1FFFFF;;;SY)(A;;0x1FFFFF;;;BA)";
        if (!ConvertStringSecurityDescriptorToSecurityDescriptor(deny, 1, out descriptor, IntPtr.Zero))
            throw new Win32Exception();
        try { if (!SetKernelObjectSecurity(process, 4, descriptor)) throw new Win32Exception(); }
        finally { LocalFree(descriptor); }
    }
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFile(
        string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetFileInformationByHandle(
        Microsoft.Win32.SafeHandles.SafeFileHandle file, out LegacyInformation information);
    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    struct LegacyInformation {
        public uint attributes; public long created, accessed, written;
        public uint volume, sizeHigh, sizeLow, links, indexHigh, indexLow;
    }
    public static string LegacyFileKey(string path) {
        using (var file = CreateFile(path, 0x80, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero)) {
            if (file.IsInvalid) throw new Win32Exception();
            LegacyInformation information;
            if (!GetFileInformationByHandle(file, out information)) throw new Win32Exception();
            var index = information.indexHigh.ToString("X8") + information.indexLow.ToString("X8");
            return information.volume.ToString("X8") + ":" + index;
        }
    }
    public bool Exited { get { return process == IntPtr.Zero || WaitForSingleObject(process, 0) == 0; } }
    public void Dispose() {
        if (process == IntPtr.Zero) return;
        if (!Exited && !TerminateProcess(process, 1)) {
            var error = new Win32Exception();
            if (!Exited) throw error;
        }
        uint wait = WaitForSingleObject(process, 5000);
        if (wait == uint.MaxValue) throw new Win32Exception();
        if (wait != 0) throw new TimeoutException("Suspended fixture PID " + Id + " did not exit.");
        if (!CloseHandle(process)) throw new Win32Exception();
        process = IntPtr.Zero;
    }
}
public sealed class RooIndustriesFileHold : IDisposable {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFile(
        string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(Microsoft.Win32.SafeHandles.SafeFileHandle file, uint code, IntPtr input,
        int inputLength, IntPtr output, int outputLength, out int returned, IntPtr overlapped);
    readonly Microsoft.Win32.SafeHandles.SafeFileHandle file;
    readonly System.Threading.ManualResetEvent opened = new System.Threading.ManualResetEvent(false);
    readonly IntPtr overlapped;
    public RooIndustriesFileHold(string path) {
        file = CreateFile(path, 0x80000000, 7, IntPtr.Zero, 3, 0x40000000, IntPtr.Zero);
        if (file.IsInvalid) throw new Win32Exception();
        overlapped = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(System.Threading.NativeOverlapped)));
        var native = new System.Threading.NativeOverlapped();
        native.EventHandle = opened.SafeWaitHandle.DangerousGetHandle();
        Marshal.StructureToPtr(native, overlapped, false);
        int returned;
        var granted = DeviceIoControl(file, 0x00090000, IntPtr.Zero, 0, IntPtr.Zero, 0, out returned, overlapped);
        var error = Marshal.GetLastWin32Error();
        if (granted || error != 997) {
            file.Dispose();
            Marshal.FreeHGlobal(overlapped);
            throw new Win32Exception(error, "The exclusive file lock was not granted");
        }
    }
    public bool WaitForOpen(int milliseconds) { return opened.WaitOne(milliseconds); }
    public void Dispose() {
        file.Dispose();
        opened.WaitOne(5000);
        Marshal.FreeHGlobal(overlapped);
        opened.Dispose();
    }
}
'@
}

try {
    New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null

    $hostDirectory = Join-Path $tempRoot 'host'
    $policyRoot = Join-Path $tempRoot 'process-rules'
    $hostExe = [IO.Path]::GetFullPath((Join-Path $hostDirectory 'Optimizer.Host.exe'))
    $hostProject = Join-Path $repoRoot 'backend\native\Optimizer.Host\Optimizer.Host.csproj'
    & $DotNetPath publish $hostProject -c Release -r win-x64 --self-contained true -o $hostDirectory | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Governor host publish failed.' }
    $probeExe = Join-Path $tempRoot 'RooIndustriesFootprintProbe.exe'
    $probeSource = 'public static class P { public static void Main() { System.Threading.Thread.Sleep(-1); } }'
    Add-Type -TypeDefinition $probeSource -OutputAssembly $probeExe -OutputType ConsoleApplication
    $probe = Start-Process -FilePath $probeExe -WindowStyle Hidden -PassThru
    $rule = @{
        schemaVersion = 1; ruleId = [guid]::NewGuid().ToString('N'); owner = (Get-RooIndustriesOperationOwner)
        name = 'Footprint probe'; enabled = $true; matchMode = 'path'; executablePath = $probe.MainModule.FileName
        executableHash = $null; affinityTopologyHash = $null; cpuSelection = $null
        controls = @{ cpuPriority = 'BelowNormal' }
    }
    $saveRequest = @{
        schemaVersion = 1; repoRoot = $repoRoot.Path; policyRoot = $policyRoot; confirm = $true; rule = $rule
    }
    $OutputEncoding = [Text.UTF8Encoding]::new($false)
    $saveJson = $saveRequest | ConvertTo-Json -Depth 16 -Compress
    $saved = $saveJson | & $hostExe rule-save '-'
    if ($LASTEXITCODE -ne 0) { throw "Saving the probe rule failed: $saved" }

    $budgetProfilePath = Join-Path $repoRoot 'backend\profiles\lightweight-governor-budget.profile.json'
    $window = [int](Read-RooIndustriesJsonFile $budgetProfilePath).measurement.idleSampleDurationSeconds
    $schemaPath = Join-Path $repoRoot 'backend\contracts\roo-industries-backend-contracts.schema.json'
    $footprintRequired = @((Read-RooIndustriesJsonFile $schemaPath).'$defs'.backendFootprintResult.required)

    $decoyRoot = Join-Path $tempRoot 'other-rules'
    $null = New-Item -ItemType Directory -Path $decoyRoot -Force
    [IO.File]::WriteAllText((Join-Path $decoyRoot 'worker-request.json'), '{}')
    $decoyArguments = 'policy-run "' + (Join-Path $decoyRoot 'worker-request.json') + '"'
    $decoyExe = Join-Path (Join-Path $tempRoot 'decoy') 'Optimizer.Host.exe'
    $null = New-Item -ItemType Directory -Path (Split-Path $decoyExe -Parent) -Force
    Copy-Item -LiteralPath $probeExe -Destination $decoyExe
    $decoys.Add((Start-Process -FilePath $decoyExe -ArgumentList $decoyArguments -WindowStyle Hidden -PassThru))

    Assert-GovernorStarted (Start-Governor) 'with its app running'
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    do {
        $probe.Refresh()
        $applied = [string]$probe.PriorityClass -eq 'BelowNormal'
        if (-not $applied) { Start-Sleep -Milliseconds 100 }
    } while (-not $applied -and [DateTime]::UtcNow -lt $deadline)
    if ($applied) {
        Add-Pass 'The governor applied its rule to the running app'
    } else {
        Add-Failure 'The governor did not apply its rule within 30 seconds'
    }
    Assert-Measured 'Resident governor holding a rule on a running app, beside another governor'
    Stop-RooIndustriesValidationProcess $probe
    $cleanup = Remove-Governor
    Assert-Clean $cleanup
    $removed = $cleanup.removed
    if ($removed.status -eq 'completed' -and -not $removed.data.registered -and $removed.data.worker.hostRunning -eq $false) {
        Add-Pass 'Removing the rules task through the worker stopped the governor'
    } else {
        Add-Failure 'The worker did not remove the rules task and stop the governor'
    }

    Assert-GovernorStarted (Start-Governor) 'with its app closed'
    Assert-Measured 'Resident governor with a saved rule and its app closed'
    $lastCreated = [string]$script:governor.CreationFileTime
    $statePath = Join-Path $policyRoot 'host.json'
    $hold = [IO.FileStream]::new($statePath, 'Open', 'Read', 'None')
    try { $cleanup = Remove-Governor } finally { $hold.Dispose() }
    Assert-Clean $cleanup
    if ($cleanup.removed.status -ne 'completed') {
        Add-Pass 'With the governor state file held open, the worker reported that it could not remove the task'
    } else {
        Add-Failure 'The worker removed the task even though the governor state file was held open'
    }

    $hold = [IO.FileStream]::new($statePath, 'Open', 'Read', 'None')
    try {
        $start = Start-Governor
        $registered = @(Get-FixtureTask).Count -gt 0
        $pending = 'The last apply is still finishing. Try again in a moment. (host.json)'
        if ($start.sync.status -eq 'failed' -and $start.sync.errors.message -ccontains $pending -and -not $registered) {
            Add-Pass 'A busy state file stops Sync before it registers the rules task'
        } else {
            Add-Failure "Sync did not report pending state before registration: status=$($start.sync.status) registered=$registered error=$($start.sync.errors.message)"
        }
    } finally { $hold.Dispose() }

    $registration = @{ hold = $null }
    function Register-ScheduledTask {
        param($TaskName, $Description, $Action, $Principal, $Settings, $Trigger, [switch]$Force)
        $registration.hold = [IO.FileStream]::new($statePath, 'Open', 'Read', 'None')
        ScheduledTasks\Register-ScheduledTask @PSBoundParameters
    }
    try {
        $start = Start-Governor
        $registered = @(Get-FixtureTask).Count -gt 0
        if ($start.sync.status -eq 'failed' -and $registration.hold -and $registered) {
            Add-Pass 'With the state file held open, Sync failed after registering the rules task'
        } else {
            Add-Failure "Sync did not fail after registering the task: status=$($start.sync.status) registered=$registered"
        }
        $cleanup = Remove-Governor
    } finally {
        if ($registration.hold) { $registration.hold.Dispose() }
        Remove-Item -LiteralPath Function:\Register-ScheduledTask
    }
    $tasksLeft = @(Get-FixtureTask).Count
    $after = Get-RooIndustriesResidentGovernors $policyRoot $hostExe
    $strays = @($after.governors)
    foreach ($stray in $strays) { $stray.Dispose() }
    $nothingLeft = $tasksLeft -eq 0 -and $strays.Count -eq 0 -and $after.errors.Count -eq 0
    if ($cleanup.removed.status -ne 'completed' -and $nothingLeft) {
        Add-Pass 'After Sync and Remove both failed, a fresh query shows the task and its governor gone'
    } else {
        Add-Failure "After Sync and Remove failed, cleanup left: tasks=$tasksLeft governors=$($strays.Count)"
    }

    $realWorker = ${function:Invoke-GovernorWorker}
    $fixtureArguments = 'policy-run "' + (Join-Path $policyRoot 'worker-request.json') + '"'
    $inspectorExe = Join-Path (Join-Path $tempRoot 'inspector') 'inspect.exe'
    $null = New-Item -ItemType Directory -Path (Split-Path $inspectorExe -Parent) -Force
    Copy-Item -LiteralPath $probeExe -Destination $inspectorExe
    $inspector = Start-Process -FilePath $inspectorExe -ArgumentList $fixtureArguments -WindowStyle Hidden -PassThru
    $decoys.Add($inspector)
    $other = Start-Process -FilePath $probeExe -WindowStyle Hidden -PassThru
    $decoys.Add($other)
    foreach ($case in @('another app', 'a stale receipt', 'a running state it could not confirm')) {
        $target = if ($case -eq 'another app') { $other } else { Start-ManualGovernor }
        $targetHandle = [RooIndustriesGovernorHandle]::Open($target.Id, $false)
        $unconfirmed = $case -eq 'a running state it could not confirm'
        $earlier = [string]($targetHandle.CreationFileTime - $(if ($unconfirmed) { 0 } else { 600000000 }))
        $targetHandle.Dispose()
        ${function:Invoke-GovernorWorker} = {
            param([string]$Action)
            $hostIdentity = [pscustomobject]@{ processId = $target.Id; creationTimeFileTimeUtc = $earlier }
            $state = [pscustomobject]@{ host = $hostIdentity }
            $running = if ($unconfirmed) { $null } else { $Action -eq 'Sync' }
            $worker = [pscustomobject]@{ hostRunning = $running; state = $state }
            $data = [pscustomobject]@{ registered = ($Action -eq 'Sync'); taskName = (Get-FixtureTaskName); worker = $worker }
            return [pscustomobject]@{ status = 'completed'; data = $data }
        }
        try {
            $start = Start-Governor
            $outcome = Measure-Governor "Governor reported with $case"
            $cleanup = Remove-Governor
        } finally { ${function:Invoke-GovernorWorker} = $realWorker }
        $target.Refresh()
        $inspector.Refresh()
        $endedAsExpected = if ($case -eq 'another app') { -not $target.HasExited } else { $target.HasExited }
        $kept = -not $inspector.HasExited
        if (-not $start.started -and $outcome -eq 'refused' -and $cleanup.clean -and $endedAsExpected -and $kept) {
            Add-Pass "When Sync reports $case, nothing is measured and cleanup ends only this fixture's governors"
        } else {
            $seen = "adopted=$($start.started) measurement=$outcome clean=$($cleanup.clean)"
            $seen += " exited=$($target.HasExited) inspector=$kept"
            Add-Failure "When Sync reported $case, the wrong process was measured or ended: $seen"
        }
    }

    $impostorExe = Join-Path (Join-Path $tempRoot 'impostor') 'Optimizer.Host.exe'
    $null = New-Item -ItemType Directory -Path (Split-Path $impostorExe -Parent) -Force
    Copy-Item -LiteralPath $probeExe -Destination $impostorExe
    $impostor = Start-Process -FilePath $impostorExe -ArgumentList $fixtureArguments -WindowStyle Hidden -PassThru
    $decoys.Add($impostor)
    $replaced = Invoke-Footprint $policyRoot $impostor.Id 5 $lastCreated
    if ($replaced.result.status -eq 'failed' -and $null -eq $replaced.result.budgetEvaluation) {
        Add-Pass 'A process that took the governor ID with the same command line is refused, with no budget result'
    } else {
        Add-Failure "A replacement process was measured as the governor: status=$($replaced.result.status)"
    }
    Stop-RooIndustriesValidationProcess $impostor

    Assert-GovernorStarted (Start-Governor) 'before it is replaced'
    $first = [RooIndustriesGovernorHandle]::Open($script:governor.ProcessId, $true)
    try {
        if ($first -and $first.CreationFileTime -eq $script:governor.CreationFileTime -and -not $first.Terminate()) {
            throw "Governor PID $($first.ProcessId) did not terminate."
        }
    } finally { if ($first) { $first.Dispose() } }
    $replacement = Start-ManualGovernor
    $hold = [IO.FileStream]::new($statePath, 'Open', 'Read', 'None')
    try { $cleanup = Remove-Governor } finally { $hold.Dispose() }
    $replacement.Refresh()
    $inspector.Refresh()
    if ($cleanup.clean -and $replacement.HasExited -and -not $inspector.HasExited) {
        Add-Pass 'When the first governor exited and another of these rules is running, cleanup ends the one running now'
    } else {
        $seen = "clean=$($cleanup.clean) exited=$($replacement.HasExited) inspector=$(-not $inspector.HasExited)"
        Add-Failure "Cleanup left a running governor of these rules or ended another program: $seen"
    }

    $open = New-Object RooIndustriesSuspendedProcess -ArgumentList $hostExe, $fixtureArguments
    $denied = New-Object RooIndustriesSuspendedProcess -ArgumentList $hostExe, $fixtureArguments
    $suspended.Add($open)
    $suspended.Add($denied)
    $denied.Deny(1)
    $limitedOut = Join-Path $tempRoot 'limited-open.txt'
    $limitedScript = Format-RooIndustriesScript (@(
        '$signature = ''[DllImport("kernel32.dll", SetLastError = true)]'''
        '$signature += '' public static extern IntPtr OpenProcess(uint a, bool i, int p);'''
        'Add-Type -MemberDefinition $signature -Name Opener -Namespace Limited'
        ('$handle = [Limited.Opener]::OpenProcess(0x20, $false, ' + $denied.Id + ')')
        '$code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()'
        '$result = if ($handle -eq [IntPtr]::Zero) { "refused $code" } else { "opened" }'
        '[IO.File]::WriteAllText(''OUT.tmp'', $result)'
        '[IO.File]::Move(''OUT.tmp'', ''OUT'')'
    ) -join "`n") @{ OUT = $limitedOut }
    $limitedLaunches = New-Object System.Collections.Generic.List[object]
    try {
        $launch = Start-RooIndustriesLimited $tempRoot $limitedScript $limitedLaunches
        $deadline = [DateTime]::UtcNow.AddSeconds(60)
        while (-not (Test-Path -LiteralPath $limitedOut) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 200 }
        $limitedResult = if (Test-Path -LiteralPath $limitedOut) { [IO.File]::ReadAllText($limitedOut) }
        else { 'no answer: ' + (Get-RooIndustriesLimitedSaid $launch) }
    } finally {
        foreach ($problem in @(Close-RooIndustriesLimited $limitedLaunches 30)) { Add-Failure "The limited check's cleanup: $problem" }
    }
    if ($limitedResult -like 'refused*') {
        Add-Pass "A user without administrator rights cannot open the fixture to write its memory: $limitedResult"
    } else {
        Add-Failure "A user without administrator rights could open the fixture to write its memory: $limitedResult"
    }
    $tokenBefore = [RooIndustriesSuspendedProcess]::DebugPrivilegeAttributes()
    $refused = $false
    try {
        if ($tokenBefore -ge 0) { [RooIndustriesSuspendedProcess]::SetDebugPrivilege(0) }
        try { $opened = [RooIndustriesGovernorHandle]::Open($denied.Id, $true); if ($opened) { $opened.Dispose() } }
        catch { $refused = $_.Exception.InnerException.NativeErrorCode -eq 5 }
        $partial = Remove-Governor
    } finally {
        if ($tokenBefore -ge 0) { [RooIndustriesSuspendedProcess]::SetDebugPrivilege($tokenBefore -band 2) }
    }
    $tokenAfter = [RooIndustriesSuspendedProcess]::DebugPrivilegeAttributes()
    if ($tokenBefore -eq $tokenAfter) {
        Add-Pass "The test's debug privilege is back as it was after the denial case: before=$tokenBefore after=$tokenAfter"
    } else {
        Add-Failure "The denial case changed the test's debug privilege: before=$tokenBefore after=$tokenAfter"
    }
    $named = @($partial.problems | Where-Object { $_ -like "process $($denied.Id):*" }).Count -gt 0
    if ($refused -and -not $partial.clean -and $named -and $open.Exited) {
        Add-Pass 'When one governor of these rules cannot be opened, cleanup still ends the others and reports that one'
    } else {
        $seen = "refused=$refused clean=$($partial.clean) named=$named firstEnded=$($open.Exited)"
        Add-Failure "One governor that could not be opened stopped cleanup of the others: $seen"
    }
    $denied.Dispose()
    Assert-Clean (Remove-Governor)

    $sealed = New-Object RooIndustriesSuspendedProcess -ArgumentList $probeExe, ''
    $suspended.Add($sealed)
    $sealed.Deny(0x1FFFFF)
    $csrss = @(Get-Process -Name csrss)[0]
    $service = @(Get-CimInstance Win32_Service -Filter "State = 'Running' AND StartName = 'LocalSystem'" -ErrorAction Stop |
        Where-Object { (Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue).ProcessName -eq 'svchost' })[0]
    $closed = @(@('a process the app cannot open', $sealed.Id), @('csrss.exe', $csrss.Id), @('System', 4))
    $answers = New-Object System.Collections.Generic.List[string]
    if ($service) { $closed += ,@('a SYSTEM svchost.exe', $service.ProcessId) }
    else { $answers.Add('a SYSTEM svchost.exe: no running LocalSystem service is hosted in svchost.exe') }
    $notGovernor = @()
    $killRefused = $false
    $tokenBefore = [RooIndustriesSuspendedProcess]::DebugPrivilegeAttributes()
    try {
        if ($tokenBefore -ge 0) { [RooIndustriesSuspendedProcess]::SetDebugPrivilege(0) }
        $tokenDuring = [RooIndustriesSuspendedProcess]::DebugPrivilegeAttributes()
        foreach ($case in $closed) {
            $opens = @({ [RooIndustriesGovernorHandle]::Open($case[1], $false) },
                { Open-RooIndustriesResidentGovernor $policyRoot $case[1] '' $hostExe })
            foreach ($open in $opens) {
                try {
                    $found = & $open
                    if ($null -ne $found) { $found.Dispose(); $answers.Add("$($case[0]): opened") }
                } catch { $answers.Add("$($case[0]): $($_.Exception.Message)") }
            }
        }
        try { $opened = [RooIndustriesGovernorHandle]::Open($sealed.Id, $true); if ($opened) { $opened.Dispose() } }
        catch { $killRefused = $_.Exception.InnerException.NativeErrorCode -eq 5 }
        $notGovernor = foreach ($id in @(4, $sealed.Id)) {
            @((Invoke-Footprint $policyRoot $id 5).result.errors | ForEach-Object { $_.message }) -join ' '
        }
    } finally {
        if ($tokenBefore -ge 0) { [RooIndustriesSuspendedProcess]::SetDebugPrivilege($tokenBefore -band 2) }
        $sealed.Dispose()
    }
    $debugOff = $tokenDuring -lt 0 -or ($tokenDuring -band 2) -eq 0
    if ($debugOff -and $answers.Count -eq 0) {
        Add-Pass 'Without debug rights, opening to read a process the app cannot open, csrss.exe, a SYSTEM svchost.exe or System finds no governor and no error'
    } else {
        Add-Failure "Opening to read a process that is not a governor did not come back empty: debug=$tokenDuring $($answers -join '; ')"
    }
    $expected = 'That process is not the governor of these rules.'
    if (@($notGovernor).Count -eq 2 -and @($notGovernor | Where-Object { $_ -ne $expected }).Count -eq 0) {
        Add-Pass 'Measuring System or a process the app cannot open says that process is not the governor'
    } else {
        Add-Failure "Measuring a process that is not a governor gave another answer: $($notGovernor -join ' | ')"
    }
    if ($killRefused) {
        Add-Pass 'Opening a live process the app cannot open to end it still fails with access denied'
    } else {
        Add-Failure 'Opening a live process the app cannot open to end it did not fail with access denied'
    }

    $escaped = New-Object System.Collections.Generic.List[string]
    $rounds = New-Object System.Collections.Generic.List[string]
    $workerPath = Join-Path $PSScriptRoot 'Invoke-ProcessPolicyWorker.ps1'
    $stopArguments = Join-RooIndustriesWindowsArguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $workerPath,
        '-Action', 'Remove', '-PolicyRoot', $policyRoot, '-DotNetPath', $DotNetPath, '-HostDirectory', $hostDirectory,
        '-ConfirmApply')
    foreach ($round in 1..5) {
        $start = Start-Governor
        if (-not $start.started) { $rounds.Add("${round}: no governor"); continue }
        $id = $script:governor.ProcessId
        $created = [string]$script:governor.CreationFileTime
        $script:governor.Dispose()
        $script:governor = $null
        $calls = 0
        $live = 0
        $stopStart = [Diagnostics.ProcessStartInfo]@{ FileName = 'powershell.exe'; RedirectStandardOutput = $true
            RedirectStandardError = $true; Arguments = $stopArguments }
        $stopper = [RooIndustriesJobChild]::Start($stopStart)
        try {
            $deadline = [DateTime]::UtcNow.AddSeconds(60)
            do {
                $left = 0
                foreach ($terminate in @($false, $true)) {
                    $calls++
                    try {
                        $found = [RooIndustriesGovernorHandle]::Open($id, $terminate)
                        if ($found -and [string]$found.CreationFileTime -eq $created) {
                            $left++
                            $live++
                            if (-not ($found.ImagePath -and $found.CommandLine)) { $escaped.Add('a handle that was not verified') }
                        }
                        if ($found) { $found.Dispose() }
                    } catch { $escaped.Add("Open terminate=${terminate}: $($_.Exception.InnerException.Message)") }
                }
                $calls++
                try {
                    $found = Open-RooIndustriesResidentGovernor $policyRoot $id $created $hostExe
                    if ($found) { $left++; $live++; $found.Dispose() }
                } catch { $escaped.Add("Open-RooIndustriesResidentGovernor: $($_.Exception.Message)") }
            } while ($left -gt 0 -and [DateTime]::UtcNow -lt $deadline)
            $stopper.Finish(120000, 'The governor removal')
        } finally { $stopper.Dispose() }
        $rounds.Add("${round}: calls=$calls live=$live left=$left")
    }
    $endedEveryRound = @($rounds | Where-Object { $_ -notlike '*left=0' }).Count -eq 0
    if ($rounds.Count -eq 5 -and $endedEveryRound -and $escaped.Count -eq 0) {
        Add-Pass "Opening a governor while it exits gives a verified live governor or nothing, never an error: $($rounds -join ', ')"
    } else {
        $kinds = @($escaped | Group-Object | ForEach-Object { "$($_.Count)x $($_.Name)" }) -join '; '
        Add-Failure "Opening a governor while it exits let an error through or never ended: $($rounds -join ', ') $kinds"
    }
    Assert-Clean (Remove-Governor)

    $softHyphen = [string][char]0xAD
    $imageTwinExe = Join-Path (Join-Path $tempRoot ('ho' + $softHyphen + 'st')) 'Optimizer.Host.exe'
    $null = New-Item -ItemType Directory -Path (Split-Path $imageTwinExe -Parent) -Force
    Copy-Item -LiteralPath $probeExe -Destination $imageTwinExe
    $imageTwin = Start-Process -FilePath $imageTwinExe -ArgumentList $fixtureArguments -WindowStyle Hidden -PassThru
    $decoys.Add($imageTwin)
    $requestTwinRoot = Join-Path $tempRoot ('process' + $softHyphen + '-rules')
    $null = New-Item -ItemType Directory -Path $requestTwinRoot -Force
    Copy-Item -LiteralPath (Join-Path $policyRoot 'worker-request.json') -Destination $requestTwinRoot
    $requestTwinArguments = 'policy-run "' + (Join-Path $requestTwinRoot 'worker-request.json') + '"'
    $requestTwin = New-Object RooIndustriesSuspendedProcess -ArgumentList $hostExe, $requestTwinArguments
    $suspended.Add($requestTwin)
    $twins = Remove-Governor
    $imageTwin.Refresh()
    if ($twins.clean -and -not $imageTwin.HasExited -and -not $requestTwin.Exited) {
        Add-Pass "A program or request in a folder whose name differs only by a soft hyphen is not this fixture's governor"
    } else {
        $seen = "clean=$($twins.clean) imageTwinEnded=$($imageTwin.HasExited) requestTwinEnded=$($requestTwin.Exited)"
        Add-Failure "A look-alike folder was treated as this fixture's governor: $seen"
    }
    Stop-RooIndustriesValidationProcess $imageTwin
    $requestTwin.Dispose()

    $lockedExe = Join-Path (Join-Path $tempRoot 'locked') 'Optimizer.Host.exe'
    $null = New-Item -ItemType Directory -Path (Split-Path $lockedExe -Parent) -Force
    Copy-Item -LiteralPath $probeExe -Destination $lockedExe
    $locked = New-Object RooIndustriesSuspendedProcess -ArgumentList $lockedExe, $fixtureArguments
    $suspended.Add($locked)
    $strangers = foreach ($start in @(@($lockedExe, ''), @($hostExe, ('policy-run "' + $lockedExe + '"')))) {
        $stranger = New-Object RooIndustriesSuspendedProcess -ArgumentList $start
        $suspended.Add($stranger)
        $handle = [RooIndustriesGovernorHandle]::Open($stranger.Id, $false)
        try { [pscustomobject]@{ process = $stranger; created = [string]$handle.CreationFileTime } } finally { $handle.Dispose() }
    }
    $everyone = [Security.Principal.SecurityIdentifier]::new('S-1-1-0')
    $lockedFile = [IO.FileInfo]$lockedExe
    $lockedFolder = [IO.DirectoryInfo](Split-Path $lockedExe -Parent)
    $fileRule = [Security.AccessControl.FileSystemAccessRule]::new($everyone, 'ReadAttributes', 'Deny')
    $folderRule = [Security.AccessControl.FileSystemAccessRule]::new($everyone, 'ListDirectory', 'Deny')
    $fileAcl = $lockedFile.GetAccessControl('Access')
    $fileAcl.AddAccessRule($fileRule)
    $lockedFile.SetAccessControl($fileAcl)
    $folderAcl = $lockedFolder.GetAccessControl('Access')
    $folderAcl.AddAccessRule($folderRule)
    $lockedFolder.SetAccessControl($folderAcl)
    try {
        $unreadable = $false
        try { $null = [RooIndustriesGovernorHandle]::FileKey($lockedExe) } catch { $unreadable = $true }
        if ($locked.Exited) { throw "The locked fixture exited before cleanup (pid $($locked.Id))" }
        $unresolved = Remove-Governor
        $strangerSaid = foreach ($stranger in $strangers) {
            @((Invoke-Footprint $policyRoot $stranger.process.Id 5 $stranger.created).result.errors | ForEach-Object { $_.message }) -join ' '
        }
    } finally {
        $folderAcl = $lockedFolder.GetAccessControl('Access')
        $null = $folderAcl.RemoveAccessRule($folderRule)
        $lockedFolder.SetAccessControl($folderAcl)
        $fileAcl = $lockedFile.GetAccessControl('Access')
        $null = $fileAcl.RemoveAccessRule($fileRule)
        $lockedFile.SetAccessControl($fileAcl)
    }
    $named = @($unresolved.problems | Where-Object { $_ -like "process $($locked.Id):*" }).Count -gt 0
    if ($unreadable -and -not $unresolved.clean -and $named -and -not $locked.Exited) {
        Add-Pass 'A candidate whose program file cannot be opened is left alone and fails cleanup as unresolved'
    } else {
        $seen = "pid=$($locked.Id) unreadable=$unreadable clean=$($unresolved.clean) named=$named ended=$($locked.Exited)"
        Add-Failure "A candidate whose program could not be checked was treated as settled: $seen"
    }
    $strangerNamed = @($unresolved.problems | Where-Object { $_ -like "process $($strangers[1].process.Id):*" }).Count -gt 0
    if (@($strangerSaid).Count -eq 2 -and @($strangerSaid | Where-Object { $_ -ne $expected }).Count -eq 0 -and -not $strangerNamed) {
        Add-Pass 'A process that is not a governor, whose program or named request file cannot be read, is not the governor when measured or cleaned up'
    } else {
        Add-Failure "A process that is not a governor, whose program or named request file cannot be read, gave an error: named=$strangerNamed $($strangerSaid -join ' | ')"
    }
    foreach ($stranger in $strangers) { $stranger.process.Dispose() }
    $locked.Dispose()
    Assert-Clean (Remove-Governor)

    $requestPath = Join-Path $policyRoot 'worker-request.json'
    $requestAway = Join-Path $tempRoot 'worker-request.away.json'
    $namesRequest = New-Object RooIndustriesSuspendedProcess -ArgumentList $hostExe, ('policy-run "' + $requestPath + '"')
    $suspended.Add($namesRequest)
    Move-Item -LiteralPath $requestPath -Destination $requestAway
    try { $requestGone = Remove-Governor } finally { Move-Item -LiteralPath $requestAway -Destination $requestPath }
    $reported = @($requestGone.problems | Where-Object { $_ -like "process $($namesRequest.Id):*worker-request.json*" }).Count -gt 0
    if (-not $requestGone.clean -and $reported -and -not $namesRequest.Exited) {
        Add-Pass 'A process naming this fixture''s request file while that file cannot be read fails cleanup with the read error'
    } else {
        $seen = "clean=$($requestGone.clean) reported=$reported ended=$($namesRequest.Exited) $($requestGone.problems -join '; ')"
        Add-Failure "A process naming this fixture's unreadable request file was left out of cleanup: $seen"
    }
    Assert-Clean (Remove-Governor)
    $namesRequest.Dispose()

    Assert-GovernorStarted (Start-Governor) 'before its task launches again'
    $first = [RooIndustriesGovernorHandle]::Open($script:governor.ProcessId, $true)
    try {
        if ($first -and $first.CreationFileTime -eq $script:governor.CreationFileTime -and -not $first.Terminate()) {
            throw "Governor PID $($first.ProcessId) did not terminate."
        }
    } finally { if ($first) { $first.Dispose() } }
    $taskName = Get-FixtureTaskName
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    do {
        $running = (Get-ScheduledTask -TaskName $taskName -ErrorAction Stop).State -eq 'Running'
        if ($running) { Start-Sleep -Milliseconds 200 }
    } while ($running -and [DateTime]::UtcNow -lt $deadline)
    $launcher = Join-Path $PSScriptRoot 'Start-RooIndustriesHelper.cmd'
    $hold = New-Object RooIndustriesFileHold -ArgumentList $launcher
    try {
        Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
        $paused = $hold.WaitForOpen(30000)
        $early = Get-RooIndustriesResidentGovernors $policyRoot $hostExe
        foreach ($found in $early.governors) { $found.Dispose() }
        $launchCleanup = Remove-Governor
    } finally { $hold.Dispose() }
    $request = [IO.Path]::GetFullPath((Join-Path $policyRoot 'worker-request.json'))
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    do {
        $launching = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
            $line = [string]$_.CommandLine
            $fromLauncher = $line.IndexOf($launcher, [StringComparison]::OrdinalIgnoreCase) -ge 0
            $fromLauncher -and $line.IndexOf($request, [StringComparison]::OrdinalIgnoreCase) -ge 0
        })
        $late = Get-RooIndustriesResidentGovernors $policyRoot $hostExe
        $lateCount = @($late.governors).Count
        foreach ($found in $late.governors) { $found.Dispose() }
        $settled = $launching.Count -eq 0 -or $lateCount -gt 0
        if (-not $settled) { Start-Sleep -Milliseconds 200 }
    } while (-not $settled -and [DateTime]::UtcNow -lt $deadline)
    $earlyCount = @($early.governors).Count
    if ($paused -and $earlyCount -eq 0 -and $launchCleanup.clean -and $launching.Count -eq 0 -and $lateCount -eq 0) {
        Add-Pass 'A task launch held before it starts the governor is stopped by cleanup and never starts one'
    } else {
        $seen = "paused=$paused early=$earlyCount clean=$($launchCleanup.clean)"
        $seen += " launching=$($launching.Count) late=$lateCount"
        Add-Failure "A task launch held before the governor started outlived cleanup: $seen"
    }
    if ($lateCount -gt 0 -or $launching.Count -gt 0) { $null = Remove-Governor }

    $cloneA = Join-Path $tempRoot 'clone-a.vhdx'
    $cloneB = Join-Path $tempRoot 'clone-b.vhdx'
    $mountA = Join-Path $tempRoot 'mount-a'
    $mountB = Join-Path $tempRoot 'mount-b'
    $null = New-Item -ItemType Directory -Path $mountA, $mountB -Force
    $cloneProcess = $null
    try {
        Set-Content -LiteralPath (Join-Path $tempRoot 'make-a.txt') -Encoding ASCII -Value @(
            "create vdisk file=`"$cloneA`" maximum=64 type=expandable", 'exit')
        $made = @(& diskpart.exe /s (Join-Path $tempRoot 'make-a.txt') 2>&1) -join ' '
        if ($LASTEXITCODE -ne 0) { throw "The first volume image could not be created: $made" }
        $diskA = Mount-DiskImage -ImagePath $cloneA -PassThru | Get-Disk
        if ($diskA.IsOffline) { Set-Disk -Number $diskA.Number -IsOffline $false }
        if ($diskA.IsReadOnly) { Set-Disk -Number $diskA.Number -IsReadOnly $false }
        Initialize-Disk -Number $diskA.Number -PartitionStyle MBR
        $partA = New-Partition -DiskNumber $diskA.Number -UseMaximumSize
        $null = Format-Volume -Partition $partA -FileSystem NTFS -Confirm:$false
        Add-PartitionAccessPath -DiskNumber $diskA.Number -PartitionNumber $partA.PartitionNumber -AccessPath $mountA
        Copy-Item -LiteralPath $probeExe -Destination (Join-Path $mountA 'Optimizer.Host.exe')
        Remove-PartitionAccessPath -DiskNumber $diskA.Number -PartitionNumber $partA.PartitionNumber -AccessPath $mountA
        Dismount-DiskImage -ImagePath $cloneA | Out-Null
        Copy-Item -LiteralPath $cloneA -Destination $cloneB
        foreach ($image in @(@($cloneA, $mountA), @($cloneB, $mountB))) {
            $disk = Mount-DiskImage -ImagePath $image[0] -PassThru | Get-Disk
            if ($image[0] -eq $cloneB) {
                Set-Disk -Number $disk.Number -Signature ([uint32](Get-Random -Minimum 1 -Maximum ([int]::MaxValue)))
            }
            if ((Get-Disk -Number $disk.Number).IsOffline) { Set-Disk -Number $disk.Number -IsOffline $false }
            if ((Get-Disk -Number $disk.Number).IsReadOnly) { Set-Disk -Number $disk.Number -IsReadOnly $false }
            $partition = @(Get-Partition -DiskNumber $disk.Number | Where-Object { $_.Type -ne 'Reserved' })[0]
            $number = $partition.PartitionNumber
            Add-PartitionAccessPath -DiskNumber $disk.Number -PartitionNumber $number -AccessPath $image[1]
        }
        $programA = Join-Path $mountA 'Optimizer.Host.exe'
        $programB = Join-Path $mountB 'Optimizer.Host.exe'
        $legacySame = [string]::Equals([RooIndustriesSuspendedProcess]::LegacyFileKey($programA),
            [RooIndustriesSuspendedProcess]::LegacyFileKey($programB), [StringComparison]::Ordinal)
        $cloneProcess = Start-Process -FilePath $programB -ArgumentList $fixtureArguments -WindowStyle Hidden -PassThru
        $decoys.Add($cloneProcess)
        $cloneHandle = [RooIndustriesGovernorHandle]::Open($cloneProcess.Id, $false)
        $cloneCreated = [string]$cloneHandle.CreationFileTime
        $cloneHandle.Dispose()
        $cloned = Invoke-Footprint $policyRoot $cloneProcess.Id 5 $cloneCreated -Program $programA
        $cloneProcess.Refresh()
        if ($legacySame -and $cloned.result.status -eq 'failed' -and $null -eq $cloned.result.budgetEvaluation) {
            Add-Pass 'A program on a cloned volume with the same volume serial and file index is not the named program'
        } else {
            $seen = "legacySame=$legacySame status=$($cloned.result.status)"
            Add-Failure "A program on a cloned volume was measured as the named program: $seen"
        }
    } finally {
        if ($cloneProcess) { Stop-RooIndustriesValidationProcess $cloneProcess }
        foreach ($image in @(@($cloneA, $mountA), @($cloneB, $mountB))) {
            $attached = Get-DiskImage -ImagePath $image[0] -ErrorAction SilentlyContinue
            if (-not ($attached -and $attached.Attached)) { continue }
            $disk = $attached | Get-Disk
            foreach ($partition in @(Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue)) {
                if (@($partition.AccessPaths) -contains ($image[1] + '\')) {
                    $number = $partition.PartitionNumber
                    Remove-PartitionAccessPath -DiskNumber $disk.Number -PartitionNumber $number -AccessPath $image[1]
                }
            }
            Dismount-DiskImage -ImagePath $image[0] | Out-Null
        }
    }

    $noVolume = '\\.\NUL'
    $inspectorHandle = [RooIndustriesGovernorHandle]::Open($inspector.Id, $false)
    $inspectorCreated = [string]$inspectorHandle.CreationFileTime
    $inspectorHandle.Dispose()
    $volumeless = Invoke-Footprint $policyRoot $inspector.Id 5 $inspectorCreated -Program $noVolume
    $volumelessMessage = @($volumeless.result.errors | ForEach-Object { $_.message }) -join ' '
    $call = 'GetFinalPathNameByHandle(VOLUME_NAME_GUID)'
    $named = $volumelessMessage.Contains($noVolume) -and $volumelessMessage.Contains($call)
    $explained = $named -and $volumelessMessage -match 'Win32 \d+'
    if ($volumeless.result.status -eq 'failed' -and $null -eq $volumeless.result.budgetEvaluation -and $explained) {
        Add-Pass "A program whose volume name cannot be read is refused with the file, call and code: $volumelessMessage"
    } else {
        Add-Failure "A program whose volume name could not be read was not refused clearly: $volumelessMessage"
    }

    $volumeName = '\\?\Volume{00000000-0000-0000-0000-000000000001}'
    $unavailable = @(
        @($hostExe, $volumeName, 1, 0, 0, 'file ID'),
        @($request, $volumeName, 1, 0, 0, 'file ID'),
        @($hostExe, $volumeName, 1, [uint64]::MaxValue, [uint64]::MaxValue, 'file ID'),
        @($hostExe, '', 1, 7, 0, 'volume name'),
        @($hostExe, $volumeName, 0, 7, 0, 'serial number')
    )
    $answers = foreach ($parts in $unavailable) {
        try {
            $key = [RooIndustriesGovernorHandle]::ComposeFileKey($parts[0], $parts[1], $parts[2], $parts[3], $parts[4])
            "matched $key"
        } catch {
            $text = $_.Exception.InnerException.Message
            if ($text.Contains($parts[0]) -and $text.Contains($parts[5])) { 'refused' } else { "unclear $text" }
        }
    }
    if (@($answers | Where-Object { $_ -ne 'refused' }).Count -eq 0) {
        Add-Pass 'An unavailable file ID, volume name or serial number never identifies a file; the refusal names it'
    } else {
        Add-Failure "An unavailable file identity was accepted or not explained: $($answers -join '; ')"
    }

    Assert-GovernorStarted (Start-Governor) 'before the worker fails ahead of disabling its task'
    $realWorker = ${function:Invoke-GovernorWorker}
    ${function:Invoke-GovernorWorker} = {
        param([string]$Action)
        $problem = [pscustomobject]@{ message = 'Removal failed early.' }
        return [pscustomobject]@{ status = 'failed'; data = $null; errors = @($problem) }
    }
    function Stop-ScheduledTask {
        [CmdletBinding()]
        param([string]$TaskName)
        ScheduledTasks\Stop-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        try {
            ScheduledTasks\Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop
            $script:launchedAfterStop = $true
        } catch { $script:launchedAfterStop = $false }
    }
    $launchedAfterStop = $null
    $hold = New-Object RooIndustriesFileHold -ArgumentList $launcher
    try {
        $gapCleanup = Remove-Governor
    } finally {
        $hold.Dispose()
        Remove-Item -LiteralPath Function:\Stop-ScheduledTask
        ${function:Invoke-GovernorWorker} = $realWorker
    }
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    do {
        $launching = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
            $line = [string]$_.CommandLine
            $fromLauncher = $line.IndexOf($launcher, [StringComparison]::OrdinalIgnoreCase) -ge 0
            $fromLauncher -and $line.IndexOf($request, [StringComparison]::OrdinalIgnoreCase) -ge 0
        })
        $late = Get-RooIndustriesResidentGovernors $policyRoot $hostExe
        $lateCount = @($late.governors).Count
        foreach ($found in $late.governors) { $found.Dispose() }
        $settled = $launching.Count -eq 0 -or $lateCount -gt 0
        if (-not $settled) { Start-Sleep -Milliseconds 200 }
    } while (-not $settled -and [DateTime]::UtcNow -lt $deadline)
    $tasksLeft = @(Get-FixtureTask).Count
    $quiet = $tasksLeft -eq 0 -and $launching.Count -eq 0 -and $lateCount -eq 0
    if ($gapCleanup.clean -and $launchedAfterStop -eq $false -and $quiet) {
        Add-Pass 'When the worker fails before disabling its task, cleanup disables it so no launch lands after the stop'
    } else {
        $seen = "clean=$($gapCleanup.clean) launchedAfterStop=$launchedAfterStop tasks=$tasksLeft"
        $seen += " launching=$($launching.Count) late=$lateCount"
        Add-Failure "A launch after the task was stopped outlived cleanup: $seen"
    }
    if ($lateCount -gt 0 -or $launching.Count -gt 0) { $null = Remove-Governor }

    Assert-GovernorStarted (Start-Governor) 'before the task and process queries fail'
    function Get-ScheduledTask {
        [CmdletBinding()]
        param([string]$TaskName, [string]$TaskPath)
        Write-Error -Message 'The task service is unavailable.' -Category ResourceUnavailable
    }
    function Get-CimInstance {
        [CmdletBinding()]
        param([Parameter(Position = 0)][string]$ClassName, [string]$Filter)
        Write-Error -Message 'The process list is unavailable.' -Category ResourceUnavailable
    }
    try { $blind = Remove-Governor } finally {
        Remove-Item -LiteralPath Function:\Get-ScheduledTask, Function:\Get-CimInstance
    }
    if (-not $blind.clean) {
        Add-Pass 'When the task and process queries fail, cleanup reports that it could not show them gone'
    } else {
        Add-Failure 'Cleanup reported success although the task and process queries failed'
    }
    Assert-Clean (Remove-Governor)

    $runner = Start-ManualGovernor
    $script:onReady = { Stop-RooIndustriesValidationProcess $runner }
    try {
        $silent = Invoke-Footprint $policyRoot $runner.Id 40 'not-its-start-time' (Join-Path $tempRoot 'silent-ready.txt')
    } finally { $script:onReady = $null }
    $runner.Refresh()
    if (-not $silent.readySeen -and -not $runner.HasExited -and $silent.result.status -eq 'failed') {
        Add-Pass 'When the sampler never signals a first reading, the governor is not stopped and the case fails'
    } else {
        $seen = "signal=$($silent.readySeen) ended=$($runner.HasExited) sampler: $($silent.said)"
        Add-Failure "The governor was stopped without a first-reading signal: $seen"
    }
    if ($runner.HasExited) { $runner = Start-ManualGovernor }
    $runnerHandle = [RooIndustriesGovernorHandle]::Open($runner.Id, $false)
    $runnerCreated = [string]$runnerHandle.CreationFileTime
    $runnerHandle.Dispose()
    $script:onReady = { Stop-RooIndustriesValidationProcess $runner }
    try {
        $failed = Invoke-Footprint $policyRoot $runner.Id 40 $runnerCreated (Join-Path $tempRoot 'sampler-ready.txt')
    } finally { $script:onReady = $null }
    $message = @($failed.result.errors | ForEach-Object { $_.message }) -join ' '
    $exited = $failed.result.status -eq 'failed' -and $message -like '*exited during the measurement*'
    if ($failed.readySeen -and $exited -and $null -eq $failed.result.budgetEvaluation) {
        Add-Pass 'A governor that exits after the first reading fails the measurement instead of passing it'
    } else {
        Add-Failure "A governor that exited after the first reading was not reported: $($failed.result.status) $message $($failed.said)"
    }
    Assert-Clean (Remove-Governor)
    foreach ($decoy in $decoys) { Stop-RooIndustriesValidationProcess $decoy }

    $residentArgs = @(
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-File',
        (Join-Path $PSScriptRoot 'Start-RooIndustriesResidentSessionHost.ps1'),
        '-MaxDurationSeconds',
        '4',
        '-PollIntervalMilliseconds',
        '1000'
    )
    $residentStart = [Diagnostics.ProcessStartInfo]@{ FileName = 'powershell.exe'; RedirectStandardOutput = $true
        RedirectStandardError = $true; Arguments = (Join-RooIndustriesWindowsArguments $residentArgs) }
    $residentProc = [RooIndustriesJobChild]::Start($residentStart)
    try { $residentProc.Finish(120000, 'The bounded resident host') } finally { $residentProc.Dispose() }
    if ($residentProc.ExitCode -eq 0) {
        Add-Pass "Bounded resident host process exited cleanly: pid=$($residentProc.Id)"
    } else {
        $errText = $residentProc.Error
        Add-Failure "Bounded resident host exited with code $($residentProc.ExitCode): $errText"
    }
    $resident = $residentProc.Output | ConvertFrom-Json
    if ($resident.actionId -eq 'backend.residentHost.start' -and $resident.status -eq 'completed' -and $resident.bounds.boundedForegroundSession -eq $true -and $resident.bounds.unboundedLoop -eq $false -and $resident.pollCount -gt 0) {
        Add-Pass "Resident host completed bounded foreground session with $($resident.pollCount) poll(s)"
    } else {
        Add-Failure 'Resident host output did not prove bounded foreground execution'
    }
    if ($resident.host.serviceReady -eq $true -and $resident.host.serviceInstalled -eq $false -and $resident.host.serviceInstallActionPerformed -eq $false) {
        Add-Pass 'Resident host is service-ready without installing or changing a service'
    } else {
        Add-Failure 'Resident host service boundary was not explicit'
    }
    if ($resident.state.wroteState -eq $false -and $resident.state.unboundedStateGrowthAllowed -eq $false) {
        Add-Pass 'Resident host wrote no state and reports bounded state policy'
    } else {
        Add-Failure 'Resident host wrote state or allowed unbounded state growth'
    }
    if ($resident.dependencyProof.frontendProcessRequired -eq $false -and $resident.dependencyProof.persistentUiProcessRequired -eq $false -and $resident.dependencyProof.externalProcessGovernorDependencyRequired -eq $false -and $resident.dependencyProof.processLassoProcessStartedByHost -eq $false) {
        Add-Pass 'Resident host requires no frontend, persistent UI process, or external process governor dependency'
    } else {
        Add-Failure 'Resident host dependency proof was not clean'
    }

    $status = & (Join-Path $PSScriptRoot 'Get-RooIndustriesResidentHostStatus.ps1') -ProcessId $PID | ConvertFrom-Json
    if ($status.actionId -eq 'backend.residentHost.status' -and $status.status -eq 'active' -and $status.host.executionMode -eq 'foregroundCli') {
        Add-Pass 'Resident host status contract reports a live foreground CLI host'
    } else {
        Add-Failure 'Resident host status contract returned an unexpected shape'
    }

    $backendAfter = @(Get-BackendScriptHostProcesses)
    $beforeIds = @{}
    foreach ($item in $backendBefore) { $beforeIds[[int]$item.processId] = $true }
    $newBackendHosts = @($backendAfter | Where-Object { -not $beforeIds.ContainsKey([int]$_.processId) })
    if ($newBackendHosts.Count -eq 0) {
        Add-Pass 'No leftover backend script host processes remained after resident validation'
    } else {
        Add-Failure "Leftover backend script host process(es) remained: $(@($newBackendHosts | ForEach-Object { "$($_.name):$($_.processId)" }) -join ', ')"
    }

    $frontendAfter = @(Get-FrontendProcessIds)
    $frontendBeforeIds = @{}
    foreach ($id in $frontendBefore) { $frontendBeforeIds[[int]$id] = $true }
    $newFrontend = @($frontendAfter | Where-Object { -not $frontendBeforeIds.ContainsKey([int]$_) })
    if ($newFrontend.Count -eq 0) {
        Add-Pass 'No frontend process was launched during resident validation'
    } else {
        Add-Failure "Frontend process id(s) appeared during resident validation: $($newFrontend -join ', ')"
    }

    $stateAfter = Get-RooIndustriesBackendStateEntryCount $repoRoot.Path
    if ($stateBefore -eq $stateAfter -and $stateAfter -eq 0) {
        Add-Pass 'backend/state remains empty after resident backend validation'
    } else {
        Add-Failure "backend/state is not empty or changed during resident validation: before=$stateBefore after=$stateAfter"
    }

} catch {
    Add-Failure "Resident backend runtime validation failed: $($_.Exception.Message)"
} finally {
    $processStopFailed = $false
    if ($governorStarted) {
        $final = Remove-Governor
        if (-not $final.clean) {
            $processStopFailed = $true
            Add-Failure "Final governor cleanup failed: $($final.problems -join '; ')"
        }
    }
    foreach ($job in $manualJobs) {
        try { $job.Dispose() }
        catch {
            $processStopFailed = $true
            Add-Failure "Manual governor job $($job.Id) did not stop: $($_.Exception.Message)"
        }
    }
    if ($probe) {
        try { Stop-RooIndustriesValidationProcess $probe }
        catch {
            $processStopFailed = $true
            Add-Failure "Probe process $($probe.Id) did not stop: $($_.Exception.Message)"
        }
    }
    foreach ($decoy in $decoys) {
        try { Stop-RooIndustriesValidationProcess $decoy }
        catch {
            $processStopFailed = $true
            Add-Failure "Decoy process $($decoy.Id) did not stop: $($_.Exception.Message)"
        }
    }
    foreach ($item in $suspended) {
        try { $item.Dispose() }
        catch {
            $processStopFailed = $true
            Add-Failure "Suspended fixture PID $($item.Id) did not stop: $($_.Exception.Message)"
        }
    }
    try { Remove-GovernorMarker } catch { Add-Failure "Governor marker cleanup failed: $($_.Exception.Message)" }
    $fullTempRoot = [System.IO.Path]::GetFullPath($tempRoot)
    $systemTempRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())
    if ($processStopFailed) {
        Add-Failure "Temporary fixture cleanup left $fullTempRoot because a fixture process did not stop."
    } elseif ($fullTempRoot.StartsWith($systemTempRoot, [System.StringComparison]::OrdinalIgnoreCase) -and
        (Test-Path -LiteralPath $fullTempRoot)) {
        try { Remove-Item -LiteralPath $fullTempRoot -Recurse -Force -ErrorAction Stop }
        catch { Add-Failure "Temporary fixture delete failed for $fullTempRoot`: $($_.Exception.Message)" }
    }
    $cleanupDone = -not (Test-Path -LiteralPath $fullTempRoot)
    if ($cleanupDone) { Add-Pass 'Resident validation temp output was cleaned up' }
    else { Add-Failure "Resident validation temp output remained: $fullTempRoot" }
}

Write-Host ''
if ($failures.Count -eq 0) {
    Write-Host "PASS Resident backend runtime validation completed. $($passes.Count) checks passed."
    exit 0
}

Write-Host "FAIL Resident backend runtime validation failed. $($failures.Count) failure(s), $($passes.Count) pass(es)."
exit 1
