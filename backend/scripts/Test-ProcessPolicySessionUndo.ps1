$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
Set-RooIndustriesValidationNormalPriority
. (Join-Path $PSScriptRoot 'ProcessPolicy.Common.ps1')

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$failures = New-Object System.Collections.Generic.List[string]
$passes = New-Object System.Collections.Generic.List[string]

function Check([bool]$Condition, [string]$Message, [object]$Detail = $null) {
    if ($Condition) {
        $passes.Add($Message) | Out-Null
        Write-Host "PASS $Message"
    } else {
        $failures.Add($Message) | Out-Null
        Write-Host "FAIL $Message $(if ($null -ne $Detail) { $Detail | ConvertTo-Json -Depth 8 -Compress })"
    }
}

Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;

public static class RooIndustriesPolicyUndoReuse {
    public static Process Start(string exe, string args) {
        return Process.Start(new ProcessStartInfo(exe, args) { UseShellExecute = false, CreateNoWindow = true });
    }
}

public static class RooIndustriesPolicyUndoJob {
    [StructLayout(LayoutKind.Sequential)]
    struct BasicLimit {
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

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateJobObject(IntPtr attributes, string name);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetInformationJobObject(IntPtr job, int kind, ref BasicLimit info, int length);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr handle);

    public static IntPtr PinAffinity(IntPtr process, long mask) {
        IntPtr job = CreateJobObject(IntPtr.Zero, null);
        if (job == IntPtr.Zero) throw new Win32Exception();
        BasicLimit info = new BasicLimit { LimitFlags = 0x10, Affinity = new UIntPtr((ulong)mask) };
        if (!SetInformationJobObject(job, 2, ref info, Marshal.SizeOf(typeof(BasicLimit))) || !AssignProcessToJobObject(job, process)) {
            int error = Marshal.GetLastWin32Error();
            CloseHandle(job);
            throw new Win32Exception(error);
        }
        return job;
    }

    public static void Release(IntPtr job) {
        BasicLimit info = new BasicLimit();
        if (!SetInformationJobObject(job, 2, ref info, Marshal.SizeOf(typeof(BasicLimit)))) throw new Win32Exception();
    }
}

public static class RooIndustriesPolicyUndoSeal {
    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    struct TokenPrivilege { public int count; public long luid; public int attributes; }

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool ConvertStringSecurityDescriptorToSecurityDescriptor(string sddl, int revision, out IntPtr descriptor, IntPtr size);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool SetKernelObjectSecurity(IntPtr handle, int information, IntPtr descriptor);
    [DllImport("kernel32.dll")]
    static extern IntPtr LocalFree(IntPtr memory);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool LookupPrivilegeValue(string system, string name, out long luid);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool AdjustTokenPrivileges(IntPtr token, bool disableAll, ref TokenPrivilege state, int length, ref TokenPrivilege previous, out int returned);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr handle);

    public static void Deny(IntPtr process, uint access) {
        IntPtr descriptor;
        if (!ConvertStringSecurityDescriptorToSecurityDescriptor("D:(D;;0x" + access.ToString("X") + ";;;WD)(A;;0x1FFFFF;;;WD)", 1, out descriptor, IntPtr.Zero)) throw new Win32Exception();
        try { if (!SetKernelObjectSecurity(process, 4, descriptor)) throw new Win32Exception(); }
        finally { LocalFree(descriptor); }
    }

    public static int SetDebug(int attributes) {
        IntPtr token;
        if (!OpenProcessToken(new IntPtr(-1), 0x28, out token)) throw new Win32Exception();
        try {
            TokenPrivilege state = new TokenPrivilege { count = 1, attributes = attributes };
            if (!LookupPrivilegeValue(null, "SeDebugPrivilege", out state.luid)) throw new Win32Exception();
            TokenPrivilege previous = new TokenPrivilege();
            int returned;
            if (!AdjustTokenPrivileges(token, false, ref state, Marshal.SizeOf(typeof(TokenPrivilege)), ref previous, out returned)) throw new Win32Exception();
            return previous.count == 0 ? attributes : previous.attributes;
        } finally { CloseHandle(token); }
    }
}
'@

function Invoke-PolicyScript([string]$Name, [string[]]$Arguments) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = Join-RooIndustriesWindowsArguments (@('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot $Name)) + $Arguments)
    $psi.WorkingDirectory = $repoRoot
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    try {
        $out = $proc.StandardOutput.ReadToEndAsync()
        $err = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit(120000)) { try { $proc.Kill() } catch { }; throw "$Name timed out." }
        $proc.WaitForExit()
        try { return $out.Result | ConvertFrom-Json } catch { throw "$Name returned no JSON (exit $($proc.ExitCode)): $($err.Result)" }
    } finally {
        $proc.Dispose()
    }
}

function Write-PolicyJson([string]$Path, [object]$Value) {
    [IO.File]::WriteAllText($Path, ($Value | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding $false))
}

function New-PolicyProfile([string]$Name, [string[]]$Probes, [hashtable]$Controls, [string[]]$CommandLines = @()) {
    $path = Join-Path $liveRoot "$Name.json"
    Write-PolicyJson $path ([ordered]@{
        schemaVersion = 1; productName = 'Roo Industries Optimization Suite'; profileId = "policy-undo-$Name"; name = "Policy undo $Name"; profileKind = 'persistent-process-policy'; risk = 'low'
        protectedCatalogPath = (Join-Path $repoRoot 'backend\profiles\protected-processes.json')
        policy = [ordered]@{
            session = [ordered]@{ pollIntervalSeconds = 1; maxSessionDurationSeconds = 1 }
            safety = [ordered]@{ confirmedApplyRequiresRuleAllow = $true; confirmedApplyRequiresPathRoot = $true; confirmedApplyPathRoots = @($liveRoot) }
            protectedProcesses = @()
            rules = @([ordered]@{
                ruleId = "policy-undo-$Name"; enabled = $true; allowConfirmedApply = $true
                match = [ordered]@{ processNames = @($Probes | ForEach-Object { "RooIndustriesPolicyUndo$_.exe" }); commandLinePatterns = $CommandLines }
                controls = $Controls
                reason = "Policy undo $Name"; risk = 'low'
            })
        }
    })
    return $path
}

function Start-PolicySession([string]$Name, [string[]]$Probes, [hashtable]$Controls) {
    return Invoke-PolicyScript 'Start-ProcessPolicySession.ps1' @('-ProfilePath', (New-PolicyProfile $Name $Probes $Controls), '-PollIntervalSeconds', '1', '-MaxDurationSeconds', '1', '-StateRoot', (Join-Path $liveRoot "state-$Name"), '-ConfirmApply')
}

function Start-Probe([string]$Name) {
    $exe = Join-Path $liveRoot "RooIndustriesPolicyUndo$Name.exe"
    Copy-Item -LiteralPath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Destination $exe -Force
    $proc = Start-Process -FilePath $exe -ArgumentList (Join-RooIndustriesWindowsArguments @('-NoProfile', '-WindowStyle', 'Hidden', '-Command', "`$marker='policy-undo-$Name'; Start-Sleep -Seconds 300")) -WindowStyle Hidden -PassThru
    $probes.Add($proc) | Out-Null
    return $proc
}

function New-ControlProfile([string]$Name) {
    $path = Join-Path $liveRoot "$Name-controls.json"
    Write-PolicyJson $path ([ordered]@{
        schemaVersion = 1; productName = 'Roo Industries Optimization Suite'; profileId = "policy-undo-$($Name.ToLowerInvariant())"; name = "Policy undo $Name"; profileKind = 'process-controls'; risk = 'medium'
        protectedCatalogPath = (Join-Path $repoRoot 'backend\profiles\protected-processes.json')
        foregroundGame = [ordered]@{ ruleId = "policy-undo-$($Name.ToLowerInvariant())"; processNames = @("RooIndustriesPolicyUndo$Name.exe"); priorityClass = 'AboveNormal'; reason = "Policy undo $Name"; reasonCodes = @('LIVE_VALIDATION') }
        targetGames = @(); protectedCompanions = @(); protectedPreviewProcessNames = @(); safeCandidates = @(); rules = @()
        rollbackPolicy = [ordered]@{ supported = $true; scope = 'process-controls'; stateRoot = (Join-Path $liveRoot "state-$Name"); restoreOriginalPriorityClass = $true }
        safety = [ordered]@{ confirmedApplyChanges = @('PriorityClass'); continuousEnforcement = $true; runtimeService = $false }
    })
    return $path
}

function Start-PingProbe([string]$Name, [string]$Address) {
    $exe = Join-Path $liveRoot "RooIndustriesPolicyUndo$Name.exe"
    Copy-Item -LiteralPath "$env:SystemRoot\System32\PING.EXE" -Destination $exe -Force
    $proc = [RooIndustriesPolicyUndoReuse]::Start($exe, "-t $Address")
    $probes.Add($proc) | Out-Null
    return $proc
}

function Get-ProbeControls([System.Diagnostics.Process]$Process) {
    $state = Get-RooIndustriesProcessControlState $Process.Id $null $Process
    return "$($state.priorityClass)|$($state.affinityMask)|$($state.ioPriority)|$($state.memoryPriority)"
}

function Get-ProbePriority([System.Diagnostics.Process]$Process) {
    $Process.Refresh()
    return [string]$Process.PriorityClass
}

function Invoke-PolicyScriptHere([string]$Name, [hashtable]$Arguments) {
    $out = Join-Path $liveRoot "out-$([guid]::NewGuid().ToString('N')).json"
    $null = & (Join-Path $PSScriptRoot $Name) @Arguments -OutputPath $out
    return Get-Content -LiteralPath $out -Raw | ConvertFrom-Json
}

function Invoke-WithoutDebug([scriptblock]$Body) {
    $before = [RooIndustriesPolicyUndoSeal]::SetDebug(0)
    try { & $Body } finally { [RooIndustriesPolicyUndoSeal]::SetDebug($before -band 2) | Out-Null }
}

function global:Step-PolicyStopOrder {
    $order = $global:RooIndustriesPolicyStopOrder
    if ($order.held -ne 0) { return }
    $record = @(Get-ChildItem -LiteralPath $order.root -Recurse -Filter 'session.json' -ErrorAction SilentlyContinue)
    if ($record.Count -eq 0) { return }
    $order.seen++
    if ($order.seen -eq 3) { $config.maxSessionDurationSeconds = 0 }
    if ($order.seen -ne $order.at) { return }
    $order.fired = $true
    $order.stop = & $order.invoke 'Stop-ProcessPolicySession.ps1' @('-SessionPath', $record[0].FullName, '-ConfirmApply')
}

function global:Step-SessionStop([string]$At) {
    $order = $global:RooIndustriesSessionStop
    if ($order.fired -or $changed.Count -eq 0 -or ($At -eq 'waiting' -and $order.held -ne 0)) { return }
    if ($At -ne $order.when) { return }
    $order.seen++
    if ($order.seen -eq 1) { & $order.finish }
    if ($order.seen -ne $order.at) { return }
    $order.fired = $true
    $order.stop = & $order.start $order.script $sessionStatePath
    if ($At -eq 'waiting') { $order.stop.process.WaitForExit(60000) | Out-Null } else { $order.waited = -not $order.stop.process.WaitForExit(8000) }
}

function Start-SessionStop([string]$Script, [string]$SessionPath) {
    $out = Join-Path $liveRoot "stop-$([guid]::NewGuid().ToString('N')).json"
    $process = Start-Process -FilePath 'powershell.exe' -ArgumentList (Join-RooIndustriesWindowsArguments @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot $Script), '-SessionPath', $SessionPath, '-ConfirmApply', '-OutputPath', $out)) -WindowStyle Hidden -PassThru
    $probes.Add($process) | Out-Null
    return @{ process = $process; output = $out }
}

function Read-SessionStop([hashtable]$Stop) {
    Wait-RooIndustriesValidationProcess $Stop.process 60
    return Get-Content -LiteralPath $Stop.output -Raw | ConvertFrom-Json
}

function global:Lock-SessionFile([string[]]$Paths) {
    $locks = $global:RooIndustriesSessionLocks
    if ($locks.Count -gt 0) { return }
    foreach ($path in $Paths) { if (Test-Path -LiteralPath $path) { $locks.Add([IO.FileStream]::new($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)) } }
}

$resultLists = @{ governor = @('activeRestraints', 'restoredItems', 'skippedItems'); tune = @('restoredItems'); policy = @('activeApplications', 'restoredItems', 'skippedItems') }
$resultCounts = @{ governor = ' {0} restraint(s), {1} restore(s), {2} skip(s), and {3} active restraint(s).'; policy = ' {0} application(s), {2} skip(s), and {3} active application(s).' }
function Get-SessionResultFault([string]$Kind, [object]$Start, [int]$Entries = -1) {
    foreach ($name in $resultLists[$Kind]) {
        if ($Start.$name -isnot [array]) { "$name is not a list" }
        elseif ($Entries -ge 0 -and $Start.$name.Count -ne $Entries) { "$name has $($Start.$name.Count) of $Entries" }
        if ($Start.result.PSObject.Properties[$name] -and ($Start.result.$name -isnot [array] -or $Start.result.$name.Count -ne @($Start.$name).Count)) { "result.$name does not match" }
    }
    if ($resultCounts[$Kind]) {
        $counts = $resultCounts[$Kind] -f @($Start.changedItems).Count, @($Start.restoredItems).Count, @($Start.skippedItems).Count, @($Start.($resultLists[$Kind][0])).Count
        if (-not ([string]$Start.result.summary).EndsWith($counts)) { "summary is '$($Start.result.summary)'" }
    }
}

$global:RooIndustriesSessionLocks = New-Object System.Collections.Generic.List[IO.FileStream]
$liveRoot = Join-Path ([System.IO.Path]::GetTempPath()) "roo-industries-policy-undo-$([guid]::NewGuid().ToString('N'))"
$probes = New-Object System.Collections.Generic.List[System.Diagnostics.Process]
$job = [IntPtr]::Zero
$failJob = [IntPtr]::Zero
try {
    New-Item -ItemType Directory -Path $liveRoot -Force | Out-Null
    $gpuProbe = Start-Probe 'Gpu'
    $ioProbe = Start-Probe 'Io'
    $partialA = Start-Probe 'PartialA'
    $partialB = Start-Probe 'PartialB'
    $reuseProbe = Start-Probe 'Reuse'
    $sealedProbe = Start-Probe 'Sealed'
    $noStartProbe = Start-Probe 'NoStart'
    $ownProbe = Start-Probe 'Own'
    $keptProbe = Start-Probe 'Kept'
    $unreadProbe = Start-Probe 'Unread'
    $orderProbe = Start-Probe 'Order'
    $laterProbe = Start-Probe 'Later'
    $failProbe = Start-Probe 'Fail'
    $cimProbe = Start-PingProbe 'Cim' '127.0.0.2'
    $governorProbe = Start-PingProbe 'Governor' '127.0.0.1'
    $profileProbe = Start-PingProbe 'Profile' '127.0.0.1'
    $tuneProbe = Start-PingProbe 'Tune' '127.0.0.1'
    $stopProbes = @{ governor = (Start-PingProbe 'StopGovernor' '127.0.0.1'); tune = (Start-PingProbe 'StopTune' '127.0.0.1'); policy = (Start-PingProbe 'StopPolicy' '127.0.0.1') }
    Start-Sleep -Milliseconds 1500

    $gpuBefore = Get-RooIndustriesProcessGpuPriority $gpuProbe -ForControl
    Check ([bool]$gpuBefore.available) 'GPU priority of the probe is readable' $gpuBefore
    if ($gpuBefore.available) {
        $gpuTarget = if ([string]$gpuBefore.name -eq 'BelowNormal') { 'Normal' } else { 'BelowNormal' }
        $gpuStart = Start-PolicySession 'Gpu' @('Gpu') @{ gpuPriority = $gpuTarget }
        $gpuBackup = Get-Content -LiteralPath ([string]$gpuStart.backupManifestPath) -Raw | ConvertFrom-Json
        $gpuApplied = (Get-RooIndustriesProcessGpuPriority $gpuProbe -ForControl).name
        Check ([string]@($gpuBackup.snapshots)[0].originalGpuPriority -eq [string]$gpuBefore.name -and $gpuApplied -eq $gpuTarget) 'The policy backup records the GPU priority it changes' @{ backup = @($gpuBackup.snapshots)[0].originalGpuPriority; before = $gpuBefore.name; applied = $gpuApplied }
        $gpuStop = Invoke-PolicyScript 'Stop-ProcessPolicySession.ps1' @('-SessionPath', [string]$gpuStart.sessionPath, '-ConfirmApply')
        $gpuAfter = (Get-RooIndustriesProcessGpuPriority $gpuProbe -ForControl).name
        Check ($gpuAfter -eq $gpuBefore.name -and $gpuStop.status -eq 'completed') 'Stopping the policy session puts the original GPU priority back' @{ status = $gpuStop.status; after = $gpuAfter }
    }

    Set-RooIndustriesProcessIoPriority $ioProbe 'High' -Restoring
    $ioBefore = (Get-RooIndustriesProcessIoPriority $ioProbe).name
    $ioStart = Start-PolicySession 'Io' @('Io') @{ ioPriority = 'Low' }
    $ioApplied = (Get-RooIndustriesProcessIoPriority $ioProbe).name
    $ioStop = Invoke-PolicyScript 'Stop-ProcessPolicySession.ps1' @('-SessionPath', [string]$ioStart.sessionPath, '-ConfirmApply')
    $ioAfter = (Get-RooIndustriesProcessIoPriority $ioProbe).name
    Check ($ioBefore -eq 'High' -and $ioApplied -eq 'Low' -and $ioAfter -eq 'High' -and $ioStop.status -eq 'completed') 'Stopping the policy session puts a High I/O priority back' @{ before = $ioBefore; applied = $ioApplied; after = $ioAfter; status = $ioStop.status }

    $fullMask = [int64]$partialB.ProcessorAffinity
    Check ($fullMask -ne 1) 'The partial-restore probe can run on more than one CPU' $fullMask
    $partialStart = Start-PolicySession 'Partial' @('PartialA', 'PartialB') @{ affinityMask = 1 }
    $partialB.Refresh()
    $job = [RooIndustriesPolicyUndoJob]::PinAffinity($partialB.Handle, 1)
    $partialStop = Invoke-PolicyScript 'Stop-ProcessPolicySession.ps1' @('-SessionPath', [string]$partialStart.sessionPath, '-ConfirmApply')
    $partialStatus = Invoke-PolicyScript 'Get-ProcessPolicySessionStatus.ps1' @('-SessionPath', [string]$partialStart.sessionPath)
    $partialA.Refresh()
    $activePids = @(Get-RooIndustriesPropertyArray (Get-Content -LiteralPath ([string]$partialStart.sessionPath) -Raw | ConvertFrom-Json) 'activeApplications' | ForEach-Object { [int]$_.processId })
    Check ([int64]$partialA.ProcessorAffinity -eq $fullMask -and $partialStop.status -eq 'partial' -and $partialStop.restorable -eq $true) 'A partial policy restore reports partial and stays restorable' @{ status = $partialStop.status; restorable = $partialStop.restorable; affinityA = [int64]$partialA.ProcessorAffinity }
    Check ($partialStatus.restorable -eq $true -and $activePids.Count -eq 1 -and $activePids[0] -eq $partialB.Id) 'The session keeps undo only for the process whose restore failed' @{ restorable = $partialStatus.restorable; active = $activePids; failedPid = $partialB.Id }
    [RooIndustriesPolicyUndoJob]::Release($job)
    $retryStop = Invoke-PolicyScript 'Stop-ProcessPolicySession.ps1' @('-SessionPath', [string]$partialStart.sessionPath, '-ConfirmApply')
    $retryRecord = Get-Content -LiteralPath ([string]$partialStart.sessionPath) -Raw | ConvertFrom-Json
    $partialB.Refresh()
    Check ($partialStatus.restorable -eq $true -and [int64]$partialB.ProcessorAffinity -eq $fullMask -and $retryStop.status -eq 'completed' -and $retryRecord.restorable -eq $false -and @(Get-RooIndustriesPropertyArray $retryRecord 'activeApplications').Count -eq 0) 'A retry stop restores the process once its block is lifted and clears undo' @{ kept = $partialStatus.restorable; affinityB = [int64]$partialB.ProcessorAffinity; status = $retryStop.status; restorable = $retryRecord.restorable }

    $global:RooIndustriesSessionStop = @{ fired = $false; job = [IntPtr]::Zero; stop = $null; probe = $partialA; invoke = ${function:Invoke-PolicyScript} }
    $endedBreak = Set-PSBreakpoint -Command 'Write-PolicySessionStateWhileRunning' -Action {
        $order = $global:RooIndustriesSessionStop
        if ($order.fired -or $pollIndex -lt 2 -or $activeApplications.Count -ne 2) { return }
        $order.fired = $true
        $order.job = [RooIndustriesPolicyUndoJob]::PinAffinity($order.probe.Handle, 1)
        $order.stop = & $order.invoke 'Stop-ProcessPolicySession.ps1' @('-SessionPath', $sessionStatePath, '-ConfirmApply')
    }
    try { $endedStart = Invoke-PolicyScriptHere 'Start-ProcessPolicySession.ps1' @{ ProfilePath = (New-PolicyProfile 'Ended' @('PartialA', 'PartialB') @{ affinityMask = 1 }); PollIntervalSeconds = 1; MaxDurationSeconds = 60; StateRoot = (Join-Path $liveRoot 'state-Ended'); ConfirmApply = $true } }
    finally {
        Remove-PSBreakpoint -Breakpoint $endedBreak
        $endedOrder = $global:RooIndustriesSessionStop
        if ($endedOrder.job -ne [IntPtr]::Zero) { [RooIndustriesPolicyUndoJob]::Release($endedOrder.job); [RooIndustriesPolicyUndoJob]::CloseHandle($endedOrder.job) | Out-Null }
    }
    $endedFaults = @(Get-SessionResultFault 'policy' $endedStart)
    $endedRetry = Invoke-PolicyScript 'Stop-ProcessPolicySession.ps1' @('-SessionPath', [string]$endedStart.sessionPath, '-ConfirmApply')
    $partialA.Refresh()
    $partialB.Refresh()
    Check ($endedOrder.fired -and $endedOrder.stop.status -eq 'partial' -and $endedStart.sessionStatus -eq 'completed' -and $endedStart.restorable -eq $true -and @($endedStart.activeApplications).Count -eq 1 -and $endedStart.activeApplications[0].processId -eq $partialA.Id -and $endedFaults.Count -eq 0 -and $endedRetry.status -eq 'completed' -and [int64]$partialA.ProcessorAffinity -eq $fullMask -and [int64]$partialB.ProcessorAffinity -eq $fullMask) 'A partial stop ends a running session, which reports what is left, and undo still works for that' @{ fired = $endedOrder.fired; stop = $endedOrder.stop.status; session = $endedStart.sessionStatus; restorable = $endedStart.restorable; active = @($endedStart.activeApplications); faults = $endedFaults; retry = $endedRetry.status }

    $reuseStart = Start-PolicySession 'Reuse' @('Reuse') @{ priorityClass = 'BelowNormal' }
    $reuseBackupPath = [string]$reuseStart.backupManifestPath
    $reuseBackup = Get-Content -LiteralPath $reuseBackupPath -Raw | ConvertFrom-Json
    $savedStart = [string]@($reuseBackup.snapshots)[0].startTimeUtc
    @($reuseBackup.snapshots)[0].startTimeUtc = [datetime]::Parse($savedStart).ToUniversalTime().AddMinutes(-5).ToString('o')
    Write-PolicyJson $reuseBackupPath $reuseBackup
    $reuseStop = Invoke-PolicyScript 'Stop-ProcessPolicySession.ps1' @('-BackupPath', $reuseBackupPath, '-StateRoot', (Join-Path $liveRoot 'state-Reuse'), '-ConfirmApply')
    $reuseAfter = Get-ProbePriority $reuseProbe
    Check ($reuseAfter -eq 'BelowNormal' -and @($reuseStop.restoredItems).Count -eq 0) 'A process at a reused PID with a different start time is left alone' @{ after = $reuseAfter; restored = @($reuseStop.restoredItems).Count }

    $sealedStart = Start-PolicySession 'Sealed' @('Sealed') @{ priorityClass = 'BelowNormal' }
    $null = $sealedProbe.Handle
    [RooIndustriesPolicyUndoSeal]::Deny($sealedProbe.Handle, 0x200)
    $sealedStop = Invoke-WithoutDebug { Invoke-PolicyScriptHere 'Stop-ProcessPolicySession.ps1' @{ SessionPath = [string]$sealedStart.sessionPath; ConfirmApply = $true } }
    $sealedRecord = Get-Content -LiteralPath ([string]$sealedStart.sessionPath) -Raw | ConvertFrom-Json
    $sealedActive = @(Get-RooIndustriesPropertyArray $sealedRecord 'activeApplications' | ForEach-Object { [int]$_.processId })
    $sealedReason = [string]@($sealedStop.skippedItems)[0].reason
    Check ($sealedStop.restorable -eq $true -and $sealedRecord.restorable -eq $true -and $sealedActive -contains $sealedProbe.Id -and $sealedReason -eq 'Live process identity could not be verified.' -and (Get-ProbePriority $sealedProbe) -eq 'BelowNormal') 'A stop keeps undo for a running process whose identity it cannot verify' @{ restorable = $sealedStop.restorable; record = $sealedRecord.restorable; active = $sealedActive; reason = $sealedReason }

    $tuneStart = Invoke-PolicyScript 'Start-GameTuneSession.ps1' @('-ProfilePath', (New-ControlProfile 'Tune'), '-TargetGameProcessName', 'RooIndustriesPolicyUndoTune.exe', '-PollIntervalSeconds', '1', '-MaxDurationSeconds', '1', '-StateRoot', (Join-Path $liveRoot 'state-Tune'), '-ConfirmApply')
    $tuneApplied = Get-ProbePriority $tuneProbe
    [RooIndustriesPolicyUndoSeal]::Deny($tuneProbe.Handle, 0x200)
    $tuneStop = Invoke-WithoutDebug { Invoke-PolicyScriptHere 'Stop-GameTuneSession.ps1' @{ SessionPath = [string]$tuneStart.sessionPath; ConfirmApply = $true } }
    Check ($tuneApplied -eq 'AboveNormal' -and (Get-ProbePriority $tuneProbe) -eq 'AboveNormal' -and $tuneStop.restorable -eq $true -and ($tuneStop | ConvertTo-Json -Depth 20) -like '*Live process identity could not be verified.*') 'A game tune stop keeps undo for a running process it cannot hold open' @{ applied = $tuneApplied; after = (Get-ProbePriority $tuneProbe); restorable = $tuneStop.restorable; skipped = @($tuneStop.skippedItems) }

    $profileApply = Invoke-PolicyScript 'Apply-ProcessProfile.ps1' @('-ProfilePath', (New-ControlProfile 'Profile'), '-TargetGameProcessName', 'RooIndustriesPolicyUndoProfile.exe', '-StateRoot', (Join-Path $liveRoot 'state-Profile'), '-ConfirmApply')
    $profileApplied = Get-ProbePriority $profileProbe
    [RooIndustriesPolicyUndoSeal]::Deny($profileProbe.Handle, 0x200)
    $profileRestore = Invoke-WithoutDebug { Invoke-PolicyScriptHere 'Restore-ProcessProfileBackup.ps1' @{ BackupPath = [string]$profileApply.backup.location; ConfirmApply = $true } }
    Check ($profileApplied -eq 'AboveNormal' -and (Get-ProbePriority $profileProbe) -eq 'AboveNormal' -and $profileRestore.result.restorePendingCount -ge 1 -and ($profileRestore | ConvertTo-Json -Depth 20) -like '*Live process identity could not be verified.*') 'A profile restore keeps undo for a running process it cannot hold open' @{ applied = $profileApplied; after = (Get-ProbePriority $profileProbe); pending = $profileRestore.result.restorePendingCount; skipped = @($profileRestore.skippedItems) }

    $governorProfile = Get-Content -LiteralPath (Join-Path $repoRoot 'backend\profiles\probalance-governor.profile.json') -Raw | ConvertFrom-Json
    $governorProfile.profileId = 'policy-undo-governor'
    $governorProfile.protectedCatalogPath = Join-Path $repoRoot 'backend\profiles\protected-processes.json'
    $governorProfile.governor.candidateSelectors = @([pscustomobject]@{ ruleId = 'policy-undo-governor'; enabled = $true; match = @{ processNames = @('RooIndustriesPolicyUndoGovernor.exe') } })
    $governorProfile.governor.thresholds.totalCpuPressureThresholdPercent = 0
    $governorProfile.governor.thresholds.perProcessCpuThresholdPercent = 0
    $governorProfile.governor.thresholds.timeOverThresholdSeconds = 0
    $governorProfile.governor.thresholds.minimumRestraintSeconds = 120
    $governorProfilePath = Join-Path $liveRoot 'governor.json'
    Write-PolicyJson $governorProfilePath $governorProfile
    $governorBefore = Get-ProbeControls $governorProbe
    $governorStart = Invoke-PolicyScript 'Start-ProcessGovernorSession.ps1' @('-ProfilePath', $governorProfilePath, '-StateRoot', (Join-Path $liveRoot 'state-Governor'), '-ConfirmApply', '-MaxDurationSeconds', '3', '-PollIntervalSeconds', '1', '-SampleIntervalMilliseconds', '250')
    $governorBackupPath = [string]$governorStart.backup.location
    $governorBackup = Get-Content -LiteralPath $governorBackupPath -Raw | ConvertFrom-Json
    $governorSnapshot = @($governorBackup.snapshots)[0]
    foreach ($holder in @($governorSnapshot, $governorSnapshot.currentState)) {
        foreach ($name in @('processStartTimeUtc', 'startTimeUtc')) { if ($null -ne $holder -and $null -ne $holder.PSObject.Properties[$name]) { $holder.$name = $null } }
    }
    Write-PolicyJson $governorBackupPath $governorBackup
    $governorApplied = Get-ProbeControls $governorProbe
    $governorStop = Invoke-PolicyScript 'Stop-ProcessGovernorSession.ps1' @('-BackupPath', $governorBackupPath, '-StateRoot', (Join-Path $liveRoot 'state-Governor'), '-ConfirmApply')
    $governorReason = @($governorStop.errors | Where-Object { $_.message.Contains($governorBackupPath) -and $_.message -like '*Live process start time could not be verified. Invalid processStartTimeUtc*' })
    Check ($governorApplied -ne $governorBefore -and (Get-ProbeControls $governorProbe) -eq $governorApplied -and $governorReason.Count -eq 1 -and $governorStop.status -eq 'failed' -and $governorStop.changedItems.Count -eq 0 -and $governorStop.restorable -eq $true) 'A governor stop keeps undo and names the reason when the saved start time is missing' @{ before = $governorBefore; applied = $governorApplied; after = (Get-ProbeControls $governorProbe); restorable = $governorStop.restorable; skipped = @($governorStop.skippedItems) }

    $noStartStart = Start-PolicySession 'NoStart' @('NoStart') @{ priorityClass = 'BelowNormal' }
    $noStartBackup = Get-Content -LiteralPath ([string]$noStartStart.backupManifestPath) -Raw | ConvertFrom-Json
    @($noStartBackup.snapshots)[0].startTimeUtc = $null
    Write-PolicyJson ([string]$noStartStart.backupManifestPath) $noStartBackup
    $noStartStop = Invoke-PolicyScript 'Stop-ProcessPolicySession.ps1' @('-SessionPath', [string]$noStartStart.sessionPath, '-ConfirmApply')
    $noStartReason = [string]$noStartStop.errors[0].message
    Check ($noStartReason.Contains($noStartStart.backupManifestPath) -and $noStartReason -like '*Live process start time could not be verified. Invalid startTimeUtc*' -and $noStartStop.status -eq 'failed' -and $noStartStop.changedItems.Count -eq 0 -and $noStartStop.restorable -eq $true) 'A start time that cannot be checked is reported as unverified, not as a different process' @{ reason = $noStartReason; restorable = $noStartStop.restorable }

    $snapshotScript = Join-Path $PSScriptRoot 'ProcessPolicy.Common.ps1'
    $itemsLine = @(Select-String -LiteralPath $snapshotScript -Pattern '^\s*\$items = New-Object System\.Collections\.Generic\.List\[object\]')[0].LineNumber
    $cimExe = Join-Path $liveRoot 'RooIndustriesPolicyUndoCim.exe'
    $global:RooIndustriesPolicyCimReuse = @{ probe = $cimProbe; exe = $cimExe; done = $false; rowMoved = $false; reused = $null; pid = $cimProbe.Id; probes = $probes }
    $cimControl = [RooIndustriesPolicyUndoReuse]::Start($cimExe, '-t 127.0.0.2')
    $probes.Add($cimControl) | Out-Null
    $cimAction = {
        $reuse = $global:RooIndustriesPolicyCimReuse
        if ($reuse.done) { return }
        $reuse.done = $true
        $reuse.probe.Kill()
        $reuse.probe.WaitForExit(5000) | Out-Null
        $reuse.probe.Dispose()
        $reuse.reused = [RooIndustriesPolicyUndoReuse]::Start($reuse.exe, '-t 127.0.0.3')
        $reuse.probes.Add($reuse.reused) | Out-Null
        $row = $cimById[$reuse.pid]
        $cimById[$reuse.reused.Id] = $row
        $reuse.rowMoved = $null -ne $row -and ([string]$row.CommandLine).Contains('127.0.0.2')
    }
    $cimBreak = Set-PSBreakpoint -Script $snapshotScript -Line $itemsLine -Action $cimAction
    try {
        try {
            $cimStart = Invoke-PolicyScriptHere 'Start-ProcessPolicySession.ps1' @{ ProfilePath = (New-PolicyProfile 'Cim' @('Cim') @{ priorityClass = 'BelowNormal' } @('*127.0.0.2*')); PollIntervalSeconds = 1; MaxDurationSeconds = 1; StateRoot = (Join-Path $liveRoot 'state-Cim'); IncludeCommandLine = $true; ConfirmApply = $true }
        } finally { Remove-PSBreakpoint -Breakpoint $cimBreak }
        $cimReuse = $global:RooIndustriesPolicyCimReuse
        $cimReused = $cimReuse.reused
        $cimPriority = if ($cimReused) { Get-ProbePriority $cimReused }
        $cimControlPriority = Get-ProbePriority $cimControl
        $cimChanged = @($cimStart.changedItems | ForEach-Object { [int]$_.processId })
    } finally {
        $cimSession = @(Get-ChildItem -LiteralPath (Join-Path $liveRoot 'state-Cim') -Recurse -Filter 'session.json' -ErrorAction SilentlyContinue)[0]
        $cimStop = if ($cimSession) { try { Invoke-PolicyScript 'Stop-ProcessPolicySession.ps1' @('-SessionPath', $cimSession.FullName, '-ConfirmApply') } catch { @{ status = $_.Exception.Message } } } else { @{ status = 'no session.json was written' } }
    }
    Check ($cimReuse.rowMoved -and $cimPriority -eq 'Normal' -and $cimControlPriority -eq 'BelowNormal' -and $cimChanged -contains $cimControl.Id -and @($cimChanged -ne $cimControl.Id).Count -eq 0 -and $cimStop.status -eq 'completed') 'A process that takes over a matched PID after the command line query is not changed by a rule that matched the old command line' @{ hookRan = $cimReuse.done; rowMoved = $cimReuse.rowMoved; matchedPid = $cimReuse.pid; takeoverPid = $(if ($cimReused) { $cimReused.Id }); controlPid = $cimControl.Id; changedPids = $cimChanged; priority = $cimPriority; controlPriority = $cimControlPriority; status = $cimStart.status; stopStatus = $cimStop.status }

    $guardedProbe = [RooIndustriesPolicyUndoReuse]::Start($cimExe, '-t 127.0.0.2')
    $probes.Add($guardedProbe) | Out-Null
    $global:RooIndustriesPolicyCimReuse = @{ probe = $guardedProbe; exe = $cimExe; done = $false; rowMoved = $false; reused = $null; pid = $guardedProbe.Id; probes = $probes }
    $guardedBreak = Set-PSBreakpoint -Variable items -Mode Write -Action $cimAction
    try { $guardedItems = Get-RooIndustriesProcessPolicySnapshot -IncludeCommandLine } finally { Remove-PSBreakpoint -Breakpoint $guardedBreak }
    $guarded = $global:RooIndustriesPolicyCimReuse
    $guardedLine = [string]@($guardedItems | Where-Object { $guarded.reused -and $_.pid -eq $guarded.reused.Id })[0].commandLine
    Check ($guarded.rowMoved -and $guardedLine.Contains('127.0.0.3')) 'A process that takes over a matched PID gets its own command line, not the old one' @{ hookRan = $guarded.done; rowMoved = $guarded.rowMoved; takeoverPid = $(if ($guarded.reused) { $guarded.reused.Id }); commandLine = $guardedLine }

    $guardedSnapshot = ${function:Get-RooIndustriesProcessPolicySnapshot}.ToString()
    $unguardedSnapshot = $guardedSnapshot -replace '(?m)^\s*try \{ if \(\[Math\]::Abs\(\$cim\.CreationDate.*$', ''
    $global:RooIndustriesPolicyCimReuse = @{ probe = $cimControl; exe = $cimExe; done = $false; rowMoved = $false; reused = $null; pid = $cimControl.Id; probes = $probes }
    $unguardedBreak = Set-PSBreakpoint -Variable items -Mode Write -Action $cimAction
    try { $unguardedItems = & ([scriptblock]::Create($unguardedSnapshot)) -IncludeCommandLine } finally { Remove-PSBreakpoint -Breakpoint $unguardedBreak }
    $unguarded = $global:RooIndustriesPolicyCimReuse
    $unguardedLine = [string]@($unguardedItems | Where-Object { $unguarded.reused -and $_.pid -eq $unguarded.reused.Id })[0].commandLine
    Check ($unguardedSnapshot -ne $guardedSnapshot -and $unguarded.rowMoved -and $unguardedLine.Contains('127.0.0.2')) 'Without the start time check, a process that takes over a matched PID would carry the old command line' @{ guardRemoved = ($unguardedSnapshot -ne $guardedSnapshot); hookRan = $unguarded.done; rowMoved = $unguarded.rowMoved; takeoverPid = $(if ($unguarded.reused) { $unguarded.reused.Id }); commandLine = $unguardedLine }

    Set-RooIndustriesProcessGpuPriority $laterProbe 'BelowNormal'
    $laterRoot = Join-Path $liveRoot 'state-Later'
    $laterScript = Join-Path $liveRoot 'later.ps1'
    [IO.File]::WriteAllText($laterScript, @'
param([string]$Scripts, [string]$ProfilePath, [string]$StateRoot, [int]$ProbeId)
$ErrorActionPreference = 'Stop'
. (Join-Path $Scripts 'ProcessPolicy.Common.ps1')
$start = Join-Path $Scripts 'Start-ProcessPolicySession.ps1'
$global:LaterProbe = Get-Process -Id $ProbeId
$global:LaterMoved = $false
$null = Set-PSBreakpoint -Command 'Exit-RooIndustriesGovernorGate' -Action {
    $global:LaterProbe.Refresh()
    if (-not $global:LaterMoved -and [string]$global:LaterProbe.PriorityClass -eq 'BelowNormal') { $global:LaterMoved = $true; Set-RooIndustriesProcessGpuPriority $global:LaterProbe 'Normal' }
}
$null = Set-PSBreakpoint -Script $start -Line @(Select-String -LiteralPath $start -Pattern '^\s*if \(\$appliedControls\.Count')[0].LineNumber -Action {
    if ($global:LaterMoved -and (Get-RooIndustriesProcessGpuPriority $global:LaterProbe -ForControl).name -eq 'BelowNormal') { Stop-Process -Id $PID -Force }
}
& $start -ProfilePath $ProfilePath -PollIntervalSeconds 1 -MaxDurationSeconds 20 -StateRoot $StateRoot -ConfirmApply | Out-Null
'@, (New-Object System.Text.UTF8Encoding $false))
    $laterChild = Start-Process -FilePath 'powershell.exe' -ArgumentList (Join-RooIndustriesWindowsArguments @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $laterScript, '-Scripts', $PSScriptRoot, '-ProfilePath', (New-PolicyProfile 'Later' @('Later') @{ priorityClass = 'BelowNormal'; gpuPriority = 'BelowNormal' }), '-StateRoot', $laterRoot, '-ProbeId', $laterProbe.Id)) -WindowStyle Hidden -PassThru -Wait
    $laterApplied = (Get-RooIndustriesProcessGpuPriority $laterProbe -ForControl).name
    $laterRecord = @(Get-ChildItem -LiteralPath $laterRoot -Recurse -Filter 'session.json')[0]
    $laterStop = Invoke-PolicyScript 'Stop-ProcessPolicySession.ps1' @('-SessionPath', $laterRecord.FullName, '-ConfirmApply')
    $laterAfter = (Get-RooIndustriesProcessGpuPriority $laterProbe -ForControl).name
    Check ($laterChild.ExitCode -ne 0 -and $laterApplied -eq 'BelowNormal' -and $laterAfter -eq 'Normal' -and (Get-ProbePriority $laterProbe) -eq 'Normal' -and $laterStop.status -eq 'completed') 'A control first needed on a later poll is applied and undone even when the session dies right after applying it' @{ exit = $laterChild.ExitCode; applied = $laterApplied; after = $laterAfter; priority = (Get-ProbePriority $laterProbe); status = $laterStop.status }

    $failMask = [int64]$failProbe.ProcessorAffinity
    Check (($failMask -band 3) -eq 3) 'The failed-apply probe can run on the first two CPUs' $failMask
    $failJob = [RooIndustriesPolicyUndoJob]::PinAffinity($failProbe.Handle, 1)
    $failStart = Start-PolicySession 'Fail' @('Fail') @{ affinityMask = 2 }
    $failProbe.Refresh()
    $failApplied = [int64]$failProbe.ProcessorAffinity
    [RooIndustriesPolicyUndoJob]::Release($failJob)
    $failProbe.ProcessorAffinity = [IntPtr]2
    $failStop = Invoke-PolicyScript 'Stop-ProcessPolicySession.ps1' @('-SessionPath', [string]$failStart.sessionPath, '-ConfirmApply')
    $failProbe.Refresh()
    Check ($failApplied -eq 1 -and [int64]$failProbe.ProcessorAffinity -eq 2) 'A stop leaves alone a control the session tried but failed to change' @{ applied = $failApplied; affinity = [int64]$failProbe.ProcessorAffinity; status = $failStop.status }

    $ownStart = Start-PolicySession 'Own' @('Own', 'Kept') @{ priorityClass = 'BelowNormal' }
    $ownMask = [int64]$ownProbe.ProcessorAffinity
    $ownProbe.ProcessorAffinity = [IntPtr]1
    $keptProbe.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::High
    $ownStop = Invoke-PolicyScript 'Stop-ProcessPolicySession.ps1' @('-SessionPath', [string]$ownStart.sessionPath, '-ConfirmApply')
    $ownProbe.Refresh()
    $keptWarning = @($ownStop.warnings | Where-Object { $_.code -eq 'PROCESS_POLICY_RESTORE_KEPT_EXTERNAL' -and [string]$_.message -like '*priorityClass*' })
    Check ($ownMask -ne 1 -and (Get-ProbePriority $ownProbe) -eq 'Normal' -and [int64]$ownProbe.ProcessorAffinity -eq 1 -and (Get-ProbePriority $keptProbe) -eq 'High' -and $keptWarning.Count -eq 1) 'A stop restores only what the session changed and keeps a later change, naming it' @{ ownPriority = (Get-ProbePriority $ownProbe); ownAffinity = [int64]$ownProbe.ProcessorAffinity; kept = (Get-ProbePriority $keptProbe); warnings = @($ownStop.warnings) }

    $startPath = Join-Path $PSScriptRoot 'Start-ProcessPolicySession.ps1'
    $originalLine = @(Select-String -LiteralPath $startPath -Pattern '^\s*\$originalState = ')[0].LineNumber
    $unreadBreak = Set-PSBreakpoint -Script $startPath -Line ($originalLine + 1) -Action { (Get-Variable originalState -ErrorAction Stop).Value.priorityClass = $null }
    try {
        $unreadStart = Invoke-PolicyScriptHere 'Start-ProcessPolicySession.ps1' @{ ProfilePath = (New-PolicyProfile 'Unread' @('Unread') @{ priorityClass = 'BelowNormal' }); PollIntervalSeconds = 1; MaxDurationSeconds = 1; StateRoot = (Join-Path $liveRoot 'state-Unread'); ConfirmApply = $true }
    } finally { Remove-PSBreakpoint -Breakpoint $unreadBreak }
    $unreadReason = @($unreadStart.skippedItems | Where-Object { [string]$_.reason -like '*priorityClass: its original value could not be read*' })
    Check ((Get-ProbePriority $unreadProbe) -eq 'Normal' -and $unreadReason.Count -ge 1 -and $unreadStart.restorable -eq $false) 'A control whose original value cannot be read is not changed' @{ priority = (Get-ProbePriority $unreadProbe); skipped = @($unreadStart.skippedItems); restorable = $unreadStart.restorable }

    $orderProfile = New-PolicyProfile 'Order' @('Order') @{ priorityClass = 'BelowNormal' }
    $orderBad = New-Object System.Collections.Generic.List[object]
    $orderRuns = 0
    $orderBreaks = @(
        (Set-PSBreakpoint -Command 'Enter-RooIndustriesGovernorGate' -Action { Step-PolicyStopOrder; $global:RooIndustriesPolicyStopOrder.held++ }),
        (Set-PSBreakpoint -Command 'Exit-RooIndustriesGovernorGate' -Action { $global:RooIndustriesPolicyStopOrder.held-- }),
        (Set-PSBreakpoint -Command 'Write-PolicySessionState' -Action { Step-PolicyStopOrder }))
    try {
        for ($at = 1; $at -le 6; $at++) {
            $orderRoot = Join-Path $liveRoot "state-Order-$at"
            $global:RooIndustriesPolicyStopOrder = @{ at = $at; seen = 0; held = 0; fired = $false; root = $orderRoot; stop = $null; invoke = ${function:Invoke-PolicyScript} }
            $orderStart = Invoke-PolicyScriptHere 'Start-ProcessPolicySession.ps1' @{ ProfilePath = $orderProfile; PollIntervalSeconds = 1; MaxDurationSeconds = 300; StateRoot = $orderRoot; ConfirmApply = $true }
            $order = $global:RooIndustriesPolicyStopOrder
            if (-not $order.fired) {
                $null = Invoke-PolicyScript 'Stop-ProcessPolicySession.ps1' @('-SessionPath', [string]$orderStart.sessionPath, '-ConfirmApply')
                break
            }
            $orderRuns++
            $orderRecord = Get-Content -LiteralPath ([string]$orderStart.sessionPath) -Raw | ConvertFrom-Json
            $orderPriority = Get-ProbePriority $orderProbe
            $orderFaults = @(Get-SessionResultFault 'policy' $orderStart)
            if ($order.stop.status -ne 'completed' -or $orderPriority -ne 'Normal' -or $orderRecord.sessionStatus -eq 'running' -or $orderRecord.restorable -ne $false -or @(Get-RooIndustriesPropertyArray $orderRecord 'activeApplications').Count -ne 0 -or $orderStart.restorable -ne $false -or $orderFaults.Count -ne 0) {
                $orderBad.Add([pscustomobject]@{ at = $at; stop = $order.stop.status; priority = $orderPriority; record = $orderRecord.sessionStatus; restorable = $orderRecord.restorable; startRestorable = $orderStart.restorable; faults = $orderFaults }) | Out-Null
            }
            $orderProbe.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::Normal
        }
    } finally { $orderBreaks | Remove-PSBreakpoint }
    Check ($orderRuns -eq 5 -and $orderBad.Count -eq 0) 'A stop that arrives at any point of a running session loop ends it, keeps the restore and is never overwritten' @{ runs = $orderRuns; bad = @($orderBad.ToArray()) }

    $governorProfile.governor.candidateSelectors[0].match.processNames = @('RooIndustriesPolicyUndoStopGovernor.exe')
    $stopGovernorProfile = Join-Path $liveRoot 'stop-governor.json'
    Write-PolicyJson $stopGovernorProfile $governorProfile
    $stopKinds = @(
        @{ name = 'governor'; start = 'Start-ProcessGovernorSession.ps1'; stop = 'Stop-ProcessGovernorSession.ps1'; write = 'Write-GovernorSessionState'; json = 'Write-RooIndustriesProcessGovernorJsonFile'; finish = { $config.maxSessionDurationSeconds = 0 }
            arguments = @{ ProfilePath = $stopGovernorProfile; SampleIntervalMilliseconds = 250 } },
        @{ name = 'tune'; start = 'Start-GameTuneSession.ps1'; stop = 'Stop-GameTuneSession.ps1'; write = 'Write-SessionState'; json = 'Write-RooIndustriesGameTuneJsonFile'; finish = { (Get-Variable MaxDurationSeconds).Value = 1 }
            arguments = @{ ProfilePath = (New-ControlProfile 'StopTune'); TargetGameProcessName = 'RooIndustriesPolicyUndoStopTune.exe' } },
        @{ name = 'policy'; start = 'Start-ProcessPolicySession.ps1'; stop = 'Stop-ProcessPolicySession.ps1'; json = 'Write-RooIndustriesProcessPolicyJsonFile'
            arguments = @{ ProfilePath = (New-PolicyProfile 'StopPolicy' @('StopPolicy') @{ priorityClass = 'BelowNormal' }) } })
    foreach ($kind in $stopKinds) {
        $stopProbe = $stopProbes[$kind.name]
        $kindArguments = $kind.arguments + @{ PollIntervalSeconds = 1; MaxDurationSeconds = 60; ConfirmApply = $true }
        foreach ($when in @(if ($kind.write) { 'waiting', 'saving' })) {
            $stopBad = New-Object System.Collections.Generic.List[object]
            $stopRuns = 0
            $stopBreaks = @(
                (Set-PSBreakpoint -Command 'Enter-RooIndustriesGovernorGate' -Action { Step-SessionStop 'waiting'; $global:RooIndustriesSessionStop.held++ }),
                (Set-PSBreakpoint -Command 'Exit-RooIndustriesGovernorGate' -Action { $global:RooIndustriesSessionStop.held-- }),
                (Set-PSBreakpoint -Command $kind.write -Action { Step-SessionStop 'waiting'; if ($pollChanged.Count -gt 0 -or $state.sessionStatus -ne 'running') { Step-SessionStop 'saving' } }))
            try {
                for ($at = 1; $at -le 5; $at++) {
                    $global:RooIndustriesSessionStop = @{ when = $when; at = $at; seen = 0; held = 0; fired = $false; waited = $null; stop = $null; script = $kind.stop; finish = $kind.finish; start = ${function:Start-SessionStop} }
                    $stopStart = Invoke-PolicyScriptHere $kind.start ($kindArguments + @{ StateRoot = (Join-Path $liveRoot "state-$($kind.name)-$when-$at") })
                    $order = $global:RooIndustriesSessionStop
                    if (-not $order.fired) {
                        $null = Invoke-PolicyScript $kind.stop @('-SessionPath', [string]$stopStart.sessionPath, '-ConfirmApply')
                        break
                    }
                    $stopRuns++
                    $stopResult = Read-SessionStop $order.stop
                    $stopRecord = Get-Content -LiteralPath ([string]$stopStart.sessionPath) -Raw | ConvertFrom-Json
                    $stopPriority = Get-ProbePriority $stopProbe
                    $stopFaults = @(Get-SessionResultFault $kind.name $stopStart)
                    if ($stopResult.status -ne 'completed' -or $stopPriority -ne 'Normal' -or $stopRecord.sessionStatus -ne 'completed' -or $stopRecord.restorable -ne $false -or @($stopRecord.restoredItems).Count -ne 1 -or ($when -eq 'waiting' -and $stopStart.restorable -ne $false) -or $order.waited -eq $false -or $stopFaults.Count -ne 0) {
                        $stopBad.Add([pscustomobject]@{ at = $at; stop = $stopResult.status; waited = $order.waited; priority = $stopPriority; record = $stopRecord.sessionStatus; restorable = $stopRecord.restorable; startRestorable = $stopStart.restorable; faults = $stopFaults; startErrors = @($stopStart.errors | ForEach-Object { $_.message }) }) | Out-Null
                    }
                    $stopProbe.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::Normal
                }
            } finally { $stopBreaks | Remove-PSBreakpoint }
            $stopName = if ($when -eq 'waiting') { "A $($kind.name) stop saved while its session waits to save is never overwritten" } else { "A $($kind.name) stop that arrives while its session saves waits, then ends it" }
            Check ($stopRuns -ge 2 -and $stopBad.Count -eq 0) $stopName @{ runs = $stopRuns; bad = @($stopBad.ToArray()) }
        }

        foreach ($point in @('save', 'intent', 'refused', 'change')) {
            if ($point -eq 'intent' -and $kind.name -ne 'tune') { continue }
            $lockCommand = @{ save = $kind.json; intent = $kind.write; refused = 'Invoke-RooIndustriesProcessControlChange'; change = 'Invoke-RooIndustriesProcessControlChange' }[$point]
            $lockAction = @{
                save = { if (Test-Path -LiteralPath $sessionStatePath) { Lock-SessionFile $sessionStatePath } }
                intent = { if ($state.restorable) { Lock-SessionFile $backupPath } }
                refused = { Lock-SessionFile $backupPath; $stopProbe.PriorityClass = 'High' }
                change = { Lock-SessionFile $sessionStatePath, $backupPath }
            }[$point]
            $lockBreak = Set-PSBreakpoint -Command $lockCommand -Action $lockAction
            try { $lockStart = Invoke-PolicyScriptHere $kind.start ($kindArguments + @{ StateRoot = (Join-Path $liveRoot "state-$($kind.name)-lock-$point") }) }
            finally {
                Remove-PSBreakpoint -Breakpoint $lockBreak
                $locked = $global:RooIndustriesSessionLocks.Count
                foreach ($stream in $global:RooIndustriesSessionLocks) { $stream.Dispose() }
                $global:RooIndustriesSessionLocks.Clear()
            }
            $lockPriority = Get-ProbePriority $stopProbe
            $lockDetail = @{ locked = $locked; status = $lockStart.status; restorable = $lockStart.restorable; priority = $lockPriority; errors = @($lockStart.errors | ForEach-Object { $_.message }) }
            if ($point -eq 'refused') {
                Check ($locked -eq 1 -and $lockStart.status -eq 'failed' -and $lockPriority -eq 'High' -and $lockStart.restorable -eq $false) "A $($kind.name) session that failed after its only change was refused offers no undo" $lockDetail
                $stopProbe.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::Normal
                continue
            }
            if ($point -ne 'change') {
                Check ($locked -eq 1 -and $lockStart.status -eq 'failed' -and $lockPriority -eq 'Normal' -and $lockStart.restorable -eq $false) "A $($kind.name) session whose $point failed before any change offers no undo" $lockDetail
                continue
            }
            $lockStop = Invoke-PolicyScript $kind.stop @('-SessionPath', [string]$lockStart.sessionPath, '-ConfirmApply')
            Check ($locked -eq 2 -and $lockStart.status -eq 'failed' -and $lockPriority -ne 'Normal' -and $lockStart.restorable -eq $true -and $lockStop.status -eq 'completed' -and (Get-ProbePriority $stopProbe) -eq 'Normal') "A $($kind.name) session that failed after a change was started keeps its undo" $lockDetail
            $stopProbe.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::Normal
        }

        Set-RooIndustriesProcessIoPriority $stopProbe 'Low'
        Set-RooIndustriesProcessMemoryPriority $stopProbe $(if ($kind.name -eq 'tune') { 5 } else { 2 })
        $heldOutside = if ($kind.name -eq 'tune') { 'Idle' } else { 'High' }
        $global:RooIndustriesHeldSave = @{ kind = $kind.name; outside = $heldOutside; id = $stopProbe.Id; shell = $null; wait = $null }
        $heldBreak = Set-PSBreakpoint -Command $kind.json -Action {
            $held = $global:RooIndustriesHeldSave
            if ($held.shell -or $snapshots.Count -eq 0) { return }
            if ($held.kind -eq 'governor') { $config.perProcessCpuThresholdPercent = 101 }
            $stream = [IO.FileStream]::new($sessionStatePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            $held.shell = [PowerShell]::Create().AddScript({
                param($Stream, $Id, $Priority)
                try {
                    [Threading.Thread]::Sleep(1000)
                    [Diagnostics.Process]::GetProcessById($Id).PriorityClass = $Priority
                } finally { $Stream.Dispose() }
            }).AddArgument($stream).AddArgument($held.id).AddArgument($held.outside)
            $held.wait = $held.shell.BeginInvoke()
        }
        $held = $global:RooIndustriesHeldSave
        try { $heldStart = Invoke-PolicyScriptHere $kind.start ($kind.arguments + @{ PollIntervalSeconds = 1; MaxDurationSeconds = 1; ConfirmApply = $true; StateRoot = (Join-Path $liveRoot "state-$($kind.name)-held") }) }
        finally {
            Remove-PSBreakpoint -Breakpoint $heldBreak
            if ($held.shell) { try { $null = $held.shell.EndInvoke($held.wait) } finally { $held.shell.Dispose() } }
        }
        $heldPriority = Get-ProbePriority $stopProbe
        $heldReasons = @($heldStart.skippedItems | ForEach-Object { [string]$_.reason })
        $heldOwned = @((Get-Content -LiteralPath ([string]$heldStart.backupManifestPath) -Raw | ConvertFrom-Json).snapshots | ForEach-Object { $_.controlChanges } | ForEach-Object { Get-RooIndustriesOwnedControlValues $_ })
        Check ($held.shell -and $heldPriority -eq $heldOutside -and $heldReasons -contains 'priorityClass: The control changed externally; its current value was preserved.' -and @($heldStart.changedItems).Count -eq 0 -and $heldStart.restorable -eq $false -and $heldOwned.Count -eq 0) "A $($kind.name) session leaves a value another program sets while its save waits, and offers no undo for it" @{ held = [bool]$held.shell; status = $heldStart.status; priority = $heldPriority; reasons = $heldReasons; changed = @($heldStart.changedItems).Count; restorable = $heldStart.restorable; owned = $heldOwned; errors = @($heldStart.errors | ForEach-Object { $_.message }) }
        $stopProbe.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::Normal
    }

    $refusedKind = @($stopKinds | Where-Object { $_.name -eq 'tune' })[0]
    $refusedReview = Join-Path $liveRoot 'refused-review.json'
    Write-PolicyJson $refusedReview (Invoke-PolicyScriptHere $refusedKind.start ($refusedKind.arguments + @{ PollIntervalSeconds = 1; MaxDurationSeconds = 1 })).review
    $reviewArguments = @{ ReviewPath = $refusedReview; ReviewSha256 = (Get-FileHash -LiteralPath $refusedReview -Algorithm SHA256).Hash }
    foreach ($case in @(
        @{ name = 'review'; label = 'after a stale review keeps the undo of its earlier change'; arguments = $reviewArguments; intent = $null; outside = 'AboveNormal'; after = 'Normal'; reason = 'The reviewed current value changed; its value was kept.' },
        @{ name = 'save'; label = 'during its save keeps the undo of its earlier change'; arguments = @{}; intent = 'applyIntent'; outside = 'AboveNormal'; after = 'Normal'; reason = 'CPU priority is already higher or at the requested value; it was left unchanged.' },
        @{ name = 'outside'; label = 'to another value during its save leaves that value after undo'; arguments = @{}; intent = 'applyIntent'; outside = 'High'; after = 'High'; reason = 'CPU priority is already higher or at the requested value; it was left unchanged.' })) {
        $global:RooIndustriesRefusedChange = @{ fired = $false; intent = $null; at = $case.intent; outside = $case.outside; probe = $stopProbes.tune }
        $refusedBreaks = @(
            (Set-PSBreakpoint -Command 'Exit-RooIndustriesGovernorGate' -Action { if ($pollIndex -eq 1 -and $changed.Count -eq 1) { $global:RooIndustriesRefusedChange.probe.PriorityClass = 'Idle' } }),
            (Set-PSBreakpoint -Command 'Invoke-RooIndustriesProcessControlChange' -Action { if ($pollIndex -eq 2) { $global:RooIndustriesRefusedChange.intent = @((Get-Content -LiteralPath $backupPath -Raw | ConvertFrom-Json).snapshots)[0].controlChanges[0].outcome } }),
            (Set-PSBreakpoint -Command $refusedKind.json -Action {
                $order = $global:RooIndustriesRefusedChange
                if ($order.fired -or $pollIndex -ne 2 -or ($order.at -and $change.outcome -ne $order.at)) { return }
                $order.fired = $true
                $order.probe.PriorityClass = $order.outside
                (Get-Variable MaxDurationSeconds).Value = 1
            }))
        try { $refusedStart = Invoke-PolicyScriptHere $refusedKind.start ($refusedKind.arguments + $case.arguments + @{ PollIntervalSeconds = 1; MaxDurationSeconds = 60; ConfirmApply = $true; StateRoot = (Join-Path $liveRoot "state-tune-refused-$($case.name)") }) }
        finally { $refusedBreaks | Remove-PSBreakpoint }
        $refusedOrder = $global:RooIndustriesRefusedChange
        $refusedPriority = Get-ProbePriority $stopProbes.tune
        $refusedReasons = @($refusedStart.skippedItems | ForEach-Object { [string]$_.reason })
        $refusedStop = Invoke-PolicyScript $refusedKind.stop @('-SessionPath', [string]$refusedStart.sessionPath, '-ConfirmApply')
        $refusedAfter = Get-ProbePriority $stopProbes.tune
        Check ($refusedOrder.fired -and $refusedOrder.intent -eq $case.intent -and @($refusedStart.changedItems).Count -eq 1 -and $refusedReasons -contains "priorityClass: $($case.reason)" -and $refusedPriority -eq $case.outside -and ($case.after -ne 'Normal' -or $refusedStart.restorable -eq $true) -and $refusedAfter -eq $case.after) "A tune session that refuses a setting changed $($case.label)" @{ fired = $refusedOrder.fired; intent = $refusedOrder.intent; status = $refusedStart.status; changed = @($refusedStart.changedItems).Count; reasons = $refusedReasons; restorable = $refusedStart.restorable; priority = $refusedPriority; stop = $refusedStop.status; after = $refusedAfter; errors = @($refusedStart.errors | ForEach-Object { $_.message }) }
        $stopProbes.tune.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::Normal
    }
    foreach ($case in @(
        @{ name = 'left'; label = 'and later changes only another one leaves the refused value and finishes its undo'; outside = 'High'; second = 'High' },
        @{ name = 'again'; label = 'and changes it at its next check puts back the value from before that change'; outside = 'Idle'; second = 'AboveNormal' })) {
        Set-RooIndustriesProcessMemoryPriority $stopProbes.tune 5
        $global:RooIndustriesRefusedChange = @{ fired = $false; outside = $case.outside; probe = $stopProbes.tune }
        $laterBreaks = @(
            (Set-PSBreakpoint -Command $refusedKind.json -Action {
                $order = $global:RooIndustriesRefusedChange
                if ($order.fired -or $pollIndex -ne 1) { return }
                $order.fired = $true
                $order.probe.PriorityClass = $order.outside
            }),
            (Set-PSBreakpoint -Command 'Exit-RooIndustriesGovernorGate' -Action {
                if ($pollIndex -eq 1) { Set-RooIndustriesProcessMemoryPriority $global:RooIndustriesRefusedChange.probe 2 }
                elseif ($pollIndex -eq 2) { (Get-Variable MaxDurationSeconds).Value = 1 }
            }))
        try { $laterStart = Invoke-PolicyScriptHere $refusedKind.start ($refusedKind.arguments + @{ PollIntervalSeconds = 1; MaxDurationSeconds = 60; ConfirmApply = $true; StateRoot = (Join-Path $liveRoot "state-tune-later-$($case.name)") }) }
        finally { $laterBreaks | Remove-PSBreakpoint }
        $laterPriority = Get-ProbePriority $stopProbes.tune
        $laterSaved = @((Get-Content -LiteralPath ([string]$laterStart.backupManifestPath) -Raw | ConvertFrom-Json).snapshots[0].controlChanges | ForEach-Object { $_.control } | Sort-Object) -join ','
        $laterStop = Invoke-PolicyScript $refusedKind.stop @('-SessionPath', [string]$laterStart.sessionPath, '-ConfirmApply')
        $laterAfter = Get-RooIndustriesProcessControlState $stopProbes.tune.Id $null
        Check ($global:RooIndustriesRefusedChange.fired -and $laterPriority -eq $case.second -and $laterSaved -eq 'memoryPriority,priorityClass' -and $laterStop.status -eq 'completed' -and $laterStop.restorable -eq $false -and $laterAfter.priorityClass -eq $case.outside -and $laterAfter.memoryPriority -eq 2) "A tune session that refuses its first change to a setting $($case.label)" @{ fired = $global:RooIndustriesRefusedChange.fired; status = $laterStart.status; priority = $laterPriority; saved = $laterSaved; stop = $laterStop.status; restorable = $laterStop.restorable; reasons = @($laterStop.skippedItems | ForEach-Object { $_.reason }); after = $laterAfter.priorityClass; memory = $laterAfter.memoryPriority; errors = @($laterStart.errors | ForEach-Object { $_.message }) }
        $stopProbes.tune.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::Normal
    }

    $global:RooIndustriesSessionStop = @{ fired = $false; stop = $null; script = 'Stop-ProcessGovernorSession.ps1'; start = ${function:Start-SessionStop}; probe = $stopProbes.governor }
    $calmBreak = Set-PSBreakpoint -Command 'Enter-RooIndustriesGovernorGate' -Action {
        $order = $global:RooIndustriesSessionStop
        if ($changed.Count -gt 0) { $config.maxSessionDurationSeconds = 0 }
        if ($order.fired -and (Test-Path variable:envelope)) { $order.late = $true }
        if ($order.fired -or -not (Test-Path variable:finalSample)) { return }
        $order.fired = $true
        $config.minimumRestraintSeconds = 0
        foreach ($active in $activeRestraints.Values) { $active | Add-Member -NotePropertyName lowCpuSampleCount -NotePropertyValue 1 -Force }
        $order.stop = & $order.start $order.script $sessionStatePath
        $order.stop.process.WaitForExit(60000) | Out-Null
        $order.probe.Refresh()
        $order.restored = [string]$order.probe.PriorityClass
        $order.probe.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal
    }
    try { $calmStart = Invoke-PolicyScriptHere 'Start-ProcessGovernorSession.ps1' @{ ProfilePath = $stopGovernorProfile; SampleIntervalMilliseconds = 250; PollIntervalSeconds = 1; MaxDurationSeconds = 60; ConfirmApply = $true; StateRoot = (Join-Path $liveRoot 'state-governor-calm') } }
    finally { Remove-PSBreakpoint -Breakpoint $calmBreak }
    $calmOrder = $global:RooIndustriesSessionStop
    $calmPriority = Get-ProbePriority $stopProbes.governor
    $calmFaults = @(Get-SessionResultFault 'governor' $calmStart)
    Check ($calmOrder.fired -and -not $calmOrder.late) 'A governor session whose stop is already saved does not wait for its turn again' @{ fired = $calmOrder.fired; late = $calmOrder.late }
    Check ($calmOrder.fired -and $calmOrder.restored -eq 'Normal' -and $calmPriority -eq 'BelowNormal' -and $calmFaults.Count -eq 0) 'A governor session stopped before its final calm sample changes no program again' @{ fired = $calmOrder.fired; restored = $calmOrder.restored; priority = $calmPriority; faults = $calmFaults; errors = @($calmStart.errors) }
    $stopProbes.governor.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::Normal

    foreach ($kind in $stopKinds) {
        $listBad = @(foreach ($entries in 0..2) {
            $global:RooIndustriesSessionStop = @{ fired = $false; lists = $resultLists[$kind.name]; entries = $entries }
            $listBreak = Set-PSBreakpoint -Command 'Enter-RooIndustriesGovernorGate' -Action {
                $order = $global:RooIndustriesSessionStop
                if ($order.fired -or -not (Test-Path variable:envelope)) { return }
                $order.fired = $true
                $saved = Get-Content -LiteralPath $sessionStatePath -Raw | ConvertFrom-Json
                foreach ($name in $order.lists) { $saved.$name = @(@(@($saved.$name) + @($saved.changedItems))[0]) * $order.entries }
                $saved.sessionStatus = 'completed'
                $saved.status = 'completed'
                $saved.restorable = $false
                [IO.File]::WriteAllText($sessionStatePath, ($saved | ConvertTo-Json -Depth 30))
            }
            try { $listStart = Invoke-PolicyScriptHere $kind.start ($kind.arguments + @{ PollIntervalSeconds = 1; MaxDurationSeconds = 3; ConfirmApply = $true; StateRoot = (Join-Path $liveRoot "state-$($kind.name)-list-$entries") }) }
            finally { Remove-PSBreakpoint -Breakpoint $listBreak }
            $listFaults = @(Get-SessionResultFault $kind.name $listStart $entries)
            if (-not $global:RooIndustriesSessionStop.fired -or $listStart.status -ne 'completed' -or $listFaults.Count -ne 0) { @{ entries = $entries; status = $listStart.status; faults = $listFaults; errors = @($listStart.errors | ForEach-Object { $_.message }) } }
            $stopProbes[$kind.name].PriorityClass = [System.Diagnostics.ProcessPriorityClass]::Normal
        })
        Check ($listBad.Count -eq 0) "A stopped $($kind.name) session reports 0, 1 and 2 entries as lists with matching counts" $listBad
    }

    $busyStarts = @{}
    foreach ($kind in @($stopKinds | Where-Object { $_.write })) {
        $busyStarts[$kind.name] = Invoke-PolicyScriptHere $kind.start ($kind.arguments + @{ PollIntervalSeconds = 1; MaxDurationSeconds = 3; ConfirmApply = $true; StateRoot = (Join-Path $liveRoot "state-$($kind.name)-busy") })
    }
    $busyRecords = @{}
    foreach ($name in @($busyStarts.Keys)) { $busyRecords[$name] = [IO.File]::ReadAllText([string]$busyStarts[$name].sessionPath) }
    $busyStops = @{}
    $busyGate = Enter-RooIndustriesGovernorGate
    try {
        if ($null -eq $busyGate) { throw 'The test could not hold the governor.' }
        foreach ($kind in @($stopKinds | Where-Object { $_.write })) { $busyStops[$kind.name] = Start-SessionStop $kind.stop ([string]$busyStarts[$kind.name].sessionPath) }
        $busyResults = @{}
        foreach ($name in @($busyStops.Keys)) { $busyResults[$name] = Read-SessionStop $busyStops[$name] }
    } finally { Exit-RooIndustriesGovernorGate $busyGate }
    foreach ($kind in @($stopKinds | Where-Object { $_.write })) {
        $busyResult = $busyResults[$kind.name]
        $busyMessage = [string]@($busyResult.errors)[0].message
        $busyPriority = Get-ProbePriority $stopProbes[$kind.name]
        $busySame = [IO.File]::ReadAllText([string]$busyStarts[$kind.name].sessionPath) -ceq $busyRecords[$kind.name]
        $busyRetry = Invoke-PolicyScript $kind.stop @('-SessionPath', [string]$busyStarts[$kind.name].sessionPath, '-ConfirmApply')
        $busyAfter = Get-ProbePriority $stopProbes[$kind.name]
        Check ($busyResult.status -eq 'failed' -and $busyResult.restorable -eq $true -and $busyMessage -eq 'Background limits were busy, so nothing was restored. Try again in a moment.' -and $busySame -and $busyPriority -ne 'Normal' -and $busyRetry.status -eq 'completed' -and $busyAfter -eq 'Normal') "A $($kind.name) undo that cannot get its turn says so, changes nothing and works on the next try" @{ status = $busyResult.status; restorable = $busyResult.restorable; message = $busyMessage; skipped = @($busyResult.skippedItems | ForEach-Object { $_.reason }); recordKept = $busySame; priority = $busyPriority; retry = $busyRetry.status; after = $busyAfter }
    }
} catch {
    $failures.Add("Policy session undo validation failed: $($_.Exception.Message)") | Out-Null
    Write-Host "FAIL Policy session undo validation failed: $($_.Exception.Message)"
} finally {
    foreach ($probe in $probes) {
        try { if (-not $probe.HasExited) { $probe.Kill(); $probe.WaitForExit(5000) | Out-Null } } catch { }
        $probe.Dispose()
    }
    foreach ($handle in @($job, $failJob)) { if ($handle -ne [IntPtr]::Zero) { [RooIndustriesPolicyUndoJob]::CloseHandle($handle) | Out-Null } }
    Remove-Item -LiteralPath $liveRoot -Recurse -Force -ErrorAction SilentlyContinue
}
Check (-not (Test-Path -LiteralPath $liveRoot)) 'The disposable policy folder was removed'
$stateRoot = Join-Path $repoRoot 'backend\state'
Check (-not (Test-Path -LiteralPath $stateRoot) -or @(Get-ChildItem -LiteralPath $stateRoot -Force -Recurse).Count -eq 0) 'backend\state stayed empty'

if ($failures.Count -eq 0) {
    Write-Host "PASS Policy session undo validation completed. $($passes.Count) checks passed."
    exit 0
}
Write-Host "FAIL Policy session undo validation failed. $($failures.Count) failure(s), $($passes.Count) pass(es)."
exit 1
