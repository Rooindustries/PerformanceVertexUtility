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

function Start-ClaimsBackground($Base,[string]$Name,[string]$Waiting='',[string]$Hold=''){
    $values=@{profilePath=(New-ClaimsProfile $Name 'background');stateRoot=$Base.state}
    $arguments='-ProfilePath $profilePath -StateRoot $stateRoot -ConfirmApply'
    return Start-ClaimsHooked $Base.scripts 'Apply-ProcessProfile.ps1' $arguments $values $Waiting $Hold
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
        if($undoFirst){
            $call=Start-ClaimsUndoAtIntent $target
            $waiting=Join-Path $script:scenarioRoot ($name+'-waiting')
            $background=Start-ClaimsBackground $base $name $waiting
            $arrived=Wait-Until {Test-Path -LiteralPath $waiting} 90 20
            Assert ($null -ne $arrived) 'Background priorities arrives while Undo holds the lock and waits'
            $undo=Read-HostAfterGate $call
        } else {
            $hold=Join-Path $script:scenarioRoot ($name+'-hold')
            $background=Start-ClaimsBackground $base $name '' $hold
            $call=Start-ClaimsUndoWaiting $target 'Background priorities'
            [IO.File]::WriteAllText($hold,'open')
            $undo=Read-HostLater $call
        }
        $profile=Wait-ClaimsChild $background 120
        $original=Get-ClaimsOriginal ([string]$profile.backup.location)
        $cpu=Read-Field $target.probe 'cpuPriority'
        Show-ClaimsUndo ($name+' undo') $undo
        Note ($name+' background') ([ordered]@{status=$profile.status;original=$original;cpu=$cpu})
        $change=(Get-ClaimsChange $undo.data 'cpuPriority')[0]
        if($undoFirst){
            $kept=(Test-ClaimsUndoRestored $undo) -and $original -eq 'Normal' -and $cpu -eq 'BelowNormal'
            Assert $kept 'Undo finishes first; Background priorities then saves the original'
        } else {
            $seen=$undo.status -eq 'completed' -and [string]$change.observed -eq 'BelowNormal'
            $kept=$seen -and $original -eq 'AboveNormal' -and $cpu -eq 'BelowNormal'
            Assert $kept 'Background priorities finishes first; Undo never wrote in between'
        }
        Write-ClaimsProfilePointer $profile
        $restore=@{BackupPath=[string]$profile.backup.location;ConfirmApply=$true}
        Invoke-ClaimsFeature 'Restore-ProcessProfileBackup.ps1' $restore|Out-Null
    }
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
