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
        $errorText='';try{Stop-OwnedProcessIdentity $identity}catch{$errorText=$_.Exception.Message}
        Check ($errorText -eq '' -and -not$actor.HasExited) ('A present native actor with different '+$kind+' is left running and counts as gone') $errorText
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
Add-Type -Path (Join-Path $Source 'tools\validation\ProcessOutput\RooIndustriesProcessFixture.cs')
. (Join-Path $Source 'backend\scripts\BrandCompatibility.Common.ps1')
function Wait-Gone([int]$Id){
    $deadline=[DateTime]::UtcNow.AddSeconds(30)
    while(-not [RooIndustriesProcessFixture]::Gone($Id)){
        if([DateTime]::UtcNow -gt $deadline){throw 'An ended process is still open elsewhere'}
        Start-Sleep -Milliseconds 50
    }
}
function Add-EndAtKill($Process){
    $wrapped=[psobject]$Process
    Add-Member -InputObject $wrapped -MemberType ScriptMethod -Name Kill -Force -Value {
        $end=[Diagnostics.Process]::GetProcessById($this.Id)
        $end.Kill()
        $end.WaitForExit()
        $end.Dispose()
        $real=[Diagnostics.Process].GetMethod('Kill',[Type[]]@())
        try{[void]$real.Invoke($this.psobject.BaseObject,@())}catch{throw $_.Exception.GetBaseException()}
    }
    $wrapped
}
function Wait-Loaded($Process){
    $deadline=[DateTime]::UtcNow.AddSeconds(30)
    while(-not $Process.MainModule.FileName){
        if([DateTime]::UtcNow -gt $deadline){throw 'A fixture did not finish starting'}
        Start-Sleep -Milliseconds 25
        $Process.Refresh()
    }
}
function Get-Helper([string]$File,[string]$Name){
    $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source $File),[ref]$null,[ref]$null)
    $found=$ast.Find({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name},$true)
    [scriptblock]::Create($found.Extent.Text)
}
. (Get-Helper 'tools\validation\LoadTimes\LauncherChecks.Common.ps1' 'Process-Row')
. (Get-Helper 'tools\validation\LoadTimes\LauncherChecks.Common.ps1' 'Stop-ProcessRow')
. (Get-Helper 'tools\validation\Governor\Test-GovernorSetupFallbacks.ps1' 'Stop-FixtureRow')
. (Get-Helper 'tools\validation\SetupMigration\Test-SetupMigration.ps1' 'StopIdentity')
. (Get-Helper 'backend\scripts\Validation.Common.ps1' 'Wait-RooIndustriesValidationProcess')
. (Get-Helper 'backend\scripts\Validation.Common.ps1' 'Stop-RooIndustriesValidationProcess')
foreach($helper in 'Stop-ProcessRow','Stop-FixtureRow','StopIdentity'){
    foreach($order in 'gone','ends at kill','different process','refused','not confirmed'){
        $actor=Start-Process -FilePath $ping -ArgumentList '-n','300','127.0.0.1' -PassThru -WindowStyle Hidden
        [void]$actor.get_Handle()
        Wait-Loaded $actor
        $row=Get-CimInstance Win32_Process -Filter ('ProcessId='+$actor.Id)
        $started=$actor.get_StartTime().ToUniversalTime().ToFileTimeUtc().ToString()
        $identity=[pscustomobject]@{processId=$actor.Id;created=$started;executable=$actor.get_MainModule().get_FileName()}
        $snapshot=[Diagnostics.Process]::GetProcessById($actor.Id)
        $stranger=$null;$debug=$null;$thrown=$null
        switch($order){
            'gone' {$actor.Kill();[void]$actor.WaitForExit(15000);$actor.Dispose();Wait-Gone $row.ProcessId}
            'ends at kill' {$snapshot=Add-EndAtKill $snapshot}
            'different process' {
                $stranger=Start-Process -FilePath $ping -ArgumentList '-n','300','127.0.0.1' -PassThru -WindowStyle Hidden
                $snapshot.Dispose();$snapshot=[Diagnostics.Process]::GetProcessById($stranger.Id)
                $actor.Kill();[void]$actor.WaitForExit(15000)
            }
            'refused' {[RooIndustriesProcessFixture]::Allow($actor.get_Handle(),0);$debug=[RooIndustriesProcessFixture]::SetDebug($false)}
            'not confirmed' {
                $wait={param($Milliseconds) if($Milliseconds -ne 0){return $false};[Diagnostics.Process].GetMethod('WaitForExit',[Type[]]@([int])).Invoke($this.psobject.BaseObject,@(0))}
                Add-Member -InputObject $snapshot -MemberType ScriptMethod -Name WaitForExit -Force -Value $wait
            }
        }
        function Get-Process {param([int]$Id,[object]$ErrorAction) $snapshot}
        try {if($helper -eq 'StopIdentity'){StopIdentity $identity}else{& $helper $row}}
        catch {$thrown=$_.Exception}
        finally {
            Remove-Item -LiteralPath Function:\Get-Process
            if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug)}
            $snapshot.Dispose()
        }
        $alive=$order -ne 'gone' -and -not $actor.HasExited
        $label=$helper+' ('+$order+')'
        switch($order){
            'refused' {Check ($thrown -is [ComponentModel.Win32Exception] -and $thrown.NativeErrorCode -eq 5 -and $alive) ($label+' keeps the Windows error of a process it cannot end') $thrown.Message}
            'different process' {Check ($null -eq $thrown -and -not $stranger.HasExited) ($label+' leaves a different process holding the ID running') $thrown.Message}
            'not confirmed' {Check ($null -ne $thrown) ($label+' does not count a process whose exit is not confirmed as stopped')}
            default {Check ($null -eq $thrown -and -not $alive) ($label+' counts a process that ends by itself as stopped') $thrown.Message}
        }
        if($order -ne 'gone'){if(-not $actor.HasExited){$actor.Kill()};$actor.Dispose()}
        if($stranger){if(-not $stranger.HasExited){$stranger.Kill()};$stranger.Dispose()}
    }
}
$actor=Start-Process -FilePath $ping -ArgumentList '-n','300','127.0.0.1' -PassThru -WindowStyle Hidden
[void]$actor.get_Handle()
$errorText=''
try {Stop-RooIndustriesValidationProcess (Add-EndAtKill $actor)}catch{$errorText=$_.Exception.Message}
Check ($errorText -eq '' -and $actor.HasExited) 'A validation process that ends by itself just before it is ended counts as stopped' $errorText
$actor.Dispose()
$passed=@($checks|Where-Object {-not$_.passed}).Count -eq 0
@{passed=$passed;checks=$checks.ToArray()}|ConvertTo-Json -Depth 7|Set-Content -LiteralPath (Join-Path $OutDir 'result.json') -Encoding UTF8
exit [int](-not$passed)
