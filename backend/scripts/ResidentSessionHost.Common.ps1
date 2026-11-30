. (Join-Path $PSScriptRoot 'ProcessProfile.Common.ps1')

function Get-RooIndustriesBackendProcessCount {
    return @(Get-Process -ErrorAction SilentlyContinue).Count
}

function Get-RooIndustriesBackendScriptProcessMeasurement {
    param([System.Diagnostics.Process]$Process)
    if ($null -eq $Process) {
        $Process = Get-Process -Id $PID
    }
    $Process.Refresh()
    $handleCount = $null
    $handleCountAvailable = $false
    try {
        $handleCount = [int]$Process.HandleCount
        $handleCountAvailable = $true
    } catch {
        $handleCount = $null
        $handleCountAvailable = $false
    }
    $cpuSeconds = 0.0
    try { $cpuSeconds = [double]$Process.TotalProcessorTime.TotalSeconds } catch { $cpuSeconds = 0.0 }
    $workingSetBytes = 0
    $privateBytes = 0
    try { $workingSetBytes = [int64]$Process.WorkingSet64 } catch { $workingSetBytes = 0 }
    try { $privateBytes = [int64]$Process.PrivateMemorySize64 } catch { $privateBytes = 0 }
    return [pscustomobject]@{
        processId = [int]$Process.Id
        processName = [string]$Process.ProcessName
        workingSetBytes = $workingSetBytes
        privateBytes = $privateBytes
        cpuSeconds = [math]::Round($cpuSeconds, 6)
        handleCount = $handleCount
        handleCountAvailable = $handleCountAvailable
    }
}

function Get-RooIndustriesBackendFootprintDelta {
    param(
        [object]$Before,
        [object]$After,
        [double]$ElapsedSeconds
    )
    $processorCount = [Environment]::ProcessorCount
    if ($processorCount -lt 1) { $processorCount = 1 }
    if ($ElapsedSeconds -le 0) { $ElapsedSeconds = 0.001 }
    $cpuDelta = [double](Get-RooIndustriesPropertyValue $After 'cpuSeconds' 0) - [double](Get-RooIndustriesPropertyValue $Before 'cpuSeconds' 0)
    if ($cpuDelta -lt 0) { $cpuDelta = 0 }
    $averageCpuPercent = (($cpuDelta / $ElapsedSeconds) / $processorCount) * 100
    return [pscustomobject]@{
        elapsedRuntimeSeconds = [math]::Round($ElapsedSeconds, 3)
        cpuTimeDeltaSeconds = [math]::Round($cpuDelta, 6)
        averageCpuPercent = [math]::Round($averageCpuPercent, 4)
        processorCount = $processorCount
    }
}

function Resolve-RooIndustriesBackendBudgetProfilePath {
    param([string]$BudgetProfilePath)
    $defaultPath = Join-Path $PSScriptRoot '..\profiles\lightweight-governor-budget.profile.json'
    return Resolve-RooIndustriesPath $BudgetProfilePath $defaultPath
}

function Get-RooIndustriesBackendBudgetProfile {
    param([string]$BudgetProfilePath)
    $resolved = Resolve-RooIndustriesBackendBudgetProfilePath $BudgetProfilePath
    if (Test-Path -LiteralPath $resolved) {
        return [pscustomobject]@{
            path = $resolved
            profile = (Read-RooIndustriesJsonFile $resolved)
        }
    }
    return [pscustomobject]@{
        path = $resolved
        profile = $null
    }
}

function New-RooIndustriesBackendBudgetEvaluation {
    param(
        [object]$BudgetProfile,
        [double]$AverageCpuPercent,
        [int64]$PrivateBytes,
        [int64]$StateEntryCount,
        [bool]$PersistentUiProcessRequired
    )
    if ($null -eq $BudgetProfile) { return $null }
    $budgets = Get-RooIndustriesPropertyValue $BudgetProfile 'budgets' $null
    $cpuMax = [double](Get-RooIndustriesPropertyValue $budgets 'idleGovernorCpuAveragePercentMax' 0.5)
    $privateMax = [int64](Get-RooIndustriesPropertyValue $budgets 'governorPrivateBytesMax' 78643200)
    $stateMax = [int64](Get-RooIndustriesPropertyValue $budgets 'backendStateEntryCountMaxAfterValidation' 0)
    $idleWithinBudget = ($AverageCpuPercent -le $cpuMax)
    $privateWithinBudget = ($PrivateBytes -le $privateMax)
    $stateWithinBudget = ($StateEntryCount -le $stateMax)
    $uiWithinBudget = (-not $PersistentUiProcessRequired)
    return [pscustomobject]@{
        profileId = [string](Get-RooIndustriesPropertyValue $BudgetProfile 'profileId' 'lightweight-governor-budget')
        idleGovernorCpuAveragePercentMax = $cpuMax
        governorPrivateBytesMax = $privateMax
        backendStateEntryCountMaxAfterValidation = $stateMax
        persistentUiProcessRequired = $PersistentUiProcessRequired
        withinBudget = ($idleWithinBudget -and $privateWithinBudget -and $stateWithinBudget -and $uiWithinBudget)
        idleCpuWithinBudget = $idleWithinBudget
        privateBytesWithinBudget = $privateWithinBudget
        stateEntryCountWithinBudget = $stateWithinBudget
        persistentUiRequirementWithinBudget = $uiWithinBudget
    }
}

if (-not ('RooIndustriesGovernorHandle' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public sealed class RooIndustriesGovernorHandle : IDisposable {
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern SafeProcessHandle OpenProcess(uint access, bool inherit, int id);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetProcessTimes(
        SafeProcessHandle h, out long created, out long exited, out long kernel, out long user);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetProcessHandleCount(SafeProcessHandle h, out uint count);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool QueryFullProcessImageName(
        SafeProcessHandle h, int flags, System.Text.StringBuilder name, ref int size);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint WaitForSingleObject(SafeProcessHandle h, uint milliseconds);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool TerminateProcess(SafeProcessHandle h, uint code);
    [DllImport("shell32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CommandLineToArgvW(string line, out int count);
    [DllImport("kernel32.dll")]
    static extern IntPtr LocalFree(IntPtr memory);
    [DllImport("ntdll.dll")]
    static extern int NtQueryInformationProcess(SafeProcessHandle h, int kind, IntPtr buffer, int size, out int returned);
    [DllImport("ntdll.dll")]
    static extern int NtQueryInformationProcess(SafeProcessHandle h, int kind, long[] buffer, int size, out int returned);
    readonly SafeProcessHandle handle;
    public readonly int ProcessId;
    public readonly long CreationFileTime;
    public readonly string CommandLine;
    public readonly string ImagePath;
    RooIndustriesGovernorHandle(SafeProcessHandle opened, int id) {
        handle = opened;
        ProcessId = id;
        long created, exited, kernel, user;
        if (!GetProcessTimes(handle, out created, out exited, out kernel, out user))
            throw new System.ComponentModel.Win32Exception();
        CreationFileTime = created;
        var name = new System.Text.StringBuilder(32768);
        var size = name.Capacity;
        ImagePath = QueryFullProcessImageName(handle, 0, name, ref size) ? name.ToString() : "";
        var buffer = Marshal.AllocHGlobal(65536);
        try {
            int returned;
            var status = NtQueryInformationProcess(handle, 60, buffer, 65536, out returned);
            if (status != 0)
                throw new InvalidOperationException("The command line could not be read (NTSTATUS 0x" + status.ToString("X8") + ").");
            var length = (ushort)Marshal.ReadInt16(buffer) / 2;
            CommandLine = Marshal.PtrToStringUni(Marshal.ReadIntPtr(buffer, IntPtr.Size), length);
        } finally { Marshal.FreeHGlobal(buffer); }
    }
    public static RooIndustriesGovernorHandle Open(int id, bool terminate) {
        var opened = OpenProcess(0x00101000u | (terminate ? 1u : 0u), false, id);
        if (opened.IsInvalid) {
            var error = Marshal.GetLastWin32Error();
            if (error == 87) return null;
            throw new System.ComponentModel.Win32Exception(error);
        }
        try { return new RooIndustriesGovernorHandle(opened, id); }
        catch { opened.Dispose(); throw; }
    }
    public static string[] SplitArguments(string line) {
        if (string.IsNullOrEmpty(line)) return new string[0];
        int count;
        var list = CommandLineToArgvW(line, out count);
        if (list == IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
        try {
            var parts = new string[count];
            for (var i = 0; i < count; i++) parts[i] = Marshal.PtrToStringUni(Marshal.ReadIntPtr(list, i * IntPtr.Size));
            return parts;
        } finally { LocalFree(list); }
    }
    public bool Exited { get { return WaitForSingleObject(handle, 0) == 0; } }
    public double CpuSeconds {
        get {
            long created, exited, kernel, user;
            if (!GetProcessTimes(handle, out created, out exited, out kernel, out user))
                throw new System.ComponentModel.Win32Exception();
            return (kernel + user) / 10000000.0;
        }
    }
    public long[] MemoryCounters() {
        if (IntPtr.Size != 8) throw new PlatformNotSupportedException("Memory counters are read in 64-bit PowerShell.");
        var counters = new long[12];
        int returned;
        var status = NtQueryInformationProcess(handle, 3, counters, 96, out returned);
        if (status != 0)
            throw new InvalidOperationException("Memory counters could not be read (NTSTATUS 0x" + status.ToString("X8") + ").");
        return counters;
    }
    public int HandleCount() {
        uint count;
        if (!GetProcessHandleCount(handle, out count)) throw new System.ComponentModel.Win32Exception();
        return (int)count;
    }
    public bool Terminate() {
        if (!Exited && !TerminateProcess(handle, 1) && !Exited) return false;
        return WaitForSingleObject(handle, 10000) == 0;
    }
    public void Dispose() { handle.Dispose(); }
}
'@
}

function Test-RooIndustriesGovernorArguments {
    param([string]$CommandLine, [string]$PolicyRoot)
    $request = [IO.Path]::GetFullPath((Join-Path $PolicyRoot 'worker-request.json'))
    $parts = [RooIndustriesGovernorHandle]::SplitArguments($CommandLine)
    return $parts.Count -eq 3 -and $parts[1] -ceq 'policy-run' -and $parts[2] -ieq $request
}

function Test-RooIndustriesGovernorIdentity {
    param([object]$Governor, [string]$PolicyRoot, [string]$HostExecutable)
    $image = $Governor.ImagePath -ieq [IO.Path]::GetFullPath($HostExecutable)
    return $image -and (Test-RooIndustriesGovernorArguments $Governor.CommandLine $PolicyRoot) -and -not $Governor.Exited
}

function Open-RooIndustriesResidentGovernor {
    param([string]$PolicyRoot, [int]$ProcessId, [string]$CreationFileTime, [string]$HostExecutable, [switch]$Terminate)
    $governor = [RooIndustriesGovernorHandle]::Open($ProcessId, [bool]$Terminate)
    if ($null -eq $governor) { return $null }
    $same = [string]$governor.CreationFileTime -eq $CreationFileTime
    if ($same -and (Test-RooIndustriesGovernorIdentity $governor $PolicyRoot $HostExecutable)) { return $governor }
    $governor.Dispose()
    return $null
}

function Get-RooIndustriesResidentGovernors {
    param([string]$PolicyRoot, [string]$HostExecutable, [switch]$Terminate)
    $found = New-Object System.Collections.Generic.List[object]
    $errors = New-Object System.Collections.Generic.List[string]
    foreach ($row in @(Get-CimInstance Win32_Process -Filter "CommandLine LIKE '%policy-run%'" -ErrorAction Stop)) {
        try {
            if (-not (Test-RooIndustriesGovernorArguments ([string]$row.CommandLine) $PolicyRoot)) { continue }
            $governor = [RooIndustriesGovernorHandle]::Open([int]$row.ProcessId, [bool]$Terminate)
            if ($null -eq $governor) { continue }
            if (Test-RooIndustriesGovernorIdentity $governor $PolicyRoot $HostExecutable) {
                $found.Add($governor)
            } else {
                $governor.Dispose()
            }
        } catch {
            $errors.Add("process $($row.ProcessId): $($_.Exception.Message)")
        }
    }
    return [pscustomobject]@{ governors = $found.ToArray(); errors = $errors.ToArray() }
}

function Get-RooIndustriesGovernorMeasurement {
    param([object]$Governor)
    $counters = $Governor.MemoryCounters()
    return [pscustomobject]@{
        processId = $Governor.ProcessId
        processName = [IO.Path]::GetFileNameWithoutExtension($Governor.ImagePath)
        workingSetBytes = $counters[4]
        privateBytes = $counters[11]
        cpuSeconds = [math]::Round($Governor.CpuSeconds, 6)
        handleCount = $Governor.HandleCount()
        handleCountAvailable = $true
    }
}

function Get-RooIndustriesBackendStateEntryCount {
    param([string]$RepositoryRoot)
    $stateRoot = Join-Path $RepositoryRoot 'backend\state'
    if (-not (Test-Path -LiteralPath $stateRoot)) { return 0 }
    return @(Get-ChildItem -LiteralPath $stateRoot -Force -Recurse -ErrorAction SilentlyContinue).Count
}

function Get-RooIndustriesResidentHostStatusModel {
    param(
        [int]$ProcessId,
        [string]$Status,
        [string]$SessionId = $null,
        [object]$Footprint = $null,
        [object]$Bounds = $null,
        [object]$State = $null,
        [object]$DependencyProof = $null,
        [object[]]$Samples = @(),
        [string]$StartedAtUtc = $null,
        [string]$CompletedAtUtc = $null,
        [int]$PollCount = 0,
        [object[]]$Warnings = @(),
        [object[]]$Errors = @(),
        [object[]]$Logs = @()
    )
    $measurement = $null
    $live = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if ($live) { $measurement = Get-RooIndustriesBackendScriptProcessMeasurement $live }
    return [pscustomobject]@{
        actionId = 'backend.residentHost.status'
        schemaVersion = 1
        productName = $script:RooIndustriesProcessProductName
        capturedAtUtc = Get-RooIndustriesUtcStamp
        startedAtUtc = $StartedAtUtc
        completedAtUtc = $CompletedAtUtc
        status = $Status
        sessionId = $SessionId
        pollCount = $PollCount
        host = [pscustomobject]@{
            processId = $ProcessId
            processName = if ($measurement) { $measurement.processName } else { $null }
            executionMode = 'foregroundCli'
            serviceReady = $true
            serviceInstalled = $false
            serviceInstallActionPerformed = $false
            persistentUiProcessRequired = $false
        }
        footprint = $Footprint
        currentMeasurement = $measurement
        bounds = $Bounds
        state = $State
        dependencyProof = $DependencyProof
        samples = @(Get-RooIndustriesArray $Samples)
        warnings = @(Get-RooIndustriesArray $Warnings)
        errors = @(Get-RooIndustriesArray $Errors)
        logs = @(Get-RooIndustriesArray $Logs)
    }
}
