function Start-ClaimsHooked([string]$Scripts,[string]$Script,[string]$Arguments,[hashtable]$Values,
    [string]$Waiting,[string]$Hold){
    $Values['hookScripts']=$Scripts
    $Values['waitMarker']=$Waiting
    $Values['hold']=$Hold
    $body='$scriptsRoot=$hookScripts;$env:ROO_INDUSTRIES_TEST_INSTANCE_WAIT_MARKER=$waitMarker;'
    $body+='$env:ROO_INDUSTRIES_TEST_INSTANCE_HOLD=$hold;'
    $body+='$output=@(& (Join-Path $scriptsRoot '''+$Script+''') '+$Arguments+')'
    $body+=' -join "`n";[IO.File]::WriteAllText($resultPath,$output)'
    return Start-ClaimsChild $body $Values
}

function Start-ClaimsGame($Base,[string]$Name,[string]$Waiting='',[string]$Hold=''){
    $arguments='-ProfilePath $profilePath -StateRoot $stateRoot'
    $arguments+=' -MaxDurationSeconds 1 -PollIntervalSeconds 1 -ConfirmApply'
    $values=@{profilePath=(New-ClaimsProfile $Name 'game');stateRoot=$Base.state}
    return Start-ClaimsHooked $Base.scripts 'Start-GameTuneSession.ps1' $arguments $values $Waiting $Hold
}

function Start-ClaimsStop($Base,$Session,[string]$Waiting='',[string]$Hold=''){
    $arguments='-SessionPath $sessionPath -BackupPath $backupPath -StateRoot $stateRoot -ConfirmApply'
    $values=@{sessionPath=$Session.sessionPath;backupPath=$Session.backupManifestPath;stateRoot=$Base.state}
    return Start-ClaimsHooked $Base.scripts 'Stop-GameTuneSession.ps1' $arguments $values $Waiting $Hold
}

function Start-ClaimsBackground($Base,[string]$Name,[string]$Waiting='',[string]$Hold='',$Apply=$null){
    $values=@{profilePath=(New-ClaimsProfile $Name 'background');stateRoot=$Base.state}
    $arguments='-ProfilePath $profilePath -StateRoot $stateRoot -ConfirmApply'
    if($Apply){
        $values['recoveryJournal']=$Apply.journal
        $values['recoveryGeneration']=$Apply.generation
        $arguments+=' -RecoveryJournal $recoveryJournal -RecoveryGeneration $recoveryGeneration'
    }
    return Start-ClaimsHooked $Base.scripts 'Apply-ProcessProfile.ps1' $arguments $values $Waiting $Hold
}

function New-ClaimsApplyJournal {
    $settings=Join-Path $script:claimsData 'settings'
    $generation=[Guid]::NewGuid().ToString('N')
    $journal=Join-Path $settings 'process-profile-apply.json'
    $backup=Join-Path $settings ('process-profile-backups\'+$generation+'\backup.json')
    Write-RooIndustriesOperationJson ([ordered]@{path=$backup;generation=$generation}) $journal
    return [pscustomobject]@{journal=$journal;generation=$generation;backup=$backup}
}

function Complete-ClaimsApplyJournal($Profile,$Apply){
    Write-ClaimsProfilePointer $Profile
    Remove-Item -LiteralPath $Apply.journal
}

function Invoke-ClaimsGame($Base,[string]$Name){
    $script=Join-Path $Base.scripts 'Start-GameTuneSession.ps1'
    $profilePath=New-ClaimsProfile $Name 'game'
    $arguments=@{ProfilePath=$profilePath;StateRoot=$Base.state;ConfirmApply=$true}
    $arguments+=@{MaxDurationSeconds=1;PollIntervalSeconds=1}
    return Read-ClaimsOutput (& $script @arguments)
}

function Invoke-ClaimsStop($Base,$Session){
    $script=Join-Path $Base.scripts 'Stop-GameTuneSession.ps1'
    $backup=$Session.backupManifestPath
    $output=& $script -SessionPath $Session.sessionPath -BackupPath $backup -StateRoot $Base.state -ConfirmApply
    return Read-ClaimsOutput $output
}

function Get-ClaimsOriginal([string]$Backup){
    $manifest=[IO.File]::ReadAllText($Backup)|ConvertFrom-Json
    return [string](@($manifest.snapshots)[0].originalPriorityClass)
}

function Wait-ClaimsUndoIntent([string]$Journal){
    return Wait-Until {
        (Get-ClaimsChange (Read-RooIndustriesOperationJson $Journal).data 'cpuPriority')[0].status -eq 'restoreIntent'
    } 20
}

function Get-ClaimsRecordedSession([string]$Sessions){
    $file=@(Get-ChildItem -LiteralPath $Sessions -Filter 'session.json' -Recurse -File)[0]
    if($null -eq $file){return $null}
    $json=[IO.File]::ReadAllText($file.FullName)|ConvertFrom-Json
    if($json.restorable -eq $true -and $json.backupManifestPath){return $json}
    return $null
}

function Show-ClaimsUndo([string]$Name,$Call){
    $changes=@($Call.data.changes|ForEach-Object {
        [ordered]@{name=$_.name;status=$_.status;observed=$_.observed;error=$_.error}
    })
    $shown=[ordered]@{status=$Call.status;error=$Call.error.message;journal=$Call.data.status;changes=$changes}
    Note $Name $shown
}

function Test-ClaimsUndoRestored($Call){
    $change=(Get-ClaimsChange $Call.data 'cpuPriority')[0]
    return $Call.status -eq 'completed' -and $Call.data.status -eq 'restored' -and $change.status -eq 'restored'
}

function New-ClaimsLockRepo {
    $repo=New-ClaimsRepo
    $scripts=New-ClaimsScriptFixture $repo $true
    $base=[pscustomobject]@{repo=$repo;state=(Join-Path $repo 'backend\state');scripts=$scripts}
    [IO.Directory]::CreateDirectory((Join-Path $base.state 'game-tune-sessions'))|Out-Null
    return $base
}

function New-ClaimsLockProbe($Base,[string]$Name,[string]$Cpu,
    [string]$Rules=$script:policyRoot,[string]$Data=$script:policyParent){
    $probe=Start-Probe (Copy-Probe $Name)
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority=$Cpu} $Rules $Data
    $set=$applied.status -eq 'applied' -and (Read-Field $probe 'cpuPriority') -eq $Cpu
    Assert $set ('Apply once set the CPU priority to '+$Cpu)
    $request=@{journalPath=$applied.journal;repoRoot=$Base.repo;policyRoot=$Rules}
    return [pscustomobject]@{probe=$probe;journal=$applied.journal;request=$request}
}

function Start-ClaimsUndoAtIntent($Probe){
    $call=Invoke-HostAtGate 'process-restore' $Probe.request 'ROO_INDUSTRIES_TEST_RESTORE_INTENT_GATE'
    $paused=Wait-ClaimsUndoIntent $Probe.journal
    Assert ($null -ne $paused) 'Undo holds the app''s lock and stopped just before its write'
    return $call
}

function Start-ClaimsUndoWaiting($Probe,[string]$Holder){
    Assert ($null -ne (Wait-InstanceBusy $Probe.probe 90)) ($Holder+' holds the app''s lock on the probe')
    $waiting=Join-Path $script:scenarioRoot ('undo-waiting-'+$Probe.probe.Id)
    $call=Invoke-HostLater 'process-restore' $Probe.request @{ROO_INDUSTRIES_TEST_INSTANCE_WAIT_MARKER=$waiting}
    $arrived=Wait-Until {Test-Path -LiteralPath $waiting} 30 20
    Assert ($null -ne $arrived) ('Undo arrives while '+$Holder+' holds the lock and waits')
    return $call
}

function Test-ScenarioClaimsApplyOnceUndoThenGame {
    $base=New-ClaimsLockRepo
    $target=New-ClaimsLockProbe $base 'ClaimsUndoThenGame.exe' 'BelowNormal'
    $undo=Core 'process-restore' $target.request
    $restored=$undo.status -eq 'restored' -and (Read-Field $target.probe 'cpuPriority') -eq 'Normal'
    Assert $restored 'Undo finishes before Game priority starts'
    $session=Invoke-ClaimsGame $base 'ClaimsUndoThenGame.exe'
    $saved=$session.restorable -eq $true -and (Get-ClaimsOriginal $session.backupManifestPath) -eq 'Normal'
    $raised=$saved -and (Read-Field $target.probe 'cpuPriority') -eq 'AboveNormal'
    Assert $raised 'Game priority then saves the original and raises the CPU priority'
    $stopped=Invoke-ClaimsStop $base $session
    $left=$stopped.restorable -eq $false -and (Read-Field $target.probe 'cpuPriority') -eq 'Normal'
    Assert $left 'Game priority Stop then leaves the original in place'
}

function Test-ScenarioClaimsApplyOnceUndoOwnRace {
    $name='ClaimsUndoGameRace.exe'
    $base=New-ClaimsLockRepo
    $target=New-ClaimsLockProbe $base $name 'BelowNormal'
    $sessions=Join-Path $base.state 'game-tune-sessions'
    $call=Start-ClaimsUndoAtIntent $target
    $pause=Join-Path $sessions 'test-pause-ms.txt'
    [IO.File]::WriteAllText($pause,'15000')
    $waiting=Join-Path $script:scenarioRoot 'game-waiting'
    $game=Start-ClaimsGame $base $name $waiting
    $met=Wait-Until {(Test-Path -LiteralPath $waiting) -or $null -ne (Get-ClaimsRecordedSession $sessions)} 90 20
    $recorded=$null -ne (Get-ClaimsRecordedSession $sessions)
    Note 'gameMetUndo' ([ordered]@{seconds=$met;waited=(Test-Path -LiteralPath $waiting);recorded=$recorded})
    Assert ($null -ne $met) 'Game priority reached the probe while Undo was mid-restore'
    $undo=Read-HostAfterGate $call
    Remove-Item -LiteralPath $pause
    $session=Wait-ClaimsChild $game 120
    $original=Get-ClaimsOriginal $session.backupManifestPath
    Show-ClaimsUndo 'undo' $undo
    Note 'game' ([ordered]@{status=$session.status;original=$original;cpu=(Read-Field $target.probe 'cpuPriority')})
    Assert (Test-ClaimsUndoRestored $undo) 'Undo finishes and puts the original back'
    $raised=$session.restorable -eq $true -and (Read-Field $target.probe 'cpuPriority') -eq 'AboveNormal'
    $message='Game priority waited for Undo, then saved the original Undo put back and raised the CPU priority'
    Assert ($raised -and $original -eq 'Normal') $message
    $stopped=Invoke-ClaimsStop $base $session
    $left=$stopped.restorable -eq $false -and (Read-Field $target.probe 'cpuPriority') -eq 'Normal'
    Assert $left 'Game priority Stop leaves the original, not the Apply once value'
}

function Test-ScenarioClaimsLockOrderGameFirst {
    $base=New-ClaimsLockRepo
    $target=New-ClaimsLockProbe $base 'ClaimsLockGameFirst.exe' 'BelowNormal'
    $hold=Join-Path $script:scenarioRoot 'game-hold'
    $game=Start-ClaimsGame $base 'ClaimsLockGameFirst.exe' '' $hold
    $call=Start-ClaimsUndoWaiting $target 'Game priority'
    [IO.File]::WriteAllText($hold,'open')
    $session=Wait-ClaimsChild $game 120
    $undo=Read-HostLater $call
    Show-ClaimsUndo 'undo' $undo
    $original=Get-ClaimsOriginal $session.backupManifestPath
    $saved=$session.restorable -eq $true -and $original -eq 'BelowNormal'
    Assert $saved 'Game priority finishes first and saves the value it found'
    $restored=(Test-ClaimsUndoRestored $undo) -and (Read-Field $target.probe 'cpuPriority') -eq 'Normal'
    Assert $restored 'Undo then finishes and puts the original back'
    $stopped=Invoke-ClaimsStop $base $session
    $left=$stopped.restorable -eq $false -and (Read-Field $target.probe 'cpuPriority') -eq 'Normal'
    Assert $left 'Game priority Stop leaves the original in place'
}

function Test-ScenarioClaimsLockOrderBackground {
    Initialize-ClaimsRedirect
    $base=New-ClaimsLockRepo
    foreach($undoFirst in $true,$false){
        $name=if($undoFirst){'ClaimsLockUndoBg.exe'}else{'ClaimsLockBgUndo.exe'}
        $target=New-ClaimsLockProbe $base $name 'AboveNormal' $script:claimsRules $script:claimsData
        $apply=New-ClaimsApplyJournal
        if($undoFirst){
            $call=Start-ClaimsUndoAtIntent $target
            $waiting=Join-Path $script:scenarioRoot ($name+'-waiting')
            $background=Start-ClaimsBackground $base $name $waiting '' $apply
            $arrived=Wait-Until {Test-Path -LiteralPath $waiting} 90 20
            Assert ($null -ne $arrived) 'Background priorities arrives while Undo holds the lock and waits'
            $undo=Read-HostAfterGate $call
        } else {
            $hold=Join-Path $script:scenarioRoot ($name+'-hold')
            $background=Start-ClaimsBackground $base $name '' $hold $apply
            $call=Start-ClaimsUndoWaiting $target 'Background priorities'
            [IO.File]::WriteAllText($hold,'open')
            $undo=Read-HostLater $call
        }
        $afterUndo=Read-Field $target.probe 'cpuPriority'
        $profile=Wait-ClaimsChild $background 120
        Complete-ClaimsApplyJournal $profile $apply
        $original=Get-ClaimsOriginal ([string]$profile.backup.location)
        $cpu=Read-Field $target.probe 'cpuPriority'
        $restore=@{BackupPath=[string]$profile.backup.location;ConfirmApply=$true}
        $restored=Invoke-ClaimsFeature 'Restore-ProcessProfileBackup.ps1' $restore
        $final=Read-Field $target.probe 'cpuPriority'
        $controls=@($restored.result.changedItems|ForEach-Object {$_.restoredControls})
        $put=@($controls|Where-Object {$_.control -eq 'priorityClass'}).Count
        $left=@($restored.result.leftAsSetItems|Where-Object {$_.control -eq 'priorityClass'}).Count
        Show-ClaimsUndo ($name+' undo') $undo
        $shown=[ordered]@{status=$profile.status;original=$original;afterUndo=$afterUndo;cpu=$cpu}
        Note ($name+' background') $shown
        Note ($name+' restore') ([ordered]@{status=$restored.status;changed=$put;leftAsSet=$left;cpu=$final})
        Assert (Test-ClaimsUndoRestored $undo) 'Undo puts the original back instead of calling it another program''s'
        if($undoFirst){
            $kept=$original -eq 'Normal' -and $cpu -eq 'BelowNormal'
            Assert $kept 'Undo finishes first; Background priorities then saves the original'
            $back=$restored.status -eq 'success' -and $put -eq 1 -and $final -eq 'Normal'
            Assert $back 'Background priorities Restore then puts the original back'
        } else {
            $kept=$original -eq 'AboveNormal' -and $afterUndo -eq 'Normal'
            Assert $kept 'Background priorities finishes first; Undo sees its claim and leaves the original'
            $back=$restored.status -eq 'success' -and $put -eq 0 -and $left -eq 1 -and $final -eq 'Normal'
            Assert $back 'Background priorities Restore keeps the original Undo put back'
        }
    }
}

function New-ClaimsLimitsSession($Base,$Probe,[string]$Name,[string]$Original,[string]$Proposed){
    $id='process-governor-claims-'+$Probe.Id
    $directory=Join-Path $Base.state ('process-governor-sessions\'+$id)
    [IO.Directory]::CreateDirectory($directory)|Out-Null
    $backup=Join-Path $directory 'backup.json'
    $change=[ordered]@{control='priorityClass';currentValue=$Original;proposedValue=$Proposed;outcome='applied'}
    $started=$Probe.StartTime.ToUniversalTime().ToString('o')
    $snapshot=[ordered]@{
        processId=$Probe.Id;processName=$Name;executablePath=$Probe.Path;originalPriorityClass=$Original
        proposedPriorityClass=$Proposed;controlChanges=@($change);processStartTimeUtc=$started
        capturedAtUtc=[DateTime]::UtcNow.ToString('o');sessionId=$id
    }
    Set-Field $Probe 'cpuPriority' $Proposed
    $manifest=[ordered]@{
        actionId='performance.governor.startSession';dryRun=$false;sessionId=$id
        profileId='claims-limits';snapshots=@($snapshot)
    }
    ($manifest|ConvertTo-Json -Depth 12)|Set-Content -LiteralPath $backup -Encoding UTF8
    $state=[ordered]@{
        sessionId=$id;profileId='claims-limits';backupManifestPath=$backup;status='completed'
        sessionStatus='completed';restorable=$true;activeRestraints=@();restoredItems=@()
        changedItems=@();skippedItems=@();completedAtUtc=[DateTime]::UtcNow.ToString('o')
    }
    $session=Join-Path $directory 'session.json'
    ($state|ConvertTo-Json -Depth 12)|Set-Content -LiteralPath $session -Encoding UTF8
    return $backup
}

function Start-ClaimsLimitsStop($Base,[string]$Backup,[string]$Waiting='',[string]$Hold=''){
    $arguments='-BackupPath $backupPath -StateRoot $stateRoot -ConfirmApply'
    $values=@{backupPath=$Backup;stateRoot=$Base.state}
    return Start-ClaimsHooked $Base.scripts 'Stop-ProcessGovernorSession.ps1' $arguments $values $Waiting $Hold
}

function Test-ScenarioClaimsLockOrderLimitsStop {
    $base=New-ClaimsLockRepo
    foreach($undoFirst in $true,$false){
        $name=if($undoFirst){'ClaimsLockUndoLimits.exe'}else{'ClaimsLockLimitsUndo.exe'}
        $target=New-ClaimsLockProbe $base $name 'BelowNormal'
        $backup=New-ClaimsLimitsSession $base $target.probe $name 'BelowNormal' 'Idle'
        if($undoFirst){
            $call=Start-ClaimsUndoAtIntent $target
            $waiting=Join-Path $script:scenarioRoot ($name+'-waiting')
            $stop=Start-ClaimsLimitsStop $base $backup $waiting
            $arrived=Wait-Until {Test-Path -LiteralPath $waiting} 90 20
            Assert ($null -ne $arrived) 'Background limits Stop arrives while Undo holds the lock and waits'
            $undo=Read-HostAfterGate $call
        } else {
            $hold=Join-Path $script:scenarioRoot ($name+'-hold')
            $stop=Start-ClaimsLimitsStop $base $backup '' $hold
            $call=Start-ClaimsUndoWaiting $target 'Background limits Stop'
            [IO.File]::WriteAllText($hold,'open')
            $undo=Read-HostLater $call
        }
        $stopped=Wait-ClaimsChild $stop 120
        $cpu=Read-Field $target.probe 'cpuPriority'
        $put=@($stopped.restoredItems).Count
        Show-ClaimsUndo ($name+' undo') $undo
        $reasons=@($stopped.skippedItems|ForEach-Object {$_.reason})
        Note ($name+' stop') ([ordered]@{status=$stopped.status;restored=$put;skipped=$reasons;cpu=$cpu})
        $restored=(Test-ClaimsUndoRestored $undo) -and $cpu -eq 'Normal'
        Assert $restored 'Both finish one after the other and the original is in place'
        $expected=if($undoFirst){0}else{1}
        $crashed=@($stopped.errors|Where-Object {$_.code -eq 'PROCESS_GOVERNOR_RESTORE_FAILED'})
        $clean=$put -eq $expected -and $crashed.Count -eq 0
        Assert $clean 'Background limits Stop writes only when it held the lock first'
    }
}

function Test-ScenarioClaimsLockOrderTwoApplies {
    $base=New-ClaimsLockRepo
    $name='ClaimsLockPair.exe'
    $path=Copy-Probe $name
    $probes=@(@((Start-Probe $path),(Start-Probe $path))|Sort-Object Id)
    $high=[Threading.Mutex]::new($false,(Get-InstanceLockName $probes[1]))
    try {
        $hold=Join-Path $script:scenarioRoot 'pair-hold'
        $first=Start-ClaimsBackground $base $name '' $hold
        $low=Wait-InstanceBusy $probes[0] 90
        $highFree=Test-MutexFree $high
        Assert ($null -ne $low -and $highFree) 'The first Background priorities run locks the lower process id first'
        $waiting=Join-Path $script:scenarioRoot 'pair-waiting'
        $second=Start-ClaimsBackground $base $name $waiting
        $arrived=Wait-Until {Test-Path -LiteralPath $waiting} 30 20
        $highFree=Test-MutexFree $high
        [IO.File]::WriteAllText($hold,'open')
        Assert ($null -ne $arrived -and $highFree) 'The second run waits on the lower process id and holds nothing else'
    } finally {
        $high.Dispose()
    }
    $one=Wait-ClaimsChild $first 120
    $two=Wait-ClaimsChild $second 120
    $skipped=@($one.result.skippedItems)+@($two.result.skippedItems)
    $busy=@($skipped|Where-Object {[string]$_.reason -like 'Another operation*'})
    $cpu=@($probes|ForEach-Object {Read-Field $_ 'cpuPriority'})
    Note 'pair' ([ordered]@{first=$one.status;second=$two.status;busy=$busy.Count;cpu=$cpu})
    $lowered=@($cpu|Where-Object {$_ -ne 'BelowNormal'}).Count -eq 0
    $done=@($one.result.changedItems).Count -eq 2 -and $busy.Count -eq 0 -and $lowered
    Assert $done 'Both runs finish without refusing a process and both apps end up changed'
    $restore=@{BackupPath=[string]$one.backup.location;ConfirmApply=$true}
    Invoke-ClaimsFeature 'Restore-ProcessProfileBackup.ps1' $restore|Out-Null
}

function Test-ScenarioClaimsUndoGateDeadline {
    $base=New-ClaimsLockRepo
    $probe=Start-Probe (Copy-Probe 'ClaimsUndoDeadline.exe')
    $memory=Read-Field $probe 'memoryPriority'
    $applied=Invoke-ClaimsApplyOnce $probe @{cpuPriority='BelowNormal';memoryPriority=3}
    $set=(Read-Field $probe 'cpuPriority') -eq 'BelowNormal' -and (Read-Field $probe 'memoryPriority') -eq 3
    Assert ($applied.status -eq 'applied' -and $set) 'Apply once changed two settings'
    $request=@{journalPath=$applied.journal;repoRoot=$base.repo;policyRoot=$script:policyRoot}
    $call=Invoke-HostAtGate 'process-restore' $request 'ROO_INDUSTRIES_TEST_RESTORE_INTENT_GATE'
    $ended=Wait-Until {$call.process.HasExited} 75 100
    $undo=Read-HostAfterGate $call
    $named=@($undo.data.changes|Where-Object {[string]$_.error -like ('*'+$call.gate+'*did not open within 60 s.')})
    $cpu=Read-Field $probe 'cpuPriority'
    $kept=$cpu -eq 'BelowNormal' -and (Read-Field $probe 'memoryPriority') -eq 3
    Show-ClaimsUndo 'undo' $undo
    Note 'deadline' ([ordered]@{seconds=$ended;cpu=$cpu;memory=(Read-Field $probe 'memoryPriority')})
    Assert ($null -ne $ended) 'One Undo call ends at its one gate deadline instead of waiting again'
    $failed=$undo.data.status -eq 'needsReconciliation' -and $named.Count -eq 2
    Assert $failed 'Undo ends with the error naming the gate on both settings it did not write'
    Assert $kept 'No setting is written after the deadline, even after the gate opens'
    $again=Core 'process-restore' $request
    $back=(Read-Field $probe 'cpuPriority') -eq 'Normal' -and (Read-Field $probe 'memoryPriority') -eq $memory
    Assert ($again.status -eq 'restored' -and $back) 'A later Undo with the gate open puts both settings back'
}

function Test-ScenarioClaimsLockOrderStop {
    $base=New-ClaimsLockRepo
    foreach($undoFirst in $true,$false){
        $name=if($undoFirst){'ClaimsLockUndoStop.exe'}else{'ClaimsLockStopUndo.exe'}
        $target=New-ClaimsLockProbe $base $name 'BelowNormal'
        $session=Invoke-ClaimsGame $base $name
        $raised=$session.restorable -eq $true -and (Read-Field $target.probe 'cpuPriority') -eq 'AboveNormal'
        Assert $raised 'Game priority raised the CPU priority'
        if($undoFirst){
            $call=Start-ClaimsUndoAtIntent $target
            $waiting=Join-Path $script:scenarioRoot ($name+'-waiting')
            $stop=Start-ClaimsStop $base $session $waiting
            $arrived=Wait-Until {Test-Path -LiteralPath $waiting} 90 20
            Assert ($null -ne $arrived) 'Stop arrives while Undo holds the lock and waits'
            $undo=Read-HostAfterGate $call
        } else {
            $hold=Join-Path $script:scenarioRoot ($name+'-hold')
            $stop=Start-ClaimsStop $base $session '' $hold
            $call=Start-ClaimsUndoWaiting $target 'Stop'
            [IO.File]::WriteAllText($hold,'open')
            $undo=Read-HostLater $call
        }
        $stopped=Wait-ClaimsChild $stop 120
        $cpu=Read-Field $target.probe 'cpuPriority'
        Show-ClaimsUndo ($name+' undo') $undo
        $errors=@($stopped.errors|ForEach-Object {$_.message})
        Note ($name+' stop') ([ordered]@{status=$stopped.status;restorable=$stopped.restorable;errors=$errors;cpu=$cpu})
        $kept=(Test-ClaimsUndoRestored $undo) -and $stopped.restorable -eq $false -and $cpu -eq 'Normal'
        Assert $kept 'Both finish one after the other and the original is in place'
    }
}

function Test-ScenarioClaimsLockReplacedInstance {
    $base=New-ClaimsLockRepo
    $name='ClaimsLockEnded.exe'
    $path=Copy-Probe $name
    $marker='claims-lock-ended-marker'
    $probe=Start-Probe $path ('3600 '+$marker)
    $hold=Join-Path $script:scenarioRoot 'ended-hold'
    $arguments='-ProfilePath $profilePath -StateRoot $stateRoot -MaxDurationSeconds 2 -PollIntervalSeconds 1'
    $arguments+=' -ConfirmApply -IncludeCommandLine'
    $values=@{profilePath=(New-ClaimsPolicyProfile $name $path $marker);stateRoot=$base.state}
    $session=Start-ClaimsHooked $base.scripts 'Start-ProcessPolicySession.ps1' $arguments $values '' $hold
    Assert ($null -ne (Wait-InstanceBusy $probe 60)) 'The policy session holds the app''s lock on the probe'
    $probe.Kill()
    $probe.WaitForExit()
    [IO.File]::WriteAllText($hold,'open')
    $result=Wait-ClaimsChild $session 120
    $reasons=@($result.skippedItems|ForEach-Object {[string]$_.reason})
    $changed=@($result.changedItems).Count
    Note 'endedDuringWait' ([ordered]@{restorable=$result.restorable;changed=$changed;reasons=$reasons})
    $skipped=$reasons -contains 'This process has ended.' -and $result.restorable -ne $true -and $changed -eq 0
    Assert $skipped 'A process that ends during the policy session''s lock wait is skipped and no original is saved'

    $first=Start-Probe $path
    $created=$first.StartTime.ToUniversalTime().ToFileTimeUtc()
    $first.Kill()
    $first.WaitForExit()
    $second=Start-Probe $path
    $waiting=Join-Path $script:scenarioRoot 'replaced-waiting'
    $body='$scriptsRoot=$hookScripts;$env:ROO_INDUSTRIES_TEST_INSTANCE_WAIT_MARKER=$waitMarker;'
    $body+='. (Join-Path $scriptsRoot ''ProcessProfile.Common.ps1'');$wait=[Diagnostics.Stopwatch]::new();'
    $body+='$lock=Enter-RooIndustriesProcessInstanceLock $processId $wait $created;'
    $body+='Exit-RooIndustriesProcessInstanceLock $lock;$found=@{outcome=$lock.outcome;reason=$lock.reason};'
    $body+='[IO.File]::WriteAllText($resultPath,($found|ConvertTo-Json))'
    $mutex=[Threading.Mutex]::new($false,(Get-InstanceLockName $second $created))
    $owned=$false
    try {
        $owned=$mutex.WaitOne(10000)
        Assert $owned 'The test holds the lock of the instance that was verified'
        $child=Start-ClaimsChild $body @{hookScripts=$base.scripts;waitMarker=$waiting;processId=$second.Id;created=$created}
        Assert ($null -ne (Wait-Until {Test-Path -LiteralPath $waiting} 60 5)) 'The lock entry waits for that lock'
        $mutex.ReleaseMutex()
        $owned=$false
        $found=Wait-ClaimsChild $child
    } finally {
        if($owned){$mutex.ReleaseMutex()}
        $mutex.Dispose()
    }
    Note 'replacedDuringWait' ([ordered]@{outcome=$found.outcome;reason=$found.reason})
    $replaced=$found.outcome -eq 'replaced' -and $found.reason -eq 'This process id now belongs to a different process.'
    Assert $replaced 'A process id that belongs to another instance after the wait is released and skipped'
}
