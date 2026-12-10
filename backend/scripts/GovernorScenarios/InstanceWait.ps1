function Get-InstanceLockName([Diagnostics.Process]$Process,[long]$Created=0){
    if($Created -le 0){$Created=$Process.StartTime.ToFileTimeUtc()}
    return 'Local\RooProcessControls-'+$Process.Id+'-'+$Created
}

function Test-MutexFree([Threading.Mutex]$Mutex){
    $free=$false
    try {$free=$Mutex.WaitOne(0)} catch [Threading.AbandonedMutexException] {$free=$true}
    if($free){$Mutex.ReleaseMutex()}
    return $free
}

function Wait-InstanceBusy([Diagnostics.Process]$Process,[double]$Seconds=10){
    $mutex=[Threading.Mutex]::new($false,(Get-InstanceLockName $Process))
    try {return Wait-Until {-not (Test-MutexFree $mutex)} $Seconds 5}
    finally {$mutex.Dispose()}
}

function Start-PausedGovernor([int]$Milliseconds){
    $request=Join-Path $script:policyRoot 'worker-request.json'
    Write-RooIndustriesOperationJson @{schemaVersion=1;repoRoot=$repoRoot;policyRoot=$script:policyRoot;confirm=$true} $request
    $env:ROO_INDUSTRIES_TEST_APPLY_PAUSE_MS=[string]$Milliseconds
    try {$null=Start-ManualWorker} finally {Remove-Item Env:\ROO_INDUSTRIES_TEST_APPLY_PAUSE_MS}
    if($null -eq (Wait-Until {(Core 'policy-status').hostRunning -eq $true} 20)){throw 'The paused governor did not start.'}
}

function New-InstancePreview([Diagnostics.Process]$Process,[hashtable]$Controls){
    $directory=Join-Path $script:policyParent ('operations\process-'+[Guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($directory)|Out-Null
    $preview=Join-Path $directory 'preview.json'
    Core 'process-preview' @{processId=$Process.Id;controls=$Controls;outputPath=$preview}|Out-Null
    $hash=(Get-FileHash -LiteralPath $preview -Algorithm SHA256).Hash
    return @{previewPath=$preview;reviewHash=$hash;journalPath=(Join-Path $directory 'journal.json')}
}

function Invoke-Caught([scriptblock]$Action){
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $result=$null;$failure=$null
    try {$result=& $Action} catch {$failure=$_.Exception.Message}
    return [pscustomobject]@{result=$result;error=$failure;seconds=[Math]::Round($clock.Elapsed.TotalSeconds,2)}
}

function Test-ScenarioApplyOnceWaitsForGovernor {
    $path=Copy-Probe
    $first=Start-Probe $path
    $memory=Read-Field $first 'memoryPriority'
    $once=New-InstancePreview $first @{memoryPriority=3}
    $applied=Core 'process-apply' $once
    Assert ($applied.status -eq 'applied' -and (Read-Field $first 'memoryPriority') -eq 3) 'Apply once lowered the memory priority before any rule existed'
    Save-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Slow first apply')|Out-Null
    Start-PausedGovernor 1500
    Assert ($null -ne (Wait-InstanceBusy $first)) 'The governor holds the app lock during its first apply to the running app'
    $undo=Invoke-Caught {Core 'process-restore' @{journalPath=$once.journalPath}}
    Note 'undoDuringFirstApply' ([ordered]@{status=$undo.result.status;error=$undo.error;seconds=$undo.seconds})
    Assert ($undo.result.status -eq 'restored' -and (Read-Field $first 'memoryPriority') -eq $memory) 'Undo of Apply once pressed during the governor''s first apply waits and puts the memory priority back'
    Assert ($null -ne (Wait-Field $first 'cpuPriority' 'AboveNormal')) 'The governor still applies its rule'

    $second=Start-Probe $path -NoWait
    $review=New-InstancePreview $second @{memoryPriority=3}
    Assert ($null -ne (Wait-InstanceBusy $second)) 'The governor holds the app lock during its first apply to a new app'
    $click=Invoke-Caught {Core 'process-apply' $review}
    Note 'applyOnceDuringFirstApply' ([ordered]@{status=$click.result.status;error=$click.error;seconds=$click.seconds})
    Assert ($click.result.status -eq 'applied' -and (Read-Field $second 'memoryPriority') -eq 3) 'Apply once pressed during the governor''s first apply to a new app waits and applies'
    Assert ($null -ne (Wait-Field $second 'cpuPriority' 'AboveNormal')) 'The governor still applies its rule to the new app'

    $mutex=[Threading.Mutex]::new($false,(Get-InstanceLockName $second))
    $owned=$false
    try {
        $owned=$mutex.WaitOne(10000)
        Assert $owned 'The test holds the app lock'
        $held=New-InstancePreview $second @{memoryPriority=4}
        $long=Invoke-Caught {Core 'process-apply' $held}
        Note 'applyOnceWhileHeldLonger' ([ordered]@{error=$long.error;seconds=$long.seconds})
        Assert ($long.error -eq 'Another operation controls this process instance.' -and $long.seconds -ge 3) 'A lock held past the wait still refuses with the same message'
        Assert ((Read-Field $second 'memoryPriority') -eq 3) 'The refused Apply once changed nothing'
        $stale=New-InstancePreview $second @{memoryPriority=2}
        $call=Invoke-HostLater 'process-apply' $stale
        $locked=Wait-Until {Test-Path -LiteralPath ($stale.journalPath+'.lock')} 20 5
        $clock=[Diagnostics.Stopwatch]::StartNew()
        while($clock.ElapsedMilliseconds -lt 300){[Threading.Thread]::Sleep(5)}
        $waiting=$null -ne $locked -and -not $call.process.HasExited
        Assert $waiting 'The stale Apply once is waiting on the held app lock'
        Set-Field $second 'memoryPriority' 1
        $mutex.ReleaseMutex();$owned=$false
        $late=Read-HostLater $call
        Note 'staleAfterWait' ([ordered]@{reachedLock=$locked;waiting=$waiting;status=$late.status;error=$late.error.message})
        $refused=$late.error.message -eq 'The memoryPriority value changed after preview.'
        Assert ($waiting -and $refused -and (Read-Field $second 'memoryPriority') -eq 1) 'A value changed while Apply once waits is refused after the wait'
    } finally {
        if($owned){$mutex.ReleaseMutex()}
        $mutex.Dispose()
    }
}

function Start-UndoWhileHeld([Diagnostics.Process]$Process,[string]$Script,[hashtable]$Arguments,[int]$HoldMilliseconds=500){
    $mutex=[Threading.Mutex]::new($false,(Get-InstanceLockName $Process))
    $gate=[Threading.Mutex]::new($false,'Global\RooIndustriesGovernorGate-'+(Get-RooIndustriesOperationOwner).userSid)
    $owned=$false
    try {
        $owned=$mutex.WaitOne(10000)
        if(-not $owned){throw 'The test could not take the app lock.'}
        $body='$splat=@{};foreach($property in (ConvertFrom-Json $argumentsJson).PSObject.Properties){$splat[$property.Name]=if($property.Value -is [bool]){[switch]$property.Value}else{$property.Value}};$output=@(& (Join-Path $scriptsRoot $scriptName) @splat) -join "`n";[IO.File]::WriteAllText($resultPath,$output)'
        $child=Start-ClaimsChild $body @{scriptName=$Script;argumentsJson=($Arguments|ConvertTo-Json -Compress)}
        $clock=[Diagnostics.Stopwatch]::StartNew();$entered=$null;$enteredAt=$null
        while($null -eq $entered -or $clock.Elapsed.TotalMilliseconds-$entered -lt $HoldMilliseconds){
            if($null -eq $entered -and -not (Test-MutexFree $gate)){$entered=$clock.Elapsed.TotalMilliseconds;$enteredAt=[DateTime]::Now}
            if($null -eq $entered -and ($child.process.HasExited -or $clock.Elapsed.TotalSeconds -gt 60)){Wait-ClaimsChild $child 5|Out-Null;throw ('The undo finished without reaching the app lock: '+$child.job.Output+$child.job.Error)}
            [Threading.Thread]::Sleep(5)
        }
        $mutex.ReleaseMutex();$owned=$false
        $result=Wait-ClaimsChild $child
        $seconds=[Math]::Round(($child.process.ExitTime-$enteredAt).TotalSeconds,2)
        return [pscustomobject]@{result=$result;seconds=$seconds}
    } finally {
        if($owned){$mutex.ReleaseMutex()}
        $mutex.Dispose();$gate.Dispose()
    }
}

function Test-ScenarioUndoWaitsForInstanceLock {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $name='WaitUndoProfile.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $profile=Invoke-ClaimsFeature 'Apply-ProcessProfile.ps1' @{ProfilePath=(New-ClaimsProfile $name 'background');StateRoot=$state;ConfirmApply=$true}
    Write-ClaimsProfilePointer $profile
    Assert ((Read-Field $probe 'cpuPriority') -eq 'BelowNormal') 'Background priorities lowered the CPU priority'
    $undo=(Start-UndoWhileHeld $probe 'Restore-ProcessProfileBackup.ps1' @{BackupPath=[string]$profile.backup.location;ConfirmApply=$true}).result
    Note 'profileUndoWhileHeld' ([ordered]@{status=$undo.status;skipped=@($undo.skippedItems|ForEach-Object {$_.reason})})
    Assert ((Read-Field $probe 'cpuPriority') -eq 'Normal') 'Background priorities Undo pressed while another operation briefly holds the app waits and restores'

    $name='WaitUndoGame.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $session=Invoke-ClaimsFeature 'Start-GameTuneSession.ps1' @{ProfilePath=(New-ClaimsProfile $name 'game');StateRoot=$state;MaxDurationSeconds=1;PollIntervalSeconds=1;ConfirmApply=$true}
    Assert ($session.restorable -eq $true -and (Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'Game priority raised the CPU priority'
    $stopped=(Start-UndoWhileHeld $probe 'Stop-GameTuneSession.ps1' @{SessionPath=$session.sessionPath;BackupPath=$session.backupManifestPath;StateRoot=$state;ConfirmApply=$true}).result
    Note 'gameUndoWhileHeld' ([ordered]@{restorable=$stopped.restorable;skipped=@($stopped.skippedItems|ForEach-Object {$_.reason})})
    Assert ($stopped.restorable -eq $false -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'Game priority Stop pressed while another operation briefly holds the app waits and restores'
}

function Test-ScenarioGameSessionWaitsForLauncherLock {
    $context=New-GameContext 'game' '{"memoryPriority":2}'
    $session=New-GameSession $context
    $mutex=[Threading.Mutex]::new($false,(Get-InstanceLockName $context.launcher))
    $owned=$false
    try {
        $owned=$mutex.WaitOne(10000)
        Assert $owned 'The test holds the launcher lock'
        $start=Start-GameSession $session -Later
        $state=Join-Path $session.root 'session.json'
        $reached=Wait-Until {[string](Read-RooIndustriesOperationJson $state).data.launcherJournal} 60 5
        Assert ($null -ne $reached) 'The session reached its launcher change while the lock was held'
        $clock=[Diagnostics.Stopwatch]::StartNew()
        while($clock.ElapsedMilliseconds -lt 500){[Threading.Thread]::Sleep(5)}
        $mutex.ReleaseMutex();$owned=$false
        $start.WaitForExit(90000)|Out-Null
    } finally {
        if($owned){$mutex.ReleaseMutex()}
        $mutex.Dispose()
    }
    $started=(Read-RooIndustriesOperationJson $state).data
    Note 'sessionStartWhileHeld' ([ordered]@{status=$started.status;errors=$started.errors;log=[IO.File]::ReadAllText($session.root+'.start.log')})
    Assert ($started.status -eq 'armed' -and (Read-Field $context.launcher 'memoryPriority') -eq 2) 'A game session started while another operation briefly holds the launcher waits and applies its launcher setting'
}

function Test-ScenarioGameSessionStopWaitsForGovernor {
    $context=New-GameContext 'game' '{"memoryPriority":2}'
    $memory=Read-Field $context.launcher 'memoryPriority'
    $session=New-GameSession $context
    Start-GameSession $session|Out-Null
    Assert ((Read-Field $context.launcher 'memoryPriority') -eq 2) 'The game session lowered the launcher memory priority'
    $launcher=Join-Path (Split-Path $context.game -Parent) 'RooIndustriesGovernorLauncher.exe'
    Save-Rule (New-Rule $launcher @{cpuPriority='AboveNormal'} 'Launcher rule')|Out-Null
    Start-PausedGovernor 2800
    Assert ($null -ne (Wait-InstanceBusy $context.launcher)) 'The governor holds the launcher lock during its first apply'
    $stop=Invoke-Caught {& (Join-Path $scriptsRoot 'Invoke-ProtectedGameSession.ps1') -Action Stop -SessionRoot $session.root -HostDirectory $hostDirectory -DotNetPath $DotNetPath -ConfirmApply}
    $state=(Read-RooIndustriesOperationJson (Join-Path $session.root 'session.json')).data
    Note 'sessionStopDuringFirstApply' ([ordered]@{error=$stop.error;seconds=$stop.seconds;status=$state.status;errors=$state.errors})
    Assert ($state.status -eq 'stopped' -and @($state.errors).Count -eq 0 -and (Read-Field $context.launcher 'memoryPriority') -eq $memory) 'A game session stopped during the governor''s first apply to its launcher waits and puts the launcher setting back'
    Assert ($null -ne (Wait-Field $context.launcher 'cpuPriority' 'AboveNormal')) 'The governor still applies its rule to the launcher'
}

function Assert-UndoWaitedOnce($Undo,[Diagnostics.Process]$Process,[string]$Label){
    $items=if($null -ne $Undo.result.result){$Undo.result.result.skippedItems}else{$Undo.result.skippedItems}
    $reasons=@($items|ForEach-Object {[string]$_.reason})
    $busy=@($reasons|ForEach-Object {[regex]::Matches($_,'Another operation controls this process instance').Count}|Measure-Object -Sum).Sum
    $kept=(Read-Field $Process 'cpuPriority') -eq 'AboveNormal' -and (Read-Field $Process 'ioPriority') -eq 2
    Note ($Label+' undo held past the wait') ([ordered]@{seconds=$Undo.seconds;busy=$busy;reasons=$reasons})
    Assert ($busy -eq 2 -and $kept) ($Label+' Undo of two settings refuses both once its single wait runs out')
    Assert ($Undo.seconds -ge 3) ($Label+' Undo of two settings waited for the lock before refusing')
}

function Test-ScenarioUndoWaitsOncePerApp {
    Initialize-ClaimsRedirect
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $name='WaitOnceProfile.exe'
    $probe=Start-Probe (Copy-Probe $name)
    Set-Field $probe 'ioPriority' 1
    $profilePath=New-ClaimsProfile $name 'game' 'Normal'
    $profile=Invoke-ClaimsFeature 'Apply-ProcessProfile.ps1' @{ProfilePath=$profilePath;StateRoot=$state;ConfirmApply=$true}
    Write-ClaimsProfilePointer $profile
    Assert ((Read-Field $probe 'cpuPriority') -eq 'AboveNormal' -and (Read-Field $probe 'ioPriority') -eq 2) 'The profile raised the CPU and I/O priority'
    $undo=Start-UndoWhileHeld $probe 'Restore-ProcessProfileBackup.ps1' @{BackupPath=[string]$profile.backup.location;ConfirmApply=$true} 4500
    Assert-UndoWaitedOnce $undo $probe 'Background priorities'

    $name='WaitOnceGame.exe'
    $probe=Start-Probe (Copy-Probe $name)
    Set-Field $probe 'ioPriority' 1
    $sessionArguments=@{ProfilePath=(New-ClaimsProfile $name 'game' 'Normal');StateRoot=$state;MaxDurationSeconds=1;PollIntervalSeconds=1;ConfirmApply=$true}
    $session=Invoke-ClaimsFeature 'Start-GameTuneSession.ps1' $sessionArguments
    Assert ((Read-Field $probe 'cpuPriority') -eq 'AboveNormal' -and (Read-Field $probe 'ioPriority') -eq 2) 'Game priority raised the CPU and I/O priority'
    $stopArguments=@{SessionPath=$session.sessionPath;BackupPath=$session.backupManifestPath;StateRoot=$state;ConfirmApply=$true}
    $stopped=Start-UndoWhileHeld $probe 'Stop-GameTuneSession.ps1' $stopArguments 4500
    Assert-UndoWaitedOnce $stopped $probe 'Game priority'
}
