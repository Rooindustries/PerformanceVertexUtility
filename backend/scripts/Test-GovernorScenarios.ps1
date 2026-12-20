param([string[]]$Scenario=@('all'),[string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE,[string]$EvidencePath='',[string]$HostDirectory='',[switch]$List,[switch]$ContinueAfterFailure,[ValidateRange(1,64)][int]$ShardCount=1,[ValidateRange(0,63)][int]$ShardIndex=0)
$ErrorActionPreference='Stop'
$script:continueAfterFailure=[bool]$ContinueAfterFailure
$ProgressPreference='SilentlyContinue'
. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
. (Join-Path $PSScriptRoot 'GovernorScenarios\Scenario.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.Process.ps1')
foreach($file in @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'GovernorScenarios') -Filter '*.ps1' -File|Where-Object {$_.Name -ne 'Scenario.Common.ps1'}|Sort-Object Name)){. $file.FullName}
$available=@(Get-Command -CommandType Function -Name 'Test-Scenario*'|ForEach-Object {$_.Name.Substring(13)}|Sort-Object)
$selected=if(Test-Listed $Scenario 'all'){$available}else{@($Scenario|ForEach-Object {$_ -split ','}|Where-Object {$_})}
foreach($name in $selected){if(-not (Test-Listed $available $name)){throw ('Unknown scenario '+$name+'. Known: '+($available -join ', '))}}
if($ShardIndex -ge $ShardCount){throw 'ShardIndex must be lower than ShardCount.'}
$allSelected=@($selected)
if($ShardCount -gt 1){
    $seconds=@{PerFieldRetry=436;IdleExitWatchOrders=247;PidReuse=164;RestoreRace=68;ConfigErrorRestoreBackoff=62;DeniedLookups=55;SleepGap=52}
    $seconds+=@{IdleExit=69;ConflictHoldsField=51;SaveLockWaitBounded=49;RetryRestore=45;RuleFileUnreadable=44}
    $weight=@{}
    foreach($name in $allSelected){$weight[$name]=if($seconds.ContainsKey($name)){$seconds[$name]}else{12}}
    $load=@(0)*$ShardCount
    $mine=New-Object 'System.Collections.Generic.HashSet[string]'
    foreach($name in @($allSelected|Sort-Object @{Expression={$weight[$_]};Descending=$true},@{Expression={$_}})){
        $index=0
        for($i=1;$i -lt $ShardCount;$i++){if($load[$i] -lt $load[$index]){$index=$i}}
        $load[$index]+=$weight[$name]
        if($index -eq $ShardIndex){[void]$mine.Add($name)}
    }
    $selected=@($allSelected|Where-Object {$mine.Contains($_)})
}
if($List){$selected;return}
Assert-RooIndustriesDisposableMachine
if(-not $DotNetPath){$DotNetPath=(Get-Command dotnet.exe -ErrorAction Stop).Source}
$env:DOTNET_ROOT=Split-Path $DotNetPath -Parent
$scriptsRoot=$PSScriptRoot
$repoRoot=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
$work=Join-Path (Get-RooIndustriesLocalAppData) ('rgs-'+[Guid]::NewGuid().ToString('N').Substring(0,16))
[IO.Directory]::CreateDirectory($work)|Out-Null
$workAcl=[Security.AccessControl.DirectorySecurity]::new()
$workAcl.SetAccessRuleProtection($true,$false)
$workAcl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
foreach($sid in @('S-1-5-32-544','S-1-5-18')){$workAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($sid),'FullControl','ContainerInherit,ObjectInherit','None','Allow'))}
$workAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new('S-1-5-32-545'),'ReadAndExecute','ContainerInherit,ObjectInherit','None','Allow'))
(Get-Item -LiteralPath $work).SetAccessControl($workAcl)
[IO.File]::WriteAllText((Join-Path $work 'fixture.marker'),$work)
if(-not $HostDirectory){
    $HostDirectory=Join-Path $work 'host'
    & $DotNetPath publish (Join-Path $repoRoot 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release --self-contained false -p:GovernorTestHooks=true -o $HostDirectory | Out-Null
    if($LASTEXITCODE -ne 0){throw 'Policy host publish failed.'}
    & $DotNetPath publish (Join-Path $repoRoot 'backend\native\Optimizer.SessionHost\Optimizer.SessionHost.csproj') -c Release -r win-x64 --self-contained true -p:GovernorTestHooks=true -o (Join-Path $HostDirectory 'session') | Out-Null
    if($LASTEXITCODE -ne 0){throw 'Session host publish failed.'}
}
$hostDirectory=$HostDirectory
Assert-RooIndustriesHostReadsRedirect $hostDirectory $DotNetPath
$probeDirectory=Join-Path $work 'probe'
Initialize-ScenarioFixtures
$sourceHashes=[ordered]@{}
$publication=Join-Path $scriptsRoot '..\native\Storage\RooIndustriesPublication.cs'
$sourceHashes[$publication]=(Get-FileHash -LiteralPath $publication -Algorithm SHA256).Hash
foreach($file in @(Get-ChildItem -LiteralPath (Join-Path $scriptsRoot 'GovernorScenarios') -File)+@(Get-Item -LiteralPath $PSCommandPath,(Join-Path $scriptsRoot 'BrandCompatibility.Common.ps1'),(Join-Path $hostDirectory 'Optimizer.Host.dll'),(Join-Path $hostDirectory 'Optimizer.Core.dll'))){$sourceHashes[$file.FullName]=(Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash}
$evidence=[ordered]@{sourceHashes=$sourceHashes;startedAtUtc=[DateTime]::UtcNow.ToString('o');machine=$env:COMPUTERNAME;scenarios=[ordered]@{}}
$failed=0
$scenarioRedirect=$null
try {
    $scenarioRedirect=New-RooIndustriesRegistryRedirect 'Scenario'
    foreach($folder in @($hostDirectory,(Join-Path $hostDirectory 'session'))){Add-RooIndustriesRegistryRedirectFile $scenarioRedirect $folder}
    foreach($name in $selected){
        $script:current=[ordered]@{passed=$true;error=$null;checks=New-Object System.Collections.Generic.List[object];measurements=[ordered]@{};startedAtUtc=[DateTime]::UtcNow.ToString('o')}
        $evidence.scenarios[$name]=$script:current
        Write-Output ('SCENARIO '+$name)
        Enter-Scenario $name
        try {& ('Test-Scenario'+$name)}
        catch {
            $script:current.passed=$false;$script:current.error=$_.Exception.Message
            Write-Output ('FAIL '+$name+': '+$_.Exception.Message)
            Write-Output ($_.ScriptStackTrace -split "`n"|Select-Object -First 3)
        }
        finally {
            try {Exit-Scenario} catch {$script:current.passed=$false;Write-Output ('FAIL cleanup of '+$name+': '+$_.Exception.Message)}
        }
        $said=[RooIndustriesJobChild]::Report()
        if(-not $script:current.passed){$failed++}
        if(-not $script:current.passed -and $said){$script:current.error=[string]$script:current.error+$said}
        if(-not $script:current.passed -and $said){Write-Output ('FAIL '+$name+' child output:'+$said)}
        Write-Output ('RESULT '+$name+' '+$(if($script:current.passed){'PASSED'}else{'FAILED'}))
    }
} finally {
    $evidence.finishedAtUtc=[DateTime]::UtcNow.ToString('o')
    if($EvidencePath){[IO.File]::WriteAllText($EvidencePath,($evidence|ConvertTo-Json -Depth 12),[Text.UTF8Encoding]::new($false))}
    foreach($task in @(Get-ScheduledTask -TaskName 'Roo Industries Protected Session *' -ErrorAction SilentlyContinue|Where-Object {@($_.Actions|Where-Object {([string]$_.Execute).StartsWith($work,[StringComparison]::OrdinalIgnoreCase)}).Count -gt 0})){Unregister-ScheduledTask -TaskName $task.TaskName -Confirm:$false -ErrorAction SilentlyContinue}
    try {Remove-RooIndustriesRegistryRedirect $scenarioRedirect} catch {$failed++;Write-Output ('FAIL registry redirect cleanup: '+$_.Exception.Message)}
    if(Test-Path -LiteralPath $work){Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue}
    if(Test-Path -LiteralPath $work){Remove-ScenarioTree $work}
}
Write-Output ('SUMMARY '+($selected.Count-$failed)+' of '+$selected.Count+' scenarios passed')
if($failed -gt 0){exit 1}
