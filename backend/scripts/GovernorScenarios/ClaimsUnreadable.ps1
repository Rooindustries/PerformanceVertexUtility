function Assert-ClaimsRefusedWith([scriptblock]$Action,[string[]]$Parts,[string]$Message){
    $text=$null
    try {& $Action|Out-Null} catch {$text=$_.Exception.Message}
    Note ('refusal: '+$Message) $text
    $missing=@($Parts|Where-Object {$null -eq $text -or $text.IndexOf($_,[StringComparison]::OrdinalIgnoreCase) -lt 0})
    Assert ($null -ne $text -and $missing.Count -eq 0) ($Message+' ['+($Parts -join ' | ')+']')
}

function Write-ClaimsRecord([string]$Path,$Value){
    $text=if($Value -is [string]){$Value}else{$Value|ConvertTo-Json -Depth 12}
    [IO.File]::WriteAllText($Path,$text,[Text.UTF8Encoding]::new($false))
}

function New-ClaimsSessionFiles([string]$Repo,[string]$Kind,[string]$Id,$Session,$Backup){
    $directory=Join-Path $Repo ('backend\state\'+$Kind+'\'+$Id)
    [IO.Directory]::CreateDirectory($directory)|Out-Null
    $files=[pscustomobject]@{directory=$directory;session=(Join-Path $directory 'session.json');backup=(Join-Path $directory 'backup.json')}
    if($null -ne $Session){Write-ClaimsRecord $files.session $Session}
    if($null -ne $Backup){Write-ClaimsRecord $files.backup $Backup}
    return $files
}

function New-ClaimsSession([string]$Id,[string]$Status='running',[bool]$Restorable=$true,$Active=@()){
    return [ordered]@{sessionId=$Id;status=$Status;sessionStatus=$Status;restorable=$Restorable;activeRestraints=@($Active);restoredItems=@()}
}

function New-ClaimsSnapshot([Diagnostics.Process]$Probe,[string]$Path,[string]$Original='Normal',[bool]$WithProcessId=$true,[string]$Proposed='AboveNormal'){
    $snapshot=[ordered]@{}
    if($WithProcessId){$snapshot['processId']=$Probe.Id}
    $snapshot['processName']=[IO.Path]::GetFileName($Path)
    $snapshot['executablePath']=$Path
    if($Original){$snapshot['originalPriorityClass']=$Original}
    $snapshot['proposedPriorityClass']=$Proposed
    $snapshot['controlChanges']=@([ordered]@{control='priorityClass';currentValue='Normal';proposedValue=$Proposed})
    $snapshot['processStartTimeUtc']=$Probe.StartTime.ToUniversalTime().ToString('o')
    $snapshot['capturedAtUtc']=[DateTime]::UtcNow.ToString('o')
    return $snapshot
}

function New-ClaimsJournalPath([string]$Prefix){
    $directory=Join-Path $script:policyParent ('operations\'+$Prefix+[Guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($directory)|Out-Null
    return (Join-Path $directory 'journal.json')
}

function Save-ClaimsAndRemove($Rule,[string]$Repo,[string]$Message){
    Save-ClaimsRule $Rule $script:policyRoot $Repo|Out-Null
    Assert $true $Message
    Remove-ClaimsRule $Rule
}

function Assert-ClaimsMemoryHeld([string]$Path,[string]$Repo,[string]$File,[string]$Feature){
    $memory=New-Rule $Path @{memoryPriority=3}
    $message=$Feature+' can change memory priority, so a memory priority rule is refused too'
    Assert-ClaimsRefusedWith {Save-ClaimsRule $memory $script:policyRoot $Repo} @($File,$Feature,'Memory priority') $message
    $power=New-Rule $Path @{executionQoS=@{controlMask=1;stateMask=1}}
    Save-ClaimsAndRemove $power $Repo ($Feature+' never changes Power mode, so a Power mode rule for the same app still saves')
}

function Test-ScenarioClaimsUnreadableSessionFile {
    $name='ClaimsUnreadable.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $otherPath=Copy-Probe 'ClaimsUnreadableOther.exe'
    $other=Start-Probe $otherPath
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $session=Read-ClaimsOutput (& (Join-Path $scriptsRoot 'Start-GameTuneSession.ps1') -ProfilePath (New-ClaimsProfile $name 'game') -StateRoot $state -MaxDurationSeconds 1 -PollIntervalSeconds 1 -ConfirmApply)
    Assert ($session.restorable -eq $true -and (Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'Game priority raised the probe and left a restorable session'
    $sessionFile=@(Get-ChildItem -LiteralPath (Join-Path $state 'game-tune-sessions') -Filter 'session.json' -Recurse -File)[0].FullName
    Save-ClaimsRule (New-Rule $otherPath @{memoryPriority=3}) $script:policyRoot $repo|Out-Null
    $held=Hold-File $sessionFile 0
    $script:cleanups.Add({$held.stream.Dispose()}.GetNewClosure())
    $clock=[Diagnostics.Stopwatch]::StartNew()
    Assert-ClaimsRefusedWith {Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:policyRoot $repo} @($sessionFile,'delete it','Game priority','CPU priority') 'A CPU priority rule is refused while the Game priority session file stays locked'
    Assert ($clock.ElapsedMilliseconds -ge 1000) 'The refusal came only after the one second read retry window'
    Assert-ClaimsMemoryHeld $path $repo $sessionFile 'Game priority'
    $off=New-Rule $path @{cpuPriority='High'}
    $off.enabled=$false
    Save-ClaimsAndRemove $off $repo 'A disabled CPU priority rule still saves while the file is locked'
    Worker 'Sync'|Out-Null
    Assert ($null -ne (Wait-Until {(Core 'policy-status').hostRunning -eq $true} 20 250)) 'The governor starts while the file is locked'
    Assert ($null -ne (Wait-Until {(Read-Field $other 'memoryPriority') -eq 3} 20)) 'The governor enforces the saved rule while the file is locked'
    $held.stream.Dispose()
    Assert-ClaimsRefusedWith {Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:policyRoot $repo} @('Undo the Game priority change on ClaimsUnreadable.exe') 'Once the file can be read again the real Game priority claim refuses the same save'
    $stopped=Read-ClaimsOutput (& (Join-Path $scriptsRoot 'Stop-GameTuneSession.ps1') -SessionPath $session.sessionPath -BackupPath $session.backupManifestPath -StateRoot $state -ConfirmApply)
    Assert ($stopped.restorable -eq $false -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'Game priority undo restored the probe'
    Save-ClaimsAndRemove (New-Rule $path @{cpuPriority='High'}) $repo 'After the file is released and the session undone the same save succeeds'
}

function Test-ScenarioClaimsDamagedBackupFile {
    $name='ClaimsDamagedBackup.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $otherPath=Copy-Probe 'ClaimsDamagedBackupOther.exe' 'other'
    $repo=New-ClaimsRepo
    $rule=New-Rule $path @{cpuPriority='High'}
    Save-ClaimsRule $rule $script:policyRoot $repo|Out-Null
    Core 'policy-pause' @{paused=$true;repoRoot=$repo}|Out-Null
    Assert ((Core 'policy-summary').paused -eq $true) 'A governor with a CPU priority rule is paused'
    $files=New-ClaimsSessionFiles $repo 'game-tune-sessions' 'game-tune-claims-damaged' (New-ClaimsSession 'game-tune-claims-damaged') '{"schemaVersion":1,"snapshots":['
    $parts=@($files.backup,'delete it','Game priority','CPU priority')
    Assert-ClaimsRefusedWith {Save-ClaimsRule (New-Rule $otherPath @{cpuPriority='High'}) $script:policyRoot $repo} $parts 'A damaged backup.json of a live-looking session refuses a CPU priority rule, even for an app the file may not concern'
    Assert-ClaimsRefusedWith {Core 'policy-pause' @{paused=$false;repoRoot=$repo}} $parts 'Resuming the governor is refused while the damaged backup.json could hide a held CPU priority'
    Assert ((Core 'policy-summary').paused -eq $true) 'The refused resume left the governor paused'
    Assert-ClaimsMemoryHeld $path $repo $files.backup 'Game priority'
    Remove-Item -LiteralPath $files.backup
    Core 'policy-pause' @{paused=$false;repoRoot=$repo}|Out-Null
    Assert ((Core 'policy-summary').paused -eq $false) 'After the damaged file is deleted the governor resumes'
    Save-ClaimsRule $rule $script:policyRoot $repo|Out-Null
    Assert $true 'After the damaged file is deleted the CPU priority rule saves'
}

function Test-ScenarioClaimsNoRecordedOriginal {
    $name='ClaimsNoOriginal.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $repo=New-ClaimsRepo
    Set-Field $probe 'cpuPriority' 'AboveNormal'
    $text='Undo the Game priority change on ClaimsNoOriginal.exe (or close ClaimsNoOriginal.exe) first'
    $files=New-ClaimsSessionFiles $repo 'game-tune-sessions' 'game-tune-claims-no-original' (New-ClaimsSession 'game-tune-claims-no-original' 'completed') ([ordered]@{sessionId='game-tune-claims-no-original';snapshots=@(New-ClaimsSnapshot $probe $path '')})
    Assert-ClaimsRefusedWith {Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:policyRoot $repo} @($text,'CPU priority') 'A live Game priority snapshot with no recorded original counts as held'
    Write-ClaimsRecord $files.backup ([ordered]@{sessionId='game-tune-claims-no-original';snapshots=@(New-ClaimsSnapshot $probe $path 'NotAPriority')})
    Assert-ClaimsRefusedWith {Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:policyRoot $repo} @($text,'CPU priority') 'A live Game priority snapshot whose original is not restorable counts as held'
    Save-ClaimsAndRemove (New-Rule $path @{ioPriority=1}) $repo 'A field the snapshot did not change is not blocked'
    Remove-Item -LiteralPath $files.directory -Recurse -Force
    $pointer=Join-Path $script:policyParent 'settings\process-profile-recovery.json'
    [IO.Directory]::CreateDirectory((Split-Path $pointer -Parent))|Out-Null
    $profileBackup=Join-Path $script:scenarioRoot 'profile-backup.json'
    Write-ClaimsRecord $profileBackup ([ordered]@{actionId='performance.applyProfile';backupId='claims-no-original';profileId='claims-background';dryRun=$false;snapshots=@(New-ClaimsSnapshot $probe $path '')})
    Write-ClaimsRecord $pointer ([ordered]@{path=$profileBackup;id='claims-no-original';generation=[Guid]::NewGuid().ToString('N')})
    Assert-ClaimsRefusedWith {Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:policyRoot $repo} @('Undo the Background priorities change on ClaimsNoOriginal.exe','CPU priority') 'A live Background priorities snapshot with no recorded original counts as held'
    Remove-Item -LiteralPath $pointer
    Set-Field $probe 'cpuPriority' 'BelowNormal'
    $limit=New-ClaimsSnapshot $probe $path '' $true 'BelowNormal'
    $limits=New-ClaimsSessionFiles $repo 'process-governor-sessions' 'process-governor-claims-no-original' (New-ClaimsSession 'process-governor-claims-no-original' 'completed' $true @([ordered]@{processId=$probe.Id;processName=$name;executablePath=$path;snapshot=$limit})) ([ordered]@{sessionId='process-governor-claims-no-original';snapshots=@($limit)})
    Assert-ClaimsRefusedWith {Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:policyRoot $repo} @('Undo the Background limits change on ClaimsNoOriginal.exe','CPU priority') 'A restrained app is held by Background limits although the record has no original, because only the restraint value is compared'
    Set-Field $probe 'cpuPriority' 'High'
    Save-ClaimsAndRemove (New-Rule $path @{cpuPriority='High'}) $repo 'A value changed by someone else, which Background limits would preserve, does not block'
    Set-Field $probe 'cpuPriority' 'BelowNormal'
    Assert-ClaimsRefusedWith {Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:policyRoot $repo} @('Undo the Background limits change on ClaimsNoOriginal.exe') 'The restrained app is held again once it carries the restraint value'
    $probe.Kill();$probe.WaitForExit(10000)|Out-Null
    Save-ClaimsAndRemove (New-Rule $path @{cpuPriority='High'}) $repo 'A record for an exited process is ignored even when it has no original'
}

function Test-ScenarioClaimsSnapshotWithoutProcess {
    $name='ClaimsNoProcess.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $repo=New-ClaimsRepo
    $files=New-ClaimsSessionFiles $repo 'game-tune-sessions' 'game-tune-claims-no-process' (New-ClaimsSession 'game-tune-claims-no-process' 'completed') ([ordered]@{sessionId='game-tune-claims-no-process';snapshots=@(New-ClaimsSnapshot $probe $path 'Normal' $false)})
    $parts=@($files.backup,'delete it','Game priority','CPU priority')
    Assert-ClaimsRefusedWith {Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:policyRoot $repo} $parts 'A Game priority snapshot that does not say which process it changed blocks the field it holds and names the file'
    Save-ClaimsAndRemove (New-Rule $path @{ioPriority=1}) $repo 'A field that snapshot did not change is not blocked'
    Save-ClaimsAndRemove (New-Rule (Copy-Probe 'ClaimsNoProcessOther.exe' 'other') @{memoryPriority=3}) $repo 'An unrelated rule is not blocked'
    $blocked=New-ClaimsSnapshot $probe $path 'Normal' $false
    $blocked.controlChanges=@([ordered]@{control='priorityClass';currentValue='Normal';proposedValue='AboveNormal';blocked=$true})
    Write-ClaimsRecord $files.backup ([ordered]@{sessionId='game-tune-claims-no-process';snapshots=@($blocked)})
    Save-ClaimsAndRemove (New-Rule $path @{cpuPriority='High'}) $repo 'A snapshot whose only change was blocked holds nothing'
    Remove-Item -LiteralPath $files.directory -Recurse -Force
    $limit=New-ClaimsSnapshot $probe $path 'Normal' $false 'BelowNormal'
    $limits=New-ClaimsSessionFiles $repo 'process-governor-sessions' 'process-governor-claims-no-process' (New-ClaimsSession 'process-governor-claims-no-process' 'completed' $true @([ordered]@{processName=$name;executablePath=$path;snapshot=$limit})) ([ordered]@{sessionId='process-governor-claims-no-process';snapshots=@()})
    Assert-ClaimsRefusedWith {Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:policyRoot $repo} @($limits.session,'delete it','Background limits','CPU priority') 'A Background limits restraint without a process ID blocks the field and names session.json'
    Remove-Item -LiteralPath $limits.directory -Recurse -Force
    Save-ClaimsAndRemove (New-Rule $path @{cpuPriority='High'}) $repo 'After the records are deleted the CPU priority rule saves'
}

function Test-ScenarioClaimsDamagedJournals {
    $name='ClaimsDamagedJournal.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $repo=New-ClaimsRepo
    $choice=Get-TopologyChoice $probe
    $apply=New-ClaimsJournalPath 'process-'
    Write-ClaimsRecord $apply '{"schemaVersion":1,"status":"applied","changes":['
    Assert-ClaimsRefusedWith {Save-ClaimsRule (New-Rule $path @{memoryPriority=3}) $script:policyRoot $repo} @($apply,'delete it','Apply once','Memory priority') 'A damaged Apply once journal could hold any setting, so even a memory priority rule is refused'
    Remove-Item -LiteralPath (Split-Path $apply -Parent) -Recurse -Force
    Save-ClaimsAndRemove (New-Rule $path @{memoryPriority=3}) $repo 'After the damaged Apply once journal is deleted the rule saves'
    $cpu=New-ClaimsJournalPath 'cpu-'
    Write-ClaimsRecord $cpu '{"schemaVersion":1,"kind":"cpu-set-journal","status":'
    Assert-ClaimsRefusedWith {Save-ClaimsRule (New-Rule $path @{} -CpuSelection $choice.selection) $script:policyRoot $repo} @($cpu,'delete it','CPU selection','Preferred CPUs') 'A damaged CPU selection journal refuses a Preferred CPUs rule'
    Save-ClaimsAndRemove (New-Rule $path @{cpuPriority='High'}) $repo 'A damaged CPU selection journal can only hold Preferred CPUs, so a CPU priority rule saves'
    Remove-Item -LiteralPath (Split-Path $cpu -Parent) -Recurse -Force
    Save-ClaimsAndRemove (New-Rule $path @{} -CpuSelection $choice.selection) $repo 'After the damaged CPU selection journal is deleted the Preferred CPUs rule saves'
    $pointer=Join-Path $script:policyParent 'settings\process-profile-recovery.json'
    [IO.Directory]::CreateDirectory((Split-Path $pointer -Parent))|Out-Null
    Write-ClaimsRecord $pointer '{"path":'
    Assert-ClaimsRefusedWith {Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:policyRoot $repo} @($pointer,'delete it','Background priorities','CPU priority') 'A damaged Background priorities recovery pointer refuses a CPU priority rule'
    Assert-ClaimsMemoryHeld $path $repo $pointer 'Background priorities'
    Remove-Item -LiteralPath $pointer
    Save-ClaimsAndRemove (New-Rule $path @{cpuPriority='High'}) $repo 'After the damaged recovery pointer is deleted the CPU priority rule saves'
}

function Test-ScenarioClaimsJournalWithoutProcess {
    $name='ClaimsJournalNoProcess.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $repo=New-ClaimsRepo
    $choice=Get-TopologyChoice $probe
    $apply=New-ClaimsJournalPath 'process-'
    $journal=[ordered]@{schemaVersion=1;status='applied';changes=@([ordered]@{name='cpuPriority';status='applied'});preview=[ordered]@{identity=[ordered]@{executablePath=$path}}}
    Write-ClaimsRecord $apply $journal
    Assert-ClaimsRefusedWith {Save-ClaimsRule (New-Rule $path @{cpuPriority='High'}) $script:policyRoot $repo} @($apply,'delete it','Apply once','CPU priority') 'An Apply once journal that does not say which process it changed blocks the field it holds and names the file'
    Save-ClaimsAndRemove (New-Rule $path @{memoryPriority=3}) $repo 'A field that journal did not change is not blocked'
    $journal.status='restored'
    Write-ClaimsRecord $apply $journal
    Save-ClaimsAndRemove (New-Rule $path @{cpuPriority='High'}) $repo 'Once the journal says restored the same rule saves'
    $cpu=New-ClaimsJournalPath 'cpu-'
    Write-ClaimsRecord $cpu ([ordered]@{schemaVersion=1;kind='cpu-set-journal';status='applied';preview=[ordered]@{identity=[ordered]@{executablePath=$path}}})
    Assert-ClaimsRefusedWith {Save-ClaimsRule (New-Rule $path @{} -CpuSelection $choice.selection) $script:policyRoot $repo} @($cpu,'delete it','CPU selection','Preferred CPUs') 'A CPU selection journal without a process ID blocks Preferred CPUs and names the file'
    Save-ClaimsAndRemove (New-Rule $path @{cpuPriority='High'}) $repo 'A CPU priority rule is not blocked by that CPU selection journal'
    Remove-Item -LiteralPath (Split-Path $cpu -Parent) -Recurse -Force
    Save-ClaimsAndRemove (New-Rule $path @{} -CpuSelection $choice.selection) $repo 'After the journal is deleted the Preferred CPUs rule saves'
}

function Test-ScenarioClaimsGameBackupFirst {
    $name='ClaimsGameFirst.exe'
    $path=Copy-Probe $name
    $probe=Start-Probe $path
    $repo=New-ClaimsRepo
    $hookScripts=New-ClaimsScriptFixture $repo $true
    $state=Join-Path $repo 'backend\state'
    $sessions=Join-Path $state 'game-tune-sessions'
    [IO.Directory]::CreateDirectory($sessions)|Out-Null
    [IO.File]::WriteAllText((Join-Path $sessions 'test-pause-ms.txt'),'60000')
    $child=Start-ClaimsChild '$scriptsRoot=$hookScripts;$output=@(& (Join-Path $scriptsRoot ''Start-GameTuneSession.ps1'') -ProfilePath $profilePath -StateRoot $stateRoot -MaxDurationSeconds 1 -PollIntervalSeconds 1 -ConfirmApply) -join "`n";[IO.File]::WriteAllText($resultPath,$output)' @{profilePath=(New-ClaimsProfile $name 'game');stateRoot=$state;hookScripts=$hookScripts}
    $recorded={$file=@(Get-ChildItem -LiteralPath $sessions -Filter 'session.json' -Recurse -File)[0];$json=[IO.File]::ReadAllText($file.FullName)|ConvertFrom-Json;if($json.restorable -eq $true -and $json.backupManifestPath){$json}}
    $ready=Wait-Until {$null -ne (& $recorded)} 90 100
    Note 'secondsToRecordedSession' $ready
    $cpuAtRecord=Read-Field $probe 'cpuPriority'
    try {& (Join-Path $env:SystemRoot 'System32\taskkill.exe') /PID $child.process.Id /T /F 2>&1|Out-Null} catch {}
    $null=$child.process.WaitForExit(15000)
    $sessionFile=@(Get-ChildItem -LiteralPath $sessions -Filter 'session.json' -Recurse -File)[0].FullName
    Assert ($null -ne $ready -and $child.process.HasExited) ('The session recorded itself as restorable and the PowerShell tree was then killed during the apply pause'+$(if($null -eq $ready){': '+$child.job.Output+$child.job.Error}))
    Assert ($cpuAtRecord -eq 'Normal' -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'No change had landed on the probe when the session first recorded itself, nor when it was killed'
    $session=[IO.File]::ReadAllText($sessionFile)|ConvertFrom-Json
    $backup=[IO.File]::ReadAllText($session.backupManifestPath)|ConvertFrom-Json
    $snapshot=@($backup.snapshots)[0]
    Note 'backupAfterKill' $backup
    Assert ((Test-Exact $backup.actionId 'performance.gameTune.startSession') -and $backup.dryRun -eq $false -and @($backup.snapshots).Count -eq 1 -and $snapshot.processId -eq $probe.Id -and $snapshot.originalPriorityClass -eq 'Normal' -and $snapshot.proposedPriorityClass -eq 'AboveNormal') 'backup.json holds the original CPU priority of the probe although the apply never ran'
    Assert ($session.restorable -eq $true -and $session.sessionStatus -eq 'running' -and (Test-SameText ([IO.Path]::GetFileName($session.backupManifestPath)) 'backup.json')) 'session.json says the session is running and restorable and points at that backup'
    $stopped=Read-ClaimsOutput (& (Join-Path $scriptsRoot 'Stop-GameTuneSession.ps1') -SessionPath $session.sessionPath -BackupPath $session.backupManifestPath -StateRoot $state -ConfirmApply)
    Note 'undoAfterKill' @{status=$stopped.status;restorable=$stopped.restorable;errors=@($stopped.errors|ForEach-Object {$_.message})}
    Assert ($stopped.status -eq 'completed' -and $stopped.restorable -eq $false -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'Undo finds the killed session through its backup and ends restored'
}

function New-ClaimsScriptFixture([string]$Repo,[bool]$TestHooks){
    $backend=Join-Path $Repo 'backend'
    Copy-Item -LiteralPath $scriptsRoot -Destination $backend -Recurse
    New-Item -ItemType Directory -Path (Join-Path $backend 'bin')|Out-Null
    Copy-Item -LiteralPath $hostDirectory -Destination (Join-Path $backend 'bin\optimizer') -Recurse
    if($TestHooks){[IO.File]::WriteAllText((Join-Path $backend 'test-hooks.enabled'),'test hooks')}
    return Join-Path $backend 'scripts'
}

function Test-ScenarioClaimsProductionPause {
    $name='ClaimsProductionPause.exe'
    $probe=Start-Probe (Copy-Probe $name)
    $repo=New-ClaimsRepo
    $fixtureScripts=New-ClaimsScriptFixture $repo $false
    $state=Join-Path $repo 'backend\state'
    $sessions=Join-Path $state 'game-tune-sessions'
    [IO.Directory]::CreateDirectory($sessions)|Out-Null
    [IO.File]::WriteAllText((Join-Path $sessions 'test-pause-ms.txt'),'60000')
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $child=Start-ClaimsChild '$scriptsRoot=$fixtureScripts;$output=@(& (Join-Path $scriptsRoot ''Start-GameTuneSession.ps1'') -ProfilePath $profilePath -StateRoot $stateRoot -MaxDurationSeconds 1 -PollIntervalSeconds 1 -ConfirmApply) -join "`n";[IO.File]::WriteAllText($resultPath,$output)' @{profilePath=(New-ClaimsProfile $name 'game');stateRoot=$state;fixtureScripts=$fixtureScripts}
    $finished=$child.process.WaitForExit(15000)
    Assert $finished ('A script without the hooks marker ignores the 60-second pause file'+$(if(-not $finished){': '+$child.job.Output+$child.job.Error}))
    $result=Wait-ClaimsChild $child 1
    Note 'productionSession' @{seconds=$clock.Elapsed.TotalSeconds;status=$result.status}
    Assert ($result.status -eq 'completed' -and (Read-Field $probe 'cpuPriority') -eq 'AboveNormal') 'The production session applies its real probe within the normal bound'
    $backups=@(Get-ChildItem -LiteralPath $sessions -Filter 'backup.json' -Recurse -File)
    $backup=[IO.File]::ReadAllText($backups[0].FullName)|ConvertFrom-Json
    Assert (@($backup.snapshots).Count -eq 1 -and $backup.snapshots[0].processId -eq $probe.Id -and $backup.snapshots[0].originalPriorityClass -eq 'Normal' -and $backup.snapshots[0].proposedPriorityClass -eq 'AboveNormal') 'The production proof retains the real priority backup and its exact probe identity'
    $stopped=Read-ClaimsOutput (& (Join-Path $fixtureScripts 'Stop-GameTuneSession.ps1') -SessionPath $result.sessionPath -BackupPath $result.backupManifestPath -StateRoot $state -ConfirmApply)
    Assert ($stopped.status -eq 'completed' -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'Undo restores the real production probe from its exact session backup'
}

function Test-ScenarioClaimsOtherAccountSession {
    $name='ClaimsOtherAccount.exe'
    $systemPath=Copy-Probe $name 'system'
    $userPath=Copy-Probe $name 'user'
    $system=Start-SystemProcess $systemPath '900'
    $own=Start-Probe $userPath
    $repo=New-ClaimsRepo
    $id='game-tune-claims-other-account'
    $foreign=New-ClaimsSnapshot $system $systemPath 'BelowNormal'
    $mine=New-ClaimsSnapshot $own $userPath 'BelowNormal'
    $files=New-ClaimsSessionFiles $repo 'game-tune-sessions' $id (New-ClaimsSession $id 'completed') ([ordered]@{sessionId=$id;snapshots=@($foreign)})
    Save-ClaimsAndRemove (New-Rule $userPath @{cpuPriority='High'} 'Other account session' 'filename') $repo 'A session snapshot whose live process runs under the SYSTEM account does not block this account''s CPU priority rule'
    $text='Undo the Game priority change on ClaimsOtherAccount.exe (or close ClaimsOtherAccount.exe) first'
    Write-ClaimsRecord $files.backup ([ordered]@{sessionId=$id;snapshots=@($mine)})
    Assert-ClaimsRefusedWith {Save-ClaimsRule (New-Rule $userPath @{cpuPriority='High'} 'Own session' 'filename') $script:policyRoot $repo} @($text,'CPU priority') 'The same snapshot for a process of the current account still blocks the rule'
    Write-ClaimsRecord $files.backup ([ordered]@{sessionId=$id;snapshots=@($foreign,$mine)})
    Assert-ClaimsRefusedWith {Save-ClaimsRule (New-Rule $userPath @{cpuPriority='High'} 'Both sessions' 'filename') $script:policyRoot $repo} @($text,'CPU priority') 'A record that lists both still blocks because of the current account''s process'
    Remove-Item -LiteralPath $files.directory -Recurse -Force
    Save-ClaimsAndRemove (New-Rule $userPath @{cpuPriority='High'} 'After the records are gone' 'filename') $repo 'After the record is deleted the rule saves'
}

function Test-ScenarioGuardUnreadableHostState {
    $setup=Start-ClaimsHostState
    $ownerName=Split-Path $setup.path -Leaf
    $name='ClaimsGuardFree.exe'
    $freePath=Copy-Probe $name
    $free=Start-Probe $freePath
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $before=Read-Field $setup.probe 'cpuPriority'
    $held=Hold-File $setup.hostState 0
    $script:cleanups.Add({$held.stream.Dispose()}.GetNewClosure())
    $body=@'
. (Join-Path $scriptsRoot 'GovernorOwnership.Common.ps1')
$clock=[Diagnostics.Stopwatch]::StartNew()
$matched=@(Get-RooIndustriesGovernorOwnedControls -ProcessId ([int]$ownerId) -ExecutablePath $ownerPath -CreationTimeFileTimeUtc $ownerCreated)
$matchedMs=$clock.ElapsedMilliseconds
$unmatched=@(Get-RooIndustriesGovernorOwnedControls -ProcessId ([int]$freeId) -ExecutablePath $freePath -CreationTimeFileTimeUtc $freeCreated)
[IO.File]::WriteAllText($resultPath,(@{matched=$matched;matchedMs=$matchedMs;unmatched=$unmatched}|ConvertTo-Json -Compress))
'@
    $calls=Invoke-ClaimsChild $body @{ownerId=$setup.probe.Id;ownerPath=$setup.path;ownerCreated=[string]$setup.probe.StartTime.ToUniversalTime().ToFileTimeUtc();freeId=$free.Id;freePath=$freePath;freeCreated=[string]$free.StartTime.ToUniversalTime().ToFileTimeUtc()}
    Note 'ownershipWhileLocked' $calls
    Assert (@($calls.matched).Count -eq 8 -and $calls.matchedMs -ge 700 -and $calls.matchedMs -lt 2000) 'With host.json locked, an app an enabled rule matches is read as fully managed after a retry of under two seconds'
    Assert (@($calls.unmatched).Count -eq 0) 'With host.json locked, an app no rule matches is not read as managed'
    $unrelated=Invoke-ClaimsFeature 'Start-GameTuneSession.ps1' @{ProfilePath=(New-ClaimsProfile $name 'game');StateRoot=$state;MaxDurationSeconds=1;PollIntervalSeconds=1;ConfirmApply=$true}
    Note 'unrelatedGame' @{restorable=$unrelated.restorable;skipped=@($unrelated.skippedItems|ForEach-Object {$_.reason})}
    Assert ($unrelated.restorable -eq $true -and (Read-Field $free 'cpuPriority') -eq 'AboveNormal') 'Game priority changes an app no rule matches while host.json stays locked'
    $matched=Invoke-ClaimsFeature 'Start-GameTuneSession.ps1' @{ProfilePath=(New-ClaimsProfile $ownerName 'game');StateRoot=$state;MaxDurationSeconds=1;PollIntervalSeconds=1;ConfirmApply=$true}
    Note 'matchedGame' @{skipped=@($matched.skippedItems|ForEach-Object {$_.reason})}
    Assert ((Read-Field $setup.probe 'cpuPriority') -eq $before -and @($matched.skippedItems|Where-Object {$_.reason -like '*Managed by the governor*'}).Count -gt 0) 'Game priority still leaves an app an enabled rule matches alone and reports Managed by the governor'
    $log=Join-Path $script:claimsData 'process-rules\logs\governor.log'
    $text=if(Test-Path -LiteralPath $log){[IO.File]::ReadAllText($log)}else{''}
    Note 'governorLog' $text
    Assert (Test-InOneEntry $text 'Could not read the saved rules' 'host.json') 'The unreadable host.json is logged'
}

function Test-ScenarioClaimsGatePolicySession {
    $name='ClaimsGatePolicy.exe'
    $path=Copy-Probe $name
    $marker='claims-gate-policy-marker'
    $probe=Start-Probe $path ('3600 '+$marker)
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $profilePath=Join-Path $script:scenarioRoot 'policy-gate.profile.json'
    $rule=[ordered]@{ruleId='claims-gate-policy';enabled=$true;allowConfirmedApply=$true;match=[ordered]@{processNames=@($name);commandLinePatterns=@('*'+$marker+'*')};controls=[ordered]@{priorityClass='BelowNormal'};reason='Claims gate scenario.';reasonCodes=@('CLAIMS_GATE_POLICY');scenarioTags=@('validation');risk='low'}
    $profile=[ordered]@{schemaVersion=1;productName='Roo Industries Optimization Suite';profileId='claims-gate-policy';name='Claims gate policy';profileKind='persistent-process-policy';risk='low';targetScenario='Claims gate scenario.'
        protectedCatalogPath=(Join-Path $repoRoot 'backend\profiles\protected-processes.json')
        policy=[ordered]@{session=[ordered]@{pollIntervalSeconds=1;maxSessionDurationSeconds=2};safety=[ordered]@{confirmedApplyRequiresRuleAllow=$true;confirmedApplyRequiresPathRoot=$true;confirmedApplyPathRoots=@((Split-Path $path -Parent))};protectedProcesses=@();rules=@($rule)}
        telemetryTargets=@('persistent-policy-enforcement')
        rollbackPolicy=[ordered]@{supported=$true;scope='persistent-process-policy-controls';stateRoot='temp-validation-state';restoreOriginalPriorityClass=$true;restoreOriginalAffinityMask=$true;restoreOriginalIoPriority=$true;restoreOriginalGpuPriority=$true}
        safety=[ordered]@{confirmedApplyChanges=@('priorityClass');continuousEnforcement=$true;runtimeService=$false;requiresExplicitApplyRoots=$true}}
    Write-ClaimsRecord $profilePath $profile
    $holder=Start-ClaimsGateHolder 12000
    $session=Start-ClaimsChild '$output=@(& (Join-Path $scriptsRoot ''Start-ProcessPolicySession.ps1'') -ProfilePath $profilePath -StateRoot $stateRoot -MaxDurationSeconds 2 -PollIntervalSeconds 1 -ConfirmApply -IncludeCommandLine) -join "`n";[IO.File]::WriteAllText($resultPath,$output)' @{profilePath=$profilePath;stateRoot=$state}
    $during=Watch-ClaimsDuringHold $holder $probe 'cpuPriority'
    $result=Wait-ClaimsChild $session
    Note 'policySessionGate' @{during=$during;status=$result.status;restorable=$result.restorable;changed=@($result.changedItems).Count;warnings=@($result.warnings|ForEach-Object {$_.code});error=$result.error}
    Assert ((@($during) -join ',') -eq 'Normal') 'A persistent policy session did not change the probe while a rule change held the governor gate'
    Assert ((Read-Field $probe 'cpuPriority') -eq 'BelowNormal' -and $result.restorable -eq $true) 'The persistent policy session changed the probe after the gate was released and left a restorable session'
    $stopped=Read-ClaimsOutput (& (Join-Path $scriptsRoot 'Stop-ProcessPolicySession.ps1') -SessionPath $result.sessionPath -ConfirmApply)
    Assert ($stopped.restorable -eq $false -and (Read-Field $probe 'cpuPriority') -eq 'Normal') 'Stopping the persistent policy session put the probe back'
    Wait-ClaimsChild $holder.child|Out-Null
}

function Test-ScenarioClaimsPolicyUnreadableCommand {
    $matcher=Invoke-ClaimsChild @'
. (Join-Path $scriptsRoot 'ProcessProfile.Common.ps1')
$rules=@([pscustomobject]@{ruleId='by-command';match=[pscustomobject]@{commandLinePatterns=@('*marker*')}},[pscustomobject]@{ruleId='by-name';match=[pscustomobject]@{processNames=@('probe.exe')}})
$found=Get-RooIndustriesRuleMatch ([pscustomobject]@{name='probe.exe';commandLine=''}) ([pscustomobject]@{rules=$rules}) @()
. (Join-Path $scriptsRoot 'ProcessGovernor.Common.ps1')
$catalog=[pscustomobject]@{protectedProcesses=@()}
$profile=[pscustomobject]@{rules=@([pscustomobject]@{ruleId='demote-by-command';action=[pscustomobject]@{actionType='setPriority';priorityClass='BelowNormal'};match=[pscustomobject]@{commandLinePatterns=@('*marker*')}});safeCandidates=@([pscustomobject]@{ruleId='safe-by-name';match=[pscustomobject]@{processNames=@('probe.exe')}});candidateSelectors=@([pscustomobject]@{ruleId='govern-by-command';match=[pscustomobject]@{commandLinePatterns=@('*marker*')}},[pscustomobject]@{ruleId='govern-by-name';match=[pscustomobject]@{processNames=@('probe.exe')}})}
$config=Get-RooIndustriesProcessGovernorConfig $profile
$classes=@{};$decisions=@{}
foreach($case in @{key='marked';line='probe.exe marker'},@{key='other';line='probe.exe other'},@{key='blank';line=''}){
    $line=$case.line
    $proc=[pscustomobject]@{pid=$PID;name='probe.exe';commandLine=$line;canChangePriority=$true;cpuPercent=90}
    $info=Get-RooIndustriesProcessClassificationInfo $proc $profile $catalog ''
    $classes[$case.key]=@{classification=$info.classification;rule=[string]$info.matchedRuleId;reasons=@($info.reasonCodes);canChange=$info.canChangePriority}
    $decision=Get-RooIndustriesProcessGovernorDecision $proc $profile $catalog 1 $config
    $decisions[$case.key]=@{matched=$decision.candidateMatched;rule=[string]$decision.matchedRuleId;reasons=@($decision.reasonCodes)}
}
function Get-RooIndustriesGovernorCpuSample{param([int]$SampleIntervalMilliseconds,[switch]$IncludeCommandLine)[pscustomobject]@{totalCpuPercent=100;processes=@([pscustomobject]@{pid=$PID;name='probe.exe';commandLine='';cpuPercent=90})}}
$preview=Get-RooIndustriesProcessGovernorPreview -Profile $profile -ProtectedCatalog $catalog -ForegroundProcessId 1
[IO.File]::WriteAllText($resultPath,(@{matched=$found.matched;rule=[string]$found.rule.ruleId;classes=$classes;decisions=$decisions;preview=@($preview.preview|ForEach-Object {[string]$_.reason})}|ConvertTo-Json -Compress -Depth 5))
'@
    Note 'profileUnreadableCommand' @{matched=$matcher.matched;rule=$matcher.rule;classes=$matcher.classes;decisions=$matcher.decisions;preview=$matcher.preview}
    Assert ($matcher.matched -eq $false) 'A process whose command line is unreadable is not matched by a lower rule while a command-line rule above it is undecided'
    $marked=$matcher.classes.marked;$other=$matcher.classes.other;$blank=$matcher.classes.blank
    Assert ($marked.classification -eq 'demotionCandidate' -and $other.classification -eq 'safeCandidate' -and $blank.classification -eq 'unknown' -and -not $blank.rule -and @($blank.reasons) -contains 'COMMAND_LINE_UNREADABLE' -and $blank.canChange -eq $false) 'An unreadable command line leaves the profile classification undecided instead of falling through to a safe candidate'
    $marked=$matcher.decisions.marked;$other=$matcher.decisions.other;$blank=$matcher.decisions.blank
    Assert ($marked.rule -eq 'govern-by-command' -and $other.rule -eq 'govern-by-name' -and $blank.matched -eq $false -and @($blank.reasons) -contains 'COMMAND_LINE_UNREADABLE' -and @($blank.reasons) -notcontains 'NO_GOVERNOR_CANDIDATE_MATCH' -and @($matcher.preview).Count -eq 0) 'An unreadable command line leaves the governor candidate undecided and out of the preview, not reported as no match'
    $name='ClaimsUnreadableCommand.exe'
    $path=Copy-Probe $name
    $marker='claims-unreadable-command-marker'
    $repo=New-ClaimsRepo
    $state=Join-Path $repo 'backend\state'
    $body=@'
Add-Type -TypeDefinition 'public static class RooIndustriesProcessPolicyCommandLineReader { public static string TryGetCommandLine(int processId) { return null; } }'
function global:Get-CimInstance{foreach($row in @(CimCmdlets\Get-CimInstance @args)){if($row.ProcessId -eq [int]$probeId -and ($blankAlways -eq 'True' -or [string](Get-Process -Id ([int]$probeId)).PriorityClass -eq 'BelowNormal')){[pscustomobject]@{ProcessId=$row.ProcessId;Name=$row.Name;ExecutablePath=$(if($blankPath -eq 'True'){$null}else{$row.ExecutablePath});CommandLine=$null;CreationDate=$row.CreationDate}}else{$row}}}
$standIn=[IO.File]::ReadAllText((Join-Path $scriptsRoot 'ProcessPolicy.Common.ps1')).Contains('ProcessStop]::Read(')
if($standIn){
    $real=[IO.File]::ReadAllText((Join-Path $scriptsRoot '..\native\ProcessOutput\RooIndustriesProcessStop.cs')).Replace('namespace RooIndustries.Optimization.ProcessOutput','namespace RooIndustriesClaimsReal')
    Add-Type -TypeDefinition ($real+'
namespace RooIndustries.Optimization.ProcessOutput { public static class ProcessStop { public static int Unread, Unnamed; public static string Read(int processId, out long created, out string image, out int error) { string result = RooIndustriesClaimsReal.ProcessStop.Read(processId, out created, out image, out error).ToString(); if (processId == Unread) { created = 0; image = null; error = 5; return "Error"; } if (processId == Unnamed && result == "Running") { image = null; error = 31; return "Error"; } return result; } } }')
    if($blankStart -eq 'True'){[RooIndustries.Optimization.ProcessOutput.ProcessStop]::Unread=[int]$probeId}
}
function global:Get-Process{
    $listing=$args -notcontains '-Id' -and $args -notcontains '-Name'
    foreach($live in @(Microsoft.PowerShell.Management\Get-Process @args)){
        if(-not $listing -or $live.Id -ne [int]$probeId){$live;continue}
        $lowered=[string]$live.PriorityClass -eq 'BelowNormal'
        if($blankPath -eq 'True' -and $lowered -and $standIn){[RooIndustries.Optimization.ProcessOutput.ProcessStop]::Unnamed=$live.Id}
        if(($blankPath -eq 'True' -and $lowered) -or ($blankStart -eq 'True' -and -not $global:RooIndustriesPollOne)){[pscustomobject]@{Id=$live.Id;ProcessName=$live.ProcessName;Path=$(if($blankPath -eq 'True'){$null}else{$live.Path});PriorityClass=$live.PriorityClass;SessionId=$live.SessionId;StartTime=$(if($blankStart -eq 'True'){$null}else{$live.StartTime})}}
        else{$live}
    }
}
function global:Start-Sleep{
    if($MyInvocation.ScriptName -like '*\Start-ProcessPolicySession.ps1' -and $blankStart -eq 'True' -and $state.pollCount -eq 1 -and -not $global:RooIndustriesPollOne){
        $global:RooIndustriesPollOne=[string](Microsoft.PowerShell.Management\Get-Process -Id ([int]$probeId)).PriorityClass
        [IO.File]::WriteAllText($parkedPath+'.first',$global:RooIndustriesPollOne)
        if($standIn){[RooIndustries.Optimization.ProcessOutput.ProcessStop]::Unread=0}
    }
    if($MyInvocation.ScriptName -like '*\Start-ProcessPolicySession.ps1' -and $state.pollCount -ge 2){[IO.File]::WriteAllText($parkedPath,$state.sessionPath);[Threading.Thread]::Sleep(-1)};Microsoft.PowerShell.Utility\Start-Sleep @args}
$output=@(& (Join-Path $scriptsRoot 'Start-ProcessPolicySession.ps1') -ProfilePath $profilePath -StateRoot $stateRoot -ConfirmApply -IncludeCommandLine) -join "`n"
[IO.File]::WriteAllText($resultPath,$output)
'@
    foreach($case in 'kept','path','start','excluded'){
        $probe=Start-Probe $path ('3600 '+$marker)
        $match=if($case -ne 'excluded'){[ordered]@{processNames=@($name);commandLinePatterns=@('*'+$marker+'*')}}else{[ordered]@{processNames=@($name);excludeCommandLinePatterns=@('*'+$marker+'*')}}
        $rule=[ordered]@{ruleId=('claims-unreadable-'+$case);enabled=$true;allowConfirmedApply=$true;match=$match;controls=[ordered]@{priorityClass='BelowNormal'};reason='Claims unreadable command scenario.';reasonCodes=@('CLAIMS_UNREADABLE_COMMAND');scenarioTags=@('validation');risk='low'}
        $profile=[ordered]@{schemaVersion=1;productName='Roo Industries Optimization Suite';profileId=('claims-unreadable-'+$case);name='Claims unreadable command';profileKind='persistent-process-policy';risk='low';targetScenario='Claims unreadable command scenario.'
            protectedCatalogPath=(Join-Path $repoRoot 'backend\profiles\protected-processes.json')
            policy=[ordered]@{session=[ordered]@{pollIntervalSeconds=1;maxSessionDurationSeconds=600};safety=[ordered]@{confirmedApplyRequiresRuleAllow=$true;confirmedApplyRequiresPathRoot=$true;confirmedApplyPathRoots=@((Split-Path $path -Parent))};protectedProcesses=@();rules=@($rule)}
            telemetryTargets=@('persistent-policy-enforcement')
            rollbackPolicy=[ordered]@{supported=$true;scope='persistent-process-policy-controls';stateRoot='temp-validation-state';restoreOriginalPriorityClass=$true;restoreOriginalAffinityMask=$true;restoreOriginalIoPriority=$true;restoreOriginalGpuPriority=$true}
            safety=[ordered]@{confirmedApplyChanges=@('priorityClass');continuousEnforcement=$true;runtimeService=$false;requiresExplicitApplyRoots=$true}}
        $profilePath=Join-Path $script:scenarioRoot ('policy-unreadable-'+$case+'.profile.json')
        Write-ClaimsRecord $profilePath $profile
        $parked=Join-Path $script:scenarioRoot ('policy-unreadable-'+$case+'.parked')
        $child=Start-ClaimsChild $body @{profilePath=$profilePath;stateRoot=$state;probeId=$probe.Id;blankAlways=($case -eq 'excluded');blankPath=($case -eq 'path');blankStart=($case -eq 'start');parkedPath=$parked}
        $null=Wait-Until {(Test-Path -LiteralPath $parked) -or $child.process.HasExited} 120
        $priority=Read-Field $probe 'cpuPriority'
        if(-not $child.process.HasExited){$child.process.Kill()}
        $child.process.WaitForExit()
        if(-not (Test-Path -LiteralPath $parked)){throw ('The policy session did not finish poll 2 within 120 seconds ('+$case+'): '+$child.error.Result+' '+$child.output.Result)}
        $result=[IO.File]::ReadAllText([IO.File]::ReadAllText($parked))|ConvertFrom-Json
        $dropped=@($result.skippedItems|Where-Object {$_.reason -eq 'Policy-controlled process exited before restore.'}).Count
        Note ('policyUnreadableCommand-'+$case) @{priority=$priority;polls=$result.pollCount;changed=@($result.changedItems).Count;dropped=$dropped;restorable=$result.restorable;errors=@($result.errors).Count}
        if($result.restorable){$stopped=Read-ClaimsOutput (& (Join-Path $scriptsRoot 'Stop-ProcessPolicySession.ps1') -SessionPath $result.sessionPath -ConfirmApply)}
        if($case -eq 'start'){
            $first=if(Test-Path -LiteralPath ($parked+'.first')){[IO.File]::ReadAllText($parked+'.first')}
            Note 'policyUnreadableStart' @{afterFirstPoll=$first;dropped=$dropped;priority=$priority}
            Assert ($first -eq 'Normal' -and $dropped -eq 0 -and $priority -eq 'BelowNormal' -and $result.restorable -eq $true) ('A process whose start time cannot be read on the first poll is left alone on that poll and controlled on the next, never dropped as exited (after poll 1: '+$first+', dropped '+$dropped+')')
        }
        if($case -ne 'excluded'){
            $lost=switch($case){'path'{'command line and path'};'start'{'start time'};default{'command line'}}
            if($case -ne 'start'){Assert ($dropped -eq 0 -and $priority -eq 'BelowNormal' -and $result.restorable -eq $true) ('A controlled process whose '+$lost+' turn unreadable stays under the session instead of being dropped as exited')}
            Assert ($stopped.restorable -eq $false -and (Read-Field $probe 'cpuPriority') -eq 'Normal') ('Stopping the session put the process with an unreadable '+$lost+' back')
        } else {
            Assert (@($result.changedItems).Count -eq 0 -and $priority -eq 'Normal') 'A process whose command line is unreadable is not changed by a rule that excludes it by command line'
        }
    }
}
