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
using System.Runtime.InteropServices;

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

function New-PolicyProfile([string]$Name, [string[]]$Probes, [hashtable]$Controls) {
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
                match = [ordered]@{ processNames = @($Probes | ForEach-Object { "RooIndustriesPolicyUndo$_.exe" }) }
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
    if ($order.held -ne 0 -or $order.fired) { return }
    $record = @(Get-ChildItem -LiteralPath $order.root -Recurse -Filter 'session.json' -ErrorAction SilentlyContinue)
    if ($record.Count -eq 0) { return }
    $order.seen++
    if ($order.seen -ne $order.at) { return }
    $order.fired = $true
    $order.stop = & $order.invoke 'Stop-ProcessPolicySession.ps1' @('-SessionPath', $record[0].FullName, '-ConfirmApply')
}

$liveRoot = Join-Path ([System.IO.Path]::GetTempPath()) "roo-industries-policy-undo-$([guid]::NewGuid().ToString('N'))"
$probes = New-Object System.Collections.Generic.List[System.Diagnostics.Process]
$job = [IntPtr]::Zero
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
    $cimMatchProbe = Start-Probe 'CimMatch'
    $cimStaleProbe = Start-Probe 'CimStale'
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

    $reuseStart = Start-PolicySession 'Reuse' @('Reuse') @{ priorityClass = 'BelowNormal' }
    $reuseBackupPath = [string]$reuseStart.backupManifestPath
    $reuseBackup = Get-Content -LiteralPath $reuseBackupPath -Raw | ConvertFrom-Json
    $savedStart = [string]@($reuseBackup.snapshots)[0].startTimeUtc
    @($reuseBackup.snapshots)[0].startTimeUtc = [datetime]::Parse($savedStart).ToUniversalTime().AddMinutes(-5).ToString('o')
    Write-PolicyJson $reuseBackupPath $reuseBackup
    $reuseProbe.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::AboveNormal
    $reuseStop = Invoke-PolicyScript 'Stop-ProcessPolicySession.ps1' @('-BackupPath', $reuseBackupPath, '-StateRoot', (Join-Path $liveRoot 'state-Reuse'), '-ConfirmApply')
    $reuseAfter = Get-ProbePriority $reuseProbe
    Check ($reuseAfter -eq 'AboveNormal' -and @($reuseStop.restoredItems).Count -eq 0) 'A process at a reused PID with a different start time is left alone' @{ after = $reuseAfter; restored = @($reuseStop.restoredItems).Count }

    $liveStart = Get-RooIndustriesProcessStartTimeUtc $reuseProbe
    $ownCommandLine = Get-RooIndustriesProcessPolicyCommandLineFallback $reuseProbe.Id $liveStart
    $staleCommandLine = Get-RooIndustriesProcessPolicyCommandLineFallback $reuseProbe.Id ([datetime]::Parse($liveStart).ToUniversalTime().AddMinutes(-5).ToString('o'))
    Check ([string]$ownCommandLine -like '*policy-undo-Reuse*' -and $null -eq $staleCommandLine) 'The command line reader refuses a process whose start time does not match' @{ own = $ownCommandLine; stale = $staleCommandLine }
    $sealedStart = Start-PolicySession 'Sealed' @('Sealed') @{ priorityClass = 'BelowNormal' }
    $null = $sealedProbe.Handle
    [RooIndustriesPolicyUndoSeal]::Deny($sealedProbe.Handle, 0x200)
    $sealedStop = Invoke-WithoutDebug { Invoke-PolicyScriptHere 'Stop-ProcessPolicySession.ps1' @{ SessionPath = [string]$sealedStart.sessionPath; ConfirmApply = $true } }
    $sealedRecord = Get-Content -LiteralPath ([string]$sealedStart.sessionPath) -Raw | ConvertFrom-Json
    $sealedActive = @(Get-RooIndustriesPropertyArray $sealedRecord 'activeApplications' | ForEach-Object { [int]$_.processId })
    $sealedReason = [string]@($sealedStop.skippedItems)[0].reason
    Check ($sealedStop.restorable -eq $true -and $sealedRecord.restorable -eq $true -and $sealedActive -contains $sealedProbe.Id -and $sealedReason -eq 'Live process identity could not be verified.' -and (Get-ProbePriority $sealedProbe) -eq 'BelowNormal') 'A stop keeps undo for a running process whose identity it cannot verify' @{ restorable = $sealedStop.restorable; record = $sealedRecord.restorable; active = $sealedActive; reason = $sealedReason }

    $tuneEntry = [pscustomobject]@{ processId = $sealedProbe.Id; processName = 'RooIndustriesPolicyUndoSealed.exe'; executablePath = Join-Path $liveRoot 'RooIndustriesPolicyUndoSealed.exe'; processStartTimeUtc = Get-RooIndustriesProcessStartTimeUtc $sealedProbe }
    $tuneIdentity = Invoke-WithoutDebug { . (Join-Path $PSScriptRoot 'GameTuneSession.Common.ps1'); Get-RooIndustriesGameTuneLiveProcessIdentity $tuneEntry }
    Check ($tuneIdentity.matches -eq $false -and $null -eq $tuneIdentity.process -and $tuneIdentity.instanceEnded -eq $false -and $tuneIdentity.reason -eq 'Live process identity could not be verified.') 'Game tune refuses a process it cannot hold open' @{ matches = $tuneIdentity.matches; ended = $tuneIdentity.instanceEnded; reason = $tuneIdentity.reason }

    $noStartStart = Start-PolicySession 'NoStart' @('NoStart') @{ priorityClass = 'BelowNormal' }
    $noStartBackup = Get-Content -LiteralPath ([string]$noStartStart.backupManifestPath) -Raw | ConvertFrom-Json
    @($noStartBackup.snapshots)[0].startTimeUtc = $null
    Write-PolicyJson ([string]$noStartStart.backupManifestPath) $noStartBackup
    $noStartStop = Invoke-PolicyScript 'Stop-ProcessPolicySession.ps1' @('-SessionPath', [string]$noStartStart.sessionPath, '-ConfirmApply')
    $noStartReason = [string]@($noStartStop.skippedItems)[0].reason
    Check ($noStartReason -eq 'Live process start time could not be verified.' -and $noStartStop.restorable -eq $true) 'A start time that cannot be checked is reported as unverified, not as a different process' @{ reason = $noStartReason; restorable = $noStartStop.restorable }

    $cimRows = @(
        [pscustomobject]@{ ProcessId = $cimMatchProbe.Id; CreationDate = $cimMatchProbe.StartTime; CommandLine = 'cim-row-match'; ExecutablePath = 'C:\cim-row-match.exe' },
        [pscustomobject]@{ ProcessId = $cimStaleProbe.Id; CreationDate = $cimStaleProbe.StartTime.AddMinutes(-5); CommandLine = 'cim-row-stale'; ExecutablePath = 'C:\cim-row-stale.exe' })
    $cimSnapshot = & {
        function Get-CimInstance { [CmdletBinding()] param([Parameter(Position = 0)][string]$ClassName) $cimRows }
        Get-RooIndustriesProcessPolicySnapshot -IncludeCommandLine
    }
    $cimMatch = @($cimSnapshot | Where-Object { $_.pid -eq $cimMatchProbe.Id })[0]
    $cimStale = @($cimSnapshot | Where-Object { $_.pid -eq $cimStaleProbe.Id })[0]
    Check ([string]$cimMatch.commandLine -eq 'cim-row-match' -and [string]$cimStale.commandLine -like '*policy-undo-CimStale*') 'The policy snapshot uses a command line only from the process instance it describes' @{ match = $cimMatch.commandLine; stale = $cimStale.commandLine }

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
        for ($at = 1; $at -le 20; $at++) {
            $orderRoot = Join-Path $liveRoot "state-Order-$at"
            $global:RooIndustriesPolicyStopOrder = @{ at = $at; seen = 0; held = 0; fired = $false; root = $orderRoot; stop = $null; invoke = ${function:Invoke-PolicyScript} }
            $orderStart = Invoke-PolicyScriptHere 'Start-ProcessPolicySession.ps1' @{ ProfilePath = $orderProfile; PollIntervalSeconds = 1; MaxDurationSeconds = 8; StateRoot = $orderRoot; ConfirmApply = $true }
            $order = $global:RooIndustriesPolicyStopOrder
            if (-not $order.fired) {
                $null = Invoke-PolicyScript 'Stop-ProcessPolicySession.ps1' @('-SessionPath', [string]$orderStart.sessionPath, '-ConfirmApply')
                break
            }
            $orderRuns++
            $orderRecord = Get-Content -LiteralPath ([string]$orderStart.sessionPath) -Raw | ConvertFrom-Json
            $orderPriority = Get-ProbePriority $orderProbe
            if ($order.stop.status -ne 'completed' -or $orderPriority -ne 'Normal' -or $orderRecord.sessionStatus -eq 'running' -or $orderRecord.restorable -ne $false -or @(Get-RooIndustriesPropertyArray $orderRecord 'activeApplications').Count -ne 0 -or $orderStart.restorable -ne $false) {
                $orderBad.Add([pscustomobject]@{ at = $at; stop = $order.stop.status; priority = $orderPriority; record = $orderRecord.sessionStatus; restorable = $orderRecord.restorable; startRestorable = $orderStart.restorable }) | Out-Null
            }
            $orderProbe.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::Normal
        }
    } finally { $orderBreaks | Remove-PSBreakpoint }
    Check ($orderRuns -ge 5 -and $orderBad.Count -eq 0) 'A stop that arrives at any point of a running session loop ends it, keeps the restore and is never overwritten' @{ runs = $orderRuns; bad = @($orderBad.ToArray()) }
} catch {
    $failures.Add("Policy session undo validation failed: $($_.Exception.Message)") | Out-Null
    Write-Host "FAIL Policy session undo validation failed: $($_.Exception.Message)"
} finally {
    foreach ($probe in $probes) {
        try { if (-not $probe.HasExited) { $probe.Kill(); $probe.WaitForExit(5000) | Out-Null } } catch { }
        $probe.Dispose()
    }
    if ($job -ne [IntPtr]::Zero) { [RooIndustriesPolicyUndoJob]::CloseHandle($job) | Out-Null }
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
