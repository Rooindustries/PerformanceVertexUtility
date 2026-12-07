function Use-Rule($Rule){
    Save-Rule $Rule|Out-Null
    return Worker 'Sync'
}

function Wait-Field([Diagnostics.Process]$Process,[string]$Field,$Value,[double]$Seconds=10){
    return Wait-Until {[string](Read-Field $Process $Field) -eq [string]$Value} $Seconds
}

function Test-ScenarioPerField {
    $path=Copy-Probe 'RooIndustriesGovernorFixture.exe' 'fixture' 'RooIndustriesGovernorFixture.exe'
    $choice=Get-TopologyChoice (Start-Probe (Copy-Probe))
    $fixture=Start-Probe $path '0 2000 0 900'
    Start-Sleep -Seconds 1
    $before=Read-Controls $fixture
    $rule=New-Rule $path @{cpuPriority='AboveNormal';ioPriority=1;memoryPriority=3} 'Per-field' 'path' $choice.selection
    Use-Rule $rule|Out-Null
    $applied=Wait-Until {$c=Read-Controls $fixture;$c.cpuPriority -eq 'AboveNormal' -and $c.ioPriority -eq 1 -and $c.memoryPriority -eq 3} 10
    Note 'secondsToAllowedFields' $applied
    Assert ($null -ne $applied) 'The fields Windows allows are applied although Windows denies CPU Sets for this app'
    Start-Sleep -Seconds 4
    $now=Read-Controls $fixture
    Note 'controls' ([ordered]@{before=$before;now=$now})
    Assert ($now.cpuPriority -eq 'AboveNormal' -and $now.ioPriority -eq 1 -and $now.memoryPriority -eq 3 -and $now.cpuSets -eq $before.cpuSets) 'The allowed fields stay applied and the denied field is left as it was'
    $state=Get-GovernorState
    $issues=@($state.issues|Where-Object {$_.processId -eq $fixture.Id})
    $records=@($state.instances|Where-Object {$_.process.processId -eq $fixture.Id -and $_.status -notin @('restored','expired')})
    Note 'issues' $issues
    Note 'records' @($records|ForEach-Object {[string]$_.field+' '+$_.status})
    Assert (@($issues|Where-Object {$_.field -eq 'cpuSets' -and $_.kind -eq 'denied'}).Count -ge 1 -and @($issues|Where-Object {$_.field -ne 'cpuSets'}).Count -eq 0) 'Only CPU Sets is reported unavailable, identified by the Windows access-denied code'
    Assert (@($records|Where-Object {$_.status -eq 'active'}).Count -eq 3 -and @($records|Where-Object {$_.field -eq 'cpuSets'}).Count -eq 0) 'Each allowed field has its own active record and the denied field has none'
}

function Test-ScenarioPerFieldRetry {
    $path=Copy-Probe 'RooIndustriesGovernorFixture.exe' 'fixture' 'RooIndustriesGovernorFixture.exe'
    $choice=Get-TopologyChoice (Start-Probe (Copy-Probe))
    $fixture=Start-Probe $path '0 2000 140 1200' -NoWait
    $started=[Diagnostics.Stopwatch]::StartNew()
    Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Per-field retry' 'path' $choice.selection)|Out-Null
    Assert ($null -ne (Wait-Field $fixture 'cpuPriority' 'AboveNormal')) 'The allowed field is applied while CPU Sets are denied'
    $null=Wait-Until {$started.Elapsed.TotalSeconds -ge 142} 160 1000
    Assert ((Read-Field $fixture 'cpuSets') -eq '') 'CPU Sets are still unchanged when Windows stops denying access after 140 s'
    $applied=Wait-Until {(Read-Field $fixture 'cpuSets') -eq [string]$choice.cpu.id} 330 1000
    Note 'secondsFromStartToCpuSets' $(if($applied){[Math]::Round($started.Elapsed.TotalSeconds,1)}else{$null})
    Assert ($null -ne $applied) 'A field that kept failing for more than two minutes is retried every 5 minutes and applied once Windows allows it'
}

function Test-ScenarioReassert {
    param([string]$RestoreAction='Pause',[string]$FinalPriority='Idle',[switch]$Crash,[switch]$RetryDenied)
    if($RetryDenied){
        $path=Copy-Probe 'RooIndustriesGovernorFixture.exe' 'fixture' 'RooIndustriesGovernorFixture.exe'
        $probe=Start-Probe $path '25 1600 10 600' -NoWait
        $started=[Diagnostics.Stopwatch]::StartNew()
    } else {$path=Copy-Probe;$probe=Start-Probe $path}
    Use-Rule (New-Rule $path @{cpuPriority='AboveNormal';ioPriority=1} 'Re-assert')|Out-Null
    Assert ($null -ne (Wait-Until {$c=Read-Controls $probe;$c.cpuPriority -eq 'AboveNormal' -and $c.ioPriority -eq 1} 10)) 'The rule is applied'
    $times=@()
    for($round=1;$round -le 3;$round++){
        Set-Field $probe 'cpuPriority' 'Idle'
        $back=Wait-Field $probe 'cpuPriority' 'AboveNormal' 6
        $times+=$back
        Assert ($null -ne $back) ('Another program''s change number '+$round+' is put back')
        Start-Sleep -Milliseconds 500
    }
    Note 'secondsToPutBack' $times
    Set-Field $probe 'cpuPriority' 'Idle'
    Start-Sleep -Seconds 6
    Assert ((Read-Field $probe 'cpuPriority') -eq 'Idle') 'After three put-backs within ten minutes the governor steps back for that field'
    $cpu=@(Get-Open $probe.Id|Where-Object {$_.field -eq 'cpuPriority'})
    Note 'steppedBack' $cpu
    Assert ($cpu.Count -eq 1 -and $cpu[0].status -eq 'conflict' -and $cpu[0].errorKind -eq 'keepsChanging' -and $cpu[0].error -eq 'This app keeps changing it back, so the Governor stepped back.') 'The stepped-back field says the app keeps changing it back'
    if($FinalPriority -ne 'Idle'){Set-Field $probe 'cpuPriority' $FinalPriority}
    Set-Field $probe 'ioPriority' 0
    Assert ($null -ne (Wait-Field $probe 'ioPriority' 1 6)) 'The other field of the same app is still enforced'
    if($Crash){
        foreach($task in $script:tasks){Disable-ScheduledTask -TaskName $task|Out-Null}
        $worker=Get-WorkerProcess;$worker.Kill();$worker.WaitForExit()
    }
    if($RetryDenied){$null=Wait-Until {$started.Elapsed.TotalSeconds -ge 27} 30 250}
    Worker $RestoreAction|Out-Null
    if($RetryDenied){
        $blocked=@(Get-Open $probe.Id|Where-Object {$_.field -eq 'cpuPriority'})
        $blockedJournal=Get-Content -LiteralPath $blocked[0].journalPath -Raw|ConvertFrom-Json
        Assert ($blocked.Count -eq 1 -and $blocked[0].errorKind -eq 'denied' -and $blockedJournal.status -ne 'restored' -and @($blockedJournal.changes|Where-Object {$_.status -eq 'leftAsSet'}).Count -eq 0) 'The stepped-back field stays open on a failed read instead of claiming leftAsSet'
        $null=Wait-Until {$started.Elapsed.TotalSeconds -ge 37} 40 250
        Core 'policy-run' @{durationSeconds=0}|Out-Null
    }
    $after=Read-Controls $probe
    Note 'afterPause' $after
    Assert ($after.cpuPriority -eq $FinalPriority -and $after.ioPriority -eq 2) ($RestoreAction+' leaves the stepped-back field as another program set it and restores the still-owned field')
    $closed=@(Get-Records $probe.Id|Where-Object {$_.field -eq 'cpuPriority'})
    Note 'closedSteppedBack' $closed
    Assert ($closed.Count -eq 1 -and $closed[0].status -eq 'restored' -and $closed[0].errorKind -eq 'leftAsSet' -and $closed[0].error -eq 'Left as another program set it.') 'The stepped-back governor record is closed with the reason it was left alone'
    $journal=Get-Content -LiteralPath $closed[0].journalPath -Raw|ConvertFrom-Json
    Note 'closedSteppedBackJournal' $journal
    Assert ($journal.status -eq 'restored' -and $journal.changes.Count -eq 1 -and $journal.changes[0].status -eq 'leftAsSet' -and $journal.changes[0].error -eq 'Left as another program set it.') 'The stepped-back recovery journal is closed without claiming the original was restored'
}

function Get-OrphanOpen([Diagnostics.Process]$Probe){
    return @(Get-Open $Probe.Id|Where-Object {-not $_.field -or $_.field -eq 'cpuPriority'})
}

function Wait-OrphanSettled([Diagnostics.Process]$Probe,[string]$Before){
    $owned={$o=@(Get-OrphanOpen $Probe);$o.Count -eq 1 -and -not (Test-SameText $o[0].ruleHash $Before) -and $o[0].status -eq 'active'}
    return Wait-Until $owned 40 250
}

function Test-ScenarioRuleEditOrphan {
    $path=Copy-Probe
    $probe=Start-Probe $path
    $rule=New-Rule $path @{cpuPriority='AboveNormal'} 'Orphan'
    Use-Rule $rule|Out-Null
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'The rule is applied'
    $before=@(Get-OrphanOpen $probe)[0].ruleHash
    Set-Field $probe 'cpuPriority' 'BelowNormal'
    $rule.name='Orphan renamed'
    Save-Rule $rule|Out-Null
    $settled=Wait-OrphanSettled $probe $before
    $open=@(Get-OrphanOpen $probe)
    Note 'afterRename' ([ordered]@{seconds=$settled;value=(Read-Field $probe 'cpuPriority');open=@($open|ForEach-Object {$_.ruleHash.Substring(0,8)+' '+$_.status})})
    Assert ($null -ne $settled) 'The old record closes and the edited rule owns the field'
    Assert ((Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'After a rule edit the app has the rule''s value, not an old original'
    Assert ($open.Count -eq 1) 'Only one unfinished record controls the field after the edit'
    $before=$open[0].ruleHash
    Set-Field $probe 'cpuPriority' 'BelowNormal'
    $rule.enabled=$false
    $off=Use-Rule $rule
    $open=@(Get-OrphanOpen $probe)
    Note 'afterOff' ([ordered]@{running=$off.worker.hostRunning;open=@($open|ForEach-Object {$_.ruleHash.Substring(0,8)+' '+$_.status})})
    Assert ($off.worker.hostRunning -ne $true -and $open.Count -eq 0) 'Turning the rule off stops the governor and closes its record'
    $rule.enabled=$true
    Use-Rule $rule|Out-Null
    $settled=Wait-OrphanSettled $probe $before
    $open=@(Get-OrphanOpen $probe)
    Note 'afterOffOn' ([ordered]@{seconds=$settled;value=(Read-Field $probe 'cpuPriority');open=@($open|ForEach-Object {$_.ruleHash.Substring(0,8)+' '+$_.status})})
    Assert ($null -ne $settled) 'The rule turned back on owns the field with a new record'
    Assert ((Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'After turning the rule off and on the app has the rule''s value'
    Assert ($open.Count -eq 1) 'Only one unfinished record controls the field after off and on'
}

function Test-ScenarioSameSizeRuleEdit {
    $path=Copy-Probe
    $probe=Start-Probe $path
    $rule=New-Rule $path @{cpuPriority='AboveNormal'} 'Same size edit'
    Use-Rule $rule|Out-Null
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'The rule is applied'
    $file=Join-Path $script:policyRoot ('rules\'+$rule.ruleId+'.json')
    $stamp=(Get-Item -LiteralPath $file).LastWriteTimeUtc.AddMinutes(-5)
    [IO.File]::SetLastWriteTimeUtc($file,$stamp)
    $before=Get-Item -LiteralPath $file
    $pause=Join-Path $script:policyRoot 'tick-pause.request'
    [IO.File]::WriteAllText($pause,'20000')
    Assert ($null -ne (Wait-Until {-not (Test-Path -LiteralPath $pause)} 5 20)) 'The governor is inside a check that read the rule with that write time'
    $paused=[Diagnostics.Stopwatch]::StartNew()
    $rule.controls.cpuPriority='BelowNormal'
    Save-Rule $rule|Out-Null
    [IO.File]::SetLastWriteTimeUtc($file,$stamp)
    $after=Get-Item -LiteralPath $file
    $edited=$paused.Elapsed.TotalSeconds
    $written=@($before.LastWriteTimeUtc.ToString('o'),$after.LastWriteTimeUtc.ToString('o'))
    Note 'sameSizeEdit' ([ordered]@{seconds=$edited;length=@($before.Length,$after.Length);written=$written})
    Assert ($edited -lt 18) 'The edit finished while the governor was still inside that check'
    Assert ($after.Length -eq $before.Length -and $after.LastWriteTimeUtc -eq $before.LastWriteTimeUtc) 'The edit kept the size and write time, as two saves in one clock tick do'
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'BelowNormal' 40)) 'The governor enforces the edited rule after the check ends'
}

function Test-ScenarioRuleRestoredDuringRead {
    $path=Copy-Probe
    $probe=Start-Probe $path
    $rule=New-Rule $path @{cpuPriority='AboveNormal'} 'Restored during read'
    Use-Rule $rule|Out-Null
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'The first version of the rule is applied'
    $file=Join-Path $script:policyRoot ('rules\'+$rule.ruleId+'.json')
    $pause=Join-Path $script:policyRoot 'rule-read-pause.request'
    [IO.File]::WriteAllText($pause,'15000')
    $rule.controls.cpuPriority='BelowNormal'
    Save-Rule $rule|Out-Null
    $second=[IO.File]::ReadAllBytes($file)
    Assert ($null -ne (Wait-Until {-not (Test-Path -LiteralPath $pause)} 10 20)) 'The governor read the second version and paused before parsing it'
    $paused=[Diagnostics.Stopwatch]::StartNew()
    $rule.controls.cpuPriority='Idle'
    Save-Rule $rule|Out-Null
    Assert ($paused.Elapsed.TotalSeconds -lt 13) 'A third version was saved while the governor was still paused'
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'Idle' 40)) 'The governor enforces the third version after the pause'
    $sha=[Security.Cryptography.SHA256]::Create()
    try {$secondHash=([BitConverter]::ToString($sha.ComputeHash($second))).Replace('-','')} finally {$sha.Dispose()}
    $enforced=Wait-Until {@(Get-Records $probe.Id|Where-Object {$_.ruleHash -eq $secondHash}).Count -gt 0} 10
    Assert ($null -ne $enforced) 'The governor enforced the second version under its own hash before the third replaced it'
    $copy=$file+'.restore.tmp'
    [IO.File]::WriteAllBytes($copy,$second)
    [IO.File]::Replace($copy,$file,[NullString]::Value)
    Assert ([Linq.Enumerable]::SequenceEqual([byte[]]$second,[IO.File]::ReadAllBytes($file))) 'The second version is back on disk byte for byte'
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'BelowNormal' 20)) 'The governor enforces the restored second version'
}

function Test-ScenarioCaseOnlyRuleCopy {
    $path=Copy-Probe
    $probe=Start-Probe $path
    $rule=New-Rule $path @{cpuPriority='AboveNormal'} 'Case only copy'
    Use-Rule $rule|Out-Null
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'The rule is applied'
    $rules=Join-Path $script:policyRoot 'rules'
    Core 'rule-delete' @{ruleId=$rule.ruleId}|Out-Null
    $made=@(& fsutil.exe file setCaseSensitiveInfo $rules enable 2>&1) -join ' '
    Assert ($LASTEXITCODE -eq 0 -and $made -notmatch 'Failed|error') ('The emptied rules folder is made case-sensitive: '+$made)
    Use-Rule $rule|Out-Null
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'The rule saved into the case-sensitive folder is applied'
    $file=Join-Path $rules ($rule.ruleId+'.json')
    $copyName=$rule.ruleId.ToUpperInvariant()+'.json'
    $copy=Join-Path $rules $copyName
    [IO.File]::WriteAllBytes($copy,[IO.File]::ReadAllBytes($file))
    Assert (@(Get-ChildItem -LiteralPath $rules -Filter '*.json').Count -eq 2) 'Two rule files differ only by case and hold the same bytes'
    $named=Wait-Until {@((Get-GovernorState).errors|Where-Object {$_ -clike ('*'+$copyName+'*filename and identity disagree*')}).Count -gt 0} 10
    Assert ($null -ne $named) 'The governor reports the copy as unreadable instead of reading the first rule twice'
    Remove-Item -LiteralPath $copy -Force
}

function Test-ScenarioLockContention {
    $path=Copy-Probe
    $probe=Start-Probe $path
    Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Lock contention')|Out-Null
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'The rule is applied'
    $operation=Join-Path $script:policyParent ('operations\process-'+[Guid]::NewGuid().ToString('N'))
    $preview=Join-Path $operation 'preview.json'
    Core 'process-preview' @{processId=$probe.Id;controls=@{memoryPriority=3};outputPath=$preview}|Out-Null
    $journal=Join-Path $operation 'journal.json'
    $request=Join-Path $operation 'apply-request.json'
    [IO.File]::WriteAllText($request,(@{schemaVersion=1;repoRoot=$repoRoot;policyRoot=$script:policyRoot;confirm=$true;previewPath=$preview;reviewHash=(Get-FileHash -LiteralPath $preview -Algorithm SHA256).Hash;journalPath=$journal}|ConvertTo-Json),[Text.UTF8Encoding]::new($false))
    $env:ROO_INDUSTRIES_TEST_APPLY_PAUSE_MS='6000'
    try {$apply=Start-Process -FilePath $DotNetPath -ArgumentList ('"'+(Join-Path $hostDirectory 'Optimizer.Host.dll')+'" process-apply "'+$request+'"') -WindowStyle Hidden -PassThru}
    finally {Remove-Item Env:\ROO_INDUSTRIES_TEST_APPLY_PAUSE_MS}
    $script:probes.Add($apply)
    Start-Sleep -Seconds 1
    Set-Field $probe 'cpuPriority' 'Idle'
    $apply.WaitForExit(30000)|Out-Null
    Assert ($apply.HasExited -and $apply.ExitCode -eq 0 -and (Read-Field $probe 'memoryPriority') -eq 3) 'Apply once changes a field the rule does not own while holding the app''s lock for 6 s'
    $back=Wait-Field $probe 'cpuPriority' 'AboveNormal' 8
    Note 'secondsToPutBackAfterLock' $back
    Assert ($null -ne $back) 'After the lock is released the governor puts its value back'
    Assert (@(Get-Records $probe.Id|Where-Object {$_.status -eq 'conflict'}).Count -eq 0) 'The busy lock did not mark the rule as conflicting'
    Set-Field $probe 'cpuPriority' 'Idle'
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal' 6)) 'The rule is still enforced afterwards'
    Core 'process-restore' @{journalPath=$journal}|Out-Null
}

function Test-ScenarioCrashAfterRestore {
    $path=Copy-Probe
    $probe=Start-Probe $path
    $synced=Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Crash after restore')
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'The rule is applied'
    Disable-ScheduledTask -TaskName $synced.taskName|Out-Null
    $worker=Get-WorkerProcess
    $worker.Kill();$worker.WaitForExit()
    $record=@(Get-Open $probe.Id)[0]
    $empty=Join-Path $script:scenarioRoot 'unrelated-rules'
    Core 'process-restore' @{journalPath=$record.journalPath} $empty|Out-Null
    $statePath=Join-Path $script:policyRoot 'host.json'
    $state=(Read-RooIndustriesOperationJson $statePath).data
    foreach($instance in @($state.instances|Where-Object {(Test-SamePath $_.journalPath $record.journalPath)})){$instance.status='conflict';$instance.error='Windows did not accept the requested value.'}
    Write-RooIndustriesOperationJson $state $statePath
    Assert ((Read-Field $probe 'cpuPriority') -eq 'Normal' -and (Read-RooIndustriesOperationJson $record.journalPath).data.status -eq 'restored') 'The journal is restored while the governor record still says conflict, as after a crash between the two writes'
    Enable-ScheduledTask -TaskName $synced.taskName|Out-Null
    Start-ScheduledTask -TaskName $synced.taskName
    $back=Wait-Field $probe 'cpuPriority' 'AboveNormal' 20
    Note 'secondsToReapply' $back
    Assert ($null -ne $back) 'After the restart the governor applies the rule again'
    Assert (@(Get-Records $probe.Id|Where-Object {$_.status -eq 'conflict'}).Count -eq 0) 'No conflict is recorded for the restored journal'
}

function Test-ScenarioClockShift {
    $path=Copy-Probe
    $probe=Start-Probe $path
    Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Clock shift')|Out-Null
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'The rule is applied'
    Start-Sleep -Seconds 4
    $wall=[DateTime]::UtcNow
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $restore={Set-Date -Date ($wall+$clock.Elapsed).ToLocalTime()|Out-Null}.GetNewClosure()
    $script:cleanups.Add($restore)
    try {
        Set-Date -Adjust ([TimeSpan]::FromHours(-1))|Out-Null
        Start-Sleep -Seconds 1
        Set-Field $probe 'cpuPriority' 'Idle'
        $reacted=Wait-Until {(Read-Field $probe 'cpuPriority') -eq 'AboveNormal' -or @(Get-Records $probe.Id|Where-Object {$_.status -eq 'conflict'}).Count -gt 0} 8 200
        Note 'secondsToReactWithClockBackOneHour' $reacted
        Assert ($null -ne $reacted) 'With the clock moved back an hour the governor still notices a changed field within seconds'
        $status=Core 'policy-status'
        Assert ($status.hostRunning -eq $true -and -not $status.error) 'With the clock moved back the governor is still reported as running'
    } finally {& $restore}
    Start-Sleep -Seconds 2
    $status=Core 'policy-status'
    Note 'statusAfterClockRestored' ([ordered]@{running=$status.hostRunning;error=$status.error})
    Assert ($status.hostRunning -eq $true -and -not $status.error) 'When the clock jumps forward again the governor is still reported as running'
}

function Test-ScenarioBusyTick {
    $path=Copy-Probe
    $probe=Start-Probe $path
    Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Busy tick')|Out-Null
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'The rule is applied'
    [IO.File]::WriteAllText((Join-Path $script:policyRoot 'tick-pause.request'),'25000')
    $null=Wait-Until {-not (Test-Path -LiteralPath (Join-Path $script:policyRoot 'tick-pause.request'))} 5
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $reports=New-Object System.Collections.Generic.List[string]
    while($clock.Elapsed.TotalSeconds -lt 24){
        $status=Core 'policy-status'
        if($status.hostRunning -ne $true -or $status.error){$reports.Add([string]([Math]::Round($clock.Elapsed.TotalSeconds,1))+' s: '+$status.hostRunning+' '+$status.error)}
        Start-Sleep -Milliseconds 800
    }
    Note 'notRespondingReports' @($reports)
    Assert ($reports.Count -eq 0) 'During a 25-second check the governor is never reported as not responding'
    Assert ((Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'The rule stays applied'
}

function Test-ScenarioPinnedHashCache {
    $path=Copy-Probe
    $stream=[IO.File]::Open($path,'Open','ReadWrite')
    try {$stream.SetLength($stream.Length+1500MB)} finally {$stream.Dispose()}
    $hash=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
    $rule=New-Rule $path @{cpuPriority='AboveNormal'} 'Pinned executable'
    $rule.executableHash=$hash
    Use-Rule $rule|Out-Null
    $worker=Get-WorkerProcess
    if($null -eq $worker){throw 'The pinned-cache fixture governor is not running'}
    $null=$worker.Handle
    $workerId=$worker.Id
    $times=@()
    $baselines=@()
    for($index=0;$index -lt 3;$index++){
        [RooIndustriesGovernorScenarioOracle]::Suspend($worker.Handle)
        try {
            $probe=Start-Probe $path
            $baseline=Read-Controls $probe
            $baselines+=@{pid=$probe.Id;workerPid=$workerId;cpu=$baseline.cpuPriority;io=$baseline.ioPriority;memory=$baseline.memoryPriority}
            Assert ($baseline.cpuPriority -ceq 'Normal' -and $baseline.ioPriority -eq 2 -and $baseline.memoryPriority -eq 5) ('Pinned fixture '+$index+' confirms its exact normal baseline before governor enforcement')
            $clock=[Diagnostics.Stopwatch]::StartNew()
        } finally {[RooIndustriesGovernorScenarioOracle]::Resume($worker.Handle)}
        $null=Wait-Field $probe 'cpuPriority' 'AboveNormal' 20 20
        $times+=[Math]::Round($clock.Elapsed.TotalSeconds,2)
        Start-Sleep -Seconds 2
    }
    Note 'pinnedFixtureBaselines' $baselines
    Assert ((Get-WorkerProcess).Id -eq $workerId) 'The same governor keeps its pinned hash cache through all fixture starts'
    Note 'secondsToApplyPinnedExecutable' $times
    Assert ($times[1] -lt 0.8 -and $times[2] -lt 0.8) 'A pinned 1.5 GB executable is hashed once, so later starts get their rules quickly'
}

function Test-ScenarioStaleHeartbeatStart {
    $path=Copy-Probe
    $probe=Start-Probe $path
    Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Stale heartbeat')|Out-Null
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'The rule is applied'
    $worker=Get-WorkerProcess
    [RooIndustriesGovernorScenarioOracle]::Suspend($worker.Handle)
    $resume={try {[RooIndustriesGovernorScenarioOracle]::Resume($worker.Handle)} catch {}}.GetNewClosure()
    $script:cleanups.Add($resume)
    Start-Sleep -Seconds 17
    $stale=Core 'policy-status'
    Assert ($stale.hostRunning -eq $true -and $stale.error) 'A suspended governor is reported as not answering'
    $resumer=Start-Process -FilePath 'powershell.exe' -ArgumentList ('-NoProfile -NonInteractive -EncodedCommand '+[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes(@"
Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class RooIndustriesResumeLater { [DllImport("ntdll.dll")] public static extern int NtResumeProcess(IntPtr p); }'
Start-Sleep -Seconds 3
`$p=Get-Process -Id $($worker.Id)
[void][RooIndustriesResumeLater]::NtResumeProcess(`$p.Handle)
"@))) -WindowStyle Hidden -PassThru
    $script:probes.Add($resumer)
    $synced=Worker 'Sync'
    Note 'afterSync' ([ordered]@{before=$worker.Id;after=$synced.worker.state.host.processId;running=$synced.worker.hostRunning;error=$synced.worker.error})
    Assert ($synced.worker.hostRunning -eq $true -and $synced.worker.state.host.processId -eq $worker.Id) 'Start governor waits for another heartbeat instead of restarting a governor that was only slow'
}

function Test-ScenarioRestoreRace {
    $path=Copy-Probe
    $probe=Start-Probe $path
    $synced=Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Restore race')
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'The rule is applied'
    $worker=Get-WorkerProcess
    [RooIndustriesGovernorScenarioOracle]::Suspend($worker.Handle)
    $watcher=Start-Process -FilePath 'powershell.exe' -ArgumentList ('-NoProfile -NonInteractive -EncodedCommand '+[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes(@"
while(Get-Process -Id $($worker.Id) -ErrorAction SilentlyContinue){Start-Sleep -Milliseconds 20}
Start-ScheduledTask -TaskName '$($synced.taskName)'
"@))) -WindowStyle Hidden -PassThru
    $script:probes.Add($watcher)
    $stale=Wait-Until {(Core 'policy-status').error -like '*heartbeat is stale*'} 30 500
    Assert ($null -ne $stale) 'The suspended governor is reported as not answering'
    $env:ROO_INDUSTRIES_TEST_RESTORE_RUN_DELAY_MS='3000'
    $result=$null;$failure=$null
    try {$result=Worker 'Sync'} catch {$failure=$_.Exception.Message} finally {Remove-Item Env:\ROO_INDUSTRIES_TEST_RESTORE_RUN_DELAY_MS}
    $status=Core 'policy-status'
    Note 'restoreRace' ([ordered]@{failure=$failure;running=$status.hostRunning;newWorker=$status.state.host.processId;oldWorker=$worker.Id})
    Assert ($null -eq $failure -and $status.hostRunning -eq $true -and $status.state.host.processId -ne $worker.Id) 'Start governor succeeds when the one-minute restart wins the race for the worker lock'
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal' 10)) 'The new governor enforces the rule'
}

function Test-ScenarioRuleReadRetry {
    $pathA=Copy-Probe 'RooIndustriesGovernorProbe.exe' 'a'
    $pathB=Copy-Probe 'RooIndustriesGovernorProbeB.exe' 'b'
    $a=Start-Probe $pathA;$b=Start-Probe $pathB
    Save-Rule (New-Rule $pathA @{cpuPriority='AboveNormal'} 'Rule A')|Out-Null
    $ruleB=New-Rule $pathB @{cpuPriority='BelowNormal'} 'Rule B'
    Use-Rule $ruleB|Out-Null
    Assert ($null -ne (Wait-Until {(Read-Field $a 'cpuPriority') -eq 'AboveNormal' -and (Read-Field $b 'cpuPriority') -eq 'BelowNormal'} 10)) 'Both rules are applied'
    $file=Join-Path $script:policyRoot ('rules\'+$ruleB.ruleId+'.json')
    [IO.File]::SetLastWriteTimeUtc($file,[DateTime]::UtcNow)
    $hold=[IO.FileStream]::new($file,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::None)
    $reverted=New-Object System.Collections.Generic.List[string]
    try {
        $clock=[Diagnostics.Stopwatch]::StartNew()
        while($clock.Elapsed.TotalSeconds -lt 5){
            $now=@((Read-Field $a 'cpuPriority'),(Read-Field $b 'cpuPriority'))
            if($now[0] -ne 'AboveNormal' -or $now[1] -ne 'BelowNormal'){$reverted.Add([string]([Math]::Round($clock.Elapsed.TotalSeconds,1))+' s '+($now -join '/'))}
            Start-Sleep -Milliseconds 100
        }
    } finally {$hold.Dispose()}
    Start-Sleep -Seconds 2
    Note 'reverted' @($reverted)
    Assert ($reverted.Count -eq 0) 'While a rule file cannot be read for 5 s no app loses its settings'
    Assert ((Read-Field $a 'cpuPriority') -eq 'AboveNormal' -and (Read-Field $b 'cpuPriority') -eq 'BelowNormal') 'Both rules are still applied afterwards'
}

function Test-ScenarioTickError {
    $path=Copy-Probe
    $first=Start-Probe $path
    Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Tick error' 'filename')|Out-Null
    Assert ($null -ne (Wait-Field $first 'cpuPriority' 'AboveNormal')) 'The rule is applied'
    $worker=Get-WorkerProcess
    $hold=[IO.FileStream]::new((Join-Path $script:policyRoot 'host.json'),[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::None)
    $reverted=New-Object System.Collections.Generic.List[string]
    try {
        $second=Start-Probe $path
        $clock=[Diagnostics.Stopwatch]::StartNew()
        while($clock.Elapsed.TotalSeconds -lt 6){
            if((Read-Field $first 'cpuPriority') -ne 'AboveNormal'){$reverted.Add([string]([Math]::Round($clock.Elapsed.TotalSeconds,1)))}
            Start-Sleep -Milliseconds 100
        }
    } finally {$hold.Dispose()}
    $applied=Wait-Field $second 'cpuPriority' 'AboveNormal' 25
    $worker.Refresh()
    Note 'tickError' ([ordered]@{reverted=@($reverted);secondApplied=$applied;workerAlive=-not $worker.HasExited})
    Assert ($reverted.Count -eq 0) 'While the state file cannot be written the running app keeps its settings'
    Assert (-not $worker.HasExited) 'The governor keeps running through the failed checks'
    Assert ($null -ne $applied) 'The new app gets its rules once the state file can be written again'
}

function Get-GovernorRuns([string]$Request){
    $folder=Join-Path (Split-Path $Request -Parent) 'governor-runs'
    return @(Get-ChildItem -LiteralPath $folder -Filter '*.json' -File -ErrorAction SilentlyContinue|ForEach-Object {
        $run=Get-Content -LiteralPath $_.FullName -Raw|ConvertFrom-Json
        $run|Add-Member started ([DateTime]::FromFileTimeUtc([int64]$run.processStartFileTimeUtc))
        $run
    })
}

function Wait-TaskOccurrence([string]$Task,[double]$Seconds,$Clock=[Diagnostics.Stopwatch]::new()){
    $service=New-Object -ComObject Schedule.Service
    $service.Connect()
    $registered=$service.GetFolder('\').GetTask($Task)
    $Clock.Restart()
    $read={if($Clock.Elapsed.TotalSeconds -lt $Seconds){,@($registered.GetInstances(0))}}
    $seen=$null
    while($null -ne ($running=& $read)){
        if(-not $seen -and $running.Count -gt 0){
            $seen=[pscustomobject]@{instance=[string]$running[0].InstanceGuid;enginePid=0;engineCreated=$null}
        }
        $mine=@($running|Where-Object {$seen -and (Test-Exact $_.InstanceGuid $seen.instance)})
        if($seen -and $mine.Count -eq 0){return $seen}
        if($seen -and $null -eq $seen.engineCreated -and [int]$mine[0].EnginePID -ne 0){
            $seen.enginePid=[int]$mine[0].EnginePID
            $engine=Get-Process -Id $seen.enginePid -ErrorAction SilentlyContinue
            try {$created=[RooIndustriesGovernorScenarioOracle]::Created($engine.Handle)} catch {$created=$null}
            $again=& $read
            if($engine){$engine.Dispose()}
            if($null -eq $again){break}
            $again=@($again|Where-Object {Test-Exact $_.InstanceGuid $seen.instance})
            if(@($again|Where-Object {$_.EnginePID -eq $seen.enginePid}).Count -eq 1){$seen.engineCreated=$created}
            if($again.Count -eq 0){return $seen}
        }
        Start-Sleep -Milliseconds 20
    }
    if(-not $seen){throw ('No run of '+$Task+' started within '+$Seconds+' s')}
    throw ('Run '+$seen.instance+' of '+$Task+' was still running after '+$Seconds+' s, engine '+$seen.enginePid)
}

function Test-ScenarioIdleExit {
    $path=Copy-Probe
    $probe=Start-Probe $path
    $rule=New-Rule $path @{cpuPriority='AboveNormal'} 'Idle exit'
    $task=(Use-Rule $rule).taskName
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'The rule is applied'
    $rule.enabled=$false
    Save-Rule $rule|Out-Null
    $ended={(Core 'policy-status').hostRunning -ne $true -and (Get-ScheduledTask -TaskName $task).State -eq 'Ready'}
    Assert ($null -ne (Wait-Until $ended 15 500)) 'The governor exits when no rule is on'
    Assert ((Read-Field $probe 'cpuPriority') -eq 'Normal') 'The app gets its original value back'
    $state=Join-Path $script:policyRoot 'host.json'
    $stamp=(Get-Item -LiteralPath $state).LastWriteTimeUtc
    $request=Join-Path $script:policyRoot 'worker-request.json'
    $occurrence=Wait-TaskOccurrence $task 90
    $all=@(Get-GovernorRuns $request)
    $launched={$p=@($_.processes);$p.Count -ge 3 -and $p[2].processId -eq $occurrence.enginePid -and $p[2].processStartFileTimeUtc -eq $occurrence.engineCreated}
    $runs=@($all|Where-Object {Test-SamePath $_.request $request}|Where-Object $launched)
    $after=(Get-Item -LiteralPath $state).LastWriteTimeUtc
    $writes=[ordered]@{before=$stamp.ToString('o');after=$after.ToString('o')}
    Note 'restart' ([ordered]@{occurrence=$occurrence;runs=$all;state=$writes})
    Assert ($null -ne $occurrence.engineCreated) 'The waiter holds the one-minute restart it observed, from its launch to its end'
    $clean=$runs.Count -eq 1 -and $null -ne $runs[0].exitCode -and $runs[0].exitCode -eq 0
    Assert $clean 'With no rule on, the one-minute trigger restarts the governor and that run exits successfully'
    Assert ($after -eq $stamp) 'With no rule on, the one-minute restarts exit without rewriting the governor state'
}

function Get-WatchPlan([string[]]$Frames,[int]$Most){
    $polls=[Collections.Generic.List[object]]::new()
    $held=$false;$seen=$false;$at=0
    while($polls.Count -lt $Most){
        $frame=$Frames[[Math]::Min($at,$Frames.Count-1)]
        $next=$Frames[[Math]::Min($at+1,$Frames.Count-1)]
        $pair=(-not $held) -and ($frame -match '^A[Px]$')
        $ended=($seen -and $frame[0] -ne 'A') -or ($pair -and $next[0] -ne 'A')
        $polls.Add([pscustomobject]@{reads=$(if($pair){@($frame,$next)}else{@($frame)});ended=$ended})
        $at+=1+[int]$pair
        $held=$held -or ($pair -and $frame -eq 'AP' -and $next -eq 'AP')
        $seen=$seen -or $frame[0] -eq 'A'
        if($ended){break}
    }
    return [pscustomobject]@{polls=$polls;held=$held}
}

function Test-ScenarioIdleExitWatchOrders {
    $self=Get-Process -Id $PID
    $created=[RooIndustriesGovernorScenarioOracle]::Created($self.Handle)
    $self.Dispose()
    $reads=[Collections.Generic.Queue[object]]::new()
    $time=@{ms=0;zero=0;limit=0;slow=0;cost=0;count=0}
    $task=[pscustomobject]@{}
    $task|Add-Member ScriptMethod GetInstances {
        $time.count++
        if($time.ms-$time.zero -ge $time.limit){throw ('Read '+$time.count+' started at the deadline or later')}
        if($time.count -eq $time.slow){$time.ms+=$time.cost}
        if($reads.Count -gt 1){,$reads.Dequeue()}else{,$reads.Peek()}
    }.GetNewClosure()
    $folder=[pscustomobject]@{}
    $folder|Add-Member ScriptMethod GetTask {return $task}.GetNewClosure()
    $service=[pscustomobject]@{}
    $service|Add-Member ScriptMethod Connect {$time.ms+=1000}.GetNewClosure()
    $service|Add-Member ScriptMethod GetFolder {return $folder}.GetNewClosure()
    $clock=[pscustomobject]@{}
    $clock|Add-Member ScriptProperty Elapsed {[pscustomobject]@{TotalSeconds=($time.ms-$time.zero)/1000}}.GetNewClosure()
    $clock|Add-Member ScriptMethod Restart {$time.zero=$time.ms}.GetNewClosure()
    function New-Object {return $service}
    $sleep=[Management.Automation.CommandMetadata]::new((Get-Command Microsoft.PowerShell.Utility\Start-Sleep))
    $binding=[Management.Automation.ProxyCommand]::GetCmdletBindingAttribute($sleep)
    $spent='$time.ms+=$(if($PSBoundParameters.ContainsKey(''Milliseconds'')){$Milliseconds}else{1000*$Seconds})'
    Set-Item function:Start-Sleep ([scriptblock]::Create($binding+'param('+[Management.Automation.ProxyCommand]::GetParamBlock($sleep)+')'+$spent))
    $runs=@{A=[Guid]::NewGuid().ToString('B');B=[Guid]::NewGuid().ToString('B')}
    $engines=@{'0'=0;P=$PID;x=3}
    $tails=@('','e','B0','BP','e B0','e BP','B0 e','B0 BP','BP e')
    $count=0
    $missed=[Collections.Generic.List[string]]::new()
    $shapes=[Collections.Generic.List[object]]::new()
    foreach($waiting in 0..2){
        foreach($starting in 0..3){
            foreach($listed in 0..3){
                foreach($kind in 'P','x','Px'){foreach($tail in $tails){$shapes.Add(@($waiting,$starting,$listed,$kind,$tail))}}
            }
        }
    }
    foreach($shape in $shapes){
        $waiting,$starting,$listed,$kind,$tail=$shape
        $none=$starting+$listed -eq 0
        if(($listed -eq 0 -and $kind -ne 'P') -or ($kind -eq 'Px' -and $listed -lt 2)){continue}
        if($none -and ($waiting+[int]($kind -ne 'P') -gt 0 -or $tail)){continue}
        $engine=@()
        if($listed){$engine=@('A'+$kind[0])+@('A'+$kind[-1])*($listed-1)}
        $frames=@('e')*$waiting+@('A0')*$starting+$engine+@($tail -split ' '|Where-Object {$_})
        if($none){$frames=@('e')}
        $plan=Get-WatchPlan $frames ($frames.Count+2)
        $starts=[Collections.Generic.List[int]]::new()
        for($i=0;$i -lt $plan.polls.Count;$i++){foreach($frame in $plan.polls[$i].reads){$starts.Add(20*$i)}}
        foreach($slow in 0..$starts.Count){
            foreach($step in 1..(2*$plan.polls.Count)){
                $limit=10*$step
                $costs=@(0)
                if($slow){
                    $begin=$starts[$slow-1]
                    if($begin -ge $limit){continue}
                    $costs=@(1000,($limit-1-$begin),($limit-$begin),($limit+10-$begin))
                }
                foreach($cost in $costs){
                    $at=0;$done=0;$id=0;$saw=$false;$want=$null
                    :walk foreach($poll in $plan.polls){
                        if($at -lt $limit){
                            $saw=$saw -or $poll.reads[0][0] -eq 'A'
                            if($poll.reads[0] -match '^A[Px]$'){$id=$engines[[string]$poll.reads[0][1]]}
                        }
                        foreach($frame in $poll.reads){
                            if($at -ge $limit){break walk}
                            $done++
                            if($done -eq $slow){$at+=$cost}
                        }
                        if($poll.ended){$want='ended A, engine '+$id+', '+$(if($plan.held){'confirmed'}else{'unconfirmed'});break}
                        $at+=20
                    }
                    if(-not $want -and $saw){$want='Run '+$runs.A+' of watch-orders was still running after '+($limit/1000)+' s, engine '+$id}
                    if(-not $want){$want='No run of watch-orders started within '+($limit/1000)+' s'}
                    $reads.Clear()
                    foreach($frame in $frames){
                        $run=[pscustomobject]@{InstanceGuid=$runs[[string]$frame[0]];EnginePID=$engines[[string]$frame[1]]}
                        $reads.Enqueue($(if($frame -eq 'e'){,@()}else{,@($run)}))
                    }
                    $time.ms=0;$time.zero=0;$time.count=0;$time.limit=$limit;$time.slow=$slow;$time.cost=$cost
                    try {
                        $seen=Wait-TaskOccurrence 'watch-orders' ($limit/1000) $clock
                        $name=@($runs.Keys|Where-Object {$seen -and (Test-Exact $runs[$_] $seen.instance)})
                        $state=if($null -eq $seen.engineCreated){'unconfirmed'}else{'other start'}
                        if($seen.engineCreated -eq $created){$state='confirmed'}
                        $got=if($seen){'ended '+($name -join '')+', engine '+$seen.enginePid+', '+$state}else{'nothing'}
                    } catch {$got=$_.Exception.Message}
                    $count++
                    if($got -ne $want){$missed.Add(($frames -join ' ')+' / read '+$slow+' takes '+$cost+' ms / limit '+$limit+' ms: '+$got)}
                }
            }
        }
    }
    Note 'orders' ([ordered]@{count=$count;missed=@($missed|Select-Object -First 20);missedCount=$missed.Count})
    Assert ($missed.Count -eq 0) 'Every generated order gets the first run as it ended, or a timeout naming what was awaited'
}

function Test-ScenarioPrunedRuntime {
    $path=Copy-Probe
    $long=Start-Probe $path
    $deniedPath=Copy-Probe 'RooIndustriesGovernorProbe.exe' 'denied' 'RooIndustriesGovernorFixture.exe'
    Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Pruning' 'filename')|Out-Null
    Assert ($null -ne (Wait-Field $long 'cpuPriority' 'AboveNormal')) 'The rule is applied'
    $denied=Start-Probe $deniedPath '0 1600 0 8' -NoWait
    for($index=0;$index -lt 20;$index++){Start-Probe $path '2' -NoWait|Out-Null;Start-Sleep -Milliseconds 400}
    $null=Wait-Until {$denied.HasExited} 20
    Start-Sleep -Seconds 8
    $beat=Get-Heartbeat
    Note 'diagnostics' $(if($beat){$beat.diagnostics}else{$null})
    Assert ($null -ne $beat -and $beat.diagnostics.watched -le 1 -and $beat.diagnostics.gates -le 1 -and $beat.diagnostics.retries -eq 0 -and $beat.diagnostics.ruleChecks -le 1) 'Per-process tracking and retry entries are dropped when the processes exit'
}

function Test-ScenarioExcluded {
    $path=Copy-Probe 'Wispr Flow.exe' 'excluded'
    $probe=Start-Probe $path
    Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Excluded app')|Out-Null
    Start-Sleep -Seconds 4
    $first=Get-Heartbeat
    Start-Sleep -Seconds 12
    $second=Get-Heartbeat
    $issues=@((Get-GovernorState).issues|Where-Object {$_.processId -eq $probe.Id})
    Note 'excluded' ([ordered]@{opensBefore=$(if($first){$first.diagnostics.processOpens});opensAfter=$(if($second){$second.diagnostics.processOpens});issues=$issues})
    Assert ($null -ne $first -and $null -ne $second -and $second.diagnostics.processOpens -eq $first.diagnostics.processOpens) 'An app on the protection list is not opened again and again'
    Assert ($issues.Count -ge 1 -and $issues[0].kind -eq 'excluded' -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'It is reported as excluded and left unchanged'
}

function Test-ScenarioRetryRestore {
    $path=Copy-Probe 'RooIndustriesGovernorFixture.exe' 'fixture' 'RooIndustriesGovernorFixture.exe'
    $fixture=Start-Probe $path '8 1600 30 600' -NoWait
    $started=[Diagnostics.Stopwatch]::StartNew()
    Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Retry restore')|Out-Null
    Assert ($null -ne (Wait-Field $fixture 'cpuPriority' 'AboveNormal' 6)) 'The rule is applied before the app starts denying access'
    $null=Wait-Until {$started.Elapsed.TotalSeconds -ge 10} 15 500
    Worker 'Pause'|Out-Null
    $stuck=@(Get-Open $fixture.Id)
    Note 'afterPause' @($stuck|ForEach-Object {[string]$_.field+' '+$_.status+' '+$_.errorKind})
    Assert ($stuck.Count -eq 1 -and $stuck[0].status -eq 'conflict' -and $stuck[0].errorKind -eq 'denied' -and (Read-Field $fixture 'cpuPriority') -eq 'AboveNormal') 'Pause cannot put the setting back while the app denies access and keeps the record'
    $blockedJournal=Get-Content -LiteralPath $stuck[0].journalPath -Raw|ConvertFrom-Json
    Assert ($blockedJournal.status -ne 'restored' -and @($blockedJournal.changes|Where-Object {$_.status -eq 'leftAsSet' -or $_.errorKind -eq 'leftAsSet'}).Count -eq 0) 'A failed read or open keeps the journal and never records leftAsSet'
    $null=Wait-Until {$started.Elapsed.TotalSeconds -ge 40} 45 500
    Core 'policy-run' @{durationSeconds=0}|Out-Null
    $after=@(Get-Open $fixture.Id)
    Note 'afterRetry' ([ordered]@{value=(Read-Field $fixture 'cpuPriority');open=$after.Count})
    Assert ((Read-Field $fixture 'cpuPriority') -eq 'Normal' -and $after.Count -eq 0) 'Put settings back restores the record once the app allows access again'
}

function Test-ScenarioPidReuse {
    $deniedPath=Copy-Probe 'RooIndustriesGovernorReuse.exe' 'denied' 'RooIndustriesGovernorFixture.exe'
    $plainPath=Copy-Probe 'RooIndustriesGovernorReuse.exe' 'plain'
    Use-Rule (New-Rule $deniedPath @{cpuPriority='AboveNormal'} 'PID reuse' 'filename')|Out-Null
    $denied=Start-Probe $deniedPath '0 1600 0 900' -NoWait
    $reused=$denied.Id
    $started=[Diagnostics.Stopwatch]::StartNew()
    $null=Wait-Until {@((Get-GovernorState).issues|Where-Object {$_.processId -eq $reused}).Count -gt 0} 15 500
    Assert (@((Get-GovernorState).issues|Where-Object {$_.processId -eq $reused}).Count -ge 1) 'The app that denies access is reported unavailable'
    $null=Wait-Until {$started.Elapsed.TotalSeconds -ge 130} 140 1000
    $pausedAt=[Diagnostics.Stopwatch]::StartNew()
    [IO.File]::WriteAllText((Join-Path $script:policyRoot 'tick-pause.request'),'25000')
    $consumed=Wait-Until {-not (Test-Path -LiteralPath (Join-Path $script:policyRoot 'tick-pause.request'))} 5 20
    Assert ($null -ne $consumed) 'The governor is inside a check that lasts 25 seconds'
    $pausedAt.Restart()
    $denied.Kill();$denied.WaitForExit();$denied.Dispose()
    $found=$null;$tries=0
    $search=[Diagnostics.Stopwatch]::StartNew()
    while($null -eq $found -and $search.Elapsed.TotalSeconds -lt 18){
        $tries++
        $info=[Diagnostics.ProcessStartInfo]::new($plainPath,'3600')
        $info.UseShellExecute=$false;$info.CreateNoWindow=$true
        $candidate=[Diagnostics.Process]::Start($info)
        if($candidate.Id -eq $reused){$found=$candidate;$script:probes.Add($candidate)}
        else {try {$candidate.Kill();$candidate.WaitForExit()} catch {};$candidate.Dispose()}
    }
    Note 'reuse' ([ordered]@{processId=$reused;tries=$tries;seconds=[Math]::Round($search.Elapsed.TotalSeconds,1)})
    Assert ($null -ne $found) 'A new app with the same file name was given the process ID of the one that denied access'
    $applied=Wait-Until {[string](Read-Field $found 'cpuPriority') -eq 'AboveNormal'} 40 100
    $sincePause=$pausedAt.Elapsed.TotalSeconds
    Note 'secondsFromCheckStartToApply' $(if($null -ne $applied){[Math]::Round($sincePause,1)}else{$null})
    Assert ($null -ne $applied -and $sincePause -le 31) 'The new app gets its rules as soon as the check ends, not after the old app''s retry delay'
}

function Test-ScenarioTopologyChanged {
    $path=Copy-Probe
    $probe=Start-Probe $path
    $rule=New-Rule $path @{cpuPriority='AboveNormal';affinity=@{group=0;mask='0x3'}} 'Topology changed'
    $rule.affinityTopologyHash=('A'*64)
    $before=Read-Field $probe 'affinity'
    Use-Rule $rule|Out-Null
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'A rule whose saved CPU topology no longer matches still applies its other fields'
    Start-Sleep -Seconds 3
    $issues=@((Get-GovernorState).issues|Where-Object {$_.processId -eq $probe.Id})
    Note 'topologyIssues' $issues
    Assert ((Read-Field $probe 'affinity') -eq $before) 'The affinity is left as it was'
    Assert (@($issues|Where-Object {$_.field -eq 'affinity' -and $_.kind -eq 'topology'}).Count -ge 1 -and @($issues|Where-Object {$_.field -ne 'affinity'}).Count -eq 0) 'Only the affinity is reported as needing review'
}

function Test-ScenarioRuleFileUnreadable {
    $pathA=Copy-Probe 'RooIndustriesGovernorProbe.exe' 'a'
    $pathB=Copy-Probe 'RooIndustriesGovernorProbeB.exe' 'b'
    $a=Start-Probe $pathA;$b=Start-Probe $pathB
    Save-Rule (New-Rule $pathA @{cpuPriority='AboveNormal'} 'Rule A')|Out-Null
    $ruleB=New-Rule $pathB @{cpuPriority='BelowNormal'} 'Rule B'
    Use-Rule $ruleB|Out-Null
    Assert ($null -ne (Wait-Until {(Read-Field $a 'cpuPriority') -eq 'AboveNormal' -and (Read-Field $b 'cpuPriority') -eq 'BelowNormal'} 10)) 'Both rules are applied'
    $file=Join-Path $script:policyRoot ('rules\'+$ruleB.ruleId+'.json')
    $good=[IO.File]::ReadAllBytes($file)
    [IO.File]::WriteAllText($file,'{"schemaVersion":1,"ruleId":',[Text.UTF8Encoding]::new($false))
    $lost=New-Object System.Collections.Generic.List[string]
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while($clock.Elapsed.TotalSeconds -lt 18){
        $value=[string](Read-Field $a 'cpuPriority')
        if($value -ne 'AboveNormal'){$lost.Add([string]([Math]::Round($clock.Elapsed.TotalSeconds,1))+' s '+$value)}
        Start-Sleep -Milliseconds 100
    }
    Note 'ruleALost' @($lost)
    Assert ($lost.Count -eq 0) 'While another rule file is damaged, the rule that can be read keeps its app set for longer than the read grace period'
    $later=Start-Probe $pathA
    Assert ($null -ne (Wait-Field $later 'cpuPriority' 'AboveNormal' 8)) 'A new app for the readable rule still gets its settings'
    $summary=Core 'policy-summary'
    $state=Get-GovernorState
    Note 'damaged' ([ordered]@{unreadableRules=$summary.unreadableRules;rulesError=$summary.rulesError;rules=$summary.rules;errors=$state.errors;status=$state.status})
    Assert (@($summary.unreadableRules).Count -eq 1 -and (Test-HasText @($summary.unreadableRules)[0] ($ruleB.ruleId+'.json')) -and -not $summary.rulesError -and $state.status -eq 'running') 'The damaged file is named and the governor keeps running'
    Assert ((Read-Field $b 'cpuPriority') -eq 'Normal') 'The app of the damaged rule is given its original setting back'
    $logged=Read-GovernorRecords
    Note 'damagedRuleWorkerLog' @($logged.records|ForEach-Object {$_.kind})
    Assert (@(Get-GovernorRecords $logged 'The running governor could not use saved rules').Count -eq 1 -and @(Get-GovernorRecords $logged 'The running governor could not use saved rules'|Where-Object {$null -eq $_.folder -and $_.rules -eq 1 -and @($_.failures).Count -eq 1 -and $_.failures[0].exception -ceq 'JsonException' -and $null -ne $_.failures[0].hResult}).Count -eq 1) 'The running governor logs the damaged rule file once as a JSON failure'
    Assert-GovernorLogSafe $logged @($script:policyRoot,$ruleB.ruleId,'Rule B')
    [IO.File]::WriteAllText($file,([Text.Encoding]::UTF8.GetString($good) -replace '"schemaVersion"\s*:\s*1','"schemaVersion":2' -replace '"owner"\s*:\s*\{[^{}]*\}','"owner":null'),[Text.UTF8Encoding]::new($false))
    Assert ($null -ne (Wait-Until {@(Get-GovernorRecords (Read-GovernorRecords) 'The running governor could not use saved rules'|Where-Object {$null -eq $_.folder -and @($_.failures|Where-Object {$_.exception -ceq 'InvalidDataException'}).Count -gt 0}).Count -gt 0} 10 250)) 'A rule file that fails in a new way at the same count is logged again'
    Assert (@(Get-GovernorRecords (Read-GovernorRecords) 'The running governor could not use saved rules'|Where-Object {$null -eq $_.folder -and @($_.failures).Count -eq 1 -and $_.failures[0].exception -ceq 'InvalidDataException' -and $_.failures[0].reason -ceq 'UnsupportedVersion'}).Count -eq 1) 'A rule that fails validation is logged with its reason'
    [IO.File]::WriteAllText($file,([Text.Encoding]::UTF8.GetString($good) -replace '"controls"\s*:\s*\{','"controls":{"cpuSets":[1],'),[Text.UTF8Encoding]::new($false))
    Assert ($null -ne (Wait-Until {@(Get-GovernorRecords (Read-GovernorRecords) 'The running governor could not use saved rules'|Where-Object {$null -eq $_.folder -and $_.rules -eq 1 -and $_.failures[0].reason -ceq 'OpaqueCpuSets'}).Count -gt 0} 10 250)) 'A rule that fails validation for another reason at the same count is logged again'
    $rules=Join-Path $script:policyRoot 'rules'
    $script:deniedRules=$rules
    $script:cleanups.Add({Set-ScenarioListDenied $script:deniedRules $false})
    Set-ScenarioListDenied $rules $true
    $folderLogged=Wait-Until {@(Get-GovernorRecords (Read-GovernorRecords) 'The running governor could not use saved rules'|Where-Object {$_.folder.exception -ceq 'UnauthorizedAccessException'}).Count -gt 0} 10 250
    Set-ScenarioListDenied $rules $false
    Assert ($null -ne $folderLogged) 'An unreadable rules folder after a damaged rule file is logged'
    Start-Sleep -Seconds 3
    $logged=Read-GovernorRecords
    $sequence=@(Get-GovernorRecords $logged 'The running governor could not use saved rules'|ForEach-Object {$_|ConvertTo-Json -Compress -Depth 5})
    Note 'ruleFailureSequence' $sequence
    $repeats=0
    for($index=1;$index -lt $sequence.Count;$index++){if($sequence[$index] -ceq $sequence[$index-1]){$repeats++}}
    Assert ($repeats -eq 0) 'The same rule failure seen at every check is logged once, not again until it changes'
    Assert-GovernorLogSafe $logged @($script:policyRoot,$ruleB.ruleId,'Rule B')
    Worker 'Pause'|Out-Null
    $resumed=$null;$resumeError=$null
    try {$resumed=Worker 'Resume'} catch {$resumeError=$_.Exception.Message}
    Note 'resumeWithDamagedFile' ([ordered]@{error=$resumeError;running=$(if($resumed){$resumed.worker.hostRunning})})
    Assert ($null -eq $resumeError -and $resumed.worker.hostRunning -eq $true) 'Start governor works while one rule file is damaged'
    Assert ($null -ne (Wait-Field $a 'cpuPriority' 'AboveNormal' 25)) 'The readable rule is applied again after the restart'
    $ruleA=@(Core 'rules-list'|Where-Object {Test-SameText $_.name 'Rule A'})[0]
    $ruleA.enabled=$false
    $off=$null;$offError=$null
    try {$off=Save-Rule $ruleA} catch {$offError=$_.Exception.Message}
    Assert ($null -eq $offError) 'A rule can be turned off while another rule file is damaged'
    $ruleA.enabled=$true
    $on=$null;$onError=$null
    try {$on=Save-Rule $ruleA} catch {$onError=$_.Exception.Message}
    $pathC=Copy-Probe 'RooIndustriesGovernorProbeC.exe' 'c'
    $added=$null;$addError=$null
    try {$added=Save-Rule (New-Rule $pathC @{ioPriority=1} 'Rule C')} catch {$addError=$_.Exception.Message}
    Note 'editsWhileDamaged' ([ordered]@{turnOn=$onError;addRule=$addError})
    Assert ($null -eq $onError -and $null -eq $addError) 'Rules can be turned on and added while another rule file is damaged'
    $c=Start-Probe $pathC
    $settled=Wait-Until {@(Get-Open $c.Id|Where-Object {$_.status -eq 'active'}).Count -gt 0} 15 250
    Assert ($null -ne $settled -and (Read-Field $c 'ioPriority') -eq 1) 'The rule added while a rule file is damaged applies'
    $operation=Join-Path $script:policyParent ('operations\process-'+[Guid]::NewGuid().ToString('N'))
    $preview=Join-Path $operation 'preview.json'
    $journal=Join-Path $operation 'journal.json'
    $unrelated=$null;$unrelatedError=$null
    try {
        Core 'process-preview' @{processId=$c.Id;controls=@{memoryPriority=3};outputPath=$preview}|Out-Null
        $unrelated=Core 'process-apply' @{previewPath=$preview;reviewHash=(Get-FileHash -LiteralPath $preview -Algorithm SHA256).Hash;journalPath=$journal}
    } catch {$unrelatedError=$_.Exception.Message}
    Note 'applyOnceWhileDamaged' ([ordered]@{error=$unrelatedError;status=$(if($unrelated){$unrelated.status})})
    Assert ($null -eq $unrelatedError -and $unrelated.status -eq 'applied' -and (Read-Field $c 'memoryPriority') -eq 3) 'Apply once still works on a setting no readable rule owns while a rule file is damaged'
    Core 'process-restore' @{journalPath=$journal}|Out-Null
    [IO.File]::WriteAllBytes($file,$good)
    Assert ($null -ne (Wait-Field $b 'cpuPriority' 'BelowNormal' 10)) 'Once the file can be read again its rule applies again'
}

function Test-ScenarioPinnedUnreadable {
    $path=Copy-Probe
    $probe=Start-Probe $path
    $rule=New-Rule $path @{cpuPriority='AboveNormal'} 'Pinned unreadable'
    $rule.executableHash=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
    $snapshot=Core 'process-status' @{processId=$probe.Id}
    Note 'pinnedIdentity' $snapshot.identity
    Assert ($snapshot.identity.processId -eq $probe.Id -and (Test-SamePath $snapshot.identity.executablePath $path) -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'The pinned rule names the exact running fixture before read access is denied'
    $script:pinnedPath=$path
    $script:cleanups.Add({Set-ClaimsReadDenied $script:pinnedPath $false})
    Set-ClaimsReadDenied $path $true
    $denied=$false
    try {$opened=[IO.File]::OpenRead($path);$opened.Dispose()} catch {$denied=$true}
    Assert $denied 'The exact pinned executable denies an actual byte read before the governor starts'
    $synced=Use-Rule $rule
    $saved=@(Core 'rules-list'|Where-Object {Test-SameText $_.ruleId $rule.ruleId})
    Note 'pinnedInputs' @{worker=$synced.worker;rule=$saved;summary=(Core 'policy-summary')}
    Assert ($synced.worker.hostRunning -eq $true -and $saved.Count -eq 1 -and $saved[0].enabled -eq $true -and (Test-SamePath $saved[0].executablePath $path) -and (Test-Exact $saved[0].executableHash $rule.executableHash)) 'The live worker reads the exact enabled pinned rule from this fixture root'
    Start-Sleep -Seconds 15
    $beat=Get-Heartbeat
    $issues=@((Get-GovernorState).issues|Where-Object {$_.processId -eq $probe.Id})
    Note 'pinnedUnreadable' ([ordered]@{hashAttempts=$(if($beat){$beat.diagnostics.hashAttempts});issues=$issues})
    Assert ($null -ne $beat -and $beat.diagnostics.hashAttempts -ge 1 -and $beat.diagnostics.hashAttempts -le 7) 'A pinned executable the governor cannot read is retried with growing delays, not on every check'
    Assert ($issues.Count -ge 1 -and $issues[0].kind -eq 'error' -and $issues[0].message -like '*could not be read to check it*' -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'It is reported as unreadable and the app is left unchanged'
    Set-ClaimsReadDenied $path $false
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal' 80)) 'Once the file can be read again the rule applies'
}

function Test-ScenarioDeniedLookups {
    $deniedPath=Copy-Probe 'RooIndustriesGovernorProbe.exe' 'denied' 'RooIndustriesGovernorFixture.exe'
    $denied=Start-Probe $deniedPath '0 1600 0 900' -NoWait
    Start-Sleep -Seconds 2
    Use-Rule (New-Rule $deniedPath @{cpuPriority='AboveNormal'} 'Denied lookups' 'filename')|Out-Null
    Start-Sleep -Seconds 45
    $beat=Get-Heartbeat
    Note 'ownerLookups' $(if($beat){$beat.diagnostics.ownerLookups})
    Assert ($null -ne $beat -and $beat.diagnostics.ownerLookups -eq 1) 'The owner of an app that denies access is looked up once, not at every retry'
}

function Test-ScenarioConflictHoldsField {
    $path=Copy-Probe 'RooIndustriesGovernorFixture.exe' 'fixture' 'RooIndustriesGovernorFixture.exe'
    $fixture=Start-Probe $path '12 1600 30 600' -NoWait
    $started=[Diagnostics.Stopwatch]::StartNew()
    $rule=New-Rule $path @{cpuPriority='AboveNormal'} 'Conflict holds'
    Use-Rule $rule|Out-Null
    Assert ($null -ne (Wait-Field $fixture 'cpuPriority' 'AboveNormal' 6)) 'The rule is applied before the app starts denying access'
    $null=Wait-Until {$started.Elapsed.TotalSeconds -ge 14} 18 500
    $rule.enabled=$false
    Save-Rule $rule|Out-Null
    Worker 'Pause'|Out-Null
    $stuck=@(Get-Open $fixture.Id)
    Assert ($stuck.Count -eq 1 -and $stuck[0].status -eq 'conflict') 'With the rule off and the app denying access the record is kept as a failed restore'
    $null=Wait-Until {$started.Elapsed.TotalSeconds -ge 46} 50 500
    $operation=Join-Path $script:policyParent ('operations\process-'+[Guid]::NewGuid().ToString('N'))
    $preview=Join-Path $operation 'preview.json'
    Core 'process-preview' @{processId=$fixture.Id;controls=@{cpuPriority='Idle'};outputPath=$preview}|Out-Null
    $refusal=$null
    try {Core 'process-apply' @{previewPath=$preview;reviewHash=(Get-FileHash -LiteralPath $preview -Algorithm SHA256).Hash;journalPath=(Join-Path $operation 'journal.json')}|Out-Null} catch {$refusal=$_.Exception.Message}
    Note 'applyOnceWhileHeld' $refusal
    Assert ($refusal -like '*Managed by the governor: cpuPriority*' -and (Read-Field $fixture 'cpuPriority') -eq 'AboveNormal') 'Apply once cannot take a field the governor still has to put back'
    Core 'policy-run' @{durationSeconds=0}|Out-Null
    Assert ((Read-Field $fixture 'cpuPriority') -eq 'Normal' -and @(Get-Open $fixture.Id).Count -eq 0) 'The pending restore then puts back the original value'
}

function Test-ScenarioRuleFailureMoves {
    $path=Copy-Probe
    $probe=Start-Probe $path
    $rule=New-Rule $path @{cpuPriority='AboveNormal'} 'Moving failure rule'
    Use-Rule $rule|Out-Null
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal' 10)) 'The readable rule is applied'
    $rules=Join-Path $script:policyRoot 'rules'
    $good=[IO.File]::ReadAllText((Join-Path $rules ($rule.ruleId+'.json')))
    $put={param([string]$Id,[string[]]$Change)
        $temp=Join-Path $rules ($Id+'.tmp');$target=Join-Path $rules ($Id+'.json')
        [IO.File]::WriteAllText($temp,($good.Replace($rule.ruleId,$Id) -replace $Change[0],$Change[1]),[Text.UTF8Encoding]::new($false))
        if(Test-Path -LiteralPath $target){[IO.File]::Replace($temp,$target,[NullString]::Value,$true)}else{[IO.File]::Move($temp,$target)}}
    $incomplete=@('"schemaVersion"\s*:\s*1','"schemaVersion":2')
    $opaque=@('"controls"\s*:\s*\{','"controls":{"cpuSets":[1],')
    $ids=@('fffffffffffffffffffffffffffffffd','fffffffffffffffffffffffffffffffe','ffffffffffffffffffffffffffffffff')
    & $put $ids[0] $incomplete;& $put $ids[1] $incomplete;& $put $ids[2] $opaque
    $kind='The running governor could not use saved rules'
    $threeRules={@(Get-GovernorRecords (Read-GovernorRecords) $kind|Where-Object {$null -eq $_.folder -and $_.rules -eq 3})}
    $first=Wait-Until {@(& $threeRules|Where-Object {(@($_.failures|ForEach-Object {[string]$_.reason+' '+$_.count}) -join ',') -ceq 'UnsupportedVersion 2,OpaqueCpuSets 1'}).Count -gt 0} 10 250
    $logged=@(& $threeRules).Count
    & $put $ids[1] $opaque
    $again=if($null -ne $first){Wait-Until {@(& $threeRules).Count -gt $logged} 10 250}
    Note 'ruleFailureMoves' @(Get-GovernorRecords (Read-GovernorRecords) $kind|ForEach-Object {$_|ConvertTo-Json -Compress -Depth 5})
    Assert ($null -ne $first -and $null -ne $again) 'A rule failure that moves to another rule at the same total and the same reasons is logged again'
}

function Set-ScenarioDenied([string]$Path,[Security.AccessControl.FileSystemRights]$Rights,[bool]$Denied){
    $directory=[IO.DirectoryInfo]::new($Path)
    $security=$directory.GetAccessControl([Security.AccessControl.AccessControlSections]::Access)
    $rule=[Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.WindowsIdentity]::GetCurrent().User,$Rights,[Security.AccessControl.AccessControlType]::Deny)
    if($Denied){$security.AddAccessRule($rule)}else{[void]$security.RemoveAccessRule($rule)}
    $directory.SetAccessControl($security)
}

function Test-ScenarioRulesFolderHidden {
    $path=Copy-Probe
    $probe=Start-Probe $path
    Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Hidden folder rule')|Out-Null
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal' 10)) 'The rule is applied before its folder is hidden'
    $rules=Join-Path $script:policyRoot 'rules'
    $moved=$rules+'.moved'
    $kind='The running governor could not use saved rules'
    $folders={@(Get-GovernorRecords (Read-GovernorRecords) $kind|Where-Object {$null -ne $_.folder}|ForEach-Object {[string]$_.folder.exception+'/'+$_.folder.win32Error})}
    $script:hiddenRules=@($rules,$moved,$script:policyRoot)
    $script:cleanups.Add({
        Set-ScenarioDenied $script:hiddenRules[0] 'ReadAttributes,ListDirectory' $false
        Set-ScenarioDenied $script:hiddenRules[2] 'ListDirectory' $false
        if([IO.File]::Exists($script:hiddenRules[0])){[IO.File]::Delete($script:hiddenRules[0])}
        if([IO.Directory]::Exists($script:hiddenRules[1])){[IO.Directory]::Move($script:hiddenRules[1],$script:hiddenRules[0])}})
    [IO.Directory]::Move($rules,$moved)
    [IO.File]::WriteAllText($rules,'')
    $asFile=Wait-Until {@(& $folders) -match '^IOException/\d+$'} 15 250
    [IO.File]::Delete($rules)
    [IO.Directory]::Move($moved,$rules)
    $cleared=Wait-Until {(Get-GovernorState).errors.Count -eq 0} 15 250
    Set-ScenarioDenied $rules 'ReadAttributes,ListDirectory' $true
    Set-ScenarioDenied $script:policyRoot 'ListDirectory' $true
    $hidden=-not [IO.Directory]::Exists($rules)
    $denied=Wait-Until {@(& $folders) -contains 'UnauthorizedAccessException/5'} 15 250
    Set-ScenarioDenied $script:policyRoot 'ListDirectory' $false
    Set-ScenarioDenied $rules 'ReadAttributes,ListDirectory' $false
    $logged=Read-GovernorRecords
    Note 'rulesFolderHidden' ([ordered]@{folders=@(& $folders);clearedBetween=($null -ne $cleared);existsWhileDenied=(-not $hidden)})
    Assert ($null -ne $asFile) 'A file where the rules folder belongs is logged as a rules folder failure with its Windows error'
    Assert ($hidden -and $null -ne $denied) 'A rules folder whose attributes cannot be read is logged as an access failure, not read as missing'
    Assert-GovernorLogSafe $logged @($script:policyRoot,'Hidden folder rule')
}

function Set-ScenarioListDenied([string]$Path,[bool]$Denied){
    $directory=[IO.DirectoryInfo]::new($Path)
    $security=$directory.GetAccessControl([Security.AccessControl.AccessControlSections]::Access)
    $rule=[Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.WindowsIdentity]::GetCurrent().User,[Security.AccessControl.FileSystemRights]::ListDirectory,[Security.AccessControl.InheritanceFlags]::None,[Security.AccessControl.PropagationFlags]::None,[Security.AccessControl.AccessControlType]::Deny)
    if($Denied){$security.AddAccessRule($rule)}else{[void]$security.RemoveAccessRule($rule)}
    $directory.SetAccessControl($security)
}

function Test-ScenarioConfigErrorRestoreBackoff {
    $path=Copy-Probe 'RooIndustriesGovernorFixture.exe' 'fixture' 'RooIndustriesGovernorFixture.exe'
    $fixture=Start-Probe $path '12 1600 32 600' -NoWait
    $started=[Diagnostics.Stopwatch]::StartNew()
    Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Config error backoff')|Out-Null
    Assert ($null -ne (Wait-Field $fixture 'cpuPriority' 'AboveNormal' 6)) 'The rule is applied before the app starts denying access'
    $rules=Join-Path $script:policyRoot 'rules'
    $script:deniedRules=$rules
    $script:cleanups.Add({Set-ScenarioListDenied $script:deniedRules $false})
    $null=Wait-Until {$started.Elapsed.TotalSeconds -ge 14} 18 500
    Set-ScenarioListDenied $rules $true
    $configError=Wait-Until {(Get-GovernorState).status -eq 'configurationError'} 30 500
    Note 'secondsToConfigurationError' $(if($configError){[Math]::Round($configError,1)})
    Assert ($null -ne $configError) 'With the rules folder unreadable the governor reports a configuration error after its grace period'
    $logged=Read-GovernorRecords
    Assert (@(Get-GovernorRecords $logged 'The running governor could not use saved rules'|Where-Object {$_.folder.exception -ceq 'UnauthorizedAccessException' -and $_.rules -eq 0}).Count -eq 1) 'The running governor logs the unreadable rules folder once as an access failure'
    Assert-GovernorLogSafe $logged @($script:policyRoot,'Config error backoff')
    $null=Wait-Until {$started.Elapsed.TotalSeconds -ge 49} 55 500
    $stillHeld=[string](Read-Field $fixture 'cpuPriority')
    Note 'fiveSecondsAfterDenialEnded' $stillHeld
    Assert ($stillHeld -eq 'AboveNormal') 'Restores that keep failing are retried with growing delays, not every half second'
    $restored=Wait-Until {(Read-Field $fixture 'cpuPriority') -eq 'Normal'} 30 500
    Note 'secondsToRestore' $(if($restored){[Math]::Round($restored,1)})
    Assert ($null -ne $restored) 'The setting is put back once a retry succeeds'
    Set-ScenarioListDenied $rules $false
    Assert ($null -ne (Wait-Until {(Get-GovernorState).status -eq 'running'} 20 500)) 'The governor goes back to running once the rules can be read'
}
