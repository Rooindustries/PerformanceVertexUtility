function ConvertTo-HardeningUtc($Value){
    if($Value -is [DateTime]){return $Value.ToUniversalTime()}
    return [DateTime]::Parse([string]$Value,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
}

function Assert-HardeningRefused([scriptblock]$Action,[string]$Expected,[string]$Message){
    $text=$null
    try {& $Action|Out-Null} catch {$text=$_.Exception.Message}
    Note ('refusal: '+$Message) $text
    Assert ($null -ne $text -and $text -like ('*'+$Expected+'*')) $Message
}

function Suspend-HardeningWorker([Diagnostics.Process]$Worker){
    [RooIndustriesGovernorScenarioOracle]::Suspend($Worker.Handle)
    $script:cleanups.Add({try {[RooIndustriesGovernorScenarioOracle]::Resume($Worker.Handle)} catch {}}.GetNewClosure())
}

function Test-ScenarioSaveWaitsForRulesLock {
    Save-Rule (New-Rule (Copy-Probe 'RooIndustriesGovernorLockSeed.exe' 'seed') @{cpuPriority='AboveNormal'} 'Seed rule')|Out-Null
    $first=New-Rule (Copy-Probe 'RooIndustriesGovernorLockFirst.exe' 'first') @{cpuPriority='BelowNormal'} 'First rule'
    $second=New-Rule (Copy-Probe 'RooIndustriesGovernorLockSecond.exe' 'second') @{ioPriority=1} 'Second rule'
    $lock=Join-Path $script:policyRoot 'rules-write.lock'
    $firstCall=Invoke-HostLater 'rule-save' @{rule=$first} @{ROO_INDUSTRIES_TEST_LOCKED_PAUSE_MS='6000'}
    $held=Wait-Until {Test-Path -LiteralPath $lock} 30 20
    Assert ($null -ne $held) 'The first save is holding the rules lock inside its pause'
    $secondCall=Invoke-HostLater 'rule-save' @{rule=$second}
    $firstResult=Read-HostLater $firstCall
    $secondResult=Read-HostLater $secondCall
    $firstSeconds=($firstCall.process.ExitTime-$firstCall.process.StartTime).TotalSeconds
    $secondSeconds=($secondCall.process.ExitTime-$secondCall.process.StartTime).TotalSeconds
    $names=@(Core 'rules-list'|ForEach-Object {$_.name})
    Note 'saveWaitsForRulesLock' ([ordered]@{first=$firstResult.status;firstError=$firstResult.error.message;firstSeconds=[Math]::Round($firstSeconds,1);second=$secondResult.status;secondError=$secondResult.error.message;secondSeconds=[Math]::Round($secondSeconds,1);rules=$names})
    Assert ($firstSeconds -ge 5) 'The pause really kept the first save inside the rules lock for about six seconds'
    Assert ($secondResult.status -eq 'completed') 'A second save that arrives while the first holds the rules lock completes instead of failing'
    Assert ($secondSeconds -ge 3) 'The second save waited for the first one to release the lock'
    Assert ($firstResult.status -eq 'completed' -and (Test-Path -LiteralPath (Join-Path $script:policyRoot ('rules\'+$first.ruleId+'.json'))) -and (Test-Path -LiteralPath (Join-Path $script:policyRoot ('rules\'+$second.ruleId+'.json')))) 'Both rule files exist'
    Assert ((Test-Listed $names 'First rule') -and (Test-Listed $names 'Second rule')) 'Both rules are listed'
}

function Test-ScenarioSaveLockWaitBounded {
    Save-Rule (New-Rule (Copy-Probe 'RooIndustriesGovernorBoundSeed.exe' 'seed') @{cpuPriority='AboveNormal'} 'Seed rule')|Out-Null
    $rule=New-Rule (Copy-Probe 'RooIndustriesGovernorBound.exe' 'bound') @{cpuPriority='BelowNormal'} 'Bounded wait'
    $lock=Join-Path $script:policyRoot 'rules-write.lock'
    $hold=[IO.FileStream]::new($lock,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None,4096,[IO.FileOptions]::DeleteOnClose)
    $script:cleanups.Add({try {$hold.Dispose()} catch {}}.GetNewClosure())
    $call=Invoke-HostLater 'rule-save' @{rule=$rule}
    $result=Read-HostLater $call
    $seconds=($call.process.ExitTime-$call.process.StartTime).TotalSeconds
    Note 'saveLockWaitBounded' ([ordered]@{status=$result.status;error=$result.error.message;seconds=[Math]::Round($seconds,1)})
    Assert ($result.status -eq 'failed' -and $result.error.message -like '*Another rule change is still running. Try again in a moment.*') 'A save that cannot get the rules lock says another rule change is still running'
    Assert ($seconds -ge 44 -and $seconds -lt 58) 'The save waited about 45 seconds for the lock before giving up'
    Assert (-not (Test-Path -LiteralPath (Join-Path $script:policyRoot ('rules\'+$rule.ruleId+'.json')))) 'The refused rule was not saved'
    $hold.Dispose()
    $saved=Save-Rule $rule
    Assert ($null -ne $saved -and (Test-Path -LiteralPath (Join-Path $script:policyRoot ('rules\'+$rule.ruleId+'.json'))) -and -not (Test-Path -LiteralPath $lock)) 'Once the lock is free the same save works and leaves no lock behind'
}

function Test-ScenarioHeartbeatLeftovers {
    $path=Copy-Probe
    $probe=Start-Probe $path
    Save-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Heartbeat leftovers')|Out-Null
    $old=@(1..3|ForEach-Object {Join-Path $script:policyRoot ('heartbeat.json.'+[Guid]::NewGuid().ToString('N')+'.tmp')})
    $fresh=Join-Path $script:policyRoot ('heartbeat.json.'+[Guid]::NewGuid().ToString('N')+'.tmp')
    $notGuid=Join-Path $script:policyRoot 'heartbeat.json.not-a-guid.tmp'
    $other=Join-Path $script:policyRoot ('host.json.'+[Guid]::NewGuid().ToString('N')+'.tmp')
    foreach($file in $old+@($notGuid,$other)){
        [IO.File]::WriteAllText($file,'{"torn":',[Text.UTF8Encoding]::new($false))
        [IO.File]::SetLastWriteTimeUtc($file,[DateTime]::UtcNow.AddMinutes(-10))
    }
    [IO.File]::WriteAllText($fresh,'{"torn":',[Text.UTF8Encoding]::new($false))
    Worker 'Sync'|Out-Null
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal' 15)) 'The rule is applied'
    $first=$null
    $null=Wait-Until {$script:beat=Get-Heartbeat;$null -ne $script:beat} 15
    $first=$script:beat
    Assert ($null -ne $first) 'The governor writes a heartbeat'
    $advanced=Wait-Until {$latest=Get-Heartbeat;$null -ne $latest -and [int64]$latest.tick -gt [int64]$first.tick} 10
    $second=$null
    $null=Wait-Until {$script:beat=Get-Heartbeat;$null -ne $script:beat -and [int64]$script:beat.tick -gt [int64]$first.tick+3000} 12
    $second=$script:beat
    $left=@(Get-ChildItem -LiteralPath $script:policyRoot -File -Filter 'heartbeat.json.*.tmp'|ForEach-Object {$_.FullName})
    Note 'heartbeatLeftovers' ([ordered]@{left=@($left|ForEach-Object {Split-Path $_ -Leaf});firstTick=$first.tick;secondTick=$(if($second){$second.tick})})
    Assert (@($old|Where-Object {Test-Path -LiteralPath $_}).Count -eq 0) 'Heartbeat temporary files older than a minute are removed when the governor starts'
    Assert ((Test-Path -LiteralPath $fresh) -and (Test-Path -LiteralPath $notGuid) -and (Test-Path -LiteralPath $other)) 'A new temporary file, a file that is not a heartbeat temporary and another file''s temporary are left alone'
    Assert ($left.Count -eq 2) 'The heartbeat does not leave temporary files of its own beside the two that were kept'
    Assert ($null -ne $advanced -and $null -ne $second -and [int64]$second.tick -gt [int64]$first.tick+3000) 'The heartbeat keeps advancing every few seconds'
    $status=Core 'policy-status'
    Assert ($status.hostRunning -eq $true -and -not $status.error) 'The status reader accepts the heartbeat file as written'
}

function Test-ScenarioSleepGap {
    $path=Copy-Probe
    $probe=Start-Probe $path
    Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Sleep gap')|Out-Null
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'The rule is applied'
    $worker=Get-WorkerProcess
    $discount=Join-Path $script:policyRoot 'clock-discount.request'
    Suspend-HardeningWorker $worker
    Start-Sleep -Seconds 17
    $control=Core 'policy-status'
    Note 'frozenWithoutDiscount' ([ordered]@{running=$control.hostRunning;error=$control.error})
    Assert ($control.hostRunning -eq $true -and [string]$control.error -like '*heartbeat is stale*') 'Control: a governor frozen for 17 seconds is reported as not answering when the clock counts all of that time'
    [RooIndustriesGovernorScenarioOracle]::Resume($worker.Handle)
    Assert ($null -ne (Wait-Until {$s=Core 'policy-status';$s.hostRunning -eq $true -and -not $s.error} 15 300)) 'Control: the heartbeat resumes after the freeze'
    $before=$null
    $null=Wait-Until {$script:beat=Get-Heartbeat;$null -ne $script:beat} 10
    $before=$script:beat
    $frozen=[Diagnostics.Stopwatch]::StartNew()
    [RooIndustriesGovernorScenarioOracle]::Suspend($worker.Handle)
    Start-Sleep -Seconds 17
    $frozenMs=[int]$frozen.ElapsedMilliseconds
    [IO.File]::WriteAllText($discount,[string]($frozenMs-1500),[Text.UTF8Encoding]::new($false))
    Start-Sleep -Milliseconds 500
    $gap=Core 'policy-status'
    Note 'frozenWithDiscount' ([ordered]@{frozenMs=$frozenMs;discountMs=($frozenMs-1500);running=$gap.hostRunning;error=$gap.error})
    Assert ($gap.hostRunning -eq $true -and -not $gap.error) 'After a gap of 17 seconds of which the unbiased clock counted only about 1.5 seconds the governor is not reported as not answering'
    [RooIndustriesGovernorScenarioOracle]::Resume($worker.Handle)
    $reports=New-Object System.Collections.Generic.List[string]
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while($clock.Elapsed.TotalSeconds -lt 6){
        $status=Core 'policy-status'
        if($status.hostRunning -ne $true -or $status.error){$reports.Add([string]([Math]::Round($clock.Elapsed.TotalSeconds,1))+' s: '+$status.hostRunning+' '+$status.error)}
        Start-Sleep -Milliseconds 300
    }
    Note 'reportsAfterWake' @($reports)
    Assert ($reports.Count -eq 0) 'Right after the gap the governor is never reported as not answering'
    $after=$null
    $null=Wait-Until {$script:beat=Get-Heartbeat;$null -ne $script:beat -and [int64]$script:beat.tick -gt [int64]$before.tick} 10
    $after=$script:beat
    Assert ($null -ne $after -and [int64]$after.tick -gt [int64]$before.tick) 'The heartbeat clock moved forward across the gap'
    Set-Field $probe 'cpuPriority' 'Idle'
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal' 15)) 'The rule is still enforced after the gap'
}

function Test-ScenarioHostStateUnknownStatus {
    $pathA=Copy-Probe 'RooIndustriesGovernorStatusA.exe' 'a'
    $pathB=Copy-Probe 'RooIndustriesGovernorStatusB.exe' 'b'
    $pathC=Copy-Probe 'RooIndustriesGovernorStatusC.exe' 'c'
    $a=Start-Probe $pathA;$b=Start-Probe $pathB;$c=Start-Probe $pathC
    Save-Rule (New-Rule $pathA @{cpuPriority='AboveNormal'} 'Status A')|Out-Null
    $synced=Use-Rule (New-Rule $pathB @{cpuPriority='AboveNormal'} 'Status B')
    Assert ($null -ne (Wait-Until {(Read-Field $a 'cpuPriority') -eq 'AboveNormal' -and (Read-Field $b 'cpuPriority') -eq 'AboveNormal'} 15)) 'Both rules are applied'
    $statePath=Join-Path $script:policyRoot 'host.json'
    $log=Join-Path $script:policyRoot 'logs\governor.log'
    $script:cleanups.Add({
        try {
            $repair=(Read-RooIndustriesOperationJson $statePath).data
            foreach($instance in @($repair.instances|Where-Object {$_.status -eq 'weird'})){$instance.status='expired'}
            Write-RooIndustriesOperationJson $repair $statePath
        } catch {}
    }.GetNewClosure())
    Disable-ScheduledTask -TaskName $synced.taskName|Out-Null
    $worker=Get-WorkerProcess
    $worker.Kill();$worker.WaitForExit()
    $state=(Read-RooIndustriesOperationJson $statePath).data
    $count=@($state.instances).Count
    $weird=@($state.instances|Where-Object {$_.process.processId -eq $b.Id})[0]
    $weird.status='weird'
    Write-RooIndustriesOperationJson $state $statePath
    Set-Field $b 'cpuPriority' 'Idle'
    $memoryBefore=Read-Field $c 'memoryPriority'
    Enable-ScheduledTask -TaskName $synced.taskName|Out-Null
    Start-ScheduledTask -TaskName $synced.taskName
    Start-Sleep -Seconds 8
    $status=Core 'policy-status'
    $after=(Read-RooIndustriesOperationJson $statePath).data
    $kept=@($after.instances|Where-Object {$_.process.processId -eq $b.Id})
    $text=if(Test-Path -LiteralPath $log){[IO.File]::ReadAllText($log)}else{''}
    Note 'unknownStatus' ([ordered]@{running=$status.hostRunning;records=@($after.instances).Count;recordStatus=$(if($kept.Count -gt 0){$kept[0].status});priority=(Read-Field $b 'cpuPriority');log=$text})
    Assert ($status.hostRunning -ne $true) 'The governor does not start while a saved record has an unknown status'
    Assert ((Read-Field $b 'cpuPriority') -eq 'Idle') 'The app named by the unknown record is not enforced'
    Assert ($kept.Count -eq 1 -and $kept[0].status -eq 'weird' -and @($after.instances).Count -eq $count) 'The record is left as it was and no record is added'
    $logged=Read-GovernorRecords
    Assert (@(Get-GovernorRecords $logged 'The governor did not start because its saved state could not be used'|Where-Object {$_.failure.reason -ceq 'UnknownStatus'}).Count -gt 0) 'The refusal is written to the governor log with its reason'
    Assert-GovernorLogSafe $logged @($script:policyRoot)
    $refusal=$null
    try {Core 'policy-run' @{durationSeconds=0}|Out-Null} catch {$refusal=$_.Exception.Message}
    Note 'putBack' $refusal
    Assert ($refusal -like '*unknown status*') 'Put settings back is refused for the same reason instead of acting on a record it cannot read'
    $operation=Join-Path $script:policyParent ('operations\process-'+[Guid]::NewGuid().ToString('N'))
    $preview=Join-Path $operation 'preview.json'
    $journal=Join-Path $operation 'journal.json'
    Core 'process-preview' @{processId=$c.Id;controls=@{memoryPriority=3};outputPath=$preview}|Out-Null
    $applied=Core 'process-apply' @{previewPath=$preview;reviewHash=(Get-FileHash -LiteralPath $preview -Algorithm SHA256).Hash;journalPath=$journal}
    Assert ($applied.status -eq 'applied' -and (Read-Field $c 'memoryPriority') -eq 3) 'Apply once still works on another app while the state holds the unknown record'
    $restored=Core 'process-restore' @{journalPath=$journal}
    Assert ($restored.status -eq 'restored' -and (Read-Field $c 'memoryPriority') -eq $memoryBefore) 'Undo of that change still works'
    $repair=(Read-RooIndustriesOperationJson $statePath).data
    $repair.schemaVersion=2
    Write-RooIndustriesOperationJson $repair $statePath
    try {Core 'policy-run' @{durationSeconds=0}|Out-Null} catch {}
    Assert (@(Get-GovernorRecords (Read-GovernorRecords) 'The governor did not start because its saved state could not be used'|Where-Object {$_.failure.reason -ceq 'UnsupportedVersion'}).Count -gt 0) 'A saved state from an unsupported version is logged with that reason'
    $repair.schemaVersion=1
    foreach($instance in @($repair.instances|Where-Object {$_.status -eq 'weird'})){$instance.status='active'}
    Write-RooIndustriesOperationJson $repair $statePath
    Start-ScheduledTask -TaskName $synced.taskName
    Assert ($null -ne (Wait-Until {(Core 'policy-status').hostRunning -eq $true} 25 500)) 'Once the record has a known status the governor starts again'
    Worker 'Pause'|Out-Null
    Note 'afterPause' ([ordered]@{a=(Read-Field $a 'cpuPriority');b=(Read-Field $b 'cpuPriority');openA=@(Get-Open $a.Id).Count;openB=@(Get-Open $b.Id).Count})
    Assert ((Read-Field $a 'cpuPriority') -eq 'Normal' -and (Read-Field $b 'cpuPriority') -eq 'Normal' -and @(Get-Open $a.Id).Count -eq 0 -and @(Get-Open $b.Id).Count -eq 0) 'Put settings back then restores every app that the records cover'
}

function Test-ScenarioHostStateReloadFails {
    Save-Rule (New-Rule (Copy-Probe) @{cpuPriority='AboveNormal'} 'Reload rule')|Out-Null
    $statePath=Join-Path $script:policyRoot 'host.json'
    $pause=Join-Path $script:policyRoot 'state-reload-pause.request'
    $script:cleanups.Add({Remove-Item -LiteralPath $statePath,$pause -Force -ErrorAction SilentlyContinue}.GetNewClosure())
    Core 'policy-run' @{durationSeconds=0}|Out-Null
    $saved=(Read-RooIndustriesOperationJson $statePath).data
    $breaks=[ordered]@{
        json={[IO.File]::WriteAllText($statePath,'not json',[Text.UTF8Encoding]::new($false))}
        version={$saved.schemaVersion=2;Write-RooIndustriesOperationJson $saved $statePath;$saved.schemaVersion=1}
        owner={$owner=$saved.owner;$saved.owner=@{machine=$owner.machine;userSid='S-1-5-21-1-2-3-4001'};Write-RooIndustriesOperationJson $saved $statePath;$saved.owner=$owner}
    }
    $results=[ordered]@{}
    foreach($name in $breaks.Keys){
        Write-RooIndustriesOperationJson $saved $statePath
        [IO.File]::WriteAllText($pause,'15000')
        $call=Invoke-HostLater 'policy-run' @{durationSeconds=0}
        Assert ($null -ne (Wait-Until {-not (Test-Path -LiteralPath $pause)} 20 20)) ('The governor loaded its saved state and paused before loading it again ('+$name+')')
        & $breaks[$name]
        $results[$name]=Read-HostLater $call
    }
    $logged=Read-GovernorRecords
    $reloads=@(Get-GovernorRecords $logged 'The governor stopped because its saved state could not be reloaded')
    Note 'stateReload' ([ordered]@{status=@($results.Values|ForEach-Object {$_.status});log=$logged.text})
    Assert (@($results.Values|Where-Object {$null -eq $_ -or $_.status -eq 'completed'}).Count -eq 0) 'The run still fails when its saved state cannot be loaded again'
    Assert (@($reloads|Where-Object {$_.failure.exception -ceq 'JsonException' -and $null -ne $_.failure.hResult -and $null -eq $_.failure.reason}).Count -eq 1 -and @(Get-GovernorRecords $logged 'The governor did not start because its saved state could not be used').Count -eq 0) 'The failed reload is written to the governor log as a JSON failure'
    Assert (@($reloads|Where-Object {$_.failure.reason -ceq 'UnsupportedVersion'}).Count -eq 1 -and @($reloads|Where-Object {$_.failure.reason -ceq 'OtherOwner'}).Count -eq 1) 'A reload of a state from an unsupported version and one of another owner each carry their own reason'
    Assert-GovernorLogSafe $logged @($script:policyRoot,'Reload rule')
}

function Test-ScenarioRuleFileDamagedLogged {
    Save-Rule (New-Rule (Copy-Probe 'RooIndustriesGovernorDamagedValid.exe' 'valid') @{cpuPriority='AboveNormal'} 'Readable rule')|Out-Null
    $id=[Guid]::NewGuid().ToString('N')
    $damaged=Join-Path $script:policyRoot ('rules\'+$id+'.json')
    [IO.File]::WriteAllText($damaged,'{"schemaVersion":1,"ruleId":',[Text.UTF8Encoding]::new($false))
    $log=Join-Path $script:policyRoot 'logs\governor.log'
    $probe=Start-Probe (Copy-Probe 'RooIndustriesGovernorDamagedProbe.exe' 'probe')
    $operation=Join-Path $script:policyParent ('operations\process-'+[Guid]::NewGuid().ToString('N'))
    $preview=Join-Path $operation 'preview.json'
    $journal=Join-Path $operation 'journal.json'
    Core 'process-preview' @{processId=$probe.Id;controls=@{memoryPriority=3};outputPath=$preview}|Out-Null
    $applied=Core 'process-apply' @{previewPath=$preview;reviewHash=(Get-FileHash -LiteralPath $preview -Algorithm SHA256).Hash;journalPath=$journal}
    $text=if(Test-Path -LiteralPath $log){[IO.File]::ReadAllText($log)}else{''}
    Note 'damagedRuleLog' ([ordered]@{status=$applied.status;log=$text})
    Assert ($applied.status -eq 'applied' -and (Read-Field $probe 'memoryPriority') -eq 3) 'Apply once on an app no readable rule owns still works while one rule file is damaged'
    $logged=Read-GovernorRecords
    Note 'damagedRuleRecords' @($logged.records|ForEach-Object {$_.kind})
    Assert (@(@(Get-GovernorRecords $logged 'Skipped damaged saved rules')+@(Get-GovernorRecords $logged 'Skipped damaged saved rules while checking which process settings the governor manages')|Where-Object {$_.rules -ge 1}).Count -gt 0) 'The skipped rule is counted in the governor log when the ownership check reads the rules'
    Assert (@(Get-GovernorRecords $logged 'Skipped damaged saved rules'|Where-Object {$_.rules -ge 1 -and $_.failures[0].exception -ceq 'JsonException'}).Count -gt 0) 'The governor logs the damaged rule as a JSON failure'
    Assert-GovernorLogSafe $logged @($script:policyRoot,$id)
    Core 'process-restore' @{journalPath=$journal}|Out-Null
}

function Test-ScenarioDamagedFileReasons {
    $member='QuillReasonMember'
    $utf8=[Text.UTF8Encoding]::new($false)
    $damaged=@('null',('{"schemaVersion":1,"'+$member+'":1,"'+$member+'":1}'))
    Save-Rule (New-Rule (Copy-Probe 'RooIndustriesGovernorReasonsFirst.exe' 'first') @{cpuPriority='AboveNormal'} 'Reason rule')|Out-Null
    $rules=Join-Path $script:policyRoot 'rules'
    foreach($text in $damaged){
        [IO.File]::WriteAllText((Join-Path $rules ([Guid]::NewGuid().ToString('N')+'.json')),$text,$utf8)
        $session=Join-Path $script:policyParent ('operations\game-session-'+[Guid]::NewGuid().ToString('N')+'\session')
        [IO.Directory]::CreateDirectory($session)|Out-Null
        [IO.File]::WriteAllText((Join-Path $session 'session.json'),$text,$utf8)
    }
    Save-Rule (New-Rule (Copy-Probe 'RooIndustriesGovernorReasonsSecond.exe' 'second') @{cpuPriority='AboveNormal'} 'Reason rule')|Out-Null
    $statePath=Join-Path $script:policyRoot 'host.json'
    try {
        foreach($text in $damaged){
            [IO.File]::WriteAllText($statePath,$text,$utf8)
            try {Core 'policy-run' @{durationSeconds=0}|Out-Null} catch {}
        }
    } finally {[IO.File]::Delete($statePath)}
    $logged=Read-GovernorRecords
    $ruleReasons=@(Get-GovernorRecords $logged 'Skipped damaged saved rules'|ForEach-Object {(@($_.failures|ForEach-Object {$_.reason}|Sort-Object) -join ',')})
    $sessionReasons=(@(Get-GovernorRecords $logged 'Skipped a game session that could not be read'|ForEach-Object {$_.failure.reason}|Sort-Object -Unique) -join ',')
    $stateReasons=(@(Get-GovernorRecords $logged 'The governor did not start because its saved state could not be used'|ForEach-Object {$_.failure.reason}|Sort-Object -Unique) -join ',')
    Note 'damagedFileReasons' ([ordered]@{rules=$ruleReasons;sessions=$sessionReasons;states=$stateReasons;log=$logged.text})
    Assert ($ruleReasons.Count -gt 0 -and @($ruleReasons|Where-Object {$_ -cne 'DuplicateMember,EmptyDocument'}).Count -eq 0) 'Two saved rules damaged for different reasons are logged as two failures, each with its reason code'
    Assert ($sessionReasons -ceq 'DuplicateMember,EmptyDocument') 'A game session file holding no JSON value and one with a repeated member are logged with different reason codes'
    Assert ($stateReasons -ceq 'DuplicateMember,EmptyDocument') 'A governor state holding no JSON value and one with a repeated member are logged with different reason codes'
    Assert-GovernorLogSafe $logged @($script:policyParent,$member,'Reason rule')
}

function Test-ScenarioRuleValueReasons {
    Save-Rule (New-Rule (Copy-Probe 'RooIndustriesGovernorValueFirst.exe' 'first') @{cpuPriority='AboveNormal'} 'Readable rule')|Out-Null
    $path=Copy-Probe 'RooIndustriesGovernorValueRule.exe' 'values'
    foreach($controls in @(@{cpuPriority='Fastest'},@{ioPriority=9},@{executionQoS=$null},@{cpuPriority='Realtime'},@{gpuPriority=5})){
        $rule=New-Rule $path $controls 'Value rule'
        $rule.revision=[Guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText((Join-Path $script:policyRoot ('rules\'+$rule.ruleId+'.json')),($rule|ConvertTo-Json -Depth 8),[Text.UTF8Encoding]::new($false))
    }
    Save-Rule (New-Rule (Copy-Probe 'RooIndustriesGovernorValueSecond.exe' 'second') @{cpuPriority='AboveNormal'} 'Readable rule')|Out-Null
    $logged=Read-GovernorRecords
    $reasons=@(Get-GovernorRecords $logged 'Skipped damaged saved rules'|ForEach-Object {(@($_.failures|ForEach-Object {$_.reason}|Sort-Object) -join ',')})
    Note 'ruleValueReasons' ([ordered]@{reasons=$reasons;log=$logged.text})
    Assert ($reasons.Count -gt 0 -and @($reasons|Where-Object {$_ -cne 'InvalidCpuPriority,IoPriorityRange,NoQosState,RealtimeCpuPriority,RealtimeGpuPriority'}).Count -eq 0) 'Saved rules refused for an unknown CPU priority, an I/O priority out of range, a missing QoS state, real-time CPU and real-time GPU are logged as five failures, each with its own reason code'
    Assert-GovernorLogSafe $logged @($script:policyParent,'Value rule')
}

function Write-SessionState([string]$Preview,[string]$PreviewPath,[string]$Hash,[int]$Version=1,[string]$Games='[]',[string]$Root=(Join-Path $script:policyParent ('operations\game-session-'+[Guid]::NewGuid().ToString('N')+'\session'))){
    $root=$Root
    [IO.Directory]::CreateDirectory($root)|Out-Null
    $state='{"schemaVersion":'+$Version+',"preview":'+$Preview+',"previewPath":'+(ConvertTo-Json $PreviewPath)+',"reviewHash":"'+$Hash+'","host":{"processId":4,"creationTimeFileTimeUtc":"1","executablePath":"C:\\Windows\\notepad.exe"},'+
        '"status":"stopped","registryStatus":"unchanged","jobStatus":"none","desiredAffinity":{"group":0,"mask":"1"},"launcherJournal":null,"games":'+$Games+',"errors":[],"updatedAtUtc":"2026-12-07T10:00:00Z"}'
    [IO.File]::WriteAllText((Join-Path $root 'session.json'),$state,[Text.UTF8Encoding]::new($false))
}

function Get-SkippedSessions([string]$Name){
    $unrelated=New-Rule (Copy-Probe ('RooIndustriesGovernor'+$Name+'.exe') $Name) @{cpuPriority='AboveNormal'} 'Session reason rule'
    Save-Rule $unrelated|Out-Null
    $logged=Read-GovernorRecords
    return [pscustomobject]@{logged=$logged;failures=@(Get-GovernorRecords $logged 'Skipped a game session that could not be read'|Where-Object {$_.ruleId -ceq $unrelated.ruleId}|ForEach-Object {$_.failure})}
}

function Test-ScenarioSessionReasons {
    $context=New-GameContext
    $session=New-GameSession $context
    $preview=[IO.File]::ReadAllText($session.file)
    $unknown=([regex]'"controls":\s*\{').Replace($preview,'"controls": {"unknownControl": 1, ',1)
    $cases=@(@($preview,'',$session.hash),@($unknown,$session.file,$session.hash),@($preview,$session.file,('0'*64)))
    foreach($case in $cases){Write-SessionState $case[0] $case[1] $case[2]}
    $skipped=Get-SkippedSessions 'SessionReasons'
    $logged=$skipped.logged
    $reasons=(@($skipped.failures|ForEach-Object {$_.reason}|Sort-Object) -join ',')
    Note 'sessionReasons' ([ordered]@{reasons=$reasons;log=$logged.text})
    Assert ($reasons -ceq 'IncompleteSessionState,ReviewedBytesChanged,UnknownSessionControl') 'Game sessions with incomplete recovery state, an unknown control and changed reviewed bytes are logged with three different reason codes'
    Assert-GovernorLogSafe $logged @($script:policyParent,'Session reason rule')
}

function Test-ScenarioSessionVersionReasons {
    $context=New-GameContext
    $session=New-GameSession $context
    $preview=[IO.File]::ReadAllText($session.file)
    Write-SessionState $preview $session.file $session.hash 2
    Write-SessionState (([regex]'"schemaVersion":\s*1').Replace($preview,'"schemaVersion": 2',1)) $session.file $session.hash
    Write-SessionState (([regex]'"gameLength":\s*\d+').Replace($preview,'"gameLength": 1',1)) $session.file $session.hash
    $skipped=Get-SkippedSessions 'SessionVersions'
    $reasons=(@($skipped.failures|ForEach-Object {$_.reason}|Sort-Object) -join ',')
    Note 'sessionVersionReasons' ([ordered]@{reasons=$reasons;log=$skipped.logged.text})
    Assert ($reasons -ceq 'SessionSourceChanged,UnsupportedVersion,UnsupportedVersion') 'A game session from another version, one whose preview is from another version, and one whose preview changed are each logged with the code for their own cause'
    Assert-GovernorLogSafe $skipped.logged @($script:policyParent,'Session reason rule')
    $next=([regex]'"schemaVersion":\s*1').Replace($preview,'"schemaVersion": 2',1)
    Write-SessionState (([regex]'"gameHash":\s*"[0-9A-Fa-f]*"').Replace($next,'"gameHash": ""',1)) $session.file $session.hash
    Write-SessionState $preview $session.file $session.hash 2 '[],"future":1'
    Write-SessionState (([regex]'"controls":\s*\{').Replace($next,'"future": 1, "controls": {',1)) $session.file $session.hash
    $source=Join-Path $script:policyParent ('reviewed-'+[Guid]::NewGuid().ToString('N')+'.json')
    [IO.File]::WriteAllText($source,$next,[Text.UTF8Encoding]::new($false))
    Write-SessionState $preview $source (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash
    $broken=Get-SkippedSessions 'SessionVersionsBroken'
    $reasons=(@($broken.failures|ForEach-Object {$_.reason}|Sort-Object) -join ',')
    Note 'sessionVersionsBroken' ([ordered]@{reasons=$reasons;log=$broken.logged.text})
    Assert ($reasons -ceq ('SessionSourceChanged,'+((1..6|ForEach-Object {'UnsupportedVersion'}) -join ','))) 'A game session or preview from another version that is also broken in another way, and one whose reviewed source is from another version, are logged as from another version'
    Assert-GovernorLogSafe $broken.logged @($script:policyParent,'Session reason rule')
}

function Test-ScenarioVersionedReads {
    $context=New-GameContext
    $session=New-GameSession $context
    $preview=[IO.File]::ReadAllText($session.file)
    $other=([regex]'"schemaVersion":\s*1').Replace($preview,'"schemaVersion": 2',1)
    $utf8=[Text.UTF8Encoding]::new($false)
    $folder=Join-Path $script:policyParent ('operations\game-session-'+[Guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory((Join-Path $folder 'session'))|Out-Null
    $unnamed=Join-Path $folder 'unnamed.json'
    [IO.File]::WriteAllText($unnamed,([regex]'"gameHash":\s*"[0-9A-Fa-f]*"').Replace($other,'"gameHash": ""',1),$utf8)
    $hash=(Get-FileHash -LiteralPath $unnamed -Algorithm SHA256).Hash
    $refusal={param($Action,$Values) try {Core $Action $Values|Out-Null;'read'} catch {[string]$_.Exception.Message}}
    $checked=& $refusal 'protected-session-check' @{previewPath=$unnamed;reviewHash=$hash}
    $started=& $refusal 'protected-session-run' @{previewPath=$unnamed;reviewHash=$hash;sessionRoot=(Join-Path $folder 'session');durationSeconds=0}
    $missing=Join-Path $folder 'recovered.json'
    $temporary=$missing+'.'+[Guid]::NewGuid().ToString('N')+'.tmp'
    [IO.File]::WriteAllText($temporary,([regex]'"controls":\s*\{').Replace($other,'"future": 1, "controls": {',1),$utf8)
    [IO.File]::SetLastWriteTimeUtc($temporary,[DateTime]::UtcNow.AddMinutes(-1))
    $recovered=& $refusal 'protected-session-check' @{previewPath=$missing;reviewHash=(Get-FileHash -LiteralPath $temporary -Algorithm SHA256).Hash}
    $root=Join-Path $script:policyParent ('operations\game-session-'+[Guid]::NewGuid().ToString('N')+'\session')
    [IO.Directory]::CreateDirectory($root)|Out-Null
    $reviewed=Join-Path $root 'reviewed-preview.json'
    [IO.File]::WriteAllText($reviewed,$other,$utf8)
    Write-SessionState $preview $reviewed (Get-FileHash -LiteralPath $reviewed -Algorithm SHA256).Hash 1 '[]' $root
    $rule=New-Rule $context.game @{gpuPriority=2} 'Session fallback rule'
    $saved=try {Save-Rule $rule|Out-Null;'read'} catch {[string]$_.Exception.Message}
    $logged=Read-GovernorRecords
    $skipped=@(Get-GovernorRecords $logged 'Skipped a game session that could not be read'|Where-Object {$_.ruleId -ceq $rule.ruleId}|ForEach-Object {[string]$_.failure.reason})
    $conflicts=@(Get-GovernorRecords $logged 'Refused a rule change because a game session controls the same settings'|Where-Object {$_.ruleId -ceq $rule.ruleId})
    Note 'versionedReads' ([ordered]@{checked=$checked;started=$started;recovered=$recovered;saved=$saved;skipped=$skipped;conflicts=$conflicts.Count;log=$logged.text})
    $refused='The saved data is from another version.'
    Assert ($checked -ceq $refused -and $started -ceq $refused) 'A game session preview from another version with no game identity is refused as from another version when it is checked and when a session starts from it'
    Assert ($recovered -ceq $refused) 'A leftover copy of a missing preview that is from another version and holds an unknown field is refused as from another version, not as missing'
    Assert ($saved -ceq 'read' -and ($skipped -join ',') -ceq 'UnsupportedVersion' -and $conflicts.Count -eq 0) 'A rule save skips a game session whose reviewed preview is from another version, logs it as from another version and claims none of its settings'
    Assert-GovernorLogSafe $logged @($script:policyParent,'Session fallback rule')
}

function Test-ScenarioSessionReadbackErrors {
    $context=New-GameContext
    $session=New-GameSession $context
    $preview=[IO.File]::ReadAllText($session.file)
    $message='QuillReadbackMessage'
    $game=ConvertTo-Json ($preview|ConvertFrom-Json).gamePath
    foreach($apiError in @(@(5,1314)|ForEach-Object {'{"api":"QuillApi","codeKind":"win32","code":'+$_+',"access":"0x1000","message":"'+$message+'"}'})+@('null')){
        $value=if($apiError -ceq 'null'){'null'}else{'3'}
        $games='[{"identity":{"processId":5,"creationTimeFileTimeUtc":"1","executablePath":'+$game+'},"fields":[{"name":"gpuPriority","route":"native","status":"applied","observed":{"known":true,"value":'+$value+',"error":'+$apiError+'}}],"exited":false}]'
        Write-SessionState $preview $session.file $session.hash 1 $games
    }
    $skipped=Get-SkippedSessions 'SessionReadback'
    $failures=@($skipped.failures|ForEach-Object {[string]$_.exception+'/'+$_.win32Error+'/'+$_.reason}|Sort-Object)
    Note 'sessionReadbackErrors' ([ordered]@{failures=$failures;log=$skipped.logged.text})
    Assert (($failures -join ',') -ceq 'ControlReadException/1314/OriginalUnknown,ControlReadException/5/OriginalUnknown,InvalidDataException//OriginalUnknown') 'Game sessions whose saved readback failed with access denied, with a missing privilege, or with no value are logged apart, each with its Windows error and reason'
    Assert-GovernorLogSafe $skipped.logged @($script:policyParent,'Session reason rule',$message,'QuillApi')
}

function Test-ScenarioRuleVersionReasons {
    Save-Rule (New-Rule (Copy-Probe 'RooIndustriesGovernorVersionFirst.exe' 'first') @{cpuPriority='AboveNormal'} 'Readable rule')|Out-Null
    $path=Copy-Probe 'RooIndustriesGovernorVersionRule.exe' 'versions'
    foreach($change in @(@{schemaVersion=2;owner=$null},@{schemaVersion=2;future=1},@{drop='schemaVersion';future=1},@{name=' '},@{raw='"SchemaVersion":1'},@{raw='"schemaVersion":"1"'},@{raw='"schemaVersion":1.0'},@{raw='"schemaVersion":2,"note":1,"Note":2'},@{raw='"schemaVersion":1,"note":1,"note":2'},@{raw='"schemaVersion":1,"note":1,"Note":2'})){
        $rule=New-Rule $path @{cpuPriority='AboveNormal'} 'Version rule'
        $rule.revision=[Guid]::NewGuid().ToString('N')
        foreach($key in @($change.Keys|Where-Object {$_ -cne 'raw'})){if($key -ceq 'drop'){$rule.Remove($change[$key])}else{$rule[$key]=$change[$key]}}
        $text=$rule|ConvertTo-Json -Depth 8 -Compress
        if($change.raw){$text=$text.Replace('"schemaVersion":1',$change.raw)}
        [IO.File]::WriteAllText((Join-Path $script:policyRoot ('rules\'+$rule.ruleId+'.json')),$text,[Text.UTF8Encoding]::new($false))
    }
    Save-Rule (New-Rule (Copy-Probe 'RooIndustriesGovernorVersionSecond.exe' 'second') @{cpuPriority='AboveNormal'} 'Readable rule')|Out-Null
    $logged=Read-GovernorRecords
    $record=@(Get-GovernorRecords $logged 'Skipped damaged saved rules'|Where-Object {$_.rules -eq 10})[-1]
    $failures=@($record.failures|ForEach-Object {[string]$_.exception+'/'+$_.reason+' '+$_.count}|Sort-Object)
    Note 'ruleVersionReasons' ([ordered]@{failures=$failures;log=$logged.text})
    Assert ((@($record.failures|Where-Object {$_.reason}|ForEach-Object {[string]$_.reason}|Sort-Object) -join ',') -ceq 'DuplicateMember,IncompleteRule,UnsupportedVersion') 'A saved rule from another version and a saved rule with no name are logged with different reason codes'
    Assert (($failures -join ',') -ceq 'InvalidDataException/DuplicateMember 1,InvalidDataException/IncompleteRule 1,InvalidDataException/UnsupportedVersion 7,JsonException/ 1') 'Each reason a saved rule was skipped for is logged with how many rules it covers'
    Assert-GovernorLogSafe $logged @($script:policyParent,'Version rule')
}

function Test-ScenarioGovernorLogLeakCheck {
    $logs=Join-Path $script:policyRoot 'logs'
    [IO.Directory]::CreateDirectory($logs)|Out-Null
    $log=Join-Path $logs 'governor.log'
    $clean=@('2026-12-07T10:00:00.0000000Z Kept saved rules after a PC name change: {"keptRules":0,"discardedWorkerState":true}',
        '2026-12-07T10:00:01.0000000Z Skipped damaged saved rules: {"rules":32,"failures":[{"exception":"IOException","hResult":-2147024864,"win32Error":32,"count":32}]}')
    $verdict={param([string[]]$Lines,[string[]]$Private)
        [IO.File]::WriteAllText($log,(($Lines -join "`r`n")+"`r`n"),[Text.UTF8Encoding]::new($false))
        $verdicts=New-Object System.Collections.Generic.List[object]
        function Assert([bool]$Condition,[string]$Message){$verdicts.Add([pscustomobject]@{passed=$Condition;check=$Message})}
        Assert-GovernorLogSafe (Read-GovernorRecords) $Private
        return @($verdicts|Where-Object {$_.check.StartsWith('The governor log holds no')})[0].passed}
    $results=[ordered]@{
        fixedText=(& $verdict $clean @('PC','Rules','IO','IOException'))
        valueKinds=(& $verdict $clean @('TRUE','32','07T10','2026'))
        pathLeak=(& $verdict ($clean+@('2026-12-07T10:00:02.0000000Z Kept saved rules after a PC name change: {"keptRules":0,"discardedWorkerState":true,"path":"D:\\Games\\PC\\game.exe"}')) @('PC'))
        messageLeak=(& $verdict ($clean+@('2026-12-07T10:00:02.0000000Z Skipped damaged saved rules: {"rules":1,"failures":[{"exception":"IOException","hResult":-2147024864,"win32Error":32,"count":1,"message":"Access to the path is denied"}]}')) @('Access to the path'))
        escapedLeak=(& $verdict ($clean+@('2026-12-07T10:00:02.0000000Z Kept saved rules after a PC name change: {"a":1,"A":2,"\u0052\u0037BOX":1}')) @('R7BOX'))
        codeInFreeField=(& $verdict ($clean+@('2026-12-07T10:00:02.0000000Z Skipped damaged saved rules: {"rules":1,"failures":[{"exception":"IOException","hResult":-2147024864,"win32Error":32,"count":1,"message":"IOException"}]}')) @('IOException'))
        codeInOtherSet=(& $verdict ($clean+@('2026-12-07T10:00:02.0000000Z Skipped damaged saved rules: {"rules":1,"failures":[{"exception":"EmptyDocument","hResult":-2147024864,"count":1}]}')) @('EmptyDocument'))
        userInFreeField=(& $verdict ($clean+@('2026-12-07T10:00:02.0000000Z Kept saved rules after a PC name change: {"keptRules":0,"discardedWorkerState":true,"note":'+(ConvertTo-Json $env:USERNAME)+'}')) @())
        nestedField=(& $verdict ($clean+@('2026-12-07T10:00:02.0000000Z Kept saved rules after a PC name change: {"keptRules":0,"discardedWorkerState":true,"note":{"exception":"IOException"}}')) @('IOException'))
        codeOfOtherKind=(& $verdict ($clean+@('2026-12-07T10:00:02.0000000Z Skipped damaged saved rules: {"rules":1,"failures":[{"exception":"IOException","hResult":-2147024864,"win32Error":32,"reason":"NoSnapshot","count":1}]}')) @('NoSnapshot'))
        reasonOutOfPlace=(& $verdict ($clean+@('2026-12-07T10:00:02.0000000Z Kept saved rules after a PC name change: {"keptRules":0,"discardedWorkerState":true,"reason":"EmptyDocument"}')) @('EmptyDocument'))
        createdOutOfPlace=(& $verdict ($clean+@('2026-12-07T10:00:02.0000000Z Kept saved rules after a PC name change: {"keptRules":0,"discardedWorkerState":true,"created":"4711"}')) @('4711'))
        createdInPlace=(& $verdict ($clean+@('2026-12-07T10:00:02.0000000Z Checked a matching process: {"processId":1,"created":"4711","check":2,"firstCheck":1,"firstCheckStarted":1,"beforeFirstCheckStarted":0,"applied":["cpuPriority"],"refused":{"ioPriority":{"attempt":1,"scheduled":0,"due":1}},"started":0,"processorSeconds":0}')) @('4711','cpuPriority','ioPriority','attempt'))
        userInCodeField=(& $verdict ($clean+@('2026-12-07T10:00:02.0000000Z Skipped damaged saved rules: {"rules":1,"failures":[{"exception":"IOException","hResult":-2147024864,"reason":'+(ConvertTo-Json $env:USERNAME)+',"count":1}]}')) @())
    }
    [IO.File]::Delete($log)
    Note 'leakCheck' $results
    Assert ($results.fixedText -eq $true) 'A short PC or user name that only appears in fixed record text is not reported as a leak'
    Assert ($results.valueKinds -eq $true) 'A name that only matches a Boolean, a number or a timestamp is not reported as a leak'
    Assert ($results.pathLeak -eq $false -and $results.messageLeak -eq $false -and $results.escapedLeak -eq $false) 'A path, an exception message or an escaped name planted in a record is reported as a leak'
    Assert ($results.codeInFreeField -eq $false -and $results.codeInOtherSet -eq $false) 'A private name equal to a fixed code is reported as a leak in a free field or in a field whose own set does not hold it'
    Assert ($results.userInFreeField -eq $false -and $results.userInCodeField -eq $false) 'The bare Windows user name is reported as a leak in any field'
    Assert ($results.nestedField -eq $false -and $results.codeOfOtherKind -eq $false -and $results.reasonOutOfPlace -eq $false -and $results.createdOutOfPlace -eq $false) 'A fixed field name or code is exempt only at its own place in its own record kind, at any depth'
    Assert ($results.createdInPlace -eq $true) 'A process start time, a control name or a refusal field in a checked-process record is not reported as a leak'
}

function Test-ScenarioRuleFileDamagedThenLocked {
    Save-Rule (New-Rule (Copy-Probe 'RooIndustriesGovernorLockedValid.exe' 'valid') @{cpuPriority='AboveNormal'} 'Readable rule')|Out-Null
    $rules=Join-Path $script:policyRoot 'rules'
    $id=[Guid]::NewGuid().ToString('N').Substring(1)
    [IO.File]::WriteAllText((Join-Path $rules ('0'+$id+'.json')),'{"schemaVersion":1,"ruleId":',[Text.UTF8Encoding]::new($false))
    $held=[IO.File]::Open((Join-Path $rules ('f'+$id+'.json')),[IO.FileMode]::Create,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    $refused=$null
    try {
        try {Save-Rule (New-Rule (Copy-Probe 'RooIndustriesGovernorLockedNew.exe' 'new') @{cpuPriority='AboveNormal'} 'New rule')|Out-Null} catch {$refused=$_.Exception.Message}
    } finally {$held.Dispose()}
    $logged=Read-GovernorRecords
    Note 'damagedThenLocked' ([ordered]@{refused=$refused;records=@($logged.records|ForEach-Object {$_.line})})
    Assert ($null -ne $refused) 'Saving a rule stops while a later rule file cannot be read'
    Assert (@(Get-GovernorRecords $logged 'Skipped damaged saved rules'|Where-Object {$_.rules -eq 1 -and $_.failures[0].exception -ceq 'JsonException'}).Count -gt 0) 'The damaged rule found before the unreadable file is still logged'
}

function Test-ScenarioHeartbeatBootIdMissing {
    $path=Copy-Probe
    $probe=Start-Probe $path
    Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Heartbeat identity')|Out-Null
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'The rule is applied'
    $old=Wait-Until {([DateTime]::UtcNow-(ConvertTo-HardeningUtc (Get-GovernorState).updatedAtUtc)).TotalSeconds -gt 17} 45 1000
    Assert ($null -ne $old) 'The governor state file has not changed for more than 15 seconds'
    $healthy=Core 'policy-status'
    Assert ($healthy.hostRunning -eq $true -and -not $healthy.error) 'Control: with an old state file the heartbeat is what shows the governor is answering'
    $real=$null
    $null=Wait-Until {$script:beat=Get-Heartbeat;$null -ne $script:beat} 10
    $real=$script:beat
    $worker=Get-WorkerProcess
    Suspend-HardeningWorker $worker
    $far=[int64]$real.tick+1000000000000
    $heartbeatPath=Join-Path $script:policyRoot 'heartbeat.json'
    foreach($variant in @('absent','null','noHost','sameBootFarFuture')){
        $planted=[ordered]@{host=$real.host;tick=$far;progressTick=$far;bootId=$real.bootId;atUtc=$real.atUtc;diagnostics=$real.diagnostics}
        if($variant -eq 'absent'){$planted.Remove('bootId')}
        if($variant -eq 'null'){$planted.bootId=$null}
        if($variant -eq 'noHost'){$planted.Remove('host')}
        Write-RooIndustriesOperationJson $planted $heartbeatPath
        $status=Core 'policy-status'
        Note ('planted '+$variant) ([ordered]@{running=$status.hostRunning;error=$status.error})
        Assert ($status.hostRunning -eq $true -and [string]$status.error -like '*heartbeat is stale*') ('A heartbeat with '+$variant+' that claims a far-future beat is not trusted, so a frozen governor is not reported as answering')
    }
    [RooIndustriesGovernorScenarioOracle]::Resume($worker.Handle)
    Assert ($null -ne (Wait-Until {$s=Core 'policy-status';$s.hostRunning -eq $true -and -not $s.error} 15 300)) 'The resumed governor writes a correct heartbeat and is reported as answering again, not stale forever'
}

function Test-ScenarioRecordPathMismatch {
    $path=Copy-Probe 'RooIndustriesGovernorRecord.exe' 'real'
    $elsewhere=Copy-Probe 'RooIndustriesGovernorRecord.exe' 'elsewhere'
    $probe=Start-Probe $path
    $synced=Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Record path')
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'The rule is applied'
    $statePath=Join-Path $script:policyRoot 'host.json'
    Disable-ScheduledTask -TaskName $synced.taskName|Out-Null
    $worker=Get-WorkerProcess
    $worker.Kill();$worker.WaitForExit()
    $state=(Read-RooIndustriesOperationJson $statePath).data
    $record=@($state.instances|Where-Object {$_.process.processId -eq $probe.Id -and $_.status -notin @('restored','expired')})[0]
    $journal=[string]$record.journalPath
    $record.process.executablePath=$elsewhere
    Write-RooIndustriesOperationJson $state $statePath
    Enable-ScheduledTask -TaskName $synced.taskName|Out-Null
    Start-ScheduledTask -TaskName $synced.taskName
    $seen=Wait-Until {
        $now=(Read-RooIndustriesOperationJson $statePath).data
        $script:mismatch=@($now.instances|Where-Object {(Test-SamePath $_.journalPath $journal) -and $_.status -eq 'conflict'})[0]
        $null -ne $script:mismatch
    } 25 30
    Note 'mismatch' $script:mismatch
    Assert ($null -ne $seen -and $script:mismatch.error -eq 'The process no longer matches its saved record.') 'A record whose saved path differs from the running process is marked as a conflict and not enforced'
    $restored=Wait-Until {
        $now=(Read-RooIndustriesOperationJson $statePath).data
        @($now.instances|Where-Object {(Test-SamePath $_.journalPath $journal) -and $_.status -eq 'restored'}).Count -eq 1
    } 25 200
    Assert ($null -ne $restored) 'The untrusted record is put back through its own journal and closed'
    $fresh=$null
    $null=Wait-Until {$script:open=@(Get-Open $probe.Id);$script:open.Count -eq 1 -and $script:open[0].status -eq 'active'} 25 500
    $fresh=@($script:open)[0]
    Note 'freshRecord' $fresh
    Assert ($null -ne $fresh -and (Test-SamePath $fresh.process.executablePath $path) -and -not (Test-SamePath $fresh.journalPath $journal)) 'The rule then gets a new record that names the real path'
    Assert ((Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'The app ends up under the rule again'
}

function Test-ScenarioPathRuleOtherFolder {
    $pathA=Copy-Probe 'RooIndustriesGovernorFolder.exe' 'a'
    $pathB=Copy-Probe 'RooIndustriesGovernorFolder.exe' 'b'
    $a=Start-Probe $pathA;$b=Start-Probe $pathB
    $rule=New-Rule $pathA @{cpuPriority='AboveNormal'} 'Folder A only' 'path'
    Use-Rule $rule|Out-Null
    Assert ($null -ne (Wait-Field $a 'cpuPriority' 'AboveNormal')) 'The app at the rule''s path is controlled'
    Start-Sleep -Seconds 6
    $issues=@((Get-GovernorState).issues|Where-Object {$_.processId -eq $b.Id})
    Note 'sameNameOtherFolder' ([ordered]@{priority=(Read-Field $b 'cpuPriority');records=@(Get-Records $b.Id).Count;issues=$issues})
    Assert ((Read-Field $b 'cpuPriority') -eq 'Normal' -and @(Get-Records $b.Id).Count -eq 0) 'A same-named app in another folder is not controlled by a path rule'
    Assert ($issues.Count -eq 0) 'It is not reported either, because the rule was never about it'
    $rule.matchMode='filename'
    Save-Rule $rule|Out-Null
    Assert ($null -ne (Wait-Field $b 'cpuPriority' 'AboveNormal' 20)) 'Control: the same app is controlled once the rule matches by file name, so only its folder kept it out'
}

function Test-ScenarioRuleEdgeValues {
    $probe=Start-Probe (Copy-Probe 'RooIndustriesGovernorEdgeProbe.exe' 'probe')
    $choice=Get-TopologyChoice $probe
    $make={param($Controls,$Selection,$Name) $script:edgeIndex++;New-Rule (Copy-Probe ('RooIndustriesGovernorEdge'+$script:edgeIndex+'.exe') 'edge') $Controls $Name 'path' $Selection}
    $script:edgeIndex=0
    $bad=@{kind='logical';topologyHash=$choice.topologyHash;processors=@();oneThreadPerCore=$false}
    Assert-HardeningRefused {Save-Rule (& $make @{cpuPriority='Realtime'} $null 'Realtime CPU')} 'Realtime CPU priority can freeze the PC' 'A saved rule cannot set Realtime CPU priority'
    Assert-HardeningRefused {Save-Rule (& $make @{gpuPriority=5} $null 'Realtime GPU')} 'Realtime GPU priority can freeze the PC' 'A saved rule cannot set Realtime GPU priority'
    Assert-HardeningRefused {Save-Rule (& $make @{} $bad 'No CPUs')} 'chooses no processors' 'A saved rule cannot select an empty list of CPUs'
    Assert-HardeningRefused {Save-Rule (& $make @{} @{kind='logical';topologyHash=$choice.topologyHash;processors=@($choice.selection.processors[0],$choice.selection.processors[0]);oneThreadPerCore=$false} 'Repeated CPU')} 'repeats a processor' 'A saved rule cannot repeat a CPU'
    Assert-HardeningRefused {Save-Rule (& $make @{} @{kind='bogus';topologyHash=$choice.topologyHash;processors=@();oneThreadPerCore=$false} 'Unknown selection')} 'The saved CPU selection is unknown' 'A saved rule cannot use an unknown CPU selection'
    Assert-HardeningRefused {Save-Rule (& $make @{} @{kind='all';topologyHash=$null;processors=@();oneThreadPerCore=$false} 'Unreviewed selection')} 'needs a reviewed topology fingerprint' 'A saved CPU selection needs the reviewed topology fingerprint'
    Assert-HardeningRefused {Save-Rule (& $make @{} @{kind='core';topologyHash=$choice.topologyHash;processors=@();oneThreadPerCore=$false} 'Core without index')} 'needs a group and an index' 'A saved core selection needs a group and an index'
    Assert-HardeningRefused {Save-Rule (& $make @{cpuSets=@()} $null 'Opaque empty CPU sets')} 'semantic selection' 'A saved rule cannot store opaque CPU Set IDs, not even an empty list'
    Assert-HardeningRefused {Save-Rule (& $make @{executionQoS=@{controlMask=2;stateMask=2}} $null 'Undocumented power bit')} 'documented execution speed and timer resolution bits' 'A saved rule cannot carry power mode bits that are not documented'
    Assert-HardeningRefused {Save-Rule (& $make @{executionQoS=@{controlMask=1;stateMask=8}} $null 'Undocumented state bit')} 'documented execution speed and timer resolution bits' 'A saved rule cannot carry an undocumented power mode state bit'
    Assert (@(Core 'rules-list').Count -eq 0) 'None of the refused rules was saved'
    $accepted=[ordered]@{
        'High CPU priority'=@{controls=@{cpuPriority='High'};selection=$null}
        'GPU priority 4'=@{controls=@{gpuPriority=4};selection=$null}
        'One CPU'=@{controls=@{};selection=$choice.selection}
        'Windows default CPUs'=@{controls=@{};selection=@{kind='windowsDefault';topologyHash=$null;processors=@();oneThreadPerCore=$false}}
        'Power mode eco'=@{controls=@{executionQoS=@{controlMask=1;stateMask=1}};selection=$null}
        'Power mode with timer resolution bit'=@{controls=@{executionQoS=@{controlMask=5;stateMask=5}};selection=$null}
    }
    foreach($name in $accepted.Keys){
        $rule=& $make $accepted[$name].controls $accepted[$name].selection $name
        $saved=$null;$failure=$null
        try {$saved=Save-Rule $rule} catch {$failure=$_.Exception.Message}
        Note ('accepted: '+$name) $failure
        Assert ($null -eq $failure -and $null -ne $saved) ('The neighbouring value still saves: '+$name)
    }
    Assert (@(Core 'rules-list').Count -eq $accepted.Count) 'Every neighbouring rule is listed'
    $planted=& $make @{cpuPriority='Realtime'} $null 'Planted Realtime'
    $planted.revision=[Guid]::NewGuid().ToString('N')
    Write-RooIndustriesOperationJson $planted (Join-Path $script:policyRoot ('rules\'+$planted.ruleId+'.json'))
    $summary=Core 'policy-summary'
    Note 'plantedRealtime' @($summary.unreadableRules)
    Assert (@($summary.unreadableRules|Where-Object {Test-InOneEntry $_ ($planted.ruleId+'.json') 'Realtime CPU priority'}).Count -eq 1) 'A rule file edited by hand to Realtime is refused when it is read, so the governor never applies it'
}

function Test-ScenarioWorkerRootLease {
    $path=Copy-Probe
    $probe=Start-Probe $path
    Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Worker lease')|Out-Null
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'The rule is applied'
    $worker=Get-WorkerProcess
    $ruleFile=@(Get-ChildItem -LiteralPath (Join-Path $script:policyRoot 'rules') -Filter '*.json')[0].FullName
    $out=Join-Path $script:scenarioRoot 'limited-worker-root.txt'
    $moved=$script:policyParent+'-moved'
    Start-Limited (@'
$r=@()
try {[IO.Directory]::Move('@@PARENT@@','@@MOVED@@');$r+='moved'} catch {$r+='refused'}
try {[IO.File]::WriteAllText('@@PLANT@@','x');$r+='created'} catch {$r+='refused'}
try {[IO.File]::WriteAllText('@@RULE@@','x');$r+='rewritten'} catch {$r+='refused'}
try {Remove-Item -LiteralPath '@@RULE@@' -Force -ErrorAction Stop;$r+='deleted'} catch {$r+='refused'}
[IO.File]::WriteAllText('@@OUT@@',($r -join ','))
'@).Replace('@@PARENT@@',$script:policyParent).Replace('@@MOVED@@',$moved).Replace('@@PLANT@@',(Join-Path $script:policyRoot 'planted.json')).Replace('@@RULE@@',$ruleFile).Replace('@@OUT@@',$out)|Out-Null
    $null=Wait-Until {Test-Path -LiteralPath $out} 30
    $attempt=if(Test-Path -LiteralPath $out){[IO.File]::ReadAllText($out)}else{'no report'}
    if(Test-Path -LiteralPath $moved){
        if(Test-Path -LiteralPath $script:policyParent){Remove-Item -LiteralPath $script:policyParent -Recurse -Force}
        [IO.Directory]::Move($moved,$script:policyParent)
    }
    Note 'workerRootLease' ([ordered]@{attempt=$attempt;workerAlive=-not $worker.HasExited})
    Assert ($attempt -eq 'refused,refused,refused,refused') 'While the governor runs, a process without elevation cannot move the rules folder, add a file to it, rewrite a rule or delete one'
    $worker.Refresh()
    Assert (-not $worker.HasExited) 'The governor keeps running'
    Set-Field $probe 'cpuPriority' 'Idle'
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal' 15)) 'The rule is still enforced after those attempts'
}

function Test-ScenarioIdleWithDamagedRule {
    Core 'policy-secure'|Out-Null
    if(-not (Test-Listed $script:roots $script:policyRoot)){$script:roots.Add($script:policyRoot)}
    $rules=Join-Path $script:policyRoot 'rules'
    [IO.Directory]::CreateDirectory($rules)|Out-Null
    $name=[Guid]::NewGuid().ToString('N')+'.json'
    [IO.File]::WriteAllText((Join-Path $rules $name),'{"schemaVersion":1,"ruleId":',[Text.UTF8Encoding]::new($false))
    $startError=$null
    try {Worker 'Sync'|Out-Null} catch {$startError=$_.Exception.Message}
    Start-Sleep -Seconds 6
    $status=Core 'policy-status'
    $summary=Core 'policy-summary'
    Note 'idleWithDamagedRule' ([ordered]@{startError=$startError;running=$status.hostRunning;errors=@($status.state.errors);unreadable=@($summary.unreadableRules);enabledRules=$summary.enabledRules})
    Assert ($null -eq $startError) 'Start governor works when the only saved rule file is damaged'
    Assert ($status.hostRunning -eq $true) 'The governor does not exit as idle while a rule file is damaged'
    Assert (@($status.state.errors|Where-Object {Test-HasText $_ $name}).Count -ge 1) 'The governor state names the damaged file'
    Assert (@($summary.unreadableRules|Where-Object {Test-HasText $_ $name}).Count -eq 1 -and $summary.enabledRules -eq 0) 'The summary names the damaged file and shows no enabled rule'
    Start-Sleep -Seconds 10
    $later=Core 'policy-status'
    Assert ($later.hostRunning -eq $true -and @($later.state.errors|Where-Object {Test-HasText $_ $name}).Count -ge 1) 'The governor is still running and still naming the file after the read grace period'
    Remove-Item -LiteralPath (Join-Path $rules $name) -Force
    Assert ($null -ne (Wait-Until {(Core 'policy-status').hostRunning -ne $true} 20 500)) 'Once the damaged file is gone and no rule is on, the governor exits as idle'
}

function Test-ScenarioPathRuleUnreadableImage {
    $system=$null
    foreach($name in @('Registry','Memory Compression')){if($null -eq $system){$system=@(Get-Process -Name $name -ErrorAction SilentlyContinue)[0]}}
    Assert ($null -ne $system) 'This PC has a system process without a program file, whose program path cannot be read'
    $rule=New-Rule (Join-Path $env:SystemRoot ('System32\'+$system.ProcessName)) @{cpuPriority='AboveNormal'} 'Unreadable program path' 'path'
    Use-Rule $rule|Out-Null
    $null=Wait-Until {$script:matching=@((Get-GovernorState).issues|Where-Object {$_.processId -eq $system.Id});$script:matching.Count -gt 0} 20 500
    Start-Sleep -Seconds 4
    $issues=@((Get-GovernorState).issues|Where-Object {$_.processId -eq $system.Id})
    Note 'unreadablePath' ([ordered]@{process=$system.ProcessName;id=$system.Id;issues=$issues})
    Assert ($issues.Count -eq 1 -and (Test-SameText $issues[0].ruleId $rule.ruleId) -and $issues[0].kind -eq 'unavailable' -and $issues[0].message -eq 'Its program path could not be read, so this rule cannot be applied to it.') 'A path rule reports a same-named app whose program path cannot be read, once, instead of skipping it silently'
    Assert (@(Get-Records $system.Id).Count -eq 0) 'No record is created for it'
}

function Test-ScenarioOwnershipNonExeImage {
    Initialize-ClaimsRedirect
    $path=Copy-Probe 'HardeningNonExe.scr'
    $probe=Start-Probe $path
    Save-ClaimsRule (New-Rule $path @{cpuPriority='High'} 'Program that is not an exe file' 'filename') $script:claimsRules|Out-Null
    $result=Invoke-ClaimsChild @'
. (Join-Path $scriptsRoot 'GovernorOwnership.Common.ps1')
$process=Get-Process -Id ([int]$processId)
$name=''
try {$name=$process.ProcessName} catch {}
[IO.File]::WriteAllText($resultPath,(@{name=$name;controls=@(Get-RooIndustriesGovernorProcessControls $process)}|ConvertTo-Json -Compress))
'@ @{processId=$probe.Id}
    Note 'nonExeOwnership' $result
    Assert (Test-Listed $result.controls 'cpuPriority' -Exact) 'A file-name rule for a program that is not an .exe file is seen as owning its control by the PowerShell features'
}

function Test-ScenarioRestoreAfterExclusion {
    $path=Copy-Probe 'RooIndustriesGovernorLateExclusion.exe' 'late'
    $probe=Start-Probe $path
    $repo=New-ClaimsRepo
    $before=Read-Field $probe 'memoryPriority'
    $operation=Join-Path $script:policyParent ('operations\process-'+[Guid]::NewGuid().ToString('N'))
    $preview=Join-Path $operation 'preview.json'
    $journal=Join-Path $operation 'journal.json'
    Core 'process-preview' @{processId=$probe.Id;controls=@{memoryPriority=3};outputPath=$preview;repoRoot=$repo}|Out-Null
    $applied=Core 'process-apply' @{previewPath=$preview;reviewHash=(Get-FileHash -LiteralPath $preview -Algorithm SHA256).Hash;journalPath=$journal;repoRoot=$repo}
    Assert ($applied.status -eq 'applied' -and (Read-Field $probe 'memoryPriority') -eq 3) 'Apply once changed the memory priority of the app'
    $catalogPath=Join-Path $repo 'backend\profiles\protected-processes.json'
    $catalog=[IO.File]::ReadAllText($catalogPath)|ConvertFrom-Json
    $catalog.protectedProcesses=@($catalog.protectedProcesses)+@([pscustomobject]@{itemId='scenario-late-exclusion';category='scenario';classification='protected';names=@(Split-Path $path -Leaf)})
    [IO.File]::WriteAllText($catalogPath,($catalog|ConvertTo-Json -Depth 12),[Text.UTF8Encoding]::new($false))
    $refusal=$null
    try {Core 'process-preview' @{processId=$probe.Id;controls=@{memoryPriority=4};outputPath=(Join-Path $operation 'second.json');repoRoot=$repo}|Out-Null} catch {$refusal=$_.Exception.Message}
    Note 'excludedPreview' $refusal
    Assert ($refusal -like '*excluded by the protection policy*') 'Control: once the app is on the protection list a new change to it is refused'
    $restored=Core 'process-restore' @{journalPath=$journal;repoRoot=$repo}
    Note 'restoreAfterExclusion' ([ordered]@{status=$restored.status;memoryPriority=(Read-Field $probe 'memoryPriority');before=$before})
    Assert ($restored.status -eq 'restored' -and (Read-Field $probe 'memoryPriority') -eq $before) 'Undo still puts the original value back for an app that was put on the protection list after the change'
}
