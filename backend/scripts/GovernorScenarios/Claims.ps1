function Assert-Refused([scriptblock]$Action,[string]$Expected,[string]$Message){
    $text=$null
    try {& $Action|Out-Null} catch {$text=$_.Exception.Message}
    Note ('refusal: '+$Message) $text
    Assert ($null -ne $text -and $text -like ('*'+$Expected+'*')) $Message
}

function Save-ClaimsRule($Rule,[string]$Folder=$script:policyRoot,[string]$Repo=$repoRoot){
    if(-not (Test-Listed $script:roots $Folder)){$script:roots.Add($Folder)}
    return Core 'rule-save' @{rule=$Rule;repoRoot=$Repo} $Folder
}

function Remove-ClaimsRule($Rule,[string]$Folder=$script:policyRoot){Core 'rule-delete' @{ruleId=$Rule.ruleId} $Folder|Out-Null}

function Invoke-ClaimsApplyOnce([Diagnostics.Process]$Process,[hashtable]$Controls,[string]$Folder=$script:policyRoot,[string]$Data=$script:policyParent){
    $directory=Join-Path $Data ('operations\process-'+[Guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($directory)|Out-Null
    $preview=Join-Path $directory 'preview.json'
    $journal=Join-Path $directory 'journal.json'
    Core 'process-preview' @{processId=$Process.Id;controls=$Controls;outputPath=$preview} $Folder|Out-Null
    $applied=Core 'process-apply' @{previewPath=$preview;reviewHash=(Get-FileHash -LiteralPath $preview -Algorithm SHA256).Hash;journalPath=$journal} $Folder
    return [pscustomobject]@{journal=$journal;status=$applied.status}
}

function Restore-ClaimsApplyOnce([string]$Journal,[string]$Folder=$script:policyRoot){return (Core 'process-restore' @{journalPath=$Journal} $Folder).status}

function New-ClaimsRepo {
    $root=Join-Path $script:scenarioRoot 'repo'
    $profiles=Join-Path $root 'backend\profiles'
    [IO.Directory]::CreateDirectory($profiles)|Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $root 'backend\state'))|Out-Null
    Copy-Item -LiteralPath (Join-Path $repoRoot 'backend\profiles\protected-processes.json') -Destination $profiles
    return $root
}

function New-ClaimsProfile([string]$ImageName,[string]$Kind,[string]$IoPriority=''){
    $profile=[ordered]@{schemaVersion=1;productName='Roo Industries Optimization Suite';profileId=('claims-'+$Kind);name='Claims scenario';profileKind='process-controls';risk='low'
        protectedCatalogPath=(Join-Path $repoRoot 'backend\profiles\protected-processes.json');protectedCompanions=@();protectedPreviewProcessNames=@();safeCandidates=@();targetGames=@();rules=@()}
    if($Kind -eq 'game'){
        $profile.foregroundGame=[ordered]@{ruleId='claims-game';processNames=@($ImageName);priorityClass='AboveNormal';reason='Claims scenario game boost.'}
        if($IoPriority){$profile.foregroundGame.ioPriority=$IoPriority}
    } else {
        $profile.rules=@([ordered]@{ruleId='claims-demote';enabled=$true;match=[ordered]@{processNames=@($ImageName)};action=[ordered]@{actionType='setPriority';priorityClass='BelowNormal';reason='Claims scenario demotion.'};risk='low';rollback=[ordered]@{restorePriorityClass=$true}})
    }
    $path=Join-Path $script:scenarioRoot ('profile-'+$Kind+'.json')
    [IO.File]::WriteAllText($path,($profile|ConvertTo-Json -Depth 12),[Text.UTF8Encoding]::new($false))
    return $path
}

function Read-ClaimsOutput($Lines){return (@($Lines) -join "`n")|ConvertFrom-Json}

function Remove-ClaimsProfile([string]$Folder){
    if(-not $script:claimsProfile -or -not (Test-SamePath $Folder $script:claimsProfile) -or -not (Split-Path $Folder -Leaf).StartsWith('roo-industries-claims-',[StringComparison]::OrdinalIgnoreCase)){throw 'Claims cleanup refused an unrecognized fixture root.'}
    $markers=Get-Item -LiteralPath ('HKLM:\'+$scenarioRedirect.Key) -ErrorAction SilentlyContinue
    $prefix=[IO.Path]::GetFullPath($Folder).TrimEnd('\').ToUpperInvariant()+'\'
    if($markers){try {foreach($name in @($markers.GetValueNames()|Where-Object {$_.StartsWith($prefix,[StringComparison]::Ordinal)})){Remove-ItemProperty -LiteralPath $markers.PSPath -Name $name}} finally {$markers.Dispose()}}
    for($attempt=0;$attempt -lt 20 -and (Test-Path -LiteralPath $Folder);$attempt++){
        try {Remove-Item -LiteralPath $Folder -Recurse -Force -ErrorAction Stop} catch {Start-Sleep -Milliseconds 500}
    }
    if(Test-Path -LiteralPath $Folder){throw ('The claims fixture could not be removed: '+$Folder)}
}

function Initialize-ClaimsRedirect {
    $local=[Environment]::GetFolderPath('LocalApplicationData')
    if(-not [IO.Directory]::Exists($local)){throw 'The real LocalAppData fixture parent is unavailable.'}
    $script:claimsProfile=Join-Path $local ('roo-industries-claims-'+[Guid]::NewGuid().ToString('N'))
    $script:claimsLocal=Join-Path $script:claimsProfile 'local'
    $script:claimsData=Join-Path $script:claimsLocal 'RooIndustriesOptimizationSuite'
    $script:claimsRules=Join-Path $script:claimsData 'process-rules'
    [IO.Directory]::CreateDirectory($script:claimsProfile)|Out-Null
    $security=[Security.AccessControl.DirectorySecurity]::new()
    $security.SetAccessRuleProtection($true,$false)
    $security.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    foreach($sid in @('S-1-5-32-544','S-1-5-18')){$security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($sid),'FullControl','ContainerInherit,ObjectInherit','None','Allow'))}
    (Get-Item -LiteralPath $script:claimsProfile).SetAccessControl($security)
    [IO.Directory]::CreateDirectory($script:claimsData)|Out-Null
    [IO.File]::WriteAllText((Join-Path $script:claimsProfile 'fixture.marker'),$script:claimsRules)
    $script:cleanups.Add({
        $status=Core 'policy-status' @{} $script:claimsRules
        if($status.hostRunning -ne $false){throw ('A governor is still running for '+$script:claimsRules)}
        foreach($child in $script:probes){if(-not $child.HasExited){$child.Kill();$child.WaitForExit(10000)|Out-Null}}
        Remove-ClaimsProfile $script:claimsProfile
        $script:claimsProfile=$null;$script:claimsLocal=$null;$script:claimsData=$null;$script:claimsRules=$null
    })
    Note 'claimsIsolation' @{local=$script:claimsLocal;rules=$script:claimsRules;overlay='child-only HKEY_USERS and HKLM PowerShell drive'}
}

function Start-ClaimsChild([string]$Body,[hashtable]$Values=@{}){
    $id=[Guid]::NewGuid().ToString('N').Substring(0,8)
    $Values['scriptsRoot']=$scriptsRoot
    if($script:claimsProfile -and -not (Test-Path -LiteralPath (Join-Path $script:claimsProfile 'fixture.marker'))){throw 'Claims fixture marker is missing; no child feature was started.'}
    $redirect=[bool]$script:claimsProfile
    if($redirect){$Values['fixtureLocal']=$script:claimsLocal;$Values['fixtureRoot']=$script:claimsData;$Values['fixtureHive']=Join-Path $script:claimsProfile ('hku-'+$id+'.dat');$Values['fixtureMarkers']=$scenarioRedirect.Key}
    $Values['resultPath']=Join-Path $script:scenarioRoot ('child-'+$id+'.json')
    $text="`$ErrorActionPreference='Stop'`r`n`$ProgressPreference='SilentlyContinue'`r`n"
    foreach($key in $Values.Keys){$text+='$'+$key+"='"+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent([string]$Values[$key])+"'`r`n"}
    $text+="function Wait-Signal([string]`$Path,[double]`$Seconds){`$clock=[Diagnostics.Stopwatch]::StartNew();while(-not (Test-Path -LiteralPath `$Path)){if(`$clock.Elapsed.TotalSeconds -gt `$Seconds){throw ('No signal '+`$Path)};Start-Sleep -Milliseconds 10}}`r`n"
    $setup=if($redirect){@'
Add-Type -Path (Join-Path $scriptsRoot 'GovernorScenarios\Claims.Hive.cs')
$overlay=[RooIndustriesClaimsHive]::new($fixtureHive,$fixtureLocal,$fixtureMarkers)
$machineDrive=(Get-PSDrive HKLM).Root
if(-not [string]::Equals($machineDrive,'HKEY_LOCAL_MACHINE',[StringComparison]::Ordinal)){throw 'Claims isolation refused an unexpected machine drive.'}
Remove-PSDrive HKLM -Force
New-PSDrive -Name HKLM -PSProvider Registry -Root 'HKEY_USERS\RooIndustriesClaimsMachine' -Scope Global|Out-Null
. (Join-Path $scriptsRoot 'BrandCompatibility.Common.ps1')
$actual=Get-RooIndustriesLocalDataRoot
if(-not [string]::Equals([IO.Path]::GetFullPath($actual).TrimEnd('\'),[IO.Path]::GetFullPath($fixtureRoot).TrimEnd('\'),[StringComparison]::OrdinalIgnoreCase)){throw ('Claims isolation refused: expected '+$fixtureRoot+', resolver returned '+$actual)}
'@}else{''}
    $text+="try {`r`n"+$setup+"`r`n"+$Body+"`r`n} catch { `$failure=`$_;if(`$machineDrive){Remove-PSDrive HKLM -Force;New-PSDrive -Name HKLM -PSProvider Registry -Root `$machineDrive -Scope Global|Out-Null;`$machineDrive=`$null};if(`$overlay){`$overlay.Dispose();`$overlay=`$null};[IO.File]::WriteAllText(`$resultPath,(@{error=`$failure.Exception.Message+' '+`$failure.ScriptStackTrace}|ConvertTo-Json -Compress)) } finally {if(`$machineDrive){Remove-PSDrive HKLM -Force;New-PSDrive -Name HKLM -PSProvider Registry -Root `$machineDrive -Scope Global|Out-Null};if(`$overlay){`$overlay.Dispose()};if(Test-Path -LiteralPath `$resultPath){[IO.File]::ReadAllText(`$resultPath)}}`r`n"
    $file=Join-Path (Get-RooIndustriesValidationTemp) ('roo-industries-claims-child-'+[Guid]::NewGuid().ToString('N')+'.ps1')
    $script:cleanups.Add({[IO.File]::Delete($file)}.GetNewClosure())
    [IO.File]::WriteAllText($file,$text,[Text.UTF8Encoding]::new($true))
    Assert-RooIndustriesValidationScript $file
    $info=[Diagnostics.ProcessStartInfo]::new((Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'),('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "'+$file+'"'))
    $info.RedirectStandardOutput=$true;$info.RedirectStandardError=$true
    $job=[RooIndustriesJobChild]::Start($info)
    $script:probes.Add($job)
    return [pscustomobject]@{process=$job.Process;job=$job;resultPath=$Values['resultPath']}
}

function Wait-ClaimsChild($Child,[int]$Seconds=240){
    $Child.job.Finish($Seconds*1000,'The child PowerShell')
    if($Child.job.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $Child.resultPath)){$Child.job.Stop('The child PowerShell exited '+$Child.job.ExitCode+$(if(Test-Path -LiteralPath $Child.resultPath){''}else{' without a result'}))}
    $result=[IO.File]::ReadAllText($Child.resultPath)|ConvertFrom-Json
    if($result.error -is [string]){throw ('Child failed: '+$result.error)}
    return $result
}

function Invoke-ClaimsChild([string]$Body,[hashtable]$Values=@{}){return Wait-ClaimsChild (Start-ClaimsChild $Body $Values)}

function Invoke-ClaimsFeature([string]$Script,[hashtable]$Arguments){
    $body='$splat=@{};foreach($property in (ConvertFrom-Json $argumentsJson).PSObject.Properties){$splat[$property.Name]=if($property.Value -is [bool]){[switch]$property.Value}else{$property.Value}};$output=@(& (Join-Path $scriptsRoot $scriptName) @splat) -join "`n";[IO.File]::WriteAllText($resultPath,$output)'
    $result=Invoke-ClaimsChild $body @{scriptName=$Script;argumentsJson=($Arguments|ConvertTo-Json -Compress)}
    $script:current.measurements['feature: '+$Script]=$result
    return $result
}

function Get-ClaimsCpuSetId([Diagnostics.Process]$Process){
    $status=Read-ClaimsOutput (& (Join-Path $scriptsRoot 'Invoke-ProcessCpuSets.ps1') -Action Status -TargetProcessId $Process.Id)
    $available=@($status.data.topology|Where-Object {-not $_.allocated -or $_.allocatedToTargetProcess})
    if($available.Count -lt 2){throw 'This PC exposes fewer than two usable CPU Set IDs.'}
    return [uint32]$available[1].id
}

function Invoke-ClaimsCpuSets([Diagnostics.Process]$Process,[uint32]$CpuSetId){
    $directory=Join-Path $script:policyParent ('operations\cpu-'+[Guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($directory)|Out-Null
    $preview=Join-Path $directory 'preview.json'
    $journal=Join-Path $directory 'journal.json'
    $cpuScript=Join-Path $scriptsRoot 'Invoke-ProcessCpuSets.ps1'
    $previewed=Read-ClaimsOutput (& $cpuScript -Action Preview -TargetProcessId $Process.Id -CpuSetId $CpuSetId -OutputPath $preview)
    if($previewed.status -ne 'preview'){throw ('CPU selection preview failed: '+($previewed.errors|ConvertTo-Json -Compress -Depth 6))}
    $applied=Read-ClaimsOutput (& $cpuScript -Action Apply -InputPath $preview -ReviewSha256 (Get-FileHash -LiteralPath $preview -Algorithm SHA256).Hash -JournalPath $journal -ConfirmApply)
    return [pscustomobject]@{journal=$journal;status=$applied.status;errors=$applied.errors}
}

function Invoke-ClaimsChildCpuSets([Diagnostics.Process]$Process,[uint32]$CpuSetId){
    $directory=Join-Path $script:policyParent ('operations\cpu-'+[Guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($directory)|Out-Null
    $body=@'
$cpuScript=Join-Path $scriptsRoot 'Invoke-ProcessCpuSets.ps1'
$preview=(@(& $cpuScript -Action Preview -TargetProcessId ([int]$processId) -CpuSetId ([uint32]$cpuSetId) -OutputPath $previewPath) -join "`n")|ConvertFrom-Json
$applied=$null
if($preview.status -eq 'preview'){$applied=(@(& $cpuScript -Action Apply -InputPath $previewPath -ReviewSha256 (Get-FileHash -LiteralPath $previewPath -Algorithm SHA256).Hash -JournalPath $journalPath -ConfirmApply) -join "`n")|ConvertFrom-Json}
[IO.File]::WriteAllText($resultPath,(@{preview=$preview.status;status=$(if($applied){$applied.status}else{$preview.status});errors=$(if($applied){$applied.errors}else{$preview.errors})}|ConvertTo-Json -Depth 8 -Compress))
'@
    return Invoke-ClaimsChild $body @{processId=$Process.Id;cpuSetId=$CpuSetId;previewPath=(Join-Path $directory 'preview.json');journalPath=(Join-Path $directory 'journal.json')}
}

function Set-ClaimsReadDenied([string]$Path,[bool]$Denied){
    $file=[IO.FileInfo]::new($Path)
    $security=$file.GetAccessControl([Security.AccessControl.AccessControlSections]::Access)
    $rule=[Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.WindowsIdentity]::GetCurrent().User,[Security.AccessControl.FileSystemRights]::ReadData,[Security.AccessControl.AccessControlType]::Deny)
    if($Denied){$security.AddAccessRule($rule)}else{[void]$security.RemoveAccessRule($rule)}
    $file.SetAccessControl($security)
}

function Test-ScenarioClaimsApplyOnceFirst {
    $path=Copy-Probe 'ClaimsApplyOnce.exe'
    $probe=Start-Probe $path
    $other=Join-Path (Join-Path $script:scenarioRoot 'elsewhere') 'ClaimsApplyOnce.exe'
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'}
    Assert ($applied.status -eq 'applied' -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Apply once lowered the probe CPU priority and kept its journal in the data operations folder'
    Assert-Refused {Save-ClaimsRule (New-Rule $path @{cpuPriority='High'})} 'Undo the Apply once change on ClaimsApplyOnce.exe (or close ClaimsApplyOnce.exe) first' 'A path rule for the same CPU priority is refused while Apply once holds it'
    Assert-Refused {Save-ClaimsRule (New-Rule $other @{cpuPriority='High'} -MatchMode 'filename')} 'Undo the Apply once change on ClaimsApplyOnce.exe (or close ClaimsApplyOnce.exe) first' 'A file-name rule from another folder is refused for the same running app'
    Assert ((Read-Field $probe 'cpuPriority') -eq 'BelowNormal' -and @(Get-ChildItem -LiteralPath (Join-Path $script:policyRoot 'rules') -Filter '*.json' -ErrorAction SilentlyContinue).Count -eq 0) 'Refused saves wrote no rule and left the Apply once value in place'
    $unrelated=New-Rule $path @{ioPriority=1}
    Save-ClaimsRule $unrelated|Out-Null
    Assert $true 'A rule for a setting Apply once did not change is still allowed'
    Remove-ClaimsRule $unrelated
    $elsewhere=New-Rule $other @{cpuPriority='High'}
    Save-ClaimsRule $elsewhere|Out-Null
    Assert $true 'A path rule for a different folder with the same file name is not blocked'
    Remove-ClaimsRule $elsewhere
    Assert ((Restore-ClaimsApplyOnce $applied.journal) -eq 'restored' -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'Undo restored the original CPU priority'
    Save-ClaimsRule (New-Rule $path @{cpuPriority='High'})|Out-Null
    Assert $true 'After undo the same rule saves'
}

function Get-ClaimsChange($Journal,[string]$Name){return @($Journal.changes|Where-Object name -eq $Name)}

function Test-ScenarioClaimsApplyOnceUndoKeepsOtherValue {
    $path=Copy-Probe 'ClaimsUndoKept.exe'
    $probe=Start-Probe $path
    $memoryBefore=Read-Field $probe 'memoryPriority'
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal';memoryPriority=3}
    Assert ($applied.status -eq 'applied' -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal' -and (Read-Field $probe 'memoryPriority') -eq 3) 'Apply once lowered the probe CPU and memory priority'
    Set-Field $probe 'cpuPriority' 'Idle'
    $undo=Core 'process-restore' @{journalPath=$applied.journal}
    $kept=@(Get-ClaimsChange $undo 'cpuPriority')
    Note 'undo' ([ordered]@{status=$undo.status;changes=@($undo.changes|ForEach-Object {[ordered]@{name=$_.name;status=$_.status;observed=$_.observed;error=$_.error}})})
    Assert ($undo.status -eq 'restored' -and $kept.Count -eq 1 -and $kept[0].status -eq 'leftAsSet' -and $kept[0].error -ceq 'Left as another program set it.' -and [string]$kept[0].observed -eq 'Idle') 'Undo finishes and names the CPU priority another program set after Apply once'
    Assert ((Read-Field $probe 'cpuPriority') -eq 'Idle' -and (Read-Field $probe 'memoryPriority') -eq $memoryBefore) 'Undo keeps the other program''s CPU priority and restores the memory priority it changed'
    $again=Core 'process-restore' @{journalPath=$applied.journal}
    Assert ($again.status -eq 'restored' -and (Read-Field $probe 'cpuPriority') -eq 'Idle' -and (Read-Field $probe 'memoryPriority') -eq $memoryBefore) 'Pressing Undo again changes nothing'
    Save-ClaimsRule (New-Rule $path @{cpuPriority='High'})|Out-Null
    Assert $true 'After that Undo a rule for the same CPU priority saves'
}

function Test-ScenarioClaimsApplyOnceUndoRace {
    $path=Copy-Probe 'ClaimsUndoRace.exe'
    $probe=Start-Probe $path
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'}
    Assert ($applied.status -eq 'applied' -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Apply once lowered the probe CPU priority'
    $call=Invoke-HostLater 'process-restore' @{journalPath=$applied.journal} @{ROO_INDUSTRIES_TEST_RESTORE_INTENT_PAUSE_MS='4000'}
    $paused=Wait-Until {(Get-ClaimsChange (Read-RooIndustriesOperationJson $applied.journal).data 'cpuPriority')[0].status -eq 'restoreIntent'} 20
    Assert ($null -ne $paused -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Undo saved its intent and paused before writing'
    Set-Field $probe 'cpuPriority' 'Idle'
    $undo=Read-HostLater $call
    $kept=@(Get-ClaimsChange $undo.data 'cpuPriority')
    Note 'undo' ([ordered]@{status=$undo.status;error=$undo.error.message;journal=$undo.data.status;changes=@($undo.data.changes|ForEach-Object {[ordered]@{name=$_.name;status=$_.status;observed=$_.observed;error=$_.error}})})
    Assert ($undo.status -eq 'completed' -and $undo.data.status -eq 'restored' -and $kept.Count -eq 1 -and $kept[0].status -eq 'leftAsSet' -and [string]$kept[0].observed -eq 'Idle') 'A value another program sets just before Undo writes is named and Undo finishes'
    Assert ((Read-Field $probe 'cpuPriority') -eq 'Idle') 'Undo does not overwrite it'
}

function Assert-ClaimsUndoRestored([string]$Journal,[string]$Repo,[Diagnostics.Process]$Process,[string]$Message){
    $undo=Core 'process-restore' @{journalPath=$Journal;repoRoot=$Repo} $script:claimsRules
    $cpu=@(Get-ClaimsChange $undo 'cpuPriority')
    Note ('undo: '+$Message) ([ordered]@{status=$undo.status;changes=@($undo.changes|ForEach-Object {[ordered]@{name=$_.name;status=$_.status;observed=$_.observed;error=$_.error}})})
    Assert ($undo.status -eq 'restored' -and $cpu.Count -eq 1 -and $cpu[0].status -eq 'restored' -and (Read-Field $Process 'cpuPriority') -eq 'Normal') $Message
}

function Write-ClaimsProfilePointer($Applied){
    $pointer=Join-Path $script:claimsData 'settings\process-profile-recovery.json'
    [IO.Directory]::CreateDirectory((Split-Path $pointer -Parent))|Out-Null
    [IO.File]::WriteAllText($pointer,(@{path=[string]$Applied.backup.location;id=[string]$Applied.backup.backupId;generation=[Guid]::NewGuid().ToString('N')}|ConvertTo-Json -Compress),[Text.UTF8Encoding]::new($false))
}

function Test-ScenarioClaimsApplyOnceUndoOwnChange {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $name='ClaimsUndoGame.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'} $script:claimsRules $script:claimsData
    Assert ($applied.status -eq 'applied' -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Apply once lowered the probe CPU priority'
    $session=Invoke-ClaimsFeature 'Start-GameTuneSession.ps1' @{ProfilePath=(New-ClaimsProfile $name 'game');StateRoot=$state;MaxDurationSeconds=1;PollIntervalSeconds=1;ConfirmApply=$true}
    Assert ($session.restorable -eq $true -and (Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'Game priority raised the CPU priority Apply once had lowered'
    Assert-ClaimsUndoRestored $applied.journal $repo $probe 'Undo puts the original CPU priority back under Game priority instead of calling its value another program''s'
    $stopped=Invoke-ClaimsFeature 'Stop-GameTuneSession.ps1' @{SessionPath=$session.sessionPath;BackupPath=$session.backupManifestPath;StateRoot=$state;ConfirmApply=$true}
    Note 'gameStop' @{restorable=$stopped.restorable;skipped=@($stopped.skippedItems|ForEach-Object {$_.reason})}
    Assert ($stopped.restorable -eq $false -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'Game priority Stop then closes and leaves the original in place'

    $name='ClaimsUndoProfile.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='AboveNormal'} $script:claimsRules $script:claimsData
    $profile=Invoke-ClaimsFeature 'Apply-ProcessProfile.ps1' @{ProfilePath=(New-ClaimsProfile $name 'background');StateRoot=$state;ConfirmApply=$true}
    Write-ClaimsProfilePointer $profile
    Assert ($applied.status -eq 'applied' -and $profile.backup.location -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Background priorities lowered the CPU priority Apply once had raised'
    Assert-ClaimsUndoRestored $applied.journal $repo $probe 'Undo puts the original CPU priority back under Background priorities'
    $restored=Invoke-ClaimsFeature 'Restore-ProcessProfileBackup.ps1' @{BackupPath=[string]$profile.backup.location;ConfirmApply=$true}
    Note 'profileUndo' $restored.status
    Assert ((Read-Field $probe 'cpuPriority') -eq 'Normal') 'Background priorities Undo then leaves the original in place'

    $probe=Start-Probe (Copy-Probe 'ClaimsUndoSession.exe')
    $memory=Read-Field $probe 'memoryPriority'
    $boost=if($memory -eq 2){3}else{2}
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'} $script:claimsRules $script:claimsData
    $session=Join-Path $script:claimsData ('operations\game-session-'+[Guid]::NewGuid().ToString('N')+'\session')
    [IO.Directory]::CreateDirectory($session)|Out-Null
    $preview=Join-Path $session 'launcher-preview.json'
    $launcher=Join-Path $session 'launcher-journal.json'
    Core 'process-preview' @{processId=$probe.Id;controls=@{cpuPriority='AboveNormal';memoryPriority=$boost};outputPath=$preview} $script:claimsRules|Out-Null
    $tuned=Core 'process-apply' @{previewPath=$preview;reviewHash=(Get-FileHash -LiteralPath $preview -Algorithm SHA256).Hash;journalPath=$launcher} $script:claimsRules
    Assert ($applied.status -eq 'applied' -and $tuned.status -eq 'applied' -and (Read-Field $probe 'cpuPriority') -eq 'AboveNormal' -and (Read-Field $probe 'memoryPriority') -eq $boost) 'A game session record raised the CPU priority Apply once had lowered and changed the memory priority'
    Assert-ClaimsUndoRestored $applied.journal $repo $probe 'Undo puts the original CPU priority back under a game session record'
    $record=(Read-RooIndustriesOperationJson $launcher).data
    Note 'sessionRecord' ([ordered]@{status=$record.status;changes=@($record.changes|ForEach-Object {[ordered]@{name=$_.name;status=$_.status}})})
    Assert ($record.status -eq 'applied' -and (Get-ClaimsChange $record 'cpuPriority')[0].status -eq 'restored' -and (Get-ClaimsChange $record 'memoryPriority')[0].status -eq 'applied' -and (Read-Field $probe 'memoryPriority') -eq $boost) 'Undo first undoes only the game session''s CPU priority, so that record stays consistent and keeps its other setting'
    Assert ((Core 'process-restore' @{journalPath=$launcher;repoRoot=$repo} $script:claimsRules).status -eq 'restored' -and (Read-Field $probe 'cpuPriority') -eq 'Normal' -and (Read-Field $probe 'memoryPriority') -eq $memory) 'The game session''s own Undo then restores its other setting and finishes'

    $name='ClaimsUndoForeign.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='AboveNormal'} $script:claimsRules $script:claimsData
    $profile=Invoke-ClaimsFeature 'Apply-ProcessProfile.ps1' @{ProfilePath=(New-ClaimsProfile $name 'background');StateRoot=$state;ConfirmApply=$true}
    Write-ClaimsProfilePointer $profile
    Assert ($applied.status -eq 'applied' -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Background priorities lowered the CPU priority Apply once had raised'
    Set-Field $probe 'cpuPriority' 'Idle'
    $undo=Core 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo} $script:claimsRules
    $kept=@(Get-ClaimsChange $undo 'cpuPriority')
    Note 'foreignUndo' ([ordered]@{status=$undo.status;changes=@($undo.changes|ForEach-Object {[ordered]@{name=$_.name;status=$_.status;observed=$_.observed}})})
    Assert ($undo.status -eq 'restored' -and $kept.Count -eq 1 -and $kept[0].status -eq 'leftAsSet' -and [string]$kept[0].observed -eq 'Idle' -and (Read-Field $probe 'cpuPriority') -eq 'Idle') 'A value another program set over Background priorities is still kept and named'
    Invoke-ClaimsFeature 'Restore-ProcessProfileBackup.ps1' @{BackupPath=[string]$profile.backup.location;ConfirmApply=$true}|Out-Null
    Assert ((Read-Field $probe 'cpuPriority') -eq 'Idle') 'Background priorities Undo keeps it too'
}

function Test-ScenarioClaimsUndoUnsureKeepsPending {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $probe=Start-Probe (Copy-Probe 'ClaimsUndoUnread.exe')
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'} $script:claimsRules $script:claimsData
    $damaged=Join-Path $script:claimsData ('operations\process-'+[Guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($damaged)|Out-Null
    [IO.File]::WriteAllText((Join-Path $damaged 'journal.json'),'{"schemaVersion":1,"status":"unknown"}',[Text.UTF8Encoding]::new($false))
    Set-Field $probe 'cpuPriority' 'Idle'
    $undo=Core 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo} $script:claimsRules
    Show-ClaimsJournal 'unreadUndo' $undo
    $change=(Get-ClaimsChange $undo 'cpuPriority')[0]
    Assert ($undo.status -eq 'needsReconciliation' -and $change.status -eq 'applied' -and [string]$change.error -like 'A saved change file is damaged:*' -and (Read-Field $probe 'cpuPriority') -eq 'Idle') 'When one of the app''s own records can''t be read, Undo keeps recovery pending, says which file is damaged and keeps the value'
    Remove-Item -LiteralPath $damaged -Recurse -Force
    $undo=Core 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo} $script:claimsRules
    $change=(Get-ClaimsChange $undo 'cpuPriority')[0]
    Assert ($undo.status -eq 'restored' -and $change.status -eq 'leftAsSet' -and [string]$change.observed -eq 'Idle' -and (Read-Field $probe 'cpuPriority') -eq 'Idle') 'Once that file is gone, Undo keeps and names the other program''s value and finishes'

    $name='ClaimsUndoLegacy.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'} $script:claimsRules $script:claimsData
    Set-Field $probe 'cpuPriority' 'Idle'
    $id='process-governor-claims-legacy'
    $directory=Join-Path $repo ('backend\state\process-governor-sessions\'+$id)
    [IO.Directory]::CreateDirectory($directory)|Out-Null
    $snapshot=[ordered]@{processId=$probe.Id;processName=$name;executablePath=$path;originalPriorityClass='BelowNormal';processStartTimeUtc=$probe.StartTime.ToUniversalTime().ToString('o');capturedAtUtc=[DateTime]::UtcNow.ToString('o');sessionId=$id}
    ([ordered]@{sessionId=$id;snapshots=@($snapshot)}|ConvertTo-Json -Depth 12)|Set-Content -LiteralPath (Join-Path $directory 'backup.json') -Encoding UTF8
    ([ordered]@{sessionId=$id;status='completed';restorable=$true;activeRestraints=@();restoredItems=@()}|ConvertTo-Json -Depth 12)|Set-Content -LiteralPath (Join-Path $directory 'session.json') -Encoding UTF8
    $undo=Core 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo} $script:claimsRules
    Show-ClaimsJournal 'legacyUndo' $undo
    $change=(Get-ClaimsChange $undo 'cpuPriority')[0]
    Assert ($undo.status -eq 'needsReconciliation' -and $change.status -eq 'applied' -and [string]$change.error -ne '' -and (Read-Field $probe 'cpuPriority') -eq 'Idle') 'A Background limits record that doesn''t say what value it set keeps Undo pending instead of overwriting the value (fabricated older record)'
    $snapshot.proposedPriorityClass='Idle'
    ([ordered]@{sessionId=$id;snapshots=@($snapshot)}|ConvertTo-Json -Depth 12)|Set-Content -LiteralPath (Join-Path $directory 'backup.json') -Encoding UTF8
    $undo=Core 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo} $script:claimsRules
    Assert ($undo.status -eq 'restored' -and (Get-ClaimsChange $undo 'cpuPriority')[0].status -eq 'restored' -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'When the older record says it set that value, Undo puts the original back'
}

function Test-ScenarioClaimsApplyOnceUndoHeldSave {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $name='ClaimsUndoHeld.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'} $script:claimsRules $script:claimsData
    $session=Invoke-ClaimsFeature 'Start-GameTuneSession.ps1' @{ProfilePath=(New-ClaimsProfile $name 'game');StateRoot=$state;MaxDurationSeconds=1;PollIntervalSeconds=1;ConfirmApply=$true}
    Assert ($applied.status -eq 'applied' -and $session.restorable -eq $true -and (Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'Game priority raised the CPU priority Apply once had lowered'
    $folder=Split-Path $applied.journal -Parent
    $call=Invoke-HostLater 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo;policyRoot=$script:claimsRules} @{ROO_INDUSTRIES_TEST_RESTORE_INTENT_PAUSE_MS='5000'}
    $paused=Wait-Until {(Get-ClaimsChange (Read-RooIndustriesOperationJson $applied.journal).data 'cpuPriority')[0].status -eq 'restoreIntent'} 20 50
    Assert ($null -ne $paused) 'Undo saved its intent and paused before writing'
    $files=@([IO.Directory]::GetFiles($folder)).Count
    $hold=[IO.FileStream]::new($applied.journal,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try {
        $waiting=Wait-Until {@([IO.Directory]::GetFiles($folder)).Count -gt $files} 20 50
        Set-Field $probe 'cpuPriority' 'Idle'
    } finally {$hold.Dispose()}
    Assert ($null -ne $waiting) 'Undo waits to save what it gives back while its record is in use'
    $undo=Read-HostLater $call
    Show-ClaimsJournal 'undo' $undo.data
    Assert ($undo.data.status -eq 'restored' -and (Get-ClaimsChange $undo.data 'cpuPriority')[0].status -eq 'leftAsSet' -and (Read-Field $probe 'cpuPriority') -eq 'Idle') 'A value another program sets during that save is named and not overwritten'
}

function Test-ScenarioClaimsApplyOnceUndoOwnRace {
    $name='ClaimsUndoGameRace.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $repo=New-ClaimsRepo
    $hookScripts=New-ClaimsScriptFixture $repo $true
    $state=Join-Path $repo 'backend\state'
    $sessions=Join-Path $state 'game-tune-sessions'
    [IO.Directory]::CreateDirectory($sessions)|Out-Null
    [IO.File]::WriteAllText((Join-Path $sessions 'test-pause-ms.txt'),'12000')
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'}
    Assert ($applied.status -eq 'applied' -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Apply once lowered the probe CPU priority'
    $call=Invoke-HostLater 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo} @{ROO_INDUSTRIES_TEST_RESTORE_INTENT_PAUSE_MS='10000'}
    $paused=Wait-Until {(Get-ClaimsChange (Read-RooIndustriesOperationJson $applied.journal).data 'cpuPriority')[0].status -eq 'restoreIntent'} 20
    Assert ($null -ne $paused -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Undo saved its intent and paused before writing'
    $gate=[Threading.Mutex]::new($false,'Global\RooIndustriesGovernorGate-'+[Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
    $held=$gate.WaitOne(30000)
    try {$session=Read-ClaimsOutput (& (Join-Path $hookScripts 'Start-GameTuneSession.ps1') -ProfilePath (New-ClaimsProfile $name 'game') -StateRoot $state -MaxDurationSeconds 1 -PollIntervalSeconds 1 -ConfirmApply)}
    finally {if($held){$gate.ReleaseMutex()};$gate.Dispose()}
    $raised=Read-Field $probe 'cpuPriority'
    $snapshot=@((Read-RooIndustriesSharedText $session.backupManifestPath|ConvertFrom-Json).snapshots)[0]
    Note 'session' ([ordered]@{status=$session.sessionStatus;restorable=$session.restorable;cpuPriority=$raised;original=$snapshot.originalPriorityClass;errors=@($session.errors|ForEach-Object {$_.message})})
    Assert ($held -and $session.restorable -eq $true -and $raised -eq 'AboveNormal') 'Game priority read the CPU priority while Undo was paused and raised it while Undo waited to write'
    $undo=Read-HostLater $call
    $restored=Read-Field $probe 'cpuPriority'
    Note 'undo' ([ordered]@{status=$undo.status;error=$undo.error.message;journal=$undo.data.status;cpuPriority=$restored;changes=@($undo.data.changes|ForEach-Object {[ordered]@{name=$_.name;status=$_.status;observed=$_.observed;error=$_.error}})})
    Assert ($undo.status -eq 'completed' -and $undo.data.status -eq 'restored' -and (Get-ClaimsChange $undo.data 'cpuPriority')[0].status -eq 'restored' -and $restored -eq 'Normal') 'Undo still puts the original back when Game priority set the value just before Undo wrote'
    $stopped=Read-ClaimsOutput (& (Join-Path $scriptsRoot 'Stop-GameTuneSession.ps1') -SessionPath $session.sessionPath -BackupPath $session.backupManifestPath -StateRoot $state -ConfirmApply)
    $final=Read-Field $probe 'cpuPriority'
    Note 'stop' ([ordered]@{status=$stopped.status;restorable=$stopped.restorable;cpuPriority=$final;errors=@($stopped.errors|ForEach-Object {$_.message})})
    Assert ($stopped.restorable -eq $false -and $final -eq 'Normal') 'Game priority Stop then closes and leaves the original in place'
}

function Show-ClaimsJournal([string]$Name,$Journal){
    Note $Name ([ordered]@{status=$Journal.status;changes=@($Journal.changes|ForEach-Object {[ordered]@{name=$_.name;status=$_.status;observed=$_.observed;error=$_.error;released=@($_.released|Where-Object {$null -ne $_}|ForEach-Object {$_.feature})}})})
}

function New-ClaimsSessionRecord([Diagnostics.Process]$Process,[hashtable]$Controls){
    $session=Join-Path $script:claimsData ('operations\game-session-'+[Guid]::NewGuid().ToString('N')+'\session')
    [IO.Directory]::CreateDirectory($session)|Out-Null
    $preview=Join-Path $session 'launcher-preview.json'
    $journal=Join-Path $session 'launcher-journal.json'
    Core 'process-preview' @{processId=$Process.Id;controls=$Controls;outputPath=$preview} $script:claimsRules|Out-Null
    $applied=Core 'process-apply' @{previewPath=$preview;reviewHash=(Get-FileHash -LiteralPath $preview -Algorithm SHA256).Hash;journalPath=$journal} $script:claimsRules
    return [pscustomobject]@{journal=$journal;status=$applied.status}
}

function Test-ScenarioClaimsUndoIncompleteBackup {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $name='ClaimsIncomplete.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'} $script:claimsRules $script:claimsData
    $session=Invoke-ClaimsFeature 'Start-GameTuneSession.ps1' @{ProfilePath=(New-ClaimsProfile $name 'game');StateRoot=(Join-Path $repo 'backend\state');MaxDurationSeconds=1;PollIntervalSeconds=1;ConfirmApply=$true}
    $request=@{journalPath=$applied.journal;repoRoot=$repo;policyRoot=$script:claimsRules}
    foreach($point in 'beforeHolders','afterHolders'){
        if($point -eq 'afterHolders'){
            $call=Invoke-HostLater 'process-restore' $request @{ROO_INDUSTRIES_TEST_RESTORE_INTENT_PAUSE_MS='4000'}
            $paused=Wait-Until {(Get-ClaimsChange (Read-RooIndustriesOperationJson $applied.journal).data 'cpuPriority')[0].status -eq 'restoreIntent'} 20
            Assert ($null -ne $paused) 'Undo found the Game priority claim and saved its intent'
        }
        $lock=[IO.File]::Open($session.backupManifestPath,'Open','Read','None')
        try {
            $undo=if($point -eq 'beforeHolders'){Core 'process-restore' $request}else{(Read-HostLater $call).data}
        } finally {$lock.Dispose()}
        Show-ClaimsJournal $point $undo
        $change=(Get-ClaimsChange $undo 'cpuPriority')[0]
        Assert ($undo.status -eq 'needsReconciliation' -and $change.status -in 'applied','restoreIntent' -and $change.error -and -not $change.released -and (Read-Field $probe 'cpuPriority') -eq 'AboveNormal') "An unreadable backup at $point leaves priority and the claim intact"
    }
    $retry=Core 'process-restore' $request
    Assert ($retry.status -eq 'restored' -and (Get-ClaimsChange $retry 'cpuPriority')[0].released[0].feature -eq 'Game priority' -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'Retry releases the recovered claim and restores the priority'
}

function Test-ScenarioClaimsUndoReleaseSave {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $name='ClaimsSave.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'} $script:claimsRules $script:claimsData
    $session=Invoke-ClaimsFeature 'Start-GameTuneSession.ps1' @{ProfilePath=(New-ClaimsProfile $name 'game');StateRoot=(Join-Path $repo 'backend\state');MaxDurationSeconds=1;PollIntervalSeconds=1;ConfirmApply=$true}
    $request=@{journalPath=$applied.journal;repoRoot=$repo;policyRoot=$script:claimsRules}
    $call=Invoke-HostLater 'process-restore' $request @{ROO_INDUSTRIES_TEST_FAIL_RELEASE_SAVE='1'}
    $failed=(Read-HostLater $call).data
    Show-ClaimsJournal 'saveFailure' $failed
    $change=(Get-ClaimsChange $failed 'cpuPriority')[0]
    Assert ($failed.status -eq 'needsReconciliation' -and $change.status -eq 'restoreIntent' -and $change.error -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'A release failure after readback leaves Undo pending'
    $lock=[IO.File]::Open($session.backupManifestPath,'Open','Read','None')
    try {$retry=Core 'process-restore' $request} finally {$lock.Dispose()}
    Assert ($retry.status -eq 'needsReconciliation') 'Even with the original already in place, retry waits for complete ownership evidence'
    $retry=Core 'process-restore' $request
    $change=(Get-ClaimsChange $retry 'cpuPriority')[0]
    Assert ($retry.status -eq 'restored' -and $change.status -eq 'restored' -and -not $change.error -and $change.released[0].feature -eq 'Game priority') 'Retry saves the release using the value observed before the write'
}

function Get-ClaimsDamagedJournals([string]$Json) {
    $cases=[ordered]@{
        nullChange={$journal.changes=@($null)}
        scalarChanges={$journal.changes=$change}
        missingName={$change.PSObject.Properties.Remove('name')}
        badTime={$change.appliedAtUtc='yesterday'}
        nullRelease={$change.released=@($null)}
        scalarReleased={$change.released=$release}
        missingOriginal={$release.PSObject.Properties.Remove('original')}
        badFeature={$release.feature=42}
        badRecord={$release.record=@('bad')}
        badCapture={$release.record='session|yesterday'}
    }
    foreach($key in $cases.Keys){
        $journal=$Json|ConvertFrom-Json
        $change=$journal.changes[0]
        $release=$change.released[0]
        . ($cases[$key])
        [pscustomobject]@{name=$key;journal=$journal}
    }
}

function Test-ScenarioClaimsReleasedOriginal {
    . (Join-Path $scriptsRoot 'ProcessProfile.Common.ps1')
    $path=Copy-Probe 'ClaimsReleased.exe'
    $probe=Start-Probe $path
    $item=New-ClaimsSnapshot $probe $path
    $item.sessionId='released-game'
    $item.releasedControls=@('priorityClass')
    $item.originalPriorityClass=@{value='Normal'}
    $snapshot=$item|ConvertTo-Json -Depth 8|ConvertFrom-Json
    Assert-ClaimsRefusedWith {Test-RooIndustriesSnapshotReleased $snapshot 'priorityClass' 'Game priority'} @('Game priority','released-game','priorityClass') 'A recorded release cannot confirm a damaged original'
}

function Test-ScenarioClaimsUndoSecondaryList { Invoke-ClaimsEmptySnapshot -BadList }
function Test-ScenarioClaimsUndoEmptyCapture { Invoke-ClaimsEmptySnapshot -BadTime }
function Test-ScenarioClaimsUndoEmptyDamaged { Invoke-ClaimsEmptySnapshot -BadList -BadTime }

function Invoke-ClaimsEmptySnapshot([switch]$BadList,[switch]$BadTime) {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $name='ClaimsEmpty.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'} $script:claimsRules $script:claimsData
    $session=Invoke-ClaimsFeature 'Start-GameTuneSession.ps1' @{ProfilePath=(New-ClaimsProfile $name 'game');StateRoot=(Join-Path $repo 'backend\state');MaxDurationSeconds=1;PollIntervalSeconds=1;ConfirmApply=$true}
    $backup=Read-RooIndustriesSharedText $session.backupManifestPath
    $manifest=$backup|ConvertFrom-Json
    $item=$manifest.snapshots[0]
    $item.controlChanges=@()
    if($BadList){Add-Member -InputObject $item -NotePropertyName appliedControls -NotePropertyValue @($null) -Force}
    if($BadTime){$item.capturedAtUtc='bad'}
    $request=@{journalPath=$applied.journal;repoRoot=$repo;policyRoot=$script:claimsRules}
    try {
        Write-ClaimsRecord $session.backupManifestPath $manifest
        $undo=Core 'process-restore' $request
        $change=(Get-ClaimsChange $undo 'cpuPriority')[0]
        Assert ($undo.status -eq 'needsReconciliation' -and $change.error -like '*backup.json*' -and (Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'An empty control list cannot hide a damaged Game priority backup from Undo'
    } finally {Write-ClaimsRecord $session.backupManifestPath $backup}
    $retry=Core 'process-restore' $request
    Assert ($retry.status -eq 'restored' -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'Undo succeeds after the backup is repaired'
}

function Test-ScenarioClaimsRuleNullChange {
    $repo=New-ClaimsRepo
    $path=Copy-Probe 'ClaimsNullChange.exe'
    $probe=Start-Probe $path
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'}
    $journal=[IO.File]::ReadAllText($applied.journal)|ConvertFrom-Json
    $journal.changes=@($null)
    Write-ClaimsRecord $applied.journal $journal
    Assert-ClaimsRefusedWith {Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:policyRoot $repo} @('journal.json','Apply once','CPU priority') 'Rule save names a damaged Apply once change before filtering by status'
}

function Test-ScenarioClaimsUndoMalformed {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $name='ClaimsMalformed.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'} $script:claimsRules $script:claimsData
    $session=Invoke-ClaimsFeature 'Start-GameTuneSession.ps1' @{ProfilePath=(New-ClaimsProfile $name 'game');StateRoot=(Join-Path $repo 'backend\state');MaxDurationSeconds=1;PollIntervalSeconds=1;ConfirmApply=$true}
    $request=@{journalPath=$applied.journal;repoRoot=$repo;policyRoot=$script:claimsRules}
    $initial=[IO.File]::ReadAllText($applied.journal)
    $undo=Core 'process-restore' $request
    $restored=[IO.File]::ReadAllText($applied.journal)
    $other=Join-Path $script:claimsData ('operations\process-'+[Guid]::NewGuid().ToString('N')+'\journal.json')
    [IO.Directory]::CreateDirectory((Split-Path $other -Parent))|Out-Null
    foreach($case in Get-ClaimsDamagedJournals $restored){
        Write-ClaimsRecord $applied.journal $case.journal
        try {Assert-ClaimsRefusedWith {Core 'process-restore' $request} @('journal.json','damaged') "Undo rejects its own damaged record ($($case.name))"}
        finally {Write-ClaimsRecord $applied.journal $initial}
        Write-ClaimsRecord $other $case.journal
        foreach($value in 'AboveNormal','BelowNormal'){
            Set-Field $probe 'cpuPriority' $value
            $undo=Core 'process-restore' $request
            $change=(Get-ClaimsChange $undo 'cpuPriority')[0]
            Assert ($undo.status -eq 'needsReconciliation' -and $change.error -like "*$(Split-Path (Split-Path $other -Parent) -Leaf)*journal.json*" -and (Read-Field $probe 'cpuPriority') -eq $value) "Undo waits for the other journal at $value ($($case.name))"
        }
    }
    Remove-Item -LiteralPath $other
    Set-Field $probe 'cpuPriority' 'AboveNormal'
    $backup=Read-RooIndustriesSharedText $session.backupManifestPath
    try {
        foreach($damage in { $item.controlChanges=@($null) },{ $item.capturedAtUtc='bad' },{ $item.processStartTimeUtc=42 }){
            $manifest=$backup|ConvertFrom-Json
            $item=$manifest.snapshots[0]
            . $damage
            Write-ClaimsRecord $session.backupManifestPath $manifest
            $undo=Core 'process-restore' $request
            $change=(Get-ClaimsChange $undo 'cpuPriority')[0]
            Assert ($undo.status -eq 'needsReconciliation' -and $change.error -like '*backup.json*' -and (Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'Undo names the malformed Game priority snapshot and leaves the claim pending'
        }
    } finally {Write-ClaimsRecord $session.backupManifestPath $backup}
    $undo=Core 'process-restore' $request
    Assert ($undo.status -eq 'restored' -and (Get-ClaimsChange $undo 'cpuPriority')[0].released[0].feature -eq 'Game priority' -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'Repairing the record lets Undo release the game and restore Normal'
}

function Test-ScenarioClaimsUndoIncompletePoll { Invoke-ClaimsUndoPoll }

function Test-ScenarioClaimsUndoMalformedPoll { Invoke-ClaimsUndoPoll -Malformed }

function Test-ScenarioClaimsUndoReadback { Invoke-ClaimsUndoPoll -FailReadback }

function Test-ScenarioClaimsUndoPendingPoll { Invoke-ClaimsUndoPoll -FailReadback -PollBeforeRetry }

function Test-ScenarioClaimsUndoPendingLimits {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $name='ClaimsLimitsPoll.exe'
    $path=Join-Path $script:scenarioRoot $name
    Add-Type -TypeDefinition @'
using System.Threading;
public static class ClaimsPressureProbe {
    public static void Main(string[] args) {
        using (var busy = EventWaitHandle.OpenExisting(args[0])) {
            while (busy.WaitOne()) Thread.SpinWait(100000);
        }
    }
}
'@ -OutputAssembly $path -OutputType ConsoleApplication
    $signal='ClaimsPressure'+[Guid]::NewGuid().ToString('N')
    $busy=[Threading.EventWaitHandle]::new($true,'ManualReset',$signal)
    try {
        $probe=Start-Probe $path $signal
        $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='AboveNormal'} $script:claimsRules $script:claimsData
        Assert ((Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'Apply once raised the probe from Normal'
        $profilePath=New-ClaimsLimitsProfile $name
        $profile=[IO.File]::ReadAllText($profilePath)|ConvertFrom-Json
        $profile.governor.thresholds.perProcessCpuThresholdPercent=0.1
        $profile.governor.thresholds.minimumRestraintSeconds=1
        $profile.governor.thresholds.cooldownAfterRestoreSeconds=1
        Write-ClaimsRecord $profilePath $profile
        $session=Start-ClaimsChild '$output=@(& (Join-Path $scriptsRoot ''Start-ProcessGovernorSession.ps1'') -ProfilePath $profilePath -StateRoot $stateRoot -MaxDurationSeconds 120 -PollIntervalSeconds 1 -SampleIntervalMilliseconds 250 -ConfirmApply) -join [Environment]::NewLine;[IO.File]::WriteAllText($resultPath,$output)' @{profilePath=$profilePath;stateRoot=$state}
        $started=Wait-Until {$session.process.HasExited -or (Read-Field $probe 'cpuPriority') -eq 'BelowNormal'} 30
        if($session.process.HasExited){Note 'limitsExit' (Wait-ClaimsChild $session)}
        Assert ($null -ne $started -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Background limits restrained the busy probe'
        $sessionFile=@(Get-ChildItem -LiteralPath (Join-Path $state 'process-governor-sessions') -Filter 'session.json' -Recurse -File)[0].FullName
        $readState={(Read-RooIndustriesSharedText $sessionFile)|ConvertFrom-Json}
        $request=@{journalPath=$applied.journal;repoRoot=$repo;policyRoot=$script:claimsRules}
        $call=Invoke-HostLater 'process-restore' $request @{ROO_INDUSTRIES_TEST_FAIL_RESTORE_READBACK='1'}
        $failed=(Read-HostLater $call).data
        Show-ClaimsJournal 'readbackFailure' $failed
        $change=(Get-ClaimsChange $failed 'cpuPriority')[0]
        Assert ($failed.status -eq 'needsReconciliation' -and $change.status -eq 'restoreIntent' -and $change.released[0].feature -eq 'Background limits' -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'Failed readback left the Background limits release pending after Undo wrote Normal'
        $initial=& $readState
        $busy.Reset()|Out-Null
        $idle=Wait-Until {(& $readState).pollCount -ge $initial.pollCount+4} 30
        $calm=& $readState
        $cpu=$probe.TotalProcessorTime
        $busy.Set()|Out-Null
        $pressure=Wait-Until {(& $readState).pollCount -ge $calm.pollCount+3} 30
        $later=& $readState
        $priority=Read-Field $probe 'cpuPriority'
        $snapshot=((Read-RooIndustriesSharedText $later.backupManifestPath)|ConvertFrom-Json).snapshots[0]
        $same=$snapshot.capturedAtUtc -eq $initial.activeRestraints[0].snapshot.capturedAtUtc
        Note 'pendingLimits' @{priority=$priority;calmActive=@($calm.activeRestraints).Count;busyActive=@($later.activeRestraints).Count;sameSnapshot=$same;writes=@($later.changedItems).Count}
        Assert ($null -ne $idle -and $null -ne $pressure -and ($probe.TotalProcessorTime-$cpu).TotalMilliseconds -gt 100) 'Two calm samples and cooldown elapsed before pressure returned'
        Assert ($calm.restorable -and $later.restorable -and $same -and $priority -eq 'Normal' -and @($later.changedItems).Count -eq 1 -and $snapshot.releasedControls -notcontains 'priorityClass') 'The pending restraint and its original snapshot survived without reapplying or confirming the release'
        Assert ($calm.activeRestraints[0].lowCpuSampleCount -ge 2 -and $later.activeRestraints[0].lowCpuSampleCount -eq 0) 'The same restraint saw both calm samples and renewed pressure'
        $undo=Core 'process-restore' $request
        $busy.Reset()|Out-Null
        $retired=Wait-Until {-not (& $readState).restorable} 30
        Assert ($undo.status -eq 'restored' -and $null -ne $retired -and (Read-Field $probe 'cpuPriority') -eq 'Normal' -and @((& $readState).errors).Count -eq 0) 'After retry a calm poll retired the restraint and preserved Normal without an external conflict'
    } finally {$busy.Dispose()}
}

function Invoke-ClaimsUndoPoll([switch]$FailReadback,[switch]$Malformed,[switch]$PollBeforeRetry) {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $name='ClaimsPoll.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'} $script:claimsRules $script:claimsData
    $session=Start-ClaimsChild '$output=@(& (Join-Path $scriptsRoot ''Start-GameTuneSession.ps1'') -ProfilePath $profilePath -StateRoot $stateRoot -MaxDurationSeconds 150 -PollIntervalSeconds 5 -ConfirmApply) -join [Environment]::NewLine;[IO.File]::WriteAllText($resultPath,$output)' @{profilePath=(New-ClaimsProfile $name 'game');stateRoot=$state}
    $raised=Wait-Until {(Read-Field $probe 'cpuPriority') -eq 'AboveNormal'} 30
    Assert ($null -ne $raised) 'The first poll took the claim'
    $sessionFile=@(Get-ChildItem -LiteralPath (Join-Path $state 'game-tune-sessions') -Filter 'session.json' -Recurse -File)[0].FullName
    $polls={((Read-RooIndustriesSharedText $sessionFile)|ConvertFrom-Json).pollCount}
    $started=Wait-Until {(& $polls) -ge 1} 30
    Assert ($null -ne $started) 'The first poll saved its state'
    $before=& $polls
    $request=@{journalPath=$applied.journal;repoRoot=$repo;policyRoot=$script:claimsRules}
    if ($FailReadback) {
        $call=Invoke-HostLater 'process-restore' $request @{ROO_INDUSTRIES_TEST_FAIL_RESTORE_READBACK='1'}
        $failed=(Read-HostLater $call).data
        Show-ClaimsJournal 'readbackFailure' $failed
        $change=(Get-ClaimsChange $failed 'cpuPriority')[0]
        Assert ($failed.status -eq 'needsReconciliation' -and $change.status -eq 'restoreIntent' -and $change.error -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'The write succeeded but failed readback kept Undo pending'
        if ($PollBeforeRetry) {
            $before=& $polls
            $later=Wait-Until {(& $polls) -gt $before} 30
            $backup=(Read-RooIndustriesSharedText (Join-Path (Split-Path $sessionFile -Parent) 'backup.json'))|ConvertFrom-Json
            $priority=Read-Field $probe 'cpuPriority'
            Note 'pendingPoll' @{priority=$priority;released=$backup.snapshots[0].releasedControls;staged=$change.released}
            Assert ($null -ne $later -and $priority -eq 'Normal' -and $backup.snapshots[0].releasedControls -notcontains 'priorityClass' -and @($change.released).Count -eq 1) 'A poll between failed readback and retry neither overwrites the restored priority nor confirms the staged release'
            $before=& $polls
        }
    }
    $undo=Core 'process-restore' $request
    Assert ($undo.status -eq 'restored' -and (& $polls) -eq $before) 'Undo finished before the next poll'
    if ($Malformed) {
        $valid=[IO.File]::ReadAllText($applied.journal)
        $record=Split-Path (Split-Path $applied.journal -Parent) -Leaf
        try {
            foreach($case in Get-ClaimsDamagedJournals $valid){
                $before=& $polls
                $count=@(((Read-RooIndustriesSharedText $sessionFile)|ConvertFrom-Json).warnings).Count
                Write-ClaimsRecord $applied.journal $case.journal
                $later=Wait-Until {(& $polls) -gt $before} 30
                $warnings=((Read-RooIndustriesSharedText $sessionFile)|ConvertFrom-Json).warnings
                Assert ($null -ne $later -and (Read-Field $probe 'cpuPriority') -eq 'Normal' -and $warnings.Count -gt $count -and $warnings[-1].message -like "*damaged*$record*journal.json*(*") "The poll leaves Normal alone and names the damaged journal ($($case.name))"
            }
        } finally {Write-ClaimsRecord $applied.journal $valid}
    } elseif (-not $FailReadback) {
        $lock=[IO.File]::Open($applied.journal,'Open','Read','None')
        try {
            $later=Wait-Until {(& $polls) -gt $before} 30
            Assert ($null -ne $later -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'A poll that cannot read the release leaves the restored priority alone'
            $warnings=((Read-RooIndustriesSharedText $sessionFile)|ConvertFrom-Json).warnings
            $record=Split-Path (Split-Path $applied.journal -Parent) -Leaf
            Assert (@($warnings|Where-Object {$_.message -like "*$record*journal.json*" -and $_.message -like '*used by another process*'}).Count -gt 0) 'The poll warning names the locked journal and its read error'
        } finally {$lock.Dispose()}
    }
    $before=& $polls
    $later=Wait-Until {(& $polls) -gt $before} 30
    $priority=Read-Field $probe 'cpuPriority'
    Show-ClaimsJournal 'beforeNextPoll' $undo
    Note 'nextPriority' $priority
    $change=(Get-ClaimsChange $undo 'cpuPriority')[0]
    Assert ($null -ne $later -and $priority -eq 'Normal' -and @($change.released|Where-Object {$_.feature -eq 'Game priority'}).Count -eq 1) 'The next poll honors the single verified release'
    $away=$applied.journal+'.away'
    [IO.File]::Move($applied.journal,$away)
    try {
        $before=& $polls
        $later=Wait-Until {(& $polls) -gt $before} 30
        Assert ($null -ne $later -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'The same snapshot remembers a confirmed release after the journal is gone'
    } finally {[IO.File]::Move($away,$applied.journal)}
    $live=(Read-RooIndustriesSharedText $sessionFile)|ConvertFrom-Json
    Invoke-ClaimsFeature 'Stop-GameTuneSession.ps1' @{SessionPath=$live.sessionPath;BackupPath=$live.backupManifestPath;StateRoot=$state;ConfirmApply=$true}|Out-Null
    Wait-ClaimsChild $session|Out-Null
}

function Test-ScenarioClaimsUndoLiveGameSession {
    Initialize-ClaimsRedirect
    $name='ClaimsUndoLiveGame.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    Set-Field $probe 'ioPriority' 1
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'} $script:claimsRules $script:claimsData
    $cpu=Read-Field $probe 'cpuPriority'
    Note 'applied' ([ordered]@{status=$applied.status;cpuPriority=$cpu;ioPriority=(Read-Field $probe 'ioPriority')})
    Assert ($applied.status -eq 'applied' -and $cpu -eq 'BelowNormal') 'Apply once lowered the probe CPU priority'
    $session=Start-ClaimsChild '$output=@(& (Join-Path $scriptsRoot ''Start-GameTuneSession.ps1'') -ProfilePath $profilePath -StateRoot $stateRoot -MaxDurationSeconds 150 -PollIntervalSeconds 1 -ConfirmApply) -join "`n";[IO.File]::WriteAllText($resultPath,$output)' @{profilePath=(New-ClaimsProfile $name 'game' 'Normal');stateRoot=$state}
    $raised=Wait-Until {(Read-Field $probe 'cpuPriority') -eq 'AboveNormal' -and (Read-Field $probe 'ioPriority') -eq 2} 30 100
    Note 'raised' ([ordered]@{seconds=$raised;cpuPriority=(Read-Field $probe 'cpuPriority');ioPriority=(Read-Field $probe 'ioPriority')})
    Assert ($null -ne $raised) ('Game priority raised the CPU and I/O priority'+$(if($null -eq $raised){': '+$session.job.Output+$session.job.Error}))
    $holder=Start-ClaimsGateHolder 35000
    $waited=Core 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo} $script:claimsRules
    $change=(Get-ClaimsChange $waited 'cpuPriority')[0]
    $cpu=Read-Field $probe 'cpuPriority'
    Note 'gateTimeout' ([ordered]@{journal=$waited.status;change=$change.status;error=$change.error;released=@($change.released|Where-Object {$null -ne $_});cpuPriority=$cpu})
    Assert ($waited.status -eq 'needsReconciliation' -and $change.error -and @($change.released|Where-Object {$null -ne $_}).Count -eq 0 -and $cpu -eq 'AboveNormal') 'Undo that timed out on the governor gate wrote nothing, released nothing and can be retried'
    Wait-ClaimsChild $holder.child|Out-Null
    $undo=Core 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo} $script:claimsRules
    $change=(Get-ClaimsChange $undo 'cpuPriority')[0]
    $cpu=Read-Field $probe 'cpuPriority'
    Note 'retry' ([ordered]@{journal=$undo.status;change=$change.status;error=$change.error;released=@($change.released|Where-Object {$null -ne $_});cpuPriority=$cpu})
    Assert ($undo.status -eq 'restored' -and $change.status -eq 'restored' -and $cpu -eq 'Normal') 'The retried Undo put the original CPU priority back'
    $sessionFile=@(Get-ChildItem -LiteralPath (Join-Path $state 'game-tune-sessions') -Filter 'session.json' -Recurse -File)[0].FullName
    $polls={try {[int]((Read-RooIndustriesSharedText $sessionFile)|ConvertFrom-Json).pollCount} catch {-1}}
    $before=& $polls
    $later=Wait-Until {(& $polls) -ge $before+2} 30 100
    $cpu=Read-Field $probe 'cpuPriority'
    $io=Read-Field $probe 'ioPriority'
    Note 'afterUndo' ([ordered]@{pollsAtUndo=$before;polls=(& $polls);cpuPriority=$cpu;ioPriority=$io})
    Assert ($null -ne $later -and $cpu -eq 'Normal' -and $io -eq 2) 'Polls after Undo leave the original CPU priority in place and keep the I/O boost'
    Assert (@($change.released|Where-Object {$_.feature -eq 'Game priority'}).Count -ge 1) 'Undo released the Game priority claim on CPU priority'
    $live=(Read-RooIndustriesSharedText $sessionFile)|ConvertFrom-Json
    $stopped=Invoke-ClaimsFeature 'Stop-GameTuneSession.ps1' @{SessionPath=$live.sessionPath;BackupPath=$live.backupManifestPath;StateRoot=$state;ConfirmApply=$true}
    $result=Wait-ClaimsChild $session
    $cpu=Read-Field $probe 'cpuPriority'
    $io=Read-Field $probe 'ioPriority'
    Note 'stop' ([ordered]@{restorable=$stopped.restorable;session=$result.sessionStatus;cpuPriority=$cpu;ioPriority=$io;errors=@($stopped.errors|ForEach-Object {$_.message})})
    Assert ($stopped.restorable -eq $false -and $cpu -eq 'Normal' -and $io -eq 1) 'Game priority Stop closes, keeps the original CPU priority and puts the I/O priority back'
}

function Test-ScenarioClaimsUndoKeepsEarlierGameSession {
    Initialize-ClaimsRedirect
    $name='ClaimsUndoEarlierGame.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $session=Start-ClaimsChild '$output=@(& (Join-Path $scriptsRoot ''Start-GameTuneSession.ps1'') -ProfilePath $profilePath -StateRoot $stateRoot -MaxDurationSeconds 150 -PollIntervalSeconds 20 -ConfirmApply) -join "`n";[IO.File]::WriteAllText($resultPath,$output)' @{profilePath=(New-ClaimsProfile $name 'game' 'Normal');stateRoot=$state}
    $raised=Wait-Until {(Read-Field $probe 'cpuPriority') -eq 'AboveNormal'} 30 100
    Note 'raised' ([ordered]@{seconds=$raised;cpuPriority=(Read-Field $probe 'cpuPriority')})
    Assert ($null -ne $raised) ('Game priority raised the CPU priority'+$(if($null -eq $raised){': '+$session.job.Output+$session.job.Error}))
    $sessionFile=@(Get-ChildItem -LiteralPath (Join-Path $state 'game-tune-sessions') -Filter 'session.json' -Recurse -File)[0].FullName
    $polls={try {[int]((Read-RooIndustriesSharedText $sessionFile)|ConvertFrom-Json).pollCount} catch {-1}}
    Wait-Until {(& $polls) -ge 1} 30 100|Out-Null
    $before=& $polls
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'} $script:claimsRules $script:claimsData
    $cpu=Read-Field $probe 'cpuPriority'
    Note 'applied' ([ordered]@{status=$applied.status;cpuPriority=$cpu})
    Assert ($applied.status -eq 'applied' -and $cpu -eq 'BelowNormal') 'Apply once lowered the CPU priority during the Game priority session'
    $undo=Core 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo} $script:claimsRules
    $change=(Get-ClaimsChange $undo 'cpuPriority')[0]
    $cpu=Read-Field $probe 'cpuPriority'
    $after=& $polls
    Note 'undo' ([ordered]@{journal=$undo.status;change=$change.status;released=@($change.released|Where-Object {$null -ne $_});cpuPriority=$cpu;pollsAtApply=$before;pollsAtUndo=$after})
    Assert ($after -eq $before) 'Undo ran before the next Game priority poll'
    Assert ($undo.status -eq 'restored' -and $cpu -eq 'AboveNormal' -and @($change.released|Where-Object {$null -ne $_}).Count -eq 0) 'Undo put back the Game priority value and kept the session''s claim, which started before Apply once'
    $live=(Read-RooIndustriesSharedText $sessionFile)|ConvertFrom-Json
    $stopped=Invoke-ClaimsFeature 'Stop-GameTuneSession.ps1' @{SessionPath=$live.sessionPath;BackupPath=$live.backupManifestPath;StateRoot=$state;ConfirmApply=$true}
    $result=Wait-ClaimsChild $session
    $cpu=Read-Field $probe 'cpuPriority'
    Note 'stop' ([ordered]@{restorable=$stopped.restorable;session=$result.sessionStatus;cpuPriority=$cpu;errors=@($stopped.errors|ForEach-Object {$_.message})})
    Assert ($stopped.restorable -eq $false -and $cpu -eq 'Normal') 'Game priority Stop puts the CPU priority from before the session back'
}

function Test-ScenarioClaimsUndoSetBackSession {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $probe=Start-Probe (Copy-Probe 'ClaimsBackSession.exe')
    $memory=Read-Field $probe 'memoryPriority'
    $low=if($memory -eq 2){3}else{2}
    $applied=Invoke-ClaimsApplyOnce $probe @{memoryPriority=$low} $script:claimsRules $script:claimsData
    $launcher=New-ClaimsSessionRecord $probe @{memoryPriority=$memory}
    Assert ($applied.status -eq 'applied' -and $launcher.status -eq 'applied' -and (Read-Field $probe 'memoryPriority') -eq $memory) 'A game session record set the memory priority back to the value Apply once started from'
    $undo=Core 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo} $script:claimsRules
    Show-ClaimsJournal 'undo' $undo
    $record=(Read-RooIndustriesOperationJson $launcher.journal).data
    Show-ClaimsJournal 'sessionRecord' $record
    Assert ($undo.status -eq 'restored' -and (Get-ClaimsChange $undo 'memoryPriority')[0].status -eq 'restored' -and (Read-Field $probe 'memoryPriority') -eq $memory) 'Undo finishes with the original memory priority in place'
    Assert ((Get-ClaimsChange $record 'memoryPriority')[0].status -eq 'restored') 'Undo also closes the game session''s claim on that setting'
    $ended=Core 'process-restore' @{journalPath=$launcher.journal;repoRoot=$repo} $script:claimsRules
    Assert ($ended.status -eq 'restored' -and (Read-Field $probe 'memoryPriority') -eq $memory) 'The game session''s own restore leaves the original instead of writing the Apply once value back'
}

function Test-ScenarioClaimsUndoSetBackApplyOnce {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $probe=Start-Probe (Copy-Probe 'ClaimsBackTwice.exe')
    $memory=Read-Field $probe 'memoryPriority'
    $low=if($memory -eq 2){3}else{2}
    $first=Invoke-ClaimsApplyOnce $probe @{memoryPriority=$low} $script:claimsRules $script:claimsData
    $second=Invoke-ClaimsApplyOnce $probe @{memoryPriority=$memory} $script:claimsRules $script:claimsData
    Assert ($first.status -eq 'applied' -and $second.status -eq 'applied' -and (Read-Field $probe 'memoryPriority') -eq $memory) 'A second Apply once set the memory priority back to the value the first one started from'
    $undo=Core 'process-restore' @{journalPath=$first.journal;repoRoot=$repo} $script:claimsRules
    Show-ClaimsJournal 'undo' $undo
    Assert ($undo.status -eq 'restored' -and (Read-Field $probe 'memoryPriority') -eq $memory) 'Undo of the first Apply once finishes with the original memory priority in place'
    $again=Core 'process-restore' @{journalPath=$second.journal;repoRoot=$repo} $script:claimsRules
    Show-ClaimsJournal 'secondUndo' $again
    Assert ($again.status -eq 'restored' -and (Read-Field $probe 'memoryPriority') -eq $memory) 'Undo of the second Apply once leaves the original instead of writing the first one''s value back'
}

function Test-ScenarioClaimsUndoSetBackGamePriority {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $name='ClaimsBackGame.exe'
    $probe=Start-Probe (Copy-Probe $name)
    Set-Field $probe 'cpuPriority' 'AboveNormal'
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='Normal'} $script:claimsRules $script:claimsData
    $session=Invoke-ClaimsFeature 'Start-GameTuneSession.ps1' @{ProfilePath=(New-ClaimsProfile $name 'game');StateRoot=$state;MaxDurationSeconds=1;PollIntervalSeconds=1;ConfirmApply=$true}
    Assert ($applied.status -eq 'applied' -and $session.restorable -eq $true -and (Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'Game priority set the CPU priority back to the value Apply once started from'
    $undo=Core 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo} $script:claimsRules
    Show-ClaimsJournal 'undo' $undo
    Assert ($undo.status -eq 'restored' -and (Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'Undo finishes with the original CPU priority in place'
    $stopped=Invoke-ClaimsFeature 'Stop-GameTuneSession.ps1' @{SessionPath=$session.sessionPath;BackupPath=$session.backupManifestPath;StateRoot=$state;ConfirmApply=$true}
    Note 'gameStop' @{restorable=$stopped.restorable;skipped=@($stopped.skippedItems|ForEach-Object {$_.reason})}
    Assert ($stopped.restorable -eq $false -and (Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'Game priority Stop closes and leaves the original instead of writing the Apply once value back'
}

function Test-ScenarioClaimsUndoSetBackBackgroundPriorities {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $name='ClaimsBackProfile.exe'
    $probe=Start-Probe (Copy-Probe $name)
    Set-Field $probe 'cpuPriority' 'BelowNormal'
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='Normal'} $script:claimsRules $script:claimsData
    $profile=Invoke-ClaimsFeature 'Apply-ProcessProfile.ps1' @{ProfilePath=(New-ClaimsProfile $name 'background');StateRoot=$state;ConfirmApply=$true}
    Write-ClaimsProfilePointer $profile
    Assert ($applied.status -eq 'applied' -and $profile.backup.location -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Background priorities set the CPU priority back to the value Apply once started from'
    $undo=Core 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo} $script:claimsRules
    Show-ClaimsJournal 'undo' $undo
    Assert ($undo.status -eq 'restored' -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Undo finishes with the original CPU priority in place'
    $restored=Invoke-ClaimsFeature 'Restore-ProcessProfileBackup.ps1' @{BackupPath=[string]$profile.backup.location;ConfirmApply=$true}
    Note 'profileUndo' @{status=$restored.status;pending=$restored.result.restorePendingCount}
    Assert ((Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Background priorities Undo leaves the original instead of writing the Apply once value back'
    Assert ($restored.status -eq 'success' -and $restored.result.restorePendingCount -eq 0) 'Background priorities Undo finishes instead of leaving that setting waiting'
}

function Test-ScenarioClaimsUndoNoReleaseForEarlierChange {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $name='ClaimsEarlierProfile.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $profile=Invoke-ClaimsFeature 'Apply-ProcessProfile.ps1' @{ProfilePath=(New-ClaimsProfile $name 'background');StateRoot=$state;ConfirmApply=$true}
    Write-ClaimsProfilePointer $profile
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='Normal'} $script:claimsRules $script:claimsData
    Set-Field $probe 'cpuPriority' 'BelowNormal'
    Assert ($applied.status -eq 'applied' -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Background priorities lowered the app first, Apply once put Normal back, then Below normal came back'
    $undo=Core 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo} $script:claimsRules
    Show-ClaimsJournal 'undo' $undo
    $restored=Invoke-ClaimsFeature 'Restore-ProcessProfileBackup.ps1' @{BackupPath=[string]$profile.backup.location;ConfirmApply=$true}
    Note 'profileUndo' @{status=$restored.status;pending=$restored.result.restorePendingCount}
    Assert ($undo.status -eq 'restored' -and @((Get-ClaimsChange $undo 'cpuPriority')[0].released|Where-Object {$null -ne $_}).Count -eq 0 -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'Undo doesn''t release a change made before Apply once, so its own Undo still puts the real original back'

    $probe=Start-Probe (Copy-Probe 'ClaimsEarlierSession.exe')
    $memory=Read-Field $probe 'memoryPriority'
    $low=if($memory -eq 2){3}else{2}
    $launcher=New-ClaimsSessionRecord $probe @{memoryPriority=$low}
    $applied=Invoke-ClaimsApplyOnce $probe @{memoryPriority=$memory} $script:claimsRules $script:claimsData
    Set-Field $probe 'memoryPriority' $low
    Assert ($launcher.status -eq 'applied' -and $applied.status -eq 'applied' -and (Read-Field $probe 'memoryPriority') -eq $low) 'A game session lowered the memory priority first, Apply once put it back, then the session set it again'
    $undo=Core 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo} $script:claimsRules
    Show-ClaimsJournal 'sessionUndo' $undo
    $record=(Read-RooIndustriesOperationJson $launcher.journal).data
    Assert ($undo.status -eq 'restored' -and (Get-ClaimsChange $record 'memoryPriority')[0].status -eq 'applied' -and (Read-Field $probe 'memoryPriority') -eq $low) 'Undo leaves the earlier game session record alone'
    $ended=Core 'process-restore' @{journalPath=$launcher.journal;repoRoot=$repo} $script:claimsRules
    Assert ($ended.status -eq 'restored' -and (Read-Field $probe 'memoryPriority') -eq $memory) 'The game session''s own restore then puts the real original back'
}

function Test-ScenarioClaimsLimitsRestoreWithDamagedRecord {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $name='ClaimsLimitsDamaged.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $damaged=Join-Path $script:claimsData ('operations\process-'+[Guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($damaged)|Out-Null
    [IO.File]::WriteAllText((Join-Path $damaged 'journal.json'),'{"schemaVersion":1,"status":"unknown"}',[Text.UTF8Encoding]::new($false))
    $id='process-governor-claims-damaged'
    $directory=Join-Path $state ('process-governor-sessions\'+$id)
    [IO.Directory]::CreateDirectory($directory)|Out-Null
    $backupPath=Join-Path $directory 'backup.json'
    $snapshot=[ordered]@{processId=$probe.Id;processName=$name;executablePath=$path;originalPriorityClass='Normal';proposedPriorityClass='BelowNormal'
        controlChanges=@([ordered]@{control='priorityClass';currentValue='Normal';proposedValue='BelowNormal';outcome='applied'});processStartTimeUtc=$probe.StartTime.ToUniversalTime().ToString('o');capturedAtUtc=[DateTime]::UtcNow.ToString('o');sessionId=$id}
    Set-Field $probe 'cpuPriority' 'BelowNormal'
    ([ordered]@{actionId='performance.governor.startSession';dryRun=$false;sessionId=$id;profileId='claims-limits';snapshots=@($snapshot)}|ConvertTo-Json -Depth 12)|Set-Content -LiteralPath $backupPath -Encoding UTF8
    ([ordered]@{sessionId=$id;profileId='claims-limits';backupManifestPath=$backupPath;status='completed';sessionStatus='completed';restorable=$true;activeRestraints=@();restoredItems=@()}|ConvertTo-Json -Depth 12)|Set-Content -LiteralPath (Join-Path $directory 'session.json') -Encoding UTF8
    $stopped=Invoke-ClaimsFeature 'Stop-ProcessGovernorSession.ps1' @{BackupPath=$backupPath;StateRoot=$state;ConfirmApply=$true}
    Note 'limitsStop' @{restorable=$stopped.restorable;skipped=@($stopped.skippedItems|ForEach-Object {$_.reason})}
    Assert ((Read-Field $probe 'cpuPriority') -eq 'BelowNormal' -and $stopped.restorable) 'Background limits waits when a damaged record cannot identify its owner'
    Assert ($stopped.skippedItems[0].reason -like '*journal.json*' -and (Read-RooIndustriesSharedText (Join-Path $directory 'session.json') | ConvertFrom-Json).restorable) 'The saved session keeps the damaged journal pending and names it'
    Remove-Item -LiteralPath $damaged -Recurse -Force
    $stopped=Invoke-ClaimsFeature 'Stop-ProcessGovernorSession.ps1' @{BackupPath=$backupPath;StateRoot=$state;ConfirmApply=$true}
    Assert ((Read-Field $probe 'cpuPriority') -eq 'Normal') 'Background limits can restore its own change after the damaged record is removed'
}

function Test-ScenarioClaimsUndoUnsureMemory {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $probe=Start-Probe (Copy-Probe 'ClaimsUnsureMemory.exe')
    $memory=Read-Field $probe 'memoryPriority'
    $low=if($memory -eq 2){3}else{2}
    $other=if($memory -eq 1 -or $low -eq 1){4}else{1}
    $applied=Invoke-ClaimsApplyOnce $probe @{memoryPriority=$low} $script:claimsRules $script:claimsData
    Set-Field $probe 'memoryPriority' $other
    $directory=Join-Path $repo 'backend\state\game-tune-sessions\game-tune-claims-damaged'
    [IO.Directory]::CreateDirectory($directory)|Out-Null
    [IO.File]::WriteAllText((Join-Path $directory 'session.json'),'{',[Text.UTF8Encoding]::new($false))
    $undo=Core 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo} $script:claimsRules
    Show-ClaimsJournal 'undo' $undo
    $change=(Get-ClaimsChange $undo 'memoryPriority')[0]
    Assert ($undo.status -eq 'needsReconciliation' -and $change.status -eq 'applied' -and [string]$change.error -like 'A saved change file is damaged:*' -and (Read-Field $probe 'memoryPriority') -eq $other) 'A damaged Game priority file keeps memory priority Undo pending too'
}

function Test-ScenarioClaimsUndoReleaseOnlyThatRecord {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $name='ClaimsBackOnce.exe'
    $probe=Start-Probe (Copy-Probe $name)
    Set-Field $probe 'cpuPriority' 'BelowNormal'
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='Normal'} $script:claimsRules $script:claimsData
    $first=Invoke-ClaimsFeature 'Apply-ProcessProfile.ps1' @{ProfilePath=(New-ClaimsProfile $name 'background');StateRoot=$state;ConfirmApply=$true}
    Write-ClaimsProfilePointer $first
    $undo=Core 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo} $script:claimsRules
    Show-ClaimsJournal 'undo' $undo
    Invoke-ClaimsFeature 'Restore-ProcessProfileBackup.ps1' @{BackupPath=[string]$first.backup.location;ConfirmApply=$true}|Out-Null
    Assert ($undo.status -eq 'restored' -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Undo and the first Background priorities Undo leave the original in place'
    Set-Field $probe 'cpuPriority' 'Normal'
    $second=Invoke-ClaimsFeature 'Apply-ProcessProfile.ps1' @{ProfilePath=(New-ClaimsProfile $name 'background');StateRoot=$state;ConfirmApply=$true}
    Write-ClaimsProfilePointer $second
    Assert ([string]$second.backup.location -ne [string]$first.backup.location -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Another program set Normal, then a new Background priorities run lowered it again'
    $restored=Invoke-ClaimsFeature 'Restore-ProcessProfileBackup.ps1' @{BackupPath=[string]$second.backup.location;ConfirmApply=$true}
    Note 'secondProfileUndo' $restored.status
    Assert ((Read-Field $probe 'cpuPriority') -eq 'Normal') 'The new run''s Undo puts back the value it started from; the earlier release does not apply to it'
}

function Test-ScenarioClaimsUndoSetBackBackgroundLimits {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $name='ClaimsBackLimits.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    Set-Field $probe 'cpuPriority' 'BelowNormal'
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='Normal'} $script:claimsRules $script:claimsData
    $id='process-governor-claims-setback'
    $directory=Join-Path $state ('process-governor-sessions\'+$id)
    [IO.Directory]::CreateDirectory($directory)|Out-Null
    $backupPath=Join-Path $directory 'backup.json'
    $snapshot=[ordered]@{processId=$probe.Id;processName=$name;executablePath=$path;originalPriorityClass='Normal';proposedPriorityClass='BelowNormal'
        controlChanges=@([ordered]@{control='priorityClass';currentValue='Normal';proposedValue='BelowNormal';outcome='applied'});processStartTimeUtc=$probe.StartTime.ToUniversalTime().ToString('o');capturedAtUtc=[DateTime]::UtcNow.ToString('o');sessionId=$id}
    Set-Field $probe 'cpuPriority' 'BelowNormal'
    ([ordered]@{actionId='performance.governor.startSession';dryRun=$false;sessionId=$id;profileId='claims-limits';snapshots=@($snapshot)}|ConvertTo-Json -Depth 12)|Set-Content -LiteralPath $backupPath -Encoding UTF8
    ([ordered]@{sessionId=$id;profileId='claims-limits';backupManifestPath=$backupPath;status='completed';sessionStatus='completed';restorable=$true;activeRestraints=@();restoredItems=@()}|ConvertTo-Json -Depth 12)|Set-Content -LiteralPath (Join-Path $directory 'session.json') -Encoding UTF8
    Assert ($applied.status -eq 'applied' -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'A Background limits restraint set the CPU priority back to the value Apply once started from (fabricated session record)'
    $undo=Core 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo} $script:claimsRules
    Show-ClaimsJournal 'undo' $undo
    Assert ($undo.status -eq 'restored' -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Undo finishes with the original CPU priority in place'
    $stopped=Invoke-ClaimsFeature 'Stop-ProcessGovernorSession.ps1' @{BackupPath=$backupPath;StateRoot=$state;ConfirmApply=$true}
    Note 'limitsStop' @{restorable=$stopped.restorable;restored=@($stopped.restoredItems).Count;skipped=@($stopped.skippedItems|ForEach-Object {$_.reason})}
    Assert ((Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Background limits Stop leaves the original instead of writing the Apply once value back'
}

function Test-ScenarioClaimsUndoReleaseKeepsOtherValue {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $probe=Start-Probe (Copy-Probe 'ClaimsReleaseKept.exe')
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'} $script:claimsRules $script:claimsData
    Set-Field $probe 'cpuPriority' 'Idle'
    $launcher=New-ClaimsSessionRecord $probe @{cpuPriority='AboveNormal'}
    Assert ($applied.status -eq 'applied' -and $launcher.status -eq 'applied' -and (Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'A game session record raised a CPU priority another program had set over Apply once'
    $undo=Core 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo} $script:claimsRules
    Show-ClaimsJournal 'undo' $undo
    $kept=@(Get-ClaimsChange $undo 'cpuPriority')
    Assert ($undo.status -eq 'restored' -and $kept[0].status -eq 'leftAsSet' -and [string]$kept[0].observed -eq 'Idle' -and (Read-Field $probe 'cpuPriority') -eq 'Idle') 'Undo puts back the other program''s value from under the game session and keeps it'
}

function Set-ClaimsChangeStatus([string]$Journal,[string]$Name,[string]$Status){
    $text=[IO.File]::ReadAllText($Journal)
    $edited=[regex]::Replace($text,'("name": "'+$Name+'",[^{}]*?"status": )"[A-Za-z]+"','${1}"'+$Status+'"')
    if($edited -ceq $text){throw 'The scenario could not mark the Apply once change as unconfirmed.'}
    [IO.File]::WriteAllText($Journal,$edited,[Text.UTF8Encoding]::new($false))
}

function Test-ScenarioClaimsUndoUnconfirmedRace {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $name='ClaimsUnconfirmed.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'} $script:claimsRules $script:claimsData
    Set-ClaimsChangeStatus $applied.journal 'cpuPriority' 'applyIntent'
    $session=Invoke-ClaimsFeature 'Start-GameTuneSession.ps1' @{ProfilePath=(New-ClaimsProfile $name 'game');StateRoot=$state;MaxDurationSeconds=1;PollIntervalSeconds=1;ConfirmApply=$true}
    Assert ($session.restorable -eq $true -and (Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'Game priority raised the CPU priority over an Apply once write that was never confirmed'
    $call=Invoke-HostLater 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo;policyRoot=$script:claimsRules} @{ROO_INDUSTRIES_TEST_RESTORE_INTENT_PAUSE_MS='6000'}
    $paused=Wait-Until {(Get-ClaimsChange (Read-RooIndustriesOperationJson $applied.journal).data 'cpuPriority')[0].status -eq 'restoreIntent'} 20
    Assert ($null -ne $paused) 'Undo saved its intent and paused before writing'
    Set-Field $probe 'cpuPriority' 'Idle'
    $undo=Read-HostLater $call
    Show-ClaimsJournal 'undo' $undo.data
    $change=(Get-ClaimsChange (Read-RooIndustriesOperationJson $applied.journal).data 'cpuPriority')[0]
    Assert ($change.status -ne 'leftAsSet' -and (Read-RooIndustriesOperationJson $applied.journal).data.status -ne 'restored' -and (Read-Field $probe 'cpuPriority') -eq 'Idle') 'An unconfirmed Apply once write keeps recovery pending when another program changes the value just before Undo writes'
    Invoke-ClaimsFeature 'Stop-GameTuneSession.ps1' @{SessionPath=$session.sessionPath;BackupPath=$session.backupManifestPath;StateRoot=$state;ConfirmApply=$true}|Out-Null
}

function Test-ScenarioClaimsUndoRaceOriginal {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $probe=Start-Probe (Copy-Probe 'ClaimsRaceOriginal.exe')
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'} $script:claimsRules $script:claimsData
    $call=Invoke-HostLater 'process-restore' @{journalPath=$applied.journal;repoRoot=$repo;policyRoot=$script:claimsRules} @{ROO_INDUSTRIES_TEST_RESTORE_INTENT_PAUSE_MS='4000'}
    $paused=Wait-Until {(Get-ClaimsChange (Read-RooIndustriesOperationJson $applied.journal).data 'cpuPriority')[0].status -eq 'restoreIntent'} 20
    Assert ($null -ne $paused) 'Undo saved its intent and paused before writing'
    Set-Field $probe 'cpuPriority' 'Normal'
    $undo=Read-HostLater $call
    Show-ClaimsJournal 'undo' $undo.data
    $change=(Get-ClaimsChange $undo.data 'cpuPriority')[0]
    Assert ($undo.data.status -eq 'restored' -and $change.status -eq 'restored' -and $null -eq $change.error -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'When the original comes back just before Undo writes, Undo reports it restored instead of left as another program set it'
}

function Test-ScenarioClaimsExitedProcessIgnored {
    $path=Copy-Probe 'ClaimsExited.exe'
    $probe=Start-Probe $path
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'}
    Assert ($applied.status -eq 'applied') 'Apply once changed the probe'
    $probe.Kill();$probe.WaitForExit(10000)|Out-Null
    $journal=(Read-RooIndustriesOperationJson $applied.journal).data
    Assert ($journal.status -eq 'applied') 'The journal still says applied after the process exited'
    Save-ClaimsRule (New-Rule $path @{cpuPriority='High'})|Out-Null
    Assert $true 'A record for an exited process does not block the rule'
}

function Test-ScenarioClaimsCpuSelectionFirst {
    $path=Copy-Probe 'ClaimsCpuSelection.exe'
    $probe=Start-Probe $path
    $id=Get-ClaimsCpuSetId $probe
    $applied=Invoke-ClaimsCpuSets $probe $id
    Assert ($applied.status -eq 'applied' -and (Read-Field $probe 'cpuSets') -eq [string]$id) 'CPU selection assigned a CPU Set to the probe'
    $choice=Get-TopologyChoice $probe
    Assert-Refused {Save-ClaimsRule (New-Rule $path @{} -CpuSelection $choice.selection)} 'Undo the CPU selection change on ClaimsCpuSelection.exe (or close ClaimsCpuSelection.exe) first' 'A Preferred cores rule is refused while CPU selection holds the probe'
    Save-ClaimsRule (New-Rule $path @{cpuPriority='High'})|Out-Null
    Assert $true 'A CPU priority rule is not blocked by CPU selection'
    $restored=Read-ClaimsOutput (& (Join-Path $scriptsRoot 'Invoke-ProcessCpuSets.ps1') -Action Restore -JournalPath $applied.journal -ConfirmApply)
    Assert ($restored.status -eq 'restored') 'CPU selection undo restored the probe'
    Save-ClaimsRule (New-Rule $path @{} -CpuSelection $choice.selection)|Out-Null
    Assert $true 'After undo the Preferred cores rule saves'
}

function Test-ScenarioClaimsGamePriorityFirst {
    $name='ClaimsGame.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $profile=New-ClaimsProfile $name 'game'
    $session=Read-ClaimsOutput (& (Join-Path $scriptsRoot 'Start-GameTuneSession.ps1') -ProfilePath $profile -StateRoot $state -MaxDurationSeconds 1 -PollIntervalSeconds 1 -ConfirmApply)
    Note 'gameTuneSession' @{status=$session.status;restorable=$session.restorable;sessionPath=$session.sessionPath;changed=@($session.changedItems).Count;skipped=@($session.skippedItems|ForEach-Object {$_.reason})}
    Assert ($session.restorable -eq $true -and (Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'Game priority raised the probe and left a restorable session'
    $bytes=[IO.File]::ReadAllBytes($session.sessionPath)
    Note 'sessionStartsWithBom' ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB)
    Assert-Refused {Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:policyRoot $repo} 'Undo the Game priority change on ClaimsGame.exe (or close ClaimsGame.exe) first' 'A CPU priority rule is refused while Game priority holds the probe'
    $io=New-Rule $path @{ioPriority=1}
    Save-ClaimsRule $io $script:policyRoot $repo|Out-Null
    Assert $true 'A rule for a setting Game priority did not change is still allowed'
    Remove-ClaimsRule $io
    $stopped=Read-ClaimsOutput (& (Join-Path $scriptsRoot 'Stop-GameTuneSession.ps1') -SessionPath $session.sessionPath -BackupPath $session.backupManifestPath -StateRoot $state -ConfirmApply)
    Assert ($stopped.restorable -eq $false -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'Game priority undo restored the probe'
    Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:policyRoot $repo|Out-Null
    Assert $true 'After undo the CPU priority rule saves'
}

function Test-ScenarioClaimsBackgroundPrioritiesFirst {
    $name='ClaimsBackground.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $repo=New-ClaimsRepo
    $profile=New-ClaimsProfile $name 'background'
    $applied=Read-ClaimsOutput (& (Join-Path $scriptsRoot 'Apply-ProcessProfile.ps1') -ProfilePath $profile -StateRoot (Join-Path $repo 'backend\state') -ConfirmApply)
    Note 'backgroundApply' @{status=$applied.status;backup=$applied.backup}
    Assert ($applied.backup.location -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Background priorities lowered the probe and wrote a backup'
    $pointer=Join-Path $script:policyParent 'settings\process-profile-recovery.json'
    [IO.Directory]::CreateDirectory((Split-Path $pointer -Parent))|Out-Null
    [IO.File]::WriteAllText($pointer,(@{path=[string]$applied.backup.location;id=[string]$applied.backup.backupId;generation=[Guid]::NewGuid().ToString('N')}|ConvertTo-Json -Compress),[Text.UTF8Encoding]::new($false))
    Assert-Refused {Save-ClaimsRule (New-Rule $path @{cpuPriority='High'})} 'Undo the Background priorities change on ClaimsBackground.exe (or close ClaimsBackground.exe) first' 'A CPU priority rule is refused while Background priorities holds the probe'
    Set-Field $probe 'cpuPriority' 'Normal'
    $rule=New-Rule $path @{cpuPriority='High'}
    Save-ClaimsRule $rule|Out-Null
    Assert $true 'With the recovery pointer still present, a probe already back at its original value does not block'
    Remove-ClaimsRule $rule
    Set-Field $probe 'cpuPriority' 'BelowNormal'
    $restored=Read-ClaimsOutput (& (Join-Path $scriptsRoot 'Restore-ProcessProfileBackup.ps1') -BackupPath $applied.backup.location -ConfirmApply)
    Note 'backgroundRestore' $restored.status
    Assert ((Read-Field $probe 'cpuPriority') -eq 'Normal') 'Background priorities undo restored the probe'
    Remove-Item -LiteralPath $pointer
    Save-ClaimsRule (New-Rule $path @{cpuPriority='High'})|Out-Null
    Assert $true 'After undo clears the recovery pointer the rule saves'
}

function Test-ScenarioClaimsBackgroundLimitsFirst {
    $name='ClaimsLimits.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $repo=New-ClaimsRepo
    $directory=Join-Path $repo 'backend\state\process-governor-sessions\process-governor-claims-scenario'
    [IO.Directory]::CreateDirectory($directory)|Out-Null
    Set-Field $probe 'cpuPriority' 'BelowNormal'
    $captured=[DateTime]::UtcNow.ToString('o')
    $snapshot=[ordered]@{processId=$probe.Id;processName=$name;executablePath=$path;originalPriorityClass='Normal';proposedPriorityClass='BelowNormal'
        controlChanges=@([ordered]@{control='priorityClass';currentValue='Normal';proposedValue='BelowNormal'});processStartTimeUtc=$probe.StartTime.ToUniversalTime().ToString('o');capturedAtUtc=$captured;sessionId='process-governor-claims-scenario'}
    $write={param($Session,$Backup)
        $Backup.sessionId=$Session.sessionId
        ($Session|ConvertTo-Json -Depth 12)|Set-Content -LiteralPath (Join-Path $directory 'session.json') -Encoding UTF8
        ($Backup|ConvertTo-Json -Depth 12)|Set-Content -LiteralPath (Join-Path $directory 'backup.json') -Encoding UTF8}
    $session=[ordered]@{sessionId='process-governor-claims-scenario';status='completed';sessionStatus='completed';restorable=$true;activeRestraints=@([ordered]@{processId=$probe.Id;processName=$name;executablePath=$path;snapshot=$snapshot});restoredItems=@()}
    & $write $session ([ordered]@{sessionId='process-governor-claims-scenario';snapshots=@($snapshot)})
    Assert-Refused {Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:policyRoot $repo} 'Undo the Background limits change on ClaimsLimits.exe (or close ClaimsLimits.exe) first' 'A CPU priority rule is refused while a Background limits restraint holds the probe (fabricated session record)'
    $stale=[ordered]@{};foreach($key in $snapshot.Keys){$stale[$key]=$snapshot[$key]}
    $stale.processStartTimeUtc=$probe.StartTime.ToUniversalTime().AddSeconds(-30).ToString('o')
    & $write ([ordered]@{sessionId='process-governor-claims-scenario';status='completed';restorable=$true;activeRestraints=@([ordered]@{processId=$probe.Id;snapshot=$stale});restoredItems=@()}) ([ordered]@{snapshots=@($stale)})
    $rule=New-Rule $path @{cpuPriority='High'}
    Save-ClaimsRule $rule $script:policyRoot $repo|Out-Null
    Assert $true 'A record whose start time belongs to an earlier process with the same ID does not block'
    Remove-ClaimsRule $rule
    & $write ([ordered]@{sessionId='process-governor-claims-scenario';status='running';restorable=$true;activeRestraints=@();restoredItems=@()}) ([ordered]@{snapshots=@($snapshot)})
    Assert-Refused {Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:policyRoot $repo} 'Undo the Background limits change on ClaimsLimits.exe (or close ClaimsLimits.exe) first' 'A running session whose backup still holds the probe refuses'
    Set-Field $probe 'cpuPriority' 'Normal'
    $rule=New-Rule $path @{cpuPriority='High'}
    Save-ClaimsRule $rule $script:policyRoot $repo|Out-Null
    Assert $true 'Once the probe is back at its original value the record no longer blocks'
    Remove-ClaimsRule $rule
    Set-Field $probe 'cpuPriority' 'High'
    $rule=New-Rule $path @{cpuPriority='High'}
    Save-ClaimsRule $rule $script:policyRoot $repo|Out-Null
    Assert $true 'A value changed by someone else, which Background limits would preserve, does not block'
    Remove-ClaimsRule $rule
    Set-Field $probe 'cpuPriority' 'BelowNormal'
    Save-ClaimsRule (New-Rule $path @{cpuPriority='High'})|Out-Null
    Assert $true 'Session records are read from the requesting app backend only'
}

function Test-ScenarioClaimsRuleFirst {
    Initialize-ClaimsRedirect
    $name='ClaimsRuleFirst.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $repo=New-ClaimsRepo
    Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:claimsRules|Out-Null
    Assert-Refused {Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'} $script:claimsRules} 'Managed by the governor' 'Apply once refuses a field an enabled rule owns'
    $game=Invoke-ClaimsFeature 'Start-GameTuneSession.ps1' @{ProfilePath=(New-ClaimsProfile $name 'game');StateRoot=(Join-Path $repo 'backend\state');MaxDurationSeconds=1;PollIntervalSeconds=1;ConfirmApply=$true}
    Note 'gameSkipped' @($game.skippedItems|ForEach-Object {$_.reason})
    Assert ((Read-Field $probe 'cpuPriority') -eq 'Normal' -and @($game.skippedItems|Where-Object {$_.reason -like '*Managed by the governor*'}).Count -gt 0) 'Game priority skips the CPU priority a rule owns'
    $background=Invoke-ClaimsFeature 'Apply-ProcessProfile.ps1' @{ProfilePath=(New-ClaimsProfile $name 'background');StateRoot=(Join-Path $repo 'backend\state');ConfirmApply=$true}
    Assert ((Read-Field $probe 'cpuPriority') -eq 'Normal' -and ($background|ConvertTo-Json -Depth 12) -like '*Managed by the governor*') 'Background priorities skips the CPU priority a rule owns'
    $id=Get-ClaimsCpuSetId $probe
    $applied=Invoke-ClaimsChildCpuSets $probe $id
    Note 'cpuSelection' $applied
    Assert ($applied.status -eq 'applied' -and (Read-Field $probe 'cpuSets') -eq [string]$id) 'CPU selection still changes a field the rule does not own'
}

function Test-ScenarioClaimsGovernorValueNotBlamed {
    Initialize-ClaimsRedirect
    $name='ClaimsBlame.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $repo=New-ClaimsRepo
    $rule=New-Rule $path @{cpuPriority='High'}
    Save-ClaimsRule $rule $script:claimsRules $repo|Out-Null
    Set-Field $probe 'cpuPriority' 'High'
    Set-Field $probe 'ioPriority' 1
    $game=Invoke-ClaimsFeature 'Start-GameTuneSession.ps1' @{ProfilePath=(New-ClaimsProfile $name 'game' 'Normal');StateRoot=(Join-Path $repo 'backend\state');MaxDurationSeconds=1;PollIntervalSeconds=1;ConfirmApply=$true}
    Note 'gameSession' @{restorable=$game.restorable;skipped=@($game.skippedItems|ForEach-Object {$_.reason})}
    Assert ($game.restorable -eq $true -and (Read-Field $probe 'cpuPriority') -eq 'High' -and (Read-Field $probe 'ioPriority') -eq 2) 'Game priority changed only I/O priority and recorded the rule value High as the CPU priority original'
    Set-Field $probe 'cpuPriority' 'AboveNormal'
    $rule.controls=@{cpuPriority='AboveNormal'}
    Save-ClaimsRule $rule $script:claimsRules $repo|Out-Null
    Assert $true 'Editing the rule is not blamed on Game priority for a CPU priority Game priority never changed'
    Assert-Refused {Save-ClaimsRule (New-Rule $path @{ioPriority=2}) $script:claimsRules $repo} 'Undo the Game priority change on ClaimsBlame.exe (or close ClaimsBlame.exe) first, or save this rule without I/O priority' 'An I/O priority rule is still refused while Game priority holds I/O priority'
}

function Test-ScenarioClaimsPausedRuleOwned {
    Initialize-ClaimsRedirect
    $name='ClaimsPaused.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $repo=New-ClaimsRepo
    $choice=Get-TopologyChoice $probe
    Save-ClaimsRule (New-Rule $path @{cpuPriority='High'} -CpuSelection $choice.selection) $script:claimsRules|Out-Null
    Core 'policy-pause' @{paused=$true} $script:claimsRules|Out-Null
    Assert ((Core 'policy-summary' @{} $script:claimsRules).paused -eq $true) 'The governor is paused'
    $background=Invoke-ClaimsFeature 'Apply-ProcessProfile.ps1' @{ProfilePath=(New-ClaimsProfile $name 'background');StateRoot=(Join-Path $repo 'backend\state');ConfirmApply=$true}
    Note 'backgroundStatus' $background.status
    Assert ((Read-Field $probe 'cpuPriority') -eq 'Normal' -and ($background|ConvertTo-Json -Depth 12) -like '*Managed by the governor*') 'Background priorities still skips the CPU priority of a paused rule'
    $cpu=Invoke-ClaimsChildCpuSets $probe (Get-ClaimsCpuSetId $probe)
    Note 'cpuSelection' $cpu
    Assert ($cpu.status -eq 'failed' -and ($cpu.errors|ConvertTo-Json -Depth 6) -like '*Managed by the governor*' -and (Read-Field $probe 'cpuSets') -eq '') 'CPU selection still refuses the Preferred cores of a paused rule'
    Assert-Refused {Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'} $script:claimsRules} 'Managed by the governor' 'Apply once still refuses the CPU priority of a paused rule'
}

function Test-ScenarioClaimsResumeRefused {
    $path=Copy-Probe 'ClaimsResume.exe'
    $probe=Start-Probe $path
    Save-ClaimsRule (New-Rule $path @{cpuPriority='High'})|Out-Null
    Core 'policy-pause' @{paused=$true}|Out-Null
    $unowned=Join-Path $script:scenarioRoot 'unowned-rules'
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'} $unowned
    Assert ($applied.status -eq 'applied') 'Apply once changed the probe through a rules folder without that rule'
    Assert-Refused {Core 'policy-pause' @{paused=$false}} 'Undo the Apply once change on ClaimsResume.exe (or close ClaimsResume.exe) first' 'Resuming is refused while Apply once holds a field of a paused rule'
    Assert ((Core 'policy-summary').paused -eq $true -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'The refused resume left the governor paused and the probe untouched'
    Assert ((Restore-ClaimsApplyOnce $applied.journal $unowned) -eq 'restored') 'Apply once undo restored the probe'
    Core 'policy-pause' @{paused=$false}|Out-Null
    Assert ((Core 'policy-summary').paused -eq $false) 'After undo the governor resumes'
}

function Start-ClaimsHostState {
    Initialize-ClaimsRedirect
    $path=Copy-Probe 'ClaimsHostState.exe'
    $owner=Start-Probe $path
    Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:claimsRules|Out-Null
    Core 'policy-run' @{durationSeconds=3} $script:claimsRules|Out-Null
    $hostState=Join-Path $script:claimsRules 'host.json'
    Assert (Test-Path -LiteralPath $hostState) 'The governor wrote its host state'
    return [pscustomobject]@{hostState=$hostState;path=$path;probe=$owner}
}

function Invoke-ClaimsHeldApply($Setup,[string]$Name,[string]$Label,[scriptblock]$Hold,[scriptblock]$Release,[int]$Milliseconds){
    $path=Copy-Probe $Name
    $probe=Start-Probe $path
    $id=Get-ClaimsCpuSetId $probe
    $directory=Join-Path $script:policyParent ('operations\cpu-'+[Guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($directory)|Out-Null
    $ready=Join-Path $script:scenarioRoot ('ready-'+$Name)
    $go=Join-Path $script:scenarioRoot ('go-'+$Name)
    $body=@'
. (Join-Path $scriptsRoot 'CpuSets.Common.ps1')
Initialize-RooIndustriesCpuSets
$cpuScript=Join-Path $scriptsRoot 'Invoke-ProcessCpuSets.ps1'
$preview=(@(& $cpuScript -Action Preview -TargetProcessId ([int]$processId) -CpuSetId ([uint32]$cpuSetId) -OutputPath $previewPath) -join "`n")|ConvertFrom-Json
if($preview.status -ne 'preview'){throw ('Preview failed: '+($preview.errors|ConvertTo-Json -Compress -Depth 6))}
$hash=(Get-FileHash -LiteralPath $previewPath -Algorithm SHA256).Hash
[IO.File]::WriteAllText($readyPath,'ready')
Wait-Signal $goPath 120
$clock=[Diagnostics.Stopwatch]::StartNew()
$applied=(@(& $cpuScript -Action Apply -InputPath $previewPath -ReviewSha256 $hash -JournalPath $journalPath -ConfirmApply) -join "`n")|ConvertFrom-Json
[IO.File]::WriteAllText($resultPath,(@{status=$applied.status;errors=$applied.errors;elapsedMs=$clock.ElapsedMilliseconds}|ConvertTo-Json -Depth 8 -Compress))
'@
    $child=Start-ClaimsChild $body @{processId=$probe.Id;cpuSetId=$id;previewPath=(Join-Path $directory 'preview.json');journalPath=(Join-Path $directory 'journal.json');readyPath=$ready;goPath=$go}
    $null=Wait-Until {(Test-Path -LiteralPath $ready) -or $child.process.HasExited} 180 50
    if(-not (Test-Path -LiteralPath $ready)){return Wait-ClaimsChild $child}
    $held=& $Hold $Setup.hostState
    try {
        [IO.File]::WriteAllText($go,'go')
        Start-Sleep -Milliseconds $Milliseconds
    } finally {& $Release $Setup.hostState $held}
    $result=Wait-ClaimsChild $child
    Note ($Name+' apply') @{status=$result.status;elapsedMs=$result.elapsedMs;errors=$result.errors}
    Assert ($result.elapsedMs -ge 700) ('The apply waited for host.json, so its ownership read overlapped the '+$Milliseconds+' ms hold')
    Assert ($result.status -eq 'applied' -and (Read-Field $probe 'cpuSets') -eq [string]$id) ('CPU selection on a field no rule owns succeeds while host.json is '+$Label+' for '+$Milliseconds+' ms')
}

function Test-ScenarioClaimsHostStateDeniedBriefly {
    $setup=Start-ClaimsHostState
    $script:cleanups.Add({Set-ClaimsReadDenied (Join-Path $script:claimsRules 'host.json') $false})
    Invoke-ClaimsHeldApply $setup 'ClaimsDenied.exe' 'unreadable (access denied)' {param($Path) Set-ClaimsReadDenied $Path $true} {param($Path,$Held) Set-ClaimsReadDenied $Path $false} 1000
}

function Test-ScenarioClaimsHostStateLockedBriefly {
    $setup=Start-ClaimsHostState
    Invoke-ClaimsHeldApply $setup 'ClaimsLocked.exe' 'locked with no sharing' {param($Path) Hold-File $Path} {param($Path,$Held) $Held.stream.Dispose()} 1000
}

function Test-ScenarioClaimsHostStateFailsClosed {
    $setup=Start-ClaimsHostState
    $script:cleanups.Add({Set-ClaimsReadDenied (Join-Path $script:claimsRules 'host.json') $false})
    $ready=Join-Path $script:scenarioRoot 'ready';$go=Join-Path $script:scenarioRoot 'go';$first=Join-Path $script:scenarioRoot 'first';$released=Join-Path $script:scenarioRoot 'released'
    $body=@'
. (Join-Path $scriptsRoot 'GovernorOwnership.Common.ps1')
[IO.File]::WriteAllText($readyPath,'ready')
Wait-Signal $goPath 120
$clock=[Diagnostics.Stopwatch]::StartNew()
$one=@(Get-RooIndustriesGovernorOwnedControls -ProcessId ([int]$processId) -ExecutablePath $probePath -CreationTimeFileTimeUtc $created)
$oneMs=$clock.ElapsedMilliseconds
[IO.File]::WriteAllText($firstPath,'first')
Wait-Signal $releasedPath 60
$clock.Restart()
$two=@(Get-RooIndustriesGovernorOwnedControls -ProcessId ([int]$processId) -ExecutablePath $probePath -CreationTimeFileTimeUtc $created)
[IO.File]::WriteAllText($resultPath,(@{first=$one;firstMs=$oneMs;second=$two;secondMs=$clock.ElapsedMilliseconds}|ConvertTo-Json -Compress))
'@
    $child=Start-ClaimsChild $body @{processId=$setup.probe.Id;probePath=$setup.path;created=[string]$setup.probe.StartTime.ToUniversalTime().ToFileTimeUtc();readyPath=$ready;goPath=$go;firstPath=$first;releasedPath=$released}
    $null=Wait-Until {(Test-Path -LiteralPath $ready) -or $child.process.HasExited} 120 50
    Set-ClaimsReadDenied $setup.hostState $true
    try {
        [IO.File]::WriteAllText($go,'go')
        $null=Wait-Until {(Test-Path -LiteralPath $first) -or $child.process.HasExited} 30 10
    } finally {Set-ClaimsReadDenied $setup.hostState $false}
    [IO.File]::WriteAllText($released,'released')
    $result=Wait-ClaimsChild $child
    Note 'ownershipCalls' $result
    Assert (@($result.first).Count -eq 8 -and $result.firstMs -ge 700 -and $result.firstMs -lt 2000) 'A host state that stays unreadable for the whole retry window fails closed for an app a saved rule matches, after under two seconds'
    $log=Join-Path $script:claimsData 'process-rules\logs\governor.log'
    $text=if(Test-Path -LiteralPath $log){[IO.File]::ReadAllText($log)}else{''}
    Note 'governorLog' $text
    $logged=Read-GovernorRecords $script:claimsRules
    $unread=@(Get-GovernorRecords $logged 'Could not read the saved rules')
    Assert ($unread.Count -gt 0 -and $unread[0].hostState.exception -eq 'UnauthorizedAccessException' -and -not $unread[0].PSObject.Properties['folder']) 'The fail-closed read is logged with the host state cause and its failure type'
    Assert-GovernorLogSafe $logged @($script:claimsData)
    Assert ((@($result.second) -join ',') -eq 'cpuPriority') 'The next read right after recovery is not served from the failed result'
}

function New-ClaimsLimitsProfile([string]$ImageName){
    $profile=[ordered]@{schemaVersion=1;productName='Roo Industries Optimization Suite';profileId='claims-limits';name='Claims limits scenario';profileKind='process-governor';risk='low'
        protectedCatalogPath=(Join-Path $repoRoot 'backend\profiles\protected-processes.json')
        governor=[ordered]@{thresholds=[ordered]@{totalCpuPressureThresholdPercent=0;perProcessCpuThresholdPercent=0;timeOverThresholdSeconds=0;minimumRestraintSeconds=600;restoreCpuThresholdPercent=0;cooldownAfterRestoreSeconds=20;maxSessionDurationSeconds=2;pollIntervalSeconds=1}
            restraint=[ordered]@{priorityClass='BelowNormal'};excludeForegroundProcess=$true;protectedProcesses=@()
            candidateSelectors=@([ordered]@{ruleId='claims-limits';enabled=$true;match=[ordered]@{processNames=@($ImageName)};reason='Claims scenario restraint.';reasonCodes=@();risk='low'})}}
    $path=Join-Path $script:scenarioRoot 'profile-limits.json'
    [IO.File]::WriteAllText($path,($profile|ConvertTo-Json -Depth 12),[Text.UTF8Encoding]::new($false))
    return $path
}

function Start-ClaimsGateHolder([int]$Milliseconds){
    $id=[Guid]::NewGuid().ToString('N').Substring(0,8)
    $held=Join-Path $script:scenarioRoot ('gate-held-'+$id)
    $released=Join-Path $script:scenarioRoot ('gate-released-'+$id)
    $body=@'
$mutex=[Threading.Mutex]::new($false,'Global\RooIndustriesGovernorGate-'+[Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
try {$null=$mutex.WaitOne()} catch {}
[IO.File]::WriteAllText($heldPath,[DateTime]::UtcNow.ToString('o'))
Start-Sleep -Milliseconds ([int]$hold)
[IO.File]::WriteAllText($releasedPath,[DateTime]::UtcNow.ToString('o'))
$mutex.ReleaseMutex()
[IO.File]::WriteAllText($resultPath,'{"released":true}')
'@
    $child=Start-ClaimsChild $body @{heldPath=$held;releasedPath=$released;hold=$Milliseconds}
    $null=Wait-Until {(Test-Path -LiteralPath $held) -or $child.process.HasExited} 30 20
    if(-not (Test-Path -LiteralPath $held)){Wait-ClaimsChild $child 5|Out-Null;throw ('The gate holder did not take the governor gate: '+$child.job.Output+$child.job.Error)}
    return [pscustomobject]@{child=$child;held=$held;released=$released;deadline=[DateTime]::UtcNow.AddMilliseconds($Milliseconds+60000)}
}

function Get-ClaimsReleasedAt($Holder){return [DateTime]::Parse([IO.File]::ReadAllText($Holder.released),[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::RoundtripKind)}

function Watch-ClaimsDuringHold($Holder,[Diagnostics.Process]$Probe,[string]$Field){
    $seen=New-Object System.Collections.Generic.List[string]
    while(-not (Test-Path -LiteralPath $Holder.released)){
        $seen.Add([string](Read-Field $Probe $Field))
        if(-not (Test-Path -LiteralPath $Holder.released) -and (-not $Holder.child.job.Running -or [DateTime]::UtcNow -gt $Holder.deadline)){Wait-ClaimsChild $Holder.child 5|Out-Null;throw ('The gate holder ended before it released the governor gate: '+$Holder.child.job.Output+$Holder.child.job.Error)}else{Start-Sleep -Milliseconds 200}
    }
    return @($seen|Select-Object -Unique)
}

function Test-ScenarioClaimsGateCpuSelection {
    $path=Copy-Probe 'ClaimsGateCpu.exe'
    $probe=Start-Probe $path
    $id=Get-ClaimsCpuSetId $probe
    $directory=Join-Path $script:policyParent ('operations\cpu-'+[Guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($directory)|Out-Null
    $preview=Join-Path $directory 'preview.json'
    $cpuScript=Join-Path $scriptsRoot 'Invoke-ProcessCpuSets.ps1'
    $previewed=Read-ClaimsOutput (& $cpuScript -Action Preview -TargetProcessId $probe.Id -CpuSetId $id -OutputPath $preview)
    Assert ($previewed.status -eq 'preview') 'CPU selection previewed the probe'
    $holder=Start-ClaimsGateHolder 6000
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $applied=Read-ClaimsOutput (& $cpuScript -Action Apply -InputPath $preview -ReviewSha256 (Get-FileHash -LiteralPath $preview -Algorithm SHA256).Hash -JournalPath (Join-Path $directory 'journal.json') -ConfirmApply)
    $releasedBeforeReturn=Test-Path -LiteralPath $holder.released
    Note 'cpuGate' @{status=$applied.status;elapsedMs=$clock.ElapsedMilliseconds;releasedBeforeReturn=$releasedBeforeReturn}
    Assert ($applied.status -eq 'applied' -and $releasedBeforeReturn -and (Read-Field $probe 'cpuSets') -eq [string]$id) 'CPU selection waited for the governor gate before applying'
    Assert ([DateTime]::Parse([string]$applied.data.updatedAtUtc,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime() -ge (Get-ClaimsReleasedAt $holder).ToUniversalTime()) 'Its journal was written after the gate was released'
    Wait-ClaimsChild $holder.child|Out-Null
}

function Test-ScenarioClaimsGateGamePriority {
    $name='ClaimsGateGame.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $repo=New-ClaimsRepo
    $holder=Start-ClaimsGateHolder 20000
    $session=Start-ClaimsChild '$output=@(& (Join-Path $scriptsRoot ''Start-GameTuneSession.ps1'') -ProfilePath $profilePath -StateRoot $stateRoot -MaxDurationSeconds 1 -PollIntervalSeconds 1 -ConfirmApply) -join "`n";[IO.File]::WriteAllText($resultPath,$output)' @{profilePath=(New-ClaimsProfile $name 'game');stateRoot=(Join-Path $repo 'backend\state')}
    $during=Watch-ClaimsDuringHold $holder $probe 'cpuPriority'
    $result=Wait-ClaimsChild $session
    $changedAt=@($result.changedItems|ForEach-Object {[DateTime]::Parse([string]$_.changedAtUtc,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()})
    Note 'gameGate' @{during=$during;changedAt=$changedAt;releasedAt=(Get-ClaimsReleasedAt $holder);restorable=$result.restorable}
    Assert ((@($during) -join ',') -eq 'Normal') 'Game priority did not change the probe while a rule change held the governor gate'
    Assert ((Read-Field $probe 'cpuPriority') -eq 'AboveNormal' -and $changedAt.Count -gt 0 -and @($changedAt|Where-Object {$_ -lt (Get-ClaimsReleasedAt $holder).ToUniversalTime()}).Count -eq 0) 'Game priority applied only after the gate was released'
    Wait-ClaimsChild $holder.child|Out-Null
}

function Test-ScenarioClaimsGateBackgroundLimits {
    $name='ClaimsGateLimits.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $holder=Start-ClaimsGateHolder 15000
    $session=Start-ClaimsChild '$output=@(& (Join-Path $scriptsRoot ''Start-ProcessGovernorSession.ps1'') -ProfilePath $profilePath -StateRoot $stateRoot -MaxDurationSeconds 2 -PollIntervalSeconds 1 -SampleIntervalMilliseconds 200 -ConfirmApply) -join "`n";[IO.File]::WriteAllText($resultPath,$output)' @{profilePath=(New-ClaimsLimitsProfile $name);stateRoot=$state}
    $during=Watch-ClaimsDuringHold $holder $probe 'cpuPriority'
    $result=Wait-ClaimsChild $session
    Note 'limitsGate' @{during=$during;status=$result.status;restorable=$result.restorable;changed=@($result.changedItems).Count;warnings=@($result.warnings|ForEach-Object {$_.code})}
    Assert ((@($during) -join ',') -eq 'Normal') 'Background limits did not restrain the probe while a rule change held the governor gate'
    Assert ((Read-Field $probe 'cpuPriority') -eq 'BelowNormal' -and $result.restorable -eq $true) 'Background limits restrained the probe after the gate was released and left a restorable session'
    Assert-Refused {Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:policyRoot $repo} 'Undo the Background limits change on ClaimsGateLimits.exe' 'A real Background limits session blocks a CPU priority rule for the restrained probe'
    $stopped=Read-ClaimsOutput (& (Join-Path $scriptsRoot 'Stop-ProcessGovernorSession.ps1') -SessionPath $result.sessionPath -BackupPath $result.backupManifestPath -StateRoot $state -ConfirmApply)
    Assert ((Read-Field $probe 'cpuPriority') -eq 'Normal') 'Background limits undo restored the probe'
    Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:policyRoot $repo|Out-Null
    Assert $true 'After undo the CPU priority rule saves'
    Wait-ClaimsChild $holder.child|Out-Null
}

function Test-ScenarioClaimsGateRaceCpuSelection {
    Initialize-ClaimsRedirect
    $outcomes=New-Object System.Collections.Generic.List[object]
    for($round=1;$round -le 8;$round++){
        $path=Copy-Probe ('ClaimsRace'+$round+'.exe')
        $probe=Start-Probe $path
        $id=Get-ClaimsCpuSetId $probe
        $choice=Get-TopologyChoice $probe
        $directory=Join-Path $script:claimsData ('operations\cpu-'+[Guid]::NewGuid().ToString('N'))
        [IO.Directory]::CreateDirectory($directory)|Out-Null
        $preview=Join-Path $directory 'preview.json'
        $journal=Join-Path $directory 'journal.json'
        $previewed=Read-ClaimsOutput (& (Join-Path $scriptsRoot 'Invoke-ProcessCpuSets.ps1') -Action Preview -TargetProcessId $probe.Id -CpuSetId $id -OutputPath $preview)
        if($previewed.status -ne 'preview'){throw 'CPU selection preview failed.'}
        $requestPath=Join-Path $script:scenarioRoot ('rule-request-'+$round+'.json')
        if(-not (Test-Listed $script:roots $script:claimsRules)){$script:roots.Add($script:claimsRules)}
        [IO.File]::WriteAllText($requestPath,(@{schemaVersion=1;repoRoot=$repoRoot;policyRoot=$script:claimsRules;confirm=$true;rule=(New-Rule $path @{} -CpuSelection $choice.selection)}|ConvertTo-Json -Depth 32 -Compress),[Text.UTF8Encoding]::new($false))
        $go=Join-Path $script:scenarioRoot ('race-go-'+$round)
        $cpu=Start-ClaimsChild '. (Join-Path $scriptsRoot ''CpuSets.Common.ps1'');Initialize-RooIndustriesCpuSets;$hash=(Get-FileHash -LiteralPath $previewPath -Algorithm SHA256).Hash;Wait-Signal $goPath 60;$output=@(& (Join-Path $scriptsRoot ''Invoke-ProcessCpuSets.ps1'') -Action Apply -InputPath $previewPath -ReviewSha256 $hash -JournalPath $journalPath -ConfirmApply) -join "`n";[IO.File]::WriteAllText($resultPath,$output)' @{previewPath=$preview;journalPath=$journal;goPath=$go}
        $save=Start-ClaimsChild '$text=[IO.File]::ReadAllText($requestPath);Wait-Signal $goPath 60;Start-Sleep -Milliseconds ([int]$delay);$output=@($text|& $dotnet $hostDll ''rule-save'' ''-'') -join "`n";[IO.File]::WriteAllText($resultPath,$output)' @{requestPath=$requestPath;goPath=$go;delay=(($round-1)*400);dotnet=$DotNetPath;hostDll=(Join-Path $hostDirectory 'Optimizer.Host.dll')}
        Start-Sleep -Milliseconds 2500
        [IO.File]::WriteAllText($go,'go')
        $cpuResult=Wait-ClaimsChild $cpu
        $saveResult=Wait-ClaimsChild $save
        $ruleSaved=$saveResult.status -eq 'completed'
        $applied=$cpuResult.status -eq 'applied' -and (Read-Field $probe 'cpuSets') -eq [string]$id
        $outcomes.Add([pscustomobject]@{round=$round;saveDelayMs=(($round-1)*400);ruleSaved=$ruleSaved;cpuApplied=$applied;saveError=$saveResult.error.message;cpuErrors=@($cpuResult.errors|ForEach-Object {$_.message})})
    }
    Note 'raceOutcomes' @($outcomes.ToArray())
    Assert (@($outcomes|Where-Object {$_.ruleSaved -and $_.cpuApplied}).Count -eq 0) 'In every round either the rule save or CPU selection won, never both'
    Assert (@($outcomes|Where-Object {-not $_.ruleSaved -and -not $_.cpuApplied}).Count -eq 0) 'In every round one of them succeeded'
    Note 'raceWinners' @{rule=@($outcomes|Where-Object {$_.ruleSaved}).Count;cpuSelection=@($outcomes|Where-Object {$_.cpuApplied}).Count}
}

function Test-ScenarioClaimsGameUndoOnlyRecorded {
    Initialize-ClaimsRedirect
    $name='ClaimsGameUndo.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $session=Read-ClaimsOutput (& (Join-Path $scriptsRoot 'Start-GameTuneSession.ps1') -ProfilePath (New-ClaimsProfile $name 'game') -StateRoot $state -MaxDurationSeconds 1 -PollIntervalSeconds 1 -ConfirmApply)
    Assert ($session.restorable -eq $true -and (Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'Game priority changed only the CPU priority of the probe'
    Save-ClaimsRule (New-Rule $path @{ioPriority=1}) $script:claimsRules $repo|Out-Null
    Set-Field $probe 'ioPriority' 1
    Assert ((Read-Field $probe 'ioPriority') -eq 1) 'A rule owns I/O priority and the probe carries the rule value'
    $stopped=Invoke-ClaimsFeature 'Stop-GameTuneSession.ps1' @{SessionPath=$session.sessionPath;BackupPath=$session.backupManifestPath;StateRoot=$state;ConfirmApply=$true}
    Note 'gameUndo' @{restorable=$stopped.restorable;result=$stopped.result.status;skipped=@($stopped.skippedItems|ForEach-Object {$_.reason})}
    Assert ($stopped.restorable -eq $false -and $stopped.result.status -eq 'rolledBack') 'Game priority undo ends restored, not partial'
    Assert ((Read-Field $probe 'cpuPriority') -eq 'Normal' -and (Read-Field $probe 'ioPriority') -eq 1) 'Undo restored only the CPU priority it changed and left the rule-owned I/O priority alone'
}

function Test-ScenarioClaimsRestoreAfterExit {
    $path=Copy-Probe 'ClaimsRestoreExit.exe'
    $probe=Start-Probe $path
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal'}
    Assert ($applied.status -eq 'applied') 'Apply once changed the probe'
    $probe.Kill();$probe.WaitForExit(10000)|Out-Null
    Save-ClaimsRule (New-Rule $path @{cpuPriority='High'})|Out-Null
    Assert $true 'A rule for the same app saves because the changed process has exited'
    $status=Restore-ClaimsApplyOnce $applied.journal
    Note 'restoreAfterExit' $status
    Assert ($status -eq 'expired') 'The earlier Apply once change can still be undone, and ends as expired instead of being refused'
}

function Test-ScenarioClaimsBackgroundUndoOnlyRecorded {
    $name='ClaimsBackgroundIo.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $repo=New-ClaimsRepo
    $profile=New-ClaimsProfile $name 'background'
    $applied=Read-ClaimsOutput (& (Join-Path $scriptsRoot 'Apply-ProcessProfile.ps1') -ProfilePath $profile -StateRoot (Join-Path $repo 'backend\state') -ConfirmApply)
    Note 'backgroundApply' @{status=$applied.status;backup=$applied.backup}
    Assert ($applied.backup.location -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal' -and (Read-Field $probe 'ioPriority') -eq 2) 'Background priorities lowered only the CPU priority of the probe'
    Set-Field $probe 'ioPriority' 1
    $restored=Read-ClaimsOutput (& (Join-Path $scriptsRoot 'Restore-ProcessProfileBackup.ps1') -BackupPath $applied.backup.location -ConfirmApply)
    Note 'backgroundRestore' $restored.status
    Assert ((Read-Field $probe 'cpuPriority') -eq 'Normal') 'Undo restored the CPU priority it changed'
    Assert ((Read-Field $probe 'ioPriority') -eq 1) 'Undo left the I/O priority it never changed, which another program had since lowered'
}

function Test-ScenarioClaimsGameUndoLateField {
    Initialize-ClaimsRedirect
    $name='ClaimsGameLate.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    Set-Field $probe 'ioPriority' 1
    $rule=New-Rule $path @{ioPriority=1}
    Save-ClaimsRule $rule $script:claimsRules $repo|Out-Null
    $session=Start-ClaimsChild '$output=@(& (Join-Path $scriptsRoot ''Start-GameTuneSession.ps1'') -ProfilePath $profilePath -StateRoot $stateRoot -MaxDurationSeconds 24 -PollIntervalSeconds 1 -ConfirmApply) -join "`n";[IO.File]::WriteAllText($resultPath,$output)' @{profilePath=(New-ClaimsProfile $name 'game' 'Normal');stateRoot=$state}
    $raised=Wait-Until {(Read-Field $probe 'cpuPriority') -eq 'AboveNormal'} 20 100;Assert ($null -ne $raised) ('Game priority raised the CPU priority while a rule owned the I/O priority'+$(if($null -eq $raised){': '+$session.job.Output+$session.job.Error}))
    Start-Sleep -Milliseconds 2500
    $holder=Start-ClaimsGateHolder 5000
    Assert ((Read-Field $probe 'ioPriority') -eq 1) 'The rule-owned I/O priority was left alone'
    Remove-ClaimsRule $rule $script:claimsRules
    $deletedAt=[DateTime]::UtcNow
    Assert ($null -ne (Wait-Until {(Read-Field $probe 'ioPriority') -eq 2} 15 100)) 'After the rule is deleted a later poll sets the I/O priority too'
    Wait-ClaimsChild $holder.child|Out-Null
    $releasedAt=Get-ClaimsReleasedAt $holder
    $result=Wait-ClaimsChild $session
    Assert ($result.restorable -eq $true) 'The session is left restorable'
    $cpuPolls=@($result.changedItems|Where-Object {@($_.appliedControls|ForEach-Object {$_.control}) -contains 'priorityClass'}|ForEach-Object {[int]$_.pollIndex})
    $ioItems=@($result.changedItems|Where-Object {@($_.appliedControls|ForEach-Object {$_.control}) -contains 'ioPriority'})
    $ioChangedAt=@($ioItems|ForEach-Object {[DateTime]::Parse([string]$_.changedAtUtc,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::RoundtripKind)})
    Note 'controlPolls' @{cpu=$cpuPolls;io=@($ioItems|ForEach-Object {[int]$_.pollIndex});deletedAt=$deletedAt.ToString('o');gateReleasedAt=$releasedAt.ToString('o');ioChangedAt=@($ioChangedAt|ForEach-Object {$_.ToString('o')})}
    Assert ($deletedAt -lt $releasedAt) 'The rule was deleted while the governor gate kept Game priority from polling'
    Assert ($cpuPolls.Count -ge 1 -and $ioItems.Count -eq 1 -and [int]$ioItems[0].pollIndex -gt ($cpuPolls|Measure-Object -Maximum).Maximum -and $ioChangedAt[0] -ge $releasedAt) 'Game priority changed the I/O priority only in a poll after the rule was deleted'
    $stopped=Read-ClaimsOutput (& (Join-Path $scriptsRoot 'Stop-GameTuneSession.ps1') -SessionPath $result.sessionPath -BackupPath $result.backupManifestPath -StateRoot $state -ConfirmApply)
    Note 'gameUndo' @{restorable=$stopped.restorable;result=$stopped.result.status}
    Assert ((Read-Field $probe 'cpuPriority') -eq 'Normal' -and (Read-Field $probe 'ioPriority') -eq 1) 'Undo restored both the field set at the first poll and the one set by a later poll'
}

function Test-ScenarioClaimsGateOnlyForEnabling {
    $path=Copy-Probe 'ClaimsGateEnable.exe'
    $rule=New-Rule $path @{cpuPriority='High'}
    Save-ClaimsRule $rule|Out-Null
    $holder=Start-ClaimsGateHolder 12000
    $clock=[Diagnostics.Stopwatch]::StartNew()
    Core 'policy-pause' @{paused=$true}|Out-Null
    $pauseMs=$clock.ElapsedMilliseconds
    $rule.enabled=$false
    $clock.Restart()
    Save-ClaimsRule $rule|Out-Null
    $disableMs=$clock.ElapsedMilliseconds
    Note 'whileGateHeld' @{pauseMs=$pauseMs;disableMs=$disableMs}
    Assert ($pauseMs -lt 5000 -and $disableMs -lt 5000) 'Pausing the governor and turning a rule off do not wait for the governor gate'
    $rule.enabled=$true
    $clock.Restart()
    Save-ClaimsRule $rule|Out-Null
    $enableMs=$clock.ElapsedMilliseconds
    Note 'enableWaited' $enableMs
    Assert ($enableMs -ge 4000 -and (Test-Path -LiteralPath $holder.released)) 'Turning a rule on still waits for the gate so it cannot race another feature'
    Wait-ClaimsChild $holder.child|Out-Null
}

function Test-ScenarioClaimsDamagedRuleFile {
    Initialize-ClaimsRedirect
    $name='ClaimsDamaged.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $repo=New-ClaimsRepo
    Save-ClaimsRule (New-Rule (Copy-Probe 'ClaimsDamagedOther.exe' 'other') @{cpuPriority='High'}) $script:claimsRules $repo|Out-Null
    $damaged=Join-Path $script:claimsRules ('rules\'+[Guid]::NewGuid().ToString('N')+'.json')
    [IO.File]::WriteAllText($damaged,'{"schemaVersion":1,"ruleId":',[Text.UTF8Encoding]::new($false))
    $background=Invoke-ClaimsFeature 'Apply-ProcessProfile.ps1' @{ProfilePath=(New-ClaimsProfile $name 'background');StateRoot=(Join-Path $repo 'backend\state');ConfirmApply=$true}
    Note 'backgroundWhileDamaged' @{status=$background.status;managed=(($background|ConvertTo-Json -Depth 12) -like '*Managed by the governor*')}
    Assert ((Read-Field $probe 'cpuPriority') -eq 'BelowNormal' -and ($background|ConvertTo-Json -Depth 12) -notlike '*Managed by the governor*') 'Background priorities still change an app no readable rule owns while one rule file is damaged'
    $applied=Invoke-ClaimsChildCpuSets $probe (Get-ClaimsCpuSetId $probe)
    Note 'cpuSelectionWhileDamaged' $applied
    Assert ($applied.status -eq 'applied') 'CPU selection still works for that app'
    $logged=Read-GovernorRecords $script:claimsRules
    Assert (@(Get-GovernorRecords $logged 'Skipped damaged saved rules while checking which process settings the governor manages'|Where-Object {$_.rules -eq 1}).Count -gt 0) 'The skipped file is counted'
    Assert-GovernorLogSafe $logged @($script:claimsData,(Split-Path $damaged -Leaf))
}

function Test-ScenarioClaimsRepoRootRequired {
    $path=Copy-Probe 'ClaimsRepoRoot.exe'
    $hostDll=Join-Path $hostDirectory 'Optimizer.Host.dll'
    Push-Location -LiteralPath $repoRoot
    try {$save=(@((@{schemaVersion=1;repoRoot='';policyRoot=$script:policyRoot;confirm=$true;rule=(New-Rule $path @{cpuPriority='High'})}|ConvertTo-Json -Depth 32 -Compress)|& $DotNetPath $hostDll 'rule-save' '-') -join "`n")|ConvertFrom-Json}
    finally {Pop-Location}
    Note 'saveWithEmptyRepoRoot' @{status=$save.status;error=$save.error.message}
    Assert ($save.status -eq 'failed' -and $save.error.message -like '*repository root*') 'Saving a rule with an empty repository root fails instead of skipping the game session checks'
    Save-ClaimsRule (New-Rule $path @{cpuPriority='High'})|Out-Null
    Push-Location -LiteralPath $repoRoot
    try {$resume=(@((@{schemaVersion=1;repoRoot='';policyRoot=$script:policyRoot;confirm=$true;paused=$false}|ConvertTo-Json -Compress)|& $DotNetPath $hostDll 'policy-pause' '-') -join "`n")|ConvertFrom-Json}
    finally {Pop-Location}
    Note 'resumeWithEmptyRepoRoot' @{status=$resume.status;error=$resume.error.message}
    Assert ($resume.status -eq 'failed' -and $resume.error.message -like '*repository root*') 'Resuming with an empty repository root fails instead of skipping the game session checks'
}

function Test-ScenarioClaimsRedirectIsolation {
    $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $key='Registry::HKEY_USERS\'+$sid+'\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders'
    $before=(Get-Item -LiteralPath $key).GetValue('Local AppData',$null,'DoNotExpandEnvironmentNames')
    Initialize-ClaimsRedirect
    $probe=Start-Probe (Copy-Probe 'ClaimsIsolation.exe')
    $result=Invoke-ClaimsChild @'
$all=@(Get-Process);$mine=@($all|Where-Object {$_.Id -eq [int]$probeId});$direct=Get-Process -Id ([int]$probeId)
$inventory=(@(& (Join-Path $scriptsRoot 'Get-ProcessInventory.ps1')) -join "`n")|ConvertFrom-Json
[IO.File]::WriteAllText($resultPath,(@{inventoryCount=@($inventory.processes).Count;inventoryProbe=@($inventory.processes|Where-Object {$_.pid -eq [int]$probeId});inventoryWarnings=$inventory.warnings;inventoryErrors=$inventory.errors;processCount=$all.Count;mine=@($mine|ForEach-Object {$_.ProcessName});directName=$direct.ProcessName;local=(Get-RooIndustriesLocalAppData);root=(Get-RooIndustriesLocalDataRoot);markers=@((Get-Item 'HKLM:\SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots').GetValueNames())}|ConvertTo-Json -Compress))
'@ @{probeId=$probe.Id}
    Note 'childIsolationProof' $result
    Assert ((Test-SamePath $result.local $script:claimsLocal) -and (Test-SamePath $result.root $script:claimsData)) 'The real script resolver reads only the child fixture LocalAppData and rules parent'
    Assert (@($result.inventoryProbe).Count -eq 1 -and (Test-SameText $result.inventoryProbe[0].name 'ClaimsIsolation.exe') -and $result.inventoryProbe[0].canChangePriority) 'The real inventory still sees the exact fixture executable under the overlay'
    Assert (@($result.markers|Where-Object {-not $_.StartsWith($script:claimsLocal.TrimEnd('\').ToUpperInvariant()+'\',[StringComparison]::Ordinal)}).Count -eq 0) 'Only markers inside this fixture are visible in the child machine overlay'
    $after=(Get-Item -LiteralPath $key).GetValue('Local AppData',$null,'DoNotExpandEnvironmentNames')
    Assert (Test-Exact $before $after) 'The parent process and real user folder registry value are unchanged'
    $sentinel=Join-Path $script:scenarioRoot 'unsafe-body.txt'
    $saved=$script:claimsLocal
    try {
        $script:claimsLocal=Join-Path $saved 'absent'
        Assert-Refused {Invoke-ClaimsChild '[IO.File]::WriteAllText($sentinelPath,"unsafe")' @{sentinelPath=$sentinel}} 'could not use' 'A missing redirected folder refuses before the feature body runs'
    } finally {$script:claimsLocal=$saved}
    Remove-Item -LiteralPath (Join-Path $script:claimsProfile 'fixture.marker')
    Assert-Refused {Start-ClaimsChild '[IO.File]::WriteAllText($sentinelPath,"unsafe")' @{sentinelPath=$sentinel}} 'fixture marker is missing' 'A missing fixture marker refuses before any child starts'
    Assert (-not (Test-Path -LiteralPath $sentinel)) 'Neither isolation failure executed the feature body'

}

function Test-ScenarioCleanupMarkerIsolation {
    Save-Rule (New-Rule (Copy-Probe 'CleanupMarker.exe') @{cpuPriority='AboveNormal'})|Out-Null
    $outside=Join-Path $work ('outside-'+[Guid]::NewGuid().ToString('N'))
    $sameLeaf=Join-Path $outside (Split-Path $script:scenarioRoot -Leaf)
    [IO.Directory]::CreateDirectory($sameLeaf)|Out-Null
    $key='HKLM:\'+$scenarioRedirect.Key
    $name=(Join-Path $sameLeaf 'other-rules').ToUpperInvariant()
    $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $created=$script:createdGovernorRoots
    try {
        New-ItemProperty -LiteralPath $key -Name $name -Value $sid -PropertyType String -ErrorAction Stop|Out-Null
        $script:createdGovernorRoots=@()
        Exit-Scenario
        $markers=Get-Item -LiteralPath $key
        $ownPrefix=$script:scenarioRoot.TrimEnd('\').ToUpperInvariant()+'\'
        $remaining=@($markers.GetValueNames()|Where-Object {$_.StartsWith($ownPrefix,[StringComparison]::Ordinal)})
        Note 'cleanupMarkerIsolation' @{outsideName=$name;outsideValue=$markers.GetValue($name);ownRemaining=$remaining}
        Assert ((Test-Exact $markers.GetValue($name) $sid) -and $remaining.Count -eq 0) 'Cleanup removes its exact root markers while preserving another fixture with the same scenario leaf'
    } finally {
        Remove-ItemProperty -LiteralPath $key -Name $name -ErrorAction SilentlyContinue
        $script:createdGovernorRoots=$created
        if(Test-Path -LiteralPath $outside){Remove-Item -LiteralPath $outside -Recurse -Force -ErrorAction Stop}
    }
}
