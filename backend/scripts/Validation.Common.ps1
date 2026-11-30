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
    Add-Type -TypeDefinition 'public static class RooIndustriesSpin { public static void Start() { var thread = new System.Threading.Thread(() => { double value = 0; while (true) { value += System.Math.Sqrt(144); } }); thread.IsBackground = true; thread.Start(); } }'
    [RooIndustriesSpin]::Start()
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

function Wait-RooIndustriesValidationPolls {
    param([string]$StateRoot, [int]$Count, [System.Diagnostics.Process]$Governor)
    while ((Get-RooIndustriesValidationPollCount $StateRoot) -lt $Count) {
        if ($Governor.HasExited) { throw "The governor session ended before poll $Count." }
        Start-Sleep -Milliseconds 50
    }
}

function Wait-RooIndustriesValidationPriority {
    param([System.Diagnostics.Process]$Process, [string]$Priority, [System.Diagnostics.Process]$Governor, [string]$What)
    while ($true) {
        $Process.Refresh()
        if ([string]$Process.PriorityClass -eq $Priority) { return [DateTime]::UtcNow }
        if ($Governor.HasExited) { throw "The governor session ended before $What." }
        Start-Sleep -Milliseconds 50
    }
}

function Get-RooIndustriesValidationPollsWithin {
    param([object[]]$Polls, [datetime]$FromUtc, [datetime]$ToUtc)
    $inside = New-Object System.Collections.Generic.List[int]
    for ($index = 0; $index -lt $Polls.Count; $index++) {
        $startedAt = [DateTimeOffset]::Parse([string]$Polls[$index].capturedAtUtc).UtcDateTime
        $endedBy = if ($index + 1 -lt $Polls.Count) { [DateTimeOffset]::Parse([string]$Polls[$index + 1].capturedAtUtc).UtcDateTime } else { $startedAt }
        if ($startedAt -ge $FromUtc -and $endedBy -le $ToUtc) { $inside.Add([int]$Polls[$index].pollIndex) | Out-Null }
    }
    return @($inside.ToArray())
}

function Get-RooIndustriesValidationFirstPollAfter {
    param([object[]]$Polls, [datetime]$AtUtc)
    $poll = @($Polls | Where-Object { [DateTimeOffset]::Parse([string]$_.capturedAtUtc).UtcDateTime -ge $AtUtc }) | Select-Object -First 1
    if ($null -eq $poll) { return [int]::MaxValue }
    return [int]$poll.pollIndex
}

function Initialize-RooIndustriesValidationJobNative {
    if ('RooIndustriesValidationJob' -as [type]) { return }
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class RooIndustriesValidationJob {
    [StructLayout(LayoutKind.Sequential)]
    public struct BasicLimits {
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
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr CreateJobObject(IntPtr attributes, string name);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool SetInformationJobObject(IntPtr job, int infoClass, ref BasicLimits info, int length);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr handle);
    public static void Lock(IntPtr job, bool locked) {
        BasicLimits limits = new BasicLimits();
        limits.LimitFlags = locked ? 0x20u : 0u;
        limits.PriorityClass = 0x4000;
        if (!SetInformationJobObject(job, 2, ref limits, Marshal.SizeOf(limits))) { throw new System.ComponentModel.Win32Exception(); }
    }
}
"@
}

function Lock-RooIndustriesValidationPriority {
    param([System.Diagnostics.Process]$Process)
    Initialize-RooIndustriesValidationJobNative
    $job = [RooIndustriesValidationJob]::CreateJobObject([IntPtr]::Zero, $null)
    if ($job -eq [IntPtr]::Zero) { throw "Could not create a job object: $([Runtime.InteropServices.Marshal]::GetLastWin32Error())" }
    try {
        if (-not [RooIndustriesValidationJob]::AssignProcessToJobObject($job, $Process.Handle)) { throw "Could not put process $($Process.Id) in a job: $([Runtime.InteropServices.Marshal]::GetLastWin32Error())" }
        [RooIndustriesValidationJob]::Lock($job, $true)
    } catch {
        [void][RooIndustriesValidationJob]::CloseHandle($job)
        throw
    }
    return $job
}

function Unlock-RooIndustriesValidationPriority {
    param([IntPtr]$Job)
    try { [RooIndustriesValidationJob]::Lock($Job, $false) } finally { [void][RooIndustriesValidationJob]::CloseHandle($Job) }
}

function Get-RooIndustriesValidationSession {
    param([string]$StateRoot)
    $file = @(Get-ChildItem -LiteralPath $StateRoot -Filter 'session.json' -Recurse -File -ErrorAction SilentlyContinue) | Select-Object -First 1
    if ($null -eq $file) { return $null }
    while ($true) {
        try { return Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json } catch { Start-Sleep -Milliseconds 20 }
    }
}

function Wait-RooIndustriesValidationActive {
    param([string]$StateRoot, [int]$ProcessId, [bool]$Active, [System.Diagnostics.Process]$Governor, [string]$What)
    while ($true) {
        $session = Get-RooIndustriesValidationSession $StateRoot
        $held = $null -ne $session -and @(@($session.activeRestraints) | Where-Object { $null -ne $_ -and [int]$_.processId -eq $ProcessId }).Count -gt 0
        if ($held -eq $Active) { return }
        if ($Governor.HasExited) { throw "The governor session ended before $What." }
        Start-Sleep -Milliseconds 50
    }
}
