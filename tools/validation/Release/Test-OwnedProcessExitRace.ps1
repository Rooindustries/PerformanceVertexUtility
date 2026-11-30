param([Parameter(Mandatory=$true)][string]$Source,[Parameter(Mandatory=$true)][string]$OutDir)
$ErrorActionPreference='Stop'
New-Item -ItemType Directory -Path $OutDir|Out-Null
. (Join-Path $Source 'tools\validation\LoadTimes\CleanupOwnership.Common.ps1')
$checks=[Collections.Generic.List[object]]::new()
function Check([bool]$Passed,[string]$Name,[string]$Detail=''){$checks.Add(@{passed=$Passed;check=$Name;detail=$Detail});$(if($Passed){'PASS '}else{'FAIL '})+$Name}
$actor=Start-Process -FilePath (Join-Path ([Environment]::SystemDirectory) 'cmd.exe') -ArgumentList '/d','/c','ping -n 3 127.0.0.1 >nul' -PassThru -WindowStyle Hidden
$owned=New-OwnedProcess $actor
$script:exitedSnapshot=[Diagnostics.Process]::GetProcessById($actor.Id)
try {
    $actor.WaitForExit()
    $exited=$script:exitedSnapshot.HasExited
    function Get-Process {param([int]$Id,[object]$ErrorAction) if($Id -ne $script:exitedSnapshot.Id){throw 'Unexpected forced enumeration PID'};$script:exitedSnapshot}
    $errorText=''
    try {Stop-OwnedProcessIdentity $owned.Identity}catch{$errorText=$_.Exception.Message}
    Check ($errorText -eq '' -and $exited -and $actor.HasExited) 'A native actor exiting after PID enumeration is skipped without a null-handle cleanup failure' $errorText
} finally {Remove-Item -LiteralPath Function:\Get-Process;$script:exitedSnapshot.Dispose();Stop-OwnedProcess $owned;$actor.Dispose()}
$actor=Start-Process -FilePath (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') -ArgumentList '-n','300','127.0.0.1' -PassThru -WindowStyle Hidden
$owned=New-OwnedProcess $actor
try {
    foreach($kind in @('creation','image')){
        $identity=[pscustomobject]@{pid=$owned.Identity.pid;creationTimeFileTimeUtc=$owned.Identity.creationTimeFileTimeUtc;imagePath=$owned.Identity.imagePath}
        if($kind -eq 'creation'){$identity.creationTimeFileTimeUtc=([long]$identity.creationTimeFileTimeUtc+1).ToString()}else{$identity.imagePath+='-foreign'}
        $refused=$false;try{Stop-OwnedProcessIdentity $identity}catch{$refused=$_.Exception.Message -match 'Process identity changed'}
        Check ($refused -and -not$actor.HasExited) ('A present native actor with different '+$kind+' remains strict and alive')
    }
    Stop-OwnedProcessIdentity $owned.Identity
    Check ($actor.WaitForExit(5000)) 'Only the exact started native identity is stopped'
    Stop-OwnedProcessIdentity $owned.Identity
    Check $true 'An absent native PID is skipped'
} finally {Stop-OwnedProcess $owned;$actor.Dispose()}
$ping=Join-Path ([Environment]::SystemDirectory) 'PING.EXE'
foreach($step in -1,0,1){
    $actor=Start-Process -FilePath $ping -ArgumentList '-n','300','127.0.0.1' -PassThru -WindowStyle Hidden
    $owned=New-OwnedProcess $actor
    $end=[Action]{$actor.Kill();[void]$actor.WaitForExit(15000)}.GetNewClosure()
    try {
        if($step -lt 0){$end.Invoke()}
        [RooIndustriesValidationOwnership.Native]::StepForTests=[Action[int]]{param($at) if($at -eq $step){$end.Invoke()}}.GetNewClosure()
        $created=[long]$owned.Identity.creationTimeFileTimeUtc
        $errorText=''
        try {[RooIndustriesValidationOwnership.Native]::Stop($owned.handle,$created,$owned.Identity.imagePath)}catch{$errorText=$_.Exception.Message}
        Check ($errorText -eq '' -and $actor.HasExited) ('A native actor that ends by itself at stop step '+$step+' counts as stopped') $errorText
    } finally {[RooIndustriesValidationOwnership.Native]::StepForTests=$null;Stop-OwnedProcess $owned;$actor.Dispose()}
}
Add-Type -Namespace RooIndustriesExitRace -Name Open -MemberDefinition @'
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint access,bool inherit,int id);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr handle);
'@
$actor=Start-Process -FilePath $ping -ArgumentList '-n','300','127.0.0.1' -PassThru -WindowStyle Hidden
$owned=New-OwnedProcess $actor
$limited=[RooIndustriesExitRace.Open]::OpenProcess(0x101000,$false,$actor.Id)
try {
    $created=[long]$owned.Identity.creationTimeFileTimeUtc
    $errorText=''
    try {[RooIndustriesValidationOwnership.Native]::Stop($limited,$created,$owned.Identity.imagePath)}catch{$errorText=$_.Exception.Message}
    Check ($errorText -ne '' -and -not $actor.HasExited) 'A running native actor that cannot be ended is still a failure' $errorText
} finally {[void][RooIndustriesExitRace.Open]::CloseHandle($limited);Stop-OwnedProcess $owned;$actor.Dispose()}
function Wait-Gone([int]$Id){
    $deadline=[DateTime]::UtcNow.AddSeconds(30)
    for(;;){
        $open=[RooIndustriesExitRace.Open]::OpenProcess(0x100000,$false,$Id)
        if($open -eq [IntPtr]::Zero){return}
        [void][RooIndustriesExitRace.Open]::CloseHandle($open)
        if([DateTime]::UtcNow -gt $deadline){throw 'An ended process is still open elsewhere'}
        Start-Sleep -Milliseconds 50
    }
}
function Get-Helper([string]$File,[string]$Name){
    $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source $File),[ref]$null,[ref]$null)
    $found=$ast.Find({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name},$true)
    [scriptblock]::Create($found.Extent.Text)
}
. (Get-Helper 'tools\validation\LoadTimes\LauncherChecks.Common.ps1' 'Stop-ProcessRow')
. (Get-Helper 'tools\validation\Governor\Test-GovernorSetupFallbacks.ps1' 'Stop-FixtureRow')
. (Get-Helper 'tools\validation\SetupMigration\Test-SetupMigration.ps1' 'StopIdentity')
foreach($helper in 'Stop-ProcessRow','Stop-FixtureRow','StopIdentity'){
    foreach($order in 'gone','opened'){
        $actor=Start-Process -FilePath $ping -ArgumentList '-n','300','127.0.0.1' -PassThru -WindowStyle Hidden
        $actorId=$actor.Id
        $row=Get-CimInstance Win32_Process -Filter ('ProcessId='+$actorId)
        $started=$actor.StartTime.ToUniversalTime().ToFileTimeUtc().ToString()
        $identity=[pscustomobject]@{processId=$actorId;created=$started;executable=$actor.Path}
        $snapshot=[Diagnostics.Process]::GetProcessById($actorId)
        if($order -eq 'gone'){$actor.Kill();[void]$actor.WaitForExit(15000);$actor.Dispose();Wait-Gone $actorId}
        elseif($helper -eq 'StopIdentity'){[void]$snapshot.Handle;$actor.Kill();[void]$actor.WaitForExit(15000)}
        function Get-Process {param([int]$Id,[object]$ErrorAction) $snapshot}
        function Process-Row([int]$processId){$row;if($order -eq 'opened'){$actor.Kill();[void]$actor.WaitForExit(15000)}}
        function Get-CimInstance {param([string]$ClassName,[string]$Filter,[object]$ErrorAction) $row;if($order -eq 'opened'){$actor.Kill();[void]$actor.WaitForExit(15000)}}
        $errorText=''
        try {if($helper -eq 'StopIdentity'){StopIdentity $identity}else{& $helper $row}}
        catch {$errorText=$_.Exception.Message}
        finally {
            Remove-Item -LiteralPath Function:\Get-Process,Function:\Process-Row,Function:\Get-CimInstance
            $snapshot.Dispose()
            if($order -eq 'opened' -and -not $actor.HasExited){$actor.Kill()}
            $actor.Dispose()
        }
        Check ($errorText -eq '') ($helper+' counts a process that ends by itself ('+$order+') as stopped') $errorText
    }
}
$passed=@($checks|Where-Object {-not$_.passed}).Count -eq 0
@{passed=$passed;checks=$checks.ToArray()}|ConvertTo-Json -Depth 7|Set-Content -LiteralPath (Join-Path $OutDir 'result.json') -Encoding UTF8
exit [int](-not$passed)
