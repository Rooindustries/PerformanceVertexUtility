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
