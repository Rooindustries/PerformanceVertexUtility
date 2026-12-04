$script:outcomeCut=@'
$cut=@{done=$false;id=[int]$probeId}
$null=Set-PSBreakpoint -Command Invoke-RooIndustriesProcessControlChange -Action ({if(-not $cut.done){$cut.done=$true;$ended=[Diagnostics.Process]::GetProcessById($cut.id);$ended.Kill();$ended.WaitForExit()}}.GetNewClosure())
'@

function Invoke-OutcomeChild($Base,[string]$Script,[string]$Arguments,[hashtable]$Values,[string]$Preamble){
    $Values['hookScripts']=$Base.scripts
    $body='$scriptsRoot=$hookScripts'+"`r`n"+$Preamble+"`r`n"
    $body+='$output=@(& (Join-Path $scriptsRoot '''+$Script+''') '+$Arguments+') -join "`n";[IO.File]::WriteAllText($resultPath,$output)'
    return Wait-ClaimsChild (Start-ClaimsChild $body $Values) 180
}

function Remove-OutcomeProbe([Diagnostics.Process]$Probe){
    $Probe.WaitForExit(10000)|Out-Null
    $null=$script:probes.Remove($Probe)
    $Probe.Dispose()
}

function Start-OutcomePolicy($Base,[string]$Name){
    $path=Copy-Probe $Name
    $marker=[IO.Path]::GetFileNameWithoutExtension($Name).ToLowerInvariant()+'-marker'
    $probe=Start-Probe $path ('3600 '+$marker)
    $arguments='-ProfilePath $profilePath -StateRoot $stateRoot -MaxDurationSeconds 2 -PollIntervalSeconds 1'
    $arguments+=' -ConfirmApply -IncludeCommandLine'
    $values=@{profilePath=(New-ClaimsPolicyProfile $Name $path $marker);stateRoot=$Base.state}
    $session=Invoke-OutcomeChild $Base 'Start-ProcessPolicySession.ps1' $arguments $values ''
    Assert ($session.restorable -eq $true -and (Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'The policy session changed the CPU priority'
    return [pscustomobject]@{probe=$probe;session=$session}
}

function Test-ScenarioInstanceEndsAtWriteBackground {
    Initialize-ClaimsRedirect
    $base=New-ClaimsLockRepo
    $name='EndsAtWriteBackground.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $applied=Wait-ClaimsChild (Start-ClaimsBackground $base $name) 120
    Assert ((Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Background priorities changed the CPU priority'
    $values=@{backupPath=[string]$applied.backup.location;probeId=$probe.Id}
    $result=Invoke-OutcomeChild $base 'Restore-ProcessProfileBackup.ps1' '-BackupPath $backupPath -ConfirmApply' $values $script:outcomeCut
    Remove-OutcomeProbe $probe
    Note 'endsAtWriteBackground' $result
    Assert (@($result.result.alreadyClosedItems).Count -eq 1) ('Background priorities Restore reports an app that'+
        ' closes after its lock check and before the write as already closed')
}

function Test-ScenarioInstanceEndsAtWriteGame {
    Initialize-ClaimsRedirect
    $base=New-ClaimsLockRepo
    $name='EndsAtWriteGame.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $session=Invoke-ClaimsGame $base $name
    Assert ($session.restorable -eq $true -and (Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'Game priority changed the CPU priority'
    $arguments='-SessionPath $sessionPath -BackupPath $backupPath -StateRoot $stateRoot -ConfirmApply'
    $values=@{sessionPath=$session.sessionPath;backupPath=$session.backupManifestPath;stateRoot=$base.state;probeId=$probe.Id}
    $result=Invoke-OutcomeChild $base 'Stop-GameTuneSession.ps1' $arguments $values $script:outcomeCut
    Remove-OutcomeProbe $probe
    Note 'endsAtWriteGame' $result
    $closed=@($result.skippedItems|Where-Object {$_.outcome -eq 'alreadyClosed'})
    Assert ($closed.Count -eq 1) 'Game priority Stop reports an app that closes before the write as already closed'
}

function Test-ScenarioInstanceEndsAtWritePolicyStop {
    $base=New-ClaimsLockRepo
    $policy=Start-OutcomePolicy $base 'EndsAtWritePolicy.exe'
    $values=@{sessionPath=$policy.session.sessionPath;stateRoot=$base.state;probeId=$policy.probe.Id}
    $arguments='-SessionPath $sessionPath -StateRoot $stateRoot -ConfirmApply'
    $result=Invoke-OutcomeChild $base 'Stop-ProcessPolicySession.ps1' $arguments $values $script:outcomeCut
    Remove-OutcomeProbe $policy.probe
    Note 'endsAtWritePolicyStop' $result
    $reasons=@($result.skippedItems|ForEach-Object {[string]$_.reason})
    Assert (($reasons -join '|') -eq 'Process exited before persistent policy restore.') ('Policy Stop reports an app'+
        ' that closes before the write as exited, the same as one that closed earlier')
}

function Test-ScenarioInstanceEndsAtWriteLimits {
    Initialize-ClaimsRedirect
    $base=New-ClaimsLockRepo
    $name='EndsAtWriteLimits.exe'
    $probe=Start-Probe (Copy-Probe $name)
    Set-Field $probe 'cpuPriority' 'BelowNormal'
    $body=$script:outcomeCut+"`r`n"+@'
$scriptsRoot=$hookScripts
. (Join-Path $scriptsRoot 'ProcessGovernor.Common.ps1')
$tokens=$null;$errors=$null
$tree=[Management.Automation.Language.Parser]::ParseFile((Join-Path $scriptsRoot 'Start-ProcessGovernorSession.ps1'),[ref]$tokens,[ref]$errors)
foreach($function in $tree.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst]},$false)){. ([scriptblock]::Create($function.Extent.Text))}
$live=Get-Process -Id ([int]$probeId)
$change=[pscustomobject]@{control='priorityClass';currentValue='Normal';proposedValue='BelowNormal';outcome='applied'}
$snapshot=[pscustomobject]@{processId=$live.Id;processName=$imageName;executablePath=$live.Path;originalPriorityClass='Normal';proposedPriorityClass='BelowNormal';controlChanges=@($change);processStartTimeUtc=$live.StartTime.ToUniversalTime().ToString('o')}
$active=[pscustomobject]@{snapshot=$snapshot;restrainedAtLocal=(Get-Date).AddHours(-1);lowCpuSampleCount=1}
$issues=New-Object System.Collections.Generic.List[object]
$restored=New-Object System.Collections.Generic.List[object]
$arguments=@{Key='limits';Active=$active;Process=[pscustomobject]@{cpuPercent=0};Config=[pscustomobject]@{minimumRestraintSeconds=0;restoreCpuThresholdPercent=50}}
$arguments+=@{ActiveRestraints=@{limits=$active};LastRestoreAt=@{};RestoredItems=$restored;PollRestoredItems=(New-Object System.Collections.Generic.List[object])}
$arguments+=@{Errors=$issues;PollIndex=1;Reason='calm';Now=(Get-Date)}
$done=Invoke-GovernorActiveRestore @arguments
[IO.File]::WriteAllText($resultPath,(@{done=[bool]$done;cut=$cut.done;codes=@($issues|ForEach-Object {[string]$_.code})}|ConvertTo-Json -Compress))
'@
    $result=Wait-ClaimsChild (Start-ClaimsChild $body @{hookScripts=$base.scripts;probeId=$probe.Id;imageName=$name}) 180
    Remove-OutcomeProbe $probe
    Note 'endsAtWriteLimits' $result
    Assert ($result.cut -and @($result.codes).Count -eq 0 -and -not $result.done) ('Background limits active restore'+
        ' treats an app that closes before the write as closed, with no failed restore')
}

function Test-ScenarioInstanceEndsAtWriteCpuSets {
    Initialize-ClaimsRedirect
    $script=Join-Path $scriptsRoot 'Invoke-ProcessCpuSets.ps1'
    $line=@(Select-String -LiteralPath $script -SimpleMatch '$target=[RooIndustries.Optimization.CpuSets.Target]::new([int]$preview.identity.processId,$true)')
    Assert ($line.Count -eq 1) 'The fixture finds the CPU selection target open'
    $kill=' -Action ({if(-not $cut.done){$cut.done=$true;$ended=[Diagnostics.Process]::GetProcessById($cut.id);$ended.Kill();$ended.WaitForExit()}}.GetNewClosure())'
    $cuts=[ordered]@{
        lock='-Command Enter-RooIndustriesProcessInstanceLock'
        write='-Script (Join-Path $scriptsRoot ''Invoke-ProcessCpuSets.ps1'') -Line '+$line[0].LineNumber
    }
    foreach($boundary in $cuts.Keys){
        $probe=Start-Probe (Copy-Probe ('EndsAt'+$boundary+'Cpu.exe'))
        $applied=Invoke-ClaimsChildCpuSets $probe (Get-ClaimsCpuSetId $probe)
        Assert ($applied.status -eq 'applied') 'CPU selection applied'
        $preamble='$cut=@{done=$false;id=[int]$probeId};$null=Set-PSBreakpoint '+$cuts[$boundary]+$kill
        $values=@{journalPath=[string]$applied.journal;probeId=$probe.Id}
        $result=Invoke-OutcomeChild ([pscustomobject]@{scripts=$scriptsRoot}) 'Invoke-ProcessCpuSets.ps1' '-Action Restore -JournalPath $journalPath -ConfirmApply' $values $preamble
        Remove-OutcomeProbe $probe
        Note ('endsAt'+$boundary+'CpuSets') $result
        Assert ($result.status -eq 'closed' -and -not $result.restoreAvailable -and @($result.errors).Count -eq 0) ('CPU selection'+
            ' Restore reports an app that closes at its '+$boundary+' as closed and keeps no Restore')
    }
}

function Test-ScenarioInstanceDeciderParity {
    $body=@'
$scriptsRoot=$hookScripts
. (Join-Path $scriptsRoot 'CpuSets.Common.ps1')
Initialize-RooIndustriesCpuSets
$cases=@(
    @(258,100,100,'running'),@(0,100,100,'ended'),@(258,100,200,'replaced'),@(0,100,200,'ended'),
    @([uint32]::MaxValue,100,100,'unchecked'),@(0x80,100,100,'unchecked'),@(1,100,100,'unchecked'),
    @(258,0,0,'unchecked'),@(0,0,100,'unchecked'),@(258,-1,-1,'unchecked'))
$rows=foreach($case in $cases){
    [ordered]@{wait=[uint32]$case[0];born=[long]$case[1];created=[long]$case[2];expected=$case[3]
        powershell=Resolve-RooIndustriesProcessInstanceState ([uint32]$case[0]) ([long]$case[1]) ([long]$case[2])
        native=[RooIndustries.Optimization.CpuSets.InstanceState]::Decide([uint32]$case[0],[long]$case[1],[long]$case[2])}
}
[IO.File]::WriteAllText($resultPath,(ConvertTo-Json @($rows) -Compress))
'@
    $rows=@(Wait-ClaimsChild (Start-ClaimsChild $body @{hookScripts=$scriptsRoot}) 120)
    Note 'deciderParity' $rows
    $wrong=@($rows|Where-Object {$_.powershell -cne $_.expected -or $_.native -cne $_.expected})
    Assert ($rows.Count -eq 10 -and $wrong.Count -eq 0) ('The PowerShell and native checks give the same answer for every wait'+
        ' result: only a timeout with the saved start time is running, a failed or unknown wait or unreadable times is could not check')
}

function Test-ScenarioInstanceWaitFailed {
    Initialize-ClaimsRedirect
    $base=New-ClaimsLockRepo
    $name='WaitFailed.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $adapter=@'
[DllImport("kernel32.dll", SetLastError = true, EntryPoint = "WaitForSingleObject")]
    static extern uint Wait(IntPtr h, uint m);
    public static uint WaitForSingleObject(IntPtr handle, uint milliseconds) { Wait(handle, milliseconds); return 0xFFFFFFFF; }
'@
    $preamble=@'
$text=[IO.File]::ReadAllText((Join-Path $scriptsRoot 'ProcessProfile.Common.ps1'))
$start=$text.IndexOf('using System;',$text.IndexOf('function Ensure-RooIndustriesNativeProcessControl'))
$source=$text.Substring($start,$text.IndexOf('"@',$start)-$start)
$pattern='\[DllImport\("kernel32.dll", SetLastError = true\)\]\s*public static extern uint WaitForSingleObject\([^)]*\);'
$patched=[regex]::Replace($source,$pattern,$adapter)
if($patched -eq $source){throw 'The wait adapter found no WaitForSingleObject declaration.'}
Add-Type -TypeDefinition $patched
'@
    $values=@{profilePath=(New-ClaimsProfile $name 'background');stateRoot=$base.state;adapter=$adapter}
    $result=Invoke-OutcomeChild $base 'Apply-ProcessProfile.ps1' '-ProfilePath $profilePath -StateRoot $stateRoot -ConfirmApply' $values $preamble
    $cpu=Read-Field $probe 'cpuPriority'
    $reasons=@($result.result.skippedItems|ForEach-Object {[string]$_.reason})
    $changed=@($result.result.changedItems|Where-Object {$_}).Count
    Note 'waitFailed' ([ordered]@{cpu=$cpu;reasons=$reasons;changed=$changed})
    $unchecked='This process could not be checked: Windows could not tell whether it is still running.'
    Assert ($cpu -eq 'Normal' -and $changed -eq 0 -and $reasons -contains $unchecked) ('A failed'+
        ' liveness wait counts as could not check, so the app is skipped and nothing is written')
}

function Test-ScenarioInstancePolicyStopUnverified {
    $base=New-ClaimsLockRepo
    $policy=Start-OutcomePolicy $base 'PolicyStopUnverified.exe'
    $backupPath=[string]$policy.session.backupManifestPath
    $unverified='The start time of this process was not verified, so it was skipped.'
    foreach($stamp in @($null,'1600-12-31T00:00:00.0000000Z')){
        $backup=[IO.File]::ReadAllText($backupPath)|ConvertFrom-Json
        foreach($snapshot in @($backup.snapshots)){$snapshot.startTimeUtc=$stamp}
        [IO.File]::WriteAllText($backupPath,($backup|ConvertTo-Json -Depth 20),[Text.UTF8Encoding]::new($false))
        $readsPath=Join-Path $script:scenarioRoot ('policy-stop-reads-'+[Guid]::NewGuid().ToString('N'))
        $preamble='$reads=@{count=0;path=$readsPath};$null=Set-PSBreakpoint -Command Get-RooIndustriesProcessControlState,Get-RooIndustriesProcessControlReadback'
        $preamble+=' -Action ({$reads.count++;[IO.File]::WriteAllText($reads.path,[string]$reads.count)}.GetNewClosure())'
        $values=@{sessionPath=$policy.session.sessionPath;stateRoot=$base.state;readsPath=$readsPath}
        $result=Invoke-OutcomeChild $base 'Stop-ProcessPolicySession.ps1' '-SessionPath $sessionPath -StateRoot $stateRoot -ConfirmApply' $values $preamble
        $reads=if(Test-Path -LiteralPath $readsPath){[int][IO.File]::ReadAllText($readsPath)}else{0}
        $reasons=@($result.skippedItems|ForEach-Object {[string]$_.reason})
        $cpu=Read-Field $policy.probe 'cpuPriority'
        $label=if($stamp){'preEpoch'}else{'unstamped'}
        Note ('policyStop-'+$label) ([ordered]@{reads=$reads;reasons=$reasons;cpu=$cpu})
        Assert ($reads -eq 0 -and $reasons -contains $unverified -and $cpu -eq 'BelowNormal') ('Policy Stop skips a saved'+
            ' entry whose start time is '+$label+' before it reads any setting, and writes nothing')
    }
}
