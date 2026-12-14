param([string]$Script,[Parameter(Mandatory=$true)][string]$OutDir)
$ErrorActionPreference='Stop'
if(-not $Script){$Script=Join-Path $PSScriptRoot 'Test-GovernorOtherUser.ps1'}
[IO.Directory]::CreateDirectory($OutDir)|Out-Null
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($Script,[ref]$tokens,[ref]$errors)
if($errors.Count){throw 'Other-user fixture source does not parse'}
. (Join-Path $PSScriptRoot '..\..\..\backend\scripts\Validation.Common.ps1')
$switches=@($ast.FindAll({param($node) $node -is [Management.Automation.Language.SwitchStatementAst] -and $node.Condition.Extent.Text -eq '$Phase'},$true))
if($switches.Count -ne 1){throw 'Other-user fixture phase command was not uniquely found'}
$cleanupText=$switches[0].Extent.Text
if($cleanupText -match '\[Microsoft\.Win32\.RegistryKey\]::OpenBaseKey|Registry::HKEY_LOCAL_MACHINE|HKLM:'){throw 'Other-user cleanup fixture refuses a direct registry open'}
if($cleanupText -notmatch '\bRemove-RooIndustriesGovernorRootMarkersForSid\b'){throw 'Other-user cleanup fixture requires the marker deletion seam'}
$command=[scriptblock]::Create($switches[0].Extent.Text)
foreach($node in $ast.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in @('Check','Governor-Task')},$true)){. ([scriptblock]::Create($node.Extent.Text))}
function Get-LocalUser {
    [CmdletBinding()]param([string]$Name)
    if($script:fixture.account){[pscustomobject]@{Name=$account;SID=[pscustomobject]@{Value=$sid}}}
}
function Get-ScheduledTask {
    [CmdletBinding()]param([string]$TaskName='*')
    $script:fixture.discoveries++
    if(($script:fixture.fault -eq 'discovery' -and $script:fixture.discoveries -eq 1) -or ($script:fixture.fault -eq 'rediscovery' -and $script:fixture.discoveries -eq 2)){Write-Error 'Injected task discovery failure';return}
    @($script:fixture.tasks|Where-Object TaskName -Like $TaskName)
}
function Stop-ScheduledTask {
    [CmdletBinding()]param([string]$TaskName,[string]$TaskPath)
    if($script:fixture.fault -eq 'stop' -and $TaskName -eq $tasks[0]){Write-Error 'Injected nonterminating stop failure'}
}
function Unregister-ScheduledTask {
    [CmdletBinding(SupportsShouldProcess=$true)]param([string]$TaskName,[string]$TaskPath)
    $target=if($script:fixture.target -eq 'fixture'){$tasks[0]}else{'RooIndustries.OptimizationSuite.ProcessRules.owned'}
    if($TaskName -eq $target){
        if($script:fixture.fault -eq 'removal'){Write-Error 'Injected nonterminating removal failure';return}
        if($script:fixture.fault -eq 'survivor'){return}
    }
    $script:fixture.tasks=@($script:fixture.tasks|Where-Object {-not($_.TaskName -eq $TaskName -and (-not$TaskPath -or $_.TaskPath -eq $TaskPath))})
}
function Get-CimInstance {
    [CmdletBinding()]param([Parameter(Position=0)][string]$ClassName,[string]$Filter)
    if($ClassName -eq 'Win32_UserProfile' -and $script:fixture.profile){[pscustomobject]@{SID=$sid}}
    elseif($ClassName -ne 'Win32_Process' -and $ClassName -ne 'Win32_UserProfile'){throw 'Unexpected fixture CIM query'}
}
function Remove-CimInstance {
    [CmdletBinding()]param([Parameter(ValueFromPipeline=$true)]$InputObject)
    process {if($InputObject.SID -cne $sid){throw 'Foreign profile removal attempted'};$script:fixture.profile=$false}
}
function Remove-RooIndustriesGovernorRootMarkersForSid([string]$Sid) {
    $script:fixture.markerDeleteCalls++
    $script:fixture.markerSid=$Sid
    if($Sid -cne $script:fixture.sid){throw 'Unexpected fixture marker SID'}
}
function Remove-RooIndustriesGovernorRootsCreatedLevels([string[]]$Levels) {
    $script:fixture.levelCleanupCalls++
    if($Levels.Count -ne 1 -or $Levels[0] -cne 'SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots'){throw ('Unexpected fixture GovernorRoots cleanup record: '+$Levels.Count+' '+(@($Levels)-join '|'))}
    if($script:fixture.fault -eq 'level-cleanup' -and -not $script:fixture.levelFailureInjected){$script:fixture.levelFailureInjected=$true;throw 'Injected GovernorRoots cleanup failure'}
}
function Start-Sleep {param([int]$Seconds)}
function net.exe {
    if(($args -join ' ') -cne ('user '+$account+' /delete')){throw 'Unexpected fixture account command'}
    if(-not$script:fixture.account){Write-Error 'The fixture account does not exist';return}
    $script:fixture.account=$false
}
$rows=@()
$root=Join-Path $OutDir ('other-user-cleanup-'+[Guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($root)|Out-Null
try {
    foreach($case in @('fixture-removal','governor-removal','fixture-survivor','governor-survivor','discovery','rediscovery','stop','foreign','level-cleanup','success','account-missing')){
        $account='cleanup-fixture'
        $sid='S-1-5-21-111-222-333-1001';$foreignSid='S-1-5-21-111-222-333-1002'
        $work=Join-Path $root $case
        [IO.Directory]::CreateDirectory($work)|Out-Null
        $ownerPath=Join-Path $work 'fixture-owner.txt'
        Set-Content -LiteralPath $ownerPath -Value $sid -Encoding ASCII
        $statePath=Join-Path $work 'state.json'
        [IO.File]::WriteAllText($statePath,(@{sid=$sid;createdGovernorRoots=[string[]]@('SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots')}|ConvertTo-Json -Depth 5),[Text.UTF8Encoding]::new($false))
        $state=Get-Content -Raw -LiteralPath $statePath|ConvertFrom-Json
        $createdGovernorRoots=@($state.createdGovernorRoots)
        $probeExe=Join-Path $work 'probe.exe'
        $tasks=@('RooIndustriesGovernorOtherSetup','RooIndustriesGovernorOtherProbe','RooIndustriesGovernorOtherWorker')
        $script:fixture=@{account=($case -ne 'account-missing');profile=$true;discoveries=0;fault=($case -replace '^(fixture|governor)-','');target=$(if($case -like 'governor-*'){'governor'}else{'fixture'});sid=$sid;markerDeleteCalls=0;markerSid='';levelCleanupCalls=0;levelFailureInjected=$false;tasks=@(
            [pscustomobject]@{TaskName=$tasks[0];TaskPath='\';Description='';Principal=[pscustomobject]@{UserId=$(if($case -eq 'foreign'){$foreignSid}else{$sid})}},
            [pscustomobject]@{TaskName=$tasks[1];TaskPath='\Nested\';Description='';Principal=[pscustomobject]@{UserId=$sid}},
            [pscustomobject]@{TaskName='RooIndustries.OptimizationSuite.ProcessRules.owned';TaskPath='\';Description=('owner | '+$sid);Principal=[pscustomobject]@{UserId=$sid}},
            [pscustomobject]@{TaskName='RooIndustries.OptimizationSuite.ProcessRules.foreign';TaskPath='\';Description=('owner | '+$foreignSid);Principal=[pscustomobject]@{UserId=$foreignSid}}
        )}
        $out=[ordered]@{checks=@()};$Phase='cleanup';$failure=''
        $markerCallsBefore=$script:fixture.markerDeleteCalls
        try{$transcript=@(& $command 2>&1|ForEach-Object {$_|Out-String}) -join ''}catch{$failure=$_.Exception.Message;$transcript=$failure}
        $mustKeep=$case -notin @('success','account-missing')
        $levelsFailure=$case -eq 'level-cleanup'
        $expectedAccount=$mustKeep -and -not $levelsFailure
        $expectedProfile=$mustKeep -and -not $levelsFailure
        $receipt=Test-Path -LiteralPath $ownerPath
        $stateExists=Test-Path -LiteralPath $statePath
        $stateText=if($stateExists){Get-Content -Raw -LiteralPath $statePath}else{''}
        $expectedCleanupCalls=[int]($case -in @('success','account-missing','level-cleanup'))
        $markerCallsCorrect=($script:fixture.markerDeleteCalls - $markerCallsBefore) -eq $expectedCleanupCalls -and (-not $expectedCleanupCalls -or $script:fixture.markerSid -ceq $sid)
        $levelCallsBefore=$script:fixture.levelCleanupCalls
        $levelCallsCorrect=$levelCallsBefore -eq $expectedCleanupCalls
        $foreign=@($script:fixture.tasks|Where-Object {$_.Principal.UserId -ceq $foreignSid})
        $stateRecordCorrect=-not $mustKeep -or ($stateText.Contains('"createdGovernorRoots"') -and $stateText.Contains('SOFTWARE\\RooIndustries\\OptimizationSuite\\GovernorRoots'))
        $accountCorrect=$script:fixture.account -eq $expectedAccount
        $profileCorrect=$script:fixture.profile -eq $expectedProfile
        $receiptCorrect=$receipt -eq $mustKeep
        $stateCorrect=$stateExists -eq $mustKeep
        $workCorrect=(Test-Path -LiteralPath $work) -eq $mustKeep
        $foreignCorrect=$foreign.Count -eq $(if($case -eq 'foreign'){2}else{1})
        $passed=$accountCorrect -and $profileCorrect -and $receiptCorrect -and $stateCorrect -and $stateRecordCorrect -and $workCorrect -and $levelCallsCorrect -and $markerCallsCorrect -and $foreignCorrect
        $reported=$failure -or @($out.checks|Where-Object {-not $_.passed}).Count -gt 0
        $passed=$passed -and ([bool]$reported -eq $mustKeep)
        if(-not$mustKeep){$passed=$passed -and $script:fixture.tasks.Count -eq 1}
        if($receipt){$passed=$passed -and (Get-Content -Raw -LiteralPath $ownerPath).Trim() -ceq $sid}
        $rows+=@{case=$case;passed=[bool]$passed;accountPresent=$script:fixture.account;profilePresent=$script:fixture.profile;receiptPresent=$receipt;statePresent=$stateExists;stateRecordPresent=$stateRecordCorrect;levelCleanupCalled=$levelCallsCorrect;markerHelperCalled=$markerCallsCorrect;foreignTasks=$foreign.Count;reported=[bool]$reported;tasksLeft=@($script:fixture.tasks.TaskName);transcript=$transcript}
        if($case -eq 'foreign'){
            $passed=$passed -and $transcript -like ('*'+$tasks[0]+'*')
            $rows[-1].passed=[bool]$passed
            $script:fixture.tasks=@($script:fixture.tasks|Where-Object TaskName -ne $tasks[0])
        }
        if($mustKeep){
            $script:fixture.fault='';$script:fixture.discoveries=0
            $out=[ordered]@{checks=@()};$failure=''
            $state=Get-Content -Raw -LiteralPath $statePath|ConvertFrom-Json
            $createdGovernorRoots=@($state.createdGovernorRoots)
            $levelCallsBefore=$script:fixture.levelCleanupCalls
            $markerCallsBefore=$script:fixture.markerDeleteCalls
            try{$transcript=@(& $command 2>&1|ForEach-Object {$_|Out-String}) -join ''}catch{$failure=$_.Exception.Message;$transcript=$failure}
            $retryMarkerCalled=($script:fixture.markerDeleteCalls - $markerCallsBefore) -eq 1 -and $script:fixture.markerSid -ceq $sid
            $retryLevelCalled=$script:fixture.levelCleanupCalls -eq ($levelCallsBefore+1)
            $passed=-not$failure -and -not$script:fixture.account -and -not$script:fixture.profile -and -not(Test-Path -LiteralPath $work) -and $script:fixture.tasks.Count -eq 1 -and $script:fixture.tasks[0].Principal.UserId -ceq $foreignSid -and $retryMarkerCalled -and $retryLevelCalled -and @($out.checks|Where-Object {-not $_.passed}).Count -eq 0
            $rows+=@{case=($case+'-retry');passed=[bool]$passed;accountPresent=$script:fixture.account;profilePresent=$script:fixture.profile;receiptPresent=(Test-Path -LiteralPath $ownerPath);statePresent=(Test-Path -LiteralPath $statePath);markerHelperCalled=$retryMarkerCalled;levelCleanupCalled=$retryLevelCalled;tasksLeft=@($script:fixture.tasks.TaskName);transcript=$transcript}
        }
    }
}finally{if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
$rows|ConvertTo-Json -Depth 6|Set-Content -LiteralPath (Join-Path $OutDir 'other-user-cleanup.json') -Encoding UTF8
foreach($row in $rows){$(if($row.passed){'PASS '}else{'FAIL '})+$row.case}
exit [int](@($rows|Where-Object {-not $_.passed}).Count -gt 0)
