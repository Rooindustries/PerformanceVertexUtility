. (Join-Path $PSScriptRoot 'ProcessProfile.Common.ps1')

function New-RooIndustriesFixtureFolder([string]$Path) {
    [IO.Directory]::CreateDirectory($Path)|Out-Null
    [IO.File]::WriteAllText((Join-Path $Path $script:RooIndustriesFixtureMarker),'')
}

function Save-RooIndustriesEnvironment([string[]]$Names) {
    $saved = @{}
    foreach ($name in $Names) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
    return $saved
}

function Restore-RooIndustriesEnvironment([hashtable]$Saved) {
    foreach ($name in $Saved.Keys) { [Environment]::SetEnvironmentVariable($name, $Saved[$name]) }
}

function Wait-RooIndustriesValidationProcess {
    param([System.Diagnostics.Process]$Process, [int]$TimeoutSeconds = 5)
    if ($null -eq $Process) { return }
    if (-not $Process.WaitForExit($TimeoutSeconds * 1000)) { throw "Validation process $($Process.Id) did not exit within $TimeoutSeconds seconds." }
}

function Stop-RooIndustriesValidationProcess {
    param([System.Diagnostics.Process]$Process)
    if ($null -eq $Process) { return }
    $Process.Refresh()
    if (-not $Process.HasExited) { $Process.Kill() }
    Wait-RooIndustriesValidationProcess $Process 5
}

function Set-RooIndustriesValidationNormalPriority {
    $current = [System.Diagnostics.Process]::GetCurrentProcess()
    $current.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::Normal
    Set-RooIndustriesProcessIoPriority $current 'Normal'
    $current.Dispose()
}

function Start-RooIndustriesFixtureGuard {
    param([string[]]$CurrentUserKeys=@(),[string[]]$MachineKeys=@(),[string[]]$Folders=@())
    $current=[Diagnostics.Process]::GetCurrentProcess()
    $plan=@{processId=$current.Id;started=$current.StartTime.ToUniversalTime().Ticks}
    $plan+=@{keys=@($CurrentUserKeys);machineKeys=@($MachineKeys);folders=@($Folders)}
    $payload=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($plan|ConvertTo-Json -Compress)))
    $guard=@'
$plan=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('PLAN'))|ConvertFrom-Json
try {$test=[Diagnostics.Process]::GetProcessById($plan.processId)} catch [ArgumentException] {$test=$null}
if($test -and $test.StartTime.ToUniversalTime().Ticks -eq $plan.started){$test.WaitForExit()}
$parents=[Collections.Generic.Queue[object]]::new()
$parents.Enqueue(@([int]$plan.processId,[long]$plan.started))
while($parents.Count){
    $parent=$parents.Dequeue()
    foreach($child in @(Get-CimInstance Win32_Process -Filter ('ParentProcessId='+$parent[0]))){
        $created=$child.CreationDate.ToUniversalTime().Ticks
        if($created -lt $parent[1]){continue}
        $parents.Enqueue(@([int]$child.ProcessId,$created))
        try {[Diagnostics.Process]::GetProcessById([int]$child.ProcessId).WaitForExit()} catch [ArgumentException] {}
    }
}
foreach($key in @($plan.keys)){[Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($key,$false)}
foreach($key in @($plan.machineKeys)){[Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($key,$false)}
foreach($folder in @($plan.folders)){
    if([IO.Directory]::Exists($folder)){Remove-Item -LiteralPath $folder -Recurse -Force}
}
'@
    $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($guard.Replace('PLAN',$payload)))
    $shell=Join-Path $PSHOME 'powershell.exe'
    $options='-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand '
    $line='"'+$shell+'" '+$options+$encoded
    $started=Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{CommandLine=$line}
    if($started.ReturnValue -ne 0){throw ('The fixture guard did not start (error '+$started.ReturnValue+').')}
}

function Initialize-RooIndustriesValidationWindowNative {
    if ('RooIndustriesValidationWindow' -as [type]) { return }
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class RooIndustriesValidationWindow {
    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern bool AttachThreadInput(uint attach, uint attachTo, bool on);
    [DllImport("kernel32.dll")]
    public static extern uint GetCurrentThreadId();
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr CreateDesktop(string name, IntPtr device, IntPtr mode, uint flags, uint access, IntPtr attributes);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr OpenDesktop(string name, uint flags, bool inherit, uint access);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SwitchDesktop(IntPtr desktop);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool CloseDesktop(IntPtr desktop);
    public static int ForegroundProcessId() {
        uint processId = 0;
        IntPtr window = GetForegroundWindow();
        if (window != IntPtr.Zero) { GetWindowThreadProcessId(window, out processId); }
        return (int)processId;
    }
}
"@
}

function Start-RooIndustriesValidationWindowProbe {
    param([string]$Root, [string]$Name, [switch]$Busy)
    $script = Join-Path $Root 'window-probe.ps1'
    if (-not (Test-Path -LiteralPath $script)) {
        Set-Content -LiteralPath $script -Encoding UTF8 -Value @'
param([string]$Root, [string]$Name, [int]$Busy)
Add-Type -AssemblyName System.Windows.Forms
if ($Busy -eq 1) {
    Add-Type -TypeDefinition 'public static class RooIndustriesSpin { public static void Start(string calm) { var thread = new System.Threading.Thread(() => { double value = 0; while (!System.IO.File.Exists(calm)) { for (int i = 0; i < 100000; i++) { value += System.Math.Sqrt(144); } } }); thread.IsBackground = true; thread.Start(); } }'
    [RooIndustriesSpin]::Start((Join-Path $Root ($Name + '.calm')))
}
$form = New-Object System.Windows.Forms.Form
$form.Text = $Name
$form.add_Shown({
    $temporary = Join-Path $Root ($Name + '.tmp')
    [IO.File]::WriteAllText($temporary, [string]$form.Handle)
    [IO.File]::Move($temporary, (Join-Path $Root ($Name + '.hwnd')))
})
[System.Windows.Forms.Application]::Run($form)
'@
    }
    $exe = Join-Path $Root $Name
    Copy-Item -LiteralPath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Destination $exe -Force
    $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script, $Root, $Name, [string][int][bool]$Busy)
    $process = Start-Process -FilePath $exe -ArgumentList (Join-RooIndustriesWindowsArguments $arguments) -PassThru
    $handlePath = Join-Path $Root ($Name + '.hwnd')
    $deadline = (Get-Date).AddSeconds(30)
    while (-not (Test-Path -LiteralPath $handlePath)) {
        if ($process.HasExited -or (Get-Date) -gt $deadline) {
            Stop-RooIndustriesValidationProcess $process
            throw "Window probe $Name did not show its window."
        }
        Start-Sleep -Milliseconds 50
    }
    return [pscustomobject]@{ process = $process; handle = [IntPtr][long](Get-Content -LiteralPath $handlePath -Raw) }
}

function Set-RooIndustriesValidationForeground {
    param([object]$Probe)
    Initialize-RooIndustriesValidationWindowNative
    $owner = [uint32]0
    $current = [RooIndustriesValidationWindow]::GetForegroundWindow()
    $thread = [RooIndustriesValidationWindow]::GetWindowThreadProcessId($current, [ref]$owner)
    $self = [RooIndustriesValidationWindow]::GetCurrentThreadId()
    [void][RooIndustriesValidationWindow]::AttachThreadInput($self, $thread, $true)
    try {
        [void][RooIndustriesValidationWindow]::SetForegroundWindow($Probe.handle)
    } finally {
        [void][RooIndustriesValidationWindow]::AttachThreadInput($self, $thread, $false)
    }
    $deadline = (Get-Date).AddSeconds(5)
    while ([RooIndustriesValidationWindow]::ForegroundProcessId() -ne $Probe.process.Id) {
        if ((Get-Date) -gt $deadline) { throw "Windows did not bring window probe $($Probe.process.Id) to the front." }
        Start-Sleep -Milliseconds 20
    }
    return [DateTime]::UtcNow
}

function Enter-RooIndustriesValidationEmptyDesktop {
    Initialize-RooIndustriesValidationWindowNative
    $name = 'rooind-' + [Guid]::NewGuid().ToString('N').Substring(0, 12)
    $desktop = [RooIndustriesValidationWindow]::CreateDesktop($name, [IntPtr]::Zero, [IntPtr]::Zero, 0, 0x10000000, [IntPtr]::Zero)
    if ($desktop -eq [IntPtr]::Zero) { throw "Could not create an empty desktop: $([Runtime.InteropServices.Marshal]::GetLastWin32Error())" }
    if (-not [RooIndustriesValidationWindow]::SwitchDesktop($desktop)) {
        [void][RooIndustriesValidationWindow]::CloseDesktop($desktop)
        throw "Could not switch to an empty desktop: $([Runtime.InteropServices.Marshal]::GetLastWin32Error())"
    }
    $deadline = (Get-Date).AddSeconds(5)
    while ([RooIndustriesValidationWindow]::GetForegroundWindow() -ne [IntPtr]::Zero) {
        if ((Get-Date) -gt $deadline) {
            Exit-RooIndustriesValidationEmptyDesktop $desktop
            throw 'The empty desktop still reported a foreground window.'
        }
        Start-Sleep -Milliseconds 20
    }
    return $desktop
}

function Exit-RooIndustriesValidationEmptyDesktop {
    param([IntPtr]$Desktop)
    $default = [RooIndustriesValidationWindow]::OpenDesktop('Default', 0, $false, 0x100)
    try {
        if (-not [RooIndustriesValidationWindow]::SwitchDesktop($default)) { throw "Could not switch back to the default desktop: $([Runtime.InteropServices.Marshal]::GetLastWin32Error())" }
    } finally {
        [void][RooIndustriesValidationWindow]::CloseDesktop($default)
        [void][RooIndustriesValidationWindow]::CloseDesktop($Desktop)
    }
}

function Get-RooIndustriesValidationPollCount {
    param([string]$StateRoot)
    $session = Get-RooIndustriesValidationSession $StateRoot
    if ($null -eq $session) { return 0 }
    return [int]$session.pollCount
}

function Get-RooIndustriesValidationFirstPollAfter {
    param([object[]]$Polls, [datetime]$AtUtc)
    $poll = @($Polls | Where-Object { [DateTimeOffset]::Parse([string]$_.capturedAtUtc).UtcDateTime -ge $AtUtc }) | Select-Object -First 1
    if ($null -eq $poll) { return [int]::MaxValue }
    return [int]$poll.pollIndex
}


function Get-RooIndustriesValidationSession {
    param([string]$StateRoot)
    $file = @(Get-ChildItem -LiteralPath $StateRoot -Filter 'session.json' -Recurse -File -ErrorAction SilentlyContinue) | Select-Object -First 1
    if ($null -eq $file) { return $null }
    while ($true) {
        try { return Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json } catch { Start-Sleep -Milliseconds 20 }
    }
}

function Write-GovernorValidationProfile {
    param(
        [string]$Path,
        [string[]]$CandidateNames,
        [string]$ProtectedName,
        [int]$MaxDurationSeconds,
        [double]$TimeOverThresholdSeconds = 0.3,
        [double]$CooldownAfterRestoreSeconds = 0,
        [string]$GpuPriority = $null,
        [bool]$ProtectForeground = $true
    )
    $singleCoreCpuPercent = 100.0 / [math]::Max(1, [Environment]::ProcessorCount)
    $perProcessCpuThresholdPercent = [math]::Max(0.1, [math]::Round($singleCoreCpuPercent * 0.45, 3))
    $restoreCpuThresholdPercent = [math]::Max(0.05, [math]::Round($singleCoreCpuPercent * 0.2, 3))
    $profile = [pscustomobject]@{
        schemaVersion = 1
        productName = $script:RooIndustriesProcessProductName
        profileId = 'live-governor-validation'
        name = 'Live Governor Validation'
        profileKind = 'process-governor'
        risk = 'low'
        targetScenario = 'Disposable process governor validation.'
        protectedCatalogPath = (Join-Path $PSScriptRoot '..\profiles\protected-processes.json')
        governor = [pscustomobject]@{
            thresholds = [pscustomobject]@{
                totalCpuPressureThresholdPercent = 0.1
                perProcessCpuThresholdPercent = $perProcessCpuThresholdPercent
                timeOverThresholdSeconds = $TimeOverThresholdSeconds
                minimumRestraintSeconds = 1
                restoreCpuThresholdPercent = $restoreCpuThresholdPercent
                cooldownAfterRestoreSeconds = $CooldownAfterRestoreSeconds
                maxSessionDurationSeconds = $MaxDurationSeconds
                pollIntervalSeconds = 1
            }
            restraint = [pscustomobject]@{
                priorityClass = 'BelowNormal'
                ioPriority = $null
                gpuPriority = $GpuPriority
            }
            excludeForegroundProcess = $ProtectForeground
            protectedProcesses = @(
                [pscustomobject]@{
                    itemId = 'protect-live-validation-probe'
                    type = 'process'
                    names = @($ProtectedName)
                    reason = 'Disposable protected validation probe is excluded from governor restraint.'
                    reasonCodes = @('LIVE_VALIDATION_PROTECTED_PROBE')
                    defaultAction = 'block'
                }
            )
            candidateSelectors = @(
                [pscustomobject]@{
                    ruleId = 'live-validation-probes'
                    enabled = $true
                    match = [pscustomobject]@{
                        processNames = @($CandidateNames)
                    }
                    reason = 'Disposable validation probe exceeded governor CPU thresholds.'
                    reasonCodes = @('LIVE_VALIDATION_GOVERNOR_CANDIDATE')
                    risk = 'low'
                }
            )
        }
        telemetryTargets = @('background-cpu-pressure','restraint-count','restore-count')
        rollbackPolicy = [pscustomobject]@{
            supported = $true
            scope = 'process-governor-process-controls'
            stateRoot = 'temp-validation-state'
            restoreOriginalPriorityClass = $true
        }
        safety = [pscustomobject]@{
            confirmedApplyChanges = @('PriorityClass')
            continuousEnforcement = $true
            runtimeService = $false
            foregroundExclusion = $true
        }
    }
    ($profile | ConvertTo-Json -Depth 18) | Set-Content -LiteralPath $Path -Encoding UTF8
}
