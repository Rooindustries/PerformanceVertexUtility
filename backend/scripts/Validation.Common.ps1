using module ..\..\tools\validation\SandboxVm\IsolationGuard.psm1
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
    try { $Process.Kill() } catch { if (-not $Process.HasExited) { throw } }
    Wait-RooIndustriesValidationProcess $Process 5
}

function Set-RooIndustriesValidationNormalPriority {
    $current = [System.Diagnostics.Process]::GetCurrentProcess()
    $current.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::Normal
    Set-RooIndustriesProcessIoPriority $current 'Normal'
    $current.Dispose()
}

function Start-RooIndustriesFixtureGuard {
    param([string[]]$CurrentUserKeys=@(),[string[]]$MachineKeys=@(),[string[]]$Folders=@(),[string]$Packages='')
    $current=[Diagnostics.Process]::GetCurrentProcess()
    $plan=@{processId=$current.Id;started=$current.StartTime.ToUniversalTime().Ticks}
    $plan+=@{keys=@($CurrentUserKeys);machineKeys=@($MachineKeys);folders=@($Folders);packages=$Packages}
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
if($plan.packages){
    $installed=@(Get-AppxPackage -PackageTypeFilter Main,Framework -Publisher $plan.packages|Sort-Object IsFramework)
    foreach($package in $installed){Remove-AppxPackage -Package $package.PackageFullName}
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
