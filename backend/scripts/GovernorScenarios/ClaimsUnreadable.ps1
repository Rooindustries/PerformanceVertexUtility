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
$scriptsRoot=$fixtureScripts
. (Join-Path $scriptsRoot 'GovernorOwnership.Common.ps1')
$clock=[Diagnostics.Stopwatch]::StartNew()
$matched=@(Get-RooIndustriesGovernorOwnedControls -ProcessId ([int]$ownerId) -ExecutablePath $ownerPath -CreationTimeFileTimeUtc $ownerCreated)
$matchedMs=$clock.ElapsedMilliseconds
$unmatched=@(Get-RooIndustriesGovernorOwnedControls -ProcessId ([int]$freeId) -ExecutablePath $freePath -CreationTimeFileTimeUtc $freeCreated)
[IO.File]::WriteAllText($resultPath,(@{matched=$matched;matchedMs=$matchedMs;unmatched=$unmatched}|ConvertTo-Json -Compress))
'@
    $calls=Invoke-ClaimsChild $body @{ownerId=$setup.probe.Id;ownerPath=$setup.path;ownerCreated=[string]$setup.probe.StartTime.ToUniversalTime().ToFileTimeUtc();freeId=$free.Id;freePath=$freePath;freeCreated=[string]$free.StartTime.ToUniversalTime().ToFileTimeUtc();fixtureScripts=(New-ClaimsScriptFixture $repo $false)}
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
    $logged=Read-GovernorRecords $script:claimsRules
    Assert (@(Get-GovernorRecords $logged 'Could not read the saved rules'|Where-Object {$_.PSObject.Properties['hostState'] -and $_.hostState.win32Error -in @(32,33)}).Count -gt 0) 'The locked host.json is logged as a host state sharing violation'
    Assert-GovernorLogSafe $logged @($script:claimsData)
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

function Get-OwnershipCause($Record){
    if($Record.kind -ne 'Could not read the saved rules'){return $Record.kind+' '+$Record.data.rules}
    $parts=@()
    foreach($name in @('folder','hostState')){if($Record.data.PSObject.Properties[$name]){$parts+=$name+' '+$Record.data.$name.exception}}
    foreach($name in @('previews','ruleFiles')){
        $failures=@($Record.data.($name.TrimEnd('s')+'Failures')|ForEach-Object {' '+$_.exception+'/'+$_.win32Error+'/'+$_.reason})
        $parts+=$name+' '+$Record.data.$name+($failures -join '')
    }
    return $parts -join ', '
}

function Test-ScenarioClaimsOwnershipLogCauses {
    Initialize-ClaimsRedirect
    $scriptsRoot=New-ClaimsScriptFixture (New-ClaimsRepo) $false
    $body=@'
. (Join-Path $scriptsRoot 'GovernorOwnership.Common.ps1')
$root=Join-Path (Get-RooIndustriesLocalDataRoot) 'process-rules'
$rules=Join-Path $root 'rules'
$hostPath=Join-Path $root 'host.json'
$spool=Join-Path $root 'logs'
[IO.Directory]::CreateDirectory($rules)|Out-Null
$locked=Join-Path $rules ([Guid]::NewGuid().ToString('N')+'.json')
$damaged=Join-Path $rules ([Guid]::NewGuid().ToString('N')+'.json')
[IO.File]::WriteAllText($locked,'{"enabled":false}')
$noPreview='{"instances":[{"status":"active","previewPath":'+(ConvertTo-Json (Join-Path $root 'missing-preview.json'))+',"process":{"processId":4,"creationTimeFileTimeUtc":"1"}}]}'
function Step([string[]]$Hold,[bool]$Deny=$false){
    $script:RooIndustriesGovernorOwnership=$null
    $script:RooIndustriesGovernorOwnershipFailedAtUtc=[DateTime]::MinValue
    $script:RooIndustriesGovernorOwnershipLoggedAtUtc=[DateTime]::MinValue
    $script:RooIndustriesGovernorDamagedLoggedAtUtc=[DateTime]::MinValue
    $before=if(Test-Path -LiteralPath $spool){[IO.Directory]::GetFiles($spool,'*.r').Count}else{0}
    $streams=@($Hold|ForEach-Object {[IO.File]::Open($_,'Open','Read','None')})
    $folder=[IO.DirectoryInfo]::new($rules)
    $denial=[Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.WindowsIdentity]::GetCurrent().User,'ListDirectory','Deny')
    $acl=$folder.GetAccessControl()
    if($Deny){$acl.AddAccessRule($denial);$folder.SetAccessControl($acl)}
    try {Get-RooIndustriesGovernorOwnership|Out-Null}
    finally {
        foreach($stream in $streams){$stream.Dispose()}
        if($Deny){[void]$acl.RemoveAccessRule($denial);$folder.SetAccessControl($acl)}
    }
    return [IO.Directory]::GetFiles($spool,'*.r').Count-$before
}
$counts=@()
$counts+=Step @($locked)
[IO.File]::WriteAllText($hostPath,$noPreview)
$counts+=Step @()
$counts+=Step @($hostPath)
[IO.File]::Delete($hostPath)
$counts+=Step @() $true
[IO.File]::WriteAllText($damaged,'{"schemaVersion":1,"ruleId":')
[IO.File]::WriteAllText($hostPath,$noPreview)
$counts+=Step @($locked)
$counts+=Step @($locked,$hostPath)
[IO.File]::WriteAllText($hostPath,'null')
[IO.File]::WriteAllText($damaged,'null')
$counts+=Step @()
[IO.File]::Delete($damaged)
$previewPath=Join-Path $root 'damaged-preview.json'
[IO.File]::WriteAllText($hostPath,$noPreview.Replace('missing-preview.json','damaged-preview.json'))
foreach($text in @('null','{"desired":')){
    [IO.File]::WriteAllText($previewPath,$text)
    $counts+=Step @()
}
[IO.File]::Delete($hostPath)
$file=[IO.FileInfo]::new($locked)
$fileAcl=$file.GetAccessControl()
$fileDenial=[Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.WindowsIdentity]::GetCurrent().User,'ReadData','Deny')
$fileAcl.AddAccessRule($fileDenial);$file.SetAccessControl($fileAcl)
try {$counts+=Step @()} finally {[void]$fileAcl.RemoveAccessRule($fileDenial);$file.SetAccessControl($fileAcl)}
[IO.File]::WriteAllText($resultPath,(@{counts=$counts;files=@((Split-Path $locked -Leaf),(Split-Path $damaged -Leaf))}|ConvertTo-Json -Compress))
'@
    $result=Invoke-ClaimsChild $body
    $spool=Join-Path $script:claimsRules 'logs'
    for($drain=0;$drain -lt 8 -and [IO.Directory]::GetFiles($spool,'*.r').Count -gt 0;$drain++){Core 'governor-log-write' @{} $script:claimsRules|Out-Null}
    $logged=Read-GovernorRecords $script:claimsRules
    $records=@($logged.records|Where-Object {$_.kind -cne 'Kept saved rules after a PC name change'})
    $causes=@($records|ForEach-Object {Get-OwnershipCause $_})
    Note 'ownershipLogCauses' ([ordered]@{counts=$result.counts;causes=$causes;log=$logged.text})
    $skipped='Skipped damaged saved rules while checking which process settings the governor manages 1'
    $held='ruleFiles 1 IOException/32/'
    $missing='previews 1 FileNotFoundException/2/'
    $expected=@(('previews 0, '+$held),($missing+', ruleFiles 0'),'hostState IOException, previews 0, ruleFiles 0','folder UnauthorizedAccessException, previews 0, ruleFiles 0',
        ($missing+', '+$held),$skipped,('hostState IOException, previews 0, '+$held),$skipped,'hostState InvalidDataException, previews 0, ruleFiles 0',$skipped)
    Assert ((@($result.counts) -join ',') -eq '1,1,1,1,2,2,2,1,1,1') 'Each ownership read writes one record for its read failures, and one more for a damaged rule in the same read'
    Assert (($causes[0..9] -join ' | ') -eq ($expected -join ' | ')) 'The record names each cause on its own: an unreadable rule file, an unreadable process record, an unreadable host state and an unreadable rules folder, alone and together'
    Assert ($records.Count -ge 13 -and $records[8].data.hostState.reason -ceq 'EmptyDocument' -and (@($records[9].data.failures|ForEach-Object {$_.reason}) -join ',') -ceq 'EmptyDocument') 'A host state and a rule file holding no JSON value are logged with that reason code'
    Assert ($causes.Count -eq 13 -and $causes[10] -ceq 'previews 1 InvalidDataException//EmptyDocument, ruleFiles 0' -and $causes[11] -clike 'previews 1 */*/, ruleFiles 0' -and $causes[11] -cne $causes[10]) 'A damaged process record preview is logged with its reason, and a cut one with its own failure type'
    Assert ($causes[12] -ceq 'previews 0, ruleFiles 1 UnauthorizedAccessException/5/') 'A rule file the user may not read is logged with its access error, apart from a rule file another program holds'
    Assert-GovernorLogSafe $logged (@($script:claimsData)+@($result.files))
}

function Test-ScenarioClaimsLogTwoWriters {
    Initialize-ClaimsRedirect
    $scriptsRoot=New-ClaimsScriptFixture (New-ClaimsRepo) $false
    $logs=Join-Path $script:claimsRules 'logs'
    [IO.Directory]::CreateDirectory($logs)|Out-Null
    $log=Join-Path $logs 'governor.log'
    $pause=Join-Path $logs 'rotate-pause.request'
    $busy=Join-Path $logs 'write-busy.signal'
    $kind='Skipped damaged saved rules while checking which process settings the governor manages: '
    $text={param($Rules) $kind+'{"rules":'+$Rules+',"failures":[{"exception":"InvalidDataException","hResult":-2146233087,"reason":"EmptyDocument"}]}'}
    $seeded=('2026-12-07T10:00:00.0000000Z '+(& $text 9)+"`r`n")*2400
    $writer=@'
$output=@((@{schemaVersion=1;repoRoot=$repo;policyRoot=$rulesRoot;confirm=$true}|ConvertTo-Json -Compress)|& $dotnet $hostDll 'governor-log-write' '-') -join "`n"
[IO.File]::WriteAllText($resultPath,(@{exit=$LASTEXITCODE;output=$output}|ConvertTo-Json -Compress))
'@
    $producer=@'
. (Join-Path $scriptsRoot 'GovernorOwnership.Common.ps1')
Write-RooIndustriesGovernorOwnershipLog $rulesRoot 'Skipped damaged saved rules while checking which process settings the governor manages' ([ordered]@{rules=3;failures=@([ordered]@{exception='InvalidDataException';hResult=-2146233087;reason='EmptyDocument'})})
$mapped=@([Threading.Tasks.TaskCanceledException]::new(),[Net.Sockets.SocketException]::new(10061)|ForEach-Object {ConvertTo-RooIndustriesGovernorFailure $_})
[IO.File]::WriteAllText($resultPath,(@{exceptions=$script:RooIndustriesGovernorLogExceptions;reasons=$script:RooIndustriesGovernorLogReasons;mapped=$mapped}|ConvertTo-Json -Compress -Depth 4))
'@
    [IO.File]::WriteAllText($log,$seeded)
    [IO.File]::WriteAllText($log+'.1','2026-12-07T09:00:00.0000000Z Kept saved rules after a PC name change: {"keptRules":1,"discardedWorkerState":false}'+"`r`n")
    if(Test-Path -LiteralPath $busy){[IO.File]::Delete($busy)}
    [IO.File]::WriteAllText($pause,'60000')
    $first=Start-ClaimsChild $writer @{dotnet=$DotNetPath;hostDll=(Join-Path $hostDirectory 'Optimizer.Host.dll');repo=$repoRoot;rulesRoot=$script:claimsRules}
    try {
        $clock=[Diagnostics.Stopwatch]::StartNew()
        while(Test-Path -LiteralPath $pause){if($clock.Elapsed.TotalSeconds -gt 120){throw 'The first log writer did not reach its rotation.'};Start-Sleep -Milliseconds 10}
        $result=Invoke-ClaimsChild $producer @{rulesRoot=$script:claimsRules}
        Core 'governor-log-write' @{message=('2026-12-07T10:00:00.0000000Z '+(& $text 2))} $script:claimsRules|Out-Null
    } finally {if(Test-Path -LiteralPath $pause){[IO.File]::Delete($pause)}}
    $firstResult=Wait-ClaimsChild $first
    $read=Core 'governor-log-read' @{} $script:claimsRules
    $lines=@([IO.File]::ReadAllLines($log))
    Note 'twoWriters' ([ordered]@{first=$firstResult;log=$lines;rotatedBytes=([IO.FileInfo]::new($log+'.1')).Length;secondWaited=(Test-Path -LiteralPath $busy);mapped=$result.mapped})
    Assert (Test-Path -LiteralPath $busy) 'The second log writer found the log busy while the first one held it to rotate'
    Assert ($firstResult.exit -eq 0 -and [IO.File]::ReadAllText($log+'.1') -ceq $seeded) 'Two log writers meeting a full log rotate it once and the previous log is kept whole'
    $kinds=@($lines|ForEach-Object {$_.Substring(29)}|Sort-Object)
    Assert ($kinds.Count -eq 3 -and $kinds[0] -ceq 'Kept saved rules after a PC name change: {"keptRules":7,"discardedWorkerState":false}' -and $kinds[1] -ceq (& $text 2) -and $kinds[2] -ceq (& $text 3) -and $read.leftOut -eq 0) 'The writer that waited for the busy log still adds its record, and a script record spooled meanwhile is stored once'
    Assert ((@($result.exceptions) -join ',') -ceq (@($read.exceptions) -join ',')) 'The PowerShell writer and the app use the same list of failure types'
    Assert ((@($result.reasons) -join ',') -ceq (@($read.reasons) -join ',')) 'The PowerShell writer and the app use the same list of reason codes'
    Assert ((@($result.mapped|ForEach-Object {[string]$_.exception+' '+$_.win32Error}) -join ',') -ceq 'OperationCanceledException ,Win32Exception 10061') 'A failure type the list does not name is logged as its nearest listed type'
}

function Test-ScenarioClaimsLogRotationKeepsPrevious {
    Initialize-ClaimsRedirect
    $logs=Join-Path $script:claimsRules 'logs'
    [IO.Directory]::CreateDirectory($logs)|Out-Null
    $log=Join-Path $logs 'governor.log'
    $kind='Skipped damaged saved rules while checking which process settings the governor manages: '
    $seeded=('2026-12-07T10:00:00.0000000Z '+$kind+'{"rules":9,"failures":[{"exception":"InvalidDataException","hResult":-2146233087,"reason":"EmptyDocument"}]}'+"`r`n")*2400
    $previous='2026-12-07T09:00:00.0000000Z Kept saved rules after a PC name change: {"keptRules":1,"discardedWorkerState":false}'+"`r`n"
    [IO.File]::WriteAllText($log,$seeded)
    [IO.File]::WriteAllText($log+'.1',$previous)
    $written={param($Rules) $kind+'{"rules":'+$Rules+',"failures":[{"exception":"InvalidDataException","hResult":-2146233087,"reason":"EmptyDocument"}]}'}
    $report=[IO.FileStream]::new($log+'.1','Open','Read',([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    $other=[IO.FileStream]::new($log,'Open','Read','ReadWrite')
    try {Core 'governor-log-write' @{message=('2026-12-07T10:00:00.0000000Z '+(& $written 2))} $script:claimsRules|Out-Null} finally {$report.Dispose();$other.Dispose()}
    $kept=[IO.File]::Exists($log+'.1') -and [IO.File]::ReadAllText($log+'.1') -ceq $previous
    $active=[IO.File]::ReadAllText($log)
    $lines=@([IO.File]::ReadAllLines($log))
    Note 'rotationBlocked' ([ordered]@{rotatedKept=$kept;activeLines=$lines.Count;last=$lines[-1]})
    Assert $kept 'A rotation that cannot finish while a report reads the previous governor log keeps the previous log whole'
    Assert ($active.StartsWith($seeded) -and $lines.Count -eq 2401 -and $lines[-1].Substring(29) -ceq (& $written 2)) 'The active governor log keeps every record when its rotation cannot finish, the new one included'
    Core 'governor-log-write' @{message=('2026-12-07T10:00:00.0000000Z '+(& $written 3))} $script:claimsRules|Out-Null
    $rotated=@([IO.File]::ReadAllLines($log+'.1'))
    $lines=@([IO.File]::ReadAllLines($log))
    Assert ([IO.File]::ReadAllText($log+'.1').StartsWith($seeded) -and $rotated.Count -eq 2401 -and $rotated[-1].Substring(29) -ceq (& $written 2) -and $lines.Count -eq 1 -and $lines[0].Substring(29) -ceq (& $written 3)) 'The next write rotates the governor log once nothing holds it, and no record is lost'
    $writer=[IO.FileStream]::new($log,'Open','ReadWrite',([IO.FileShare]::Read -bor [IO.FileShare]::Delete))
    try {$read=try {Core 'governor-log-read' @{} $script:claimsRules} catch {$null}} finally {$writer.Dispose()}
    Assert ($read -and @($read.records).Count -eq 2402 -and $read.leftOut -eq 0) 'The test log reader reads both governor logs while a writer holds the active log'
}

function Test-ScenarioClaimsLogSpool {
    Initialize-ClaimsRedirect
    $scriptsRoot=New-ClaimsScriptFixture (New-ClaimsRepo) $false
    $logs=Join-Path $script:claimsRules 'logs'
    [IO.Directory]::CreateDirectory($logs)|Out-Null
    $log=Join-Path $logs 'governor.log'
    $kind='Skipped damaged saved rules while checking which process settings the governor manages: '
    $text={param($Rules) $kind+'{"rules":'+$Rules+',"failures":[{"exception":"InvalidDataException","hResult":-2146233087,"reason":"EmptyDocument"}]}'}
    $line={param($Rules) '2026-12-07T10:00:00.0000000Z '+(& $text $Rules)}
    $count={param($Rules,$Folder=$logs) @(@((Join-Path $Folder 'governor.log'),(Join-Path $Folder 'governor.log.1'))|Where-Object {Test-Path -LiteralPath $_}|ForEach-Object {[IO.File]::ReadAllLines($_)}|Where-Object {$_.Length -gt 29 -and $_.Substring(29) -ceq (& $text $Rules)}).Count}
    $spooled={param($Folder=$logs) @([IO.Directory]::GetFiles($Folder)|Where-Object {$_.EndsWith('.r') -or $_.EndsWith('.taking')})}
    $seed={param($Name,$Rules) $path=Join-Path $logs $Name;[IO.File]::WriteAllText($path,(& $line $Rules),[Text.UTF8Encoding]::new($false));$path}
    $ingest={Core 'governor-log-write' @{} $script:claimsRules|Out-Null}
    $body=@'
. (Join-Path $scriptsRoot 'GovernorOwnership.Common.ps1')
if($stamp){function Get-Date {[DateTime]::Parse($stamp,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::RoundtripKind)}}
if($names){$script:drawn=@($names -split ',');function New-Guid {$next=$script:drawn[0];if($script:drawn.Count -gt 1){$script:drawn=@($script:drawn|Select-Object -Skip 1)};[pscustomobject]@{Guid=$next+'-0'}}}
$warnings=@(Write-RooIndustriesGovernorOwnershipLog $rulesRoot 'Skipped damaged saved rules while checking which process settings the governor manages' ([ordered]@{rules=[int]$rules;failures=@([ordered]@{exception='InvalidDataException';hResult=-2146233087;reason='EmptyDocument'})}) 3>&1|ForEach-Object {[string]$_})
[IO.File]::WriteAllText($resultPath,(@{warnings=$warnings}|ConvertTo-Json -Compress))
'@

    $result=Invoke-ClaimsChild $body @{rules='21';rulesRoot=$script:claimsRules}
    $waiting=@(& $spooled)
    & $ingest
    Note 'spoolWaits' ([ordered]@{warnings=$result.warnings;waiting=$waiting;stored=(& $count 21);left=@(& $spooled).Count})
    Assert (@($result.warnings).Count -eq 0 -and $waiting.Count -eq 1 -and $waiting[0] -match '\\[0-9a-f]{8}\.r$' -and (& $count 21) -eq 1 -and @(& $spooled).Count -eq 0) 'A script saves its record in the spool and returns without starting the app''s log writer, and the writer''s next run stores it once'

    $claimed=Join-Path $logs 'aaaaaaaa.t'
    [IO.File]::WriteAllText($claimed,'planted')
    $other=& $seed 'bbbbbbbb.r' 82
    $pending=& $seed 'dddddddd.7.taking' 84
    try {
        $result=Invoke-ClaimsChild $body @{rules='81';rulesRoot=$script:claimsRules;names='dddddddd,aaaaaaaa,bbbbbbbb,cccccccc'}
        $drawn=Join-Path $logs 'cccccccc.r'
        $kept=[IO.File]::ReadAllText($claimed) -ceq 'planted' -and [IO.File]::ReadAllText($other) -ceq (& $line 82) -and [IO.File]::ReadAllText($pending) -ceq (& $line 84) -and -not (Test-Path -LiteralPath (Join-Path $logs 'bbbbbbbb.t')) -and -not (Test-Path -LiteralPath (Join-Path $logs 'dddddddd.r'))
        $saved=(Test-Path -LiteralPath $drawn) -and [IO.File]::ReadAllText($drawn).Substring(29) -ceq (& $text 81)
        & $ingest
        Note 'spoolNameTaken' ([ordered]@{warnings=$result.warnings;kept=$kept;saved=$saved;stored=(& $count 81);other=(& $count 82)})
        Assert (@($result.warnings).Count -eq 0 -and $kept -and $saved -and (& $count 81) -eq 1 -and (& $count 82) -eq 1 -and (& $count 84) -eq 1 -and @(& $spooled).Count -eq 0) 'A script that draws spool names already taken, a waiting taking file''s name among them, draws again, keeps the files that hold them, and its record is stored once'
        [IO.File]::Delete($claimed)
        [IO.File]::WriteAllText($claimed,'planted')
        $result=Invoke-ClaimsChild $body @{rules='83';rulesRoot=$script:claimsRules;names='aaaaaaaa'}
        Note 'spoolNamesSpent' ([ordered]@{warnings=$result.warnings;left=@(& $spooled).Count})
        Assert ((@($result.warnings) -join "`n") -ceq 'The governor record was not saved: Every spool name drawn for the governor record was taken.' -and @(& $spooled).Count -eq 0 -and [IO.File]::ReadAllText($claimed) -ceq 'planted') 'A script that finds every spool name it draws taken says so, returns, and leaves the existing files alone'
    } finally {[IO.File]::Delete($claimed)}

    $planted=& $seed 'aaaaaaaa.r' 24
    $file=Get-Item -LiteralPath $planted
    $sealed=$file.GetAccessControl();$sealed.SetAccessRuleProtection($true,$true);$file.SetAccessControl($sealed)
    $folder=Get-Item -LiteralPath $logs
    $rights=$folder.GetAccessControl()
    $open=[Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new('S-1-5-32-545'),'Modify','ContainerInherit,ObjectInherit','None','Allow')
    $rights.AddAccessRule($open);$folder.SetAccessControl($rights)
    try {
        try {& $ingest} catch {}
        Assert ((& $count 24) -eq 0 -and (Test-Path -LiteralPath $planted) -and [IO.File]::ReadAllText($planted) -ceq (& $line 24)) 'The app''s log writer takes nothing from a log folder a standard user can change and leaves the file there'
    } finally {
        [void]$rights.RemoveAccessRule($open);$folder.SetAccessControl($rights)
        [IO.File]::Delete($planted)
    }

    $request=Join-Path $script:claimsRules 'spool-stop.request'
    $stops=[ordered]@{'taken:0'='after it marked the record as being stored';'torn:0'='before it stored any byte';'torn:1'='after one byte of the record';'torn:-2'='after the record and before its line ending';'torn:-1'='between the two characters of the line ending';'torn:len'='after the whole line, before it was flushed';'stored:0'='after it stored the record and before it removed it from the spool'}
    $rules=30
    foreach($stop in $stops.Keys){
        $rules++
        Invoke-ClaimsChild $body @{rules=[string]$rules;rulesRoot=$script:claimsRules}|Out-Null
        $length=[Text.Encoding]::UTF8.GetByteCount([IO.File]::ReadAllText(@(& $spooled)[0]))+2
        $step,$at=$stop -split ':'
        $bytes=if($at -ceq 'len'){$length}elseif([int]$at -lt 0){$length+[int]$at}else{[int]$at}
        [IO.File]::WriteAllText($request,$step+':'+$bytes)
        try {& $ingest} catch {}
        $stopped=-not (Test-Path -LiteralPath $request)
        & $ingest
        Note ('spoolStopped '+$stop) ([ordered]@{bytes=$bytes;length=$length;stopped=$stopped;stored=(& $count $rules);left=@(& $spooled).Count})
        Assert ($stopped -and (& $count $rules) -eq 1 -and @(& $spooled).Count -eq 0) ('A log writer stopped '+$stops[$stop]+' leaves exactly one copy once a writer runs again')
    }

    $first=Invoke-ClaimsChild $body @{rules='41';rulesRoot=$script:claimsRules;stamp='2026-12-07T10:00:00.0000000Z'}
    $acknowledged=@(& $spooled)
    $second=Invoke-ClaimsChild $body @{rules='41';rulesRoot=$script:claimsRules;stamp='2026-12-07T10:00:00.0000000Z'}
    $twins=@(& $spooled|ForEach-Object {[IO.File]::ReadAllText($_)}|Sort-Object -Unique)
    $waiting=@(& $spooled).Count
    & $ingest
    $stored=@([IO.File]::ReadAllLines($log)|Where-Object {$_ -ceq (& $line 41)}).Count
    Note 'spoolTwoScripts' ([ordered]@{acknowledged=$acknowledged.Count;waiting=$waiting;twins=$twins.Count;stored=$stored})
    Assert (@($first.warnings).Count -eq 0 -and @($second.warnings).Count -eq 0 -and $acknowledged.Count -eq 1 -and $waiting -eq 2 -and $twins.Count -eq 1 -and $twins[0] -ceq (& $line 41) -and $stored -eq 2 -and @(& $spooled).Count -eq 0) 'Two scripts that spool the very same line, the second after the first has published, leave two records'

    $stopped=Join-Path $logs 'dddddddd.t'
    [IO.File]::WriteAllText($stopped,(& $line 42),[Text.UTF8Encoding]::new($false))
    try {
        & $ingest
        Note 'spoolStoppedScript' ([ordered]@{stored=(& $count 42);left=(Test-Path -LiteralPath $stopped)})
        Assert ((& $count 42) -eq 0 -and [IO.File]::ReadAllText($stopped) -ceq (& $line 42)) 'A record a stopped script left under its temporary name is never stored, and the file stays as it was'
    } finally {[IO.File]::Delete($stopped)}

    $linkedRoot=Join-Path $script:claimsData ('linked-'+[Guid]::NewGuid().ToString('N'))
    $elsewhere=$linkedRoot+'-target'
    [IO.Directory]::CreateDirectory($linkedRoot)|Out-Null
    [IO.Directory]::CreateDirectory($elsewhere)|Out-Null
    try {
        New-Item -ItemType Junction -Path (Join-Path $linkedRoot 'logs') -Target $elsewhere|Out-Null
        $result=Invoke-ClaimsChild $body @{rules='43';rulesRoot=$linkedRoot}
        Note 'spoolLinkedFolder' ([ordered]@{warnings=$result.warnings;written=@([IO.Directory]::GetFiles($elsewhere)).Count})
        Assert ((@($result.warnings) -join "`n") -ceq 'The governor record was not saved: The governor log folder is a link.' -and @([IO.Directory]::GetFiles($elsewhere)).Count -eq 0) 'A script writes nothing through a log folder that is a link, and says so'
    } finally {
        if(Test-Path -LiteralPath (Join-Path $linkedRoot 'logs')){[IO.Directory]::Delete((Join-Path $linkedRoot 'logs'))}
        [IO.Directory]::Delete($linkedRoot,$true)
        [IO.Directory]::Delete($elsewhere,$true)
    }

    $held=& $seed 'eeeeeeee.r' 51
    $busy=Join-Path $logs 'write-busy.signal'
    if(Test-Path -LiteralPath $busy){[IO.File]::Delete($busy)}
    $reader=[IO.FileStream]::new($held,'Open','Read','Read')
    try {Core 'governor-log-write' @{message=(& $line 52)} $script:claimsRules|Out-Null;$whileHeld=[ordered]@{own=(& $count 52);spooled=(& $count 51);busy=(Test-Path -LiteralPath $busy)}} finally {$reader.Dispose()}
    & $ingest
    Note 'spoolHeld' $whileHeld
    Assert ($whileHeld.own -eq 1 -and $whileHeld.spooled -eq 0 -and -not $whileHeld.busy -and (& $count 51) -eq 1 -and @(& $spooled).Count -eq 0) 'A log writer stores its own record without waiting while a report reads a spooled record, and stores that record once the report closes it'

    $taking=& $seed ('ffffffff.'+([IO.FileInfo]::new($log)).Length+'.taking') 61
    & $seed 'gggggggg.r' 61|Out-Null
    $reader=[IO.FileStream]::new($taking,'Open','Read','Read')
    try {& $ingest;$whileHeld=(& $count 61)} finally {$reader.Dispose()}
    & $ingest
    Note 'spoolHeldTaking' ([ordered]@{whileHeld=$whileHeld;stored=(& $count 61)})
    Assert ($whileHeld -eq 1 -and (& $count 61) -eq 2 -and @(& $spooled).Count -eq 0) 'While a report reads a spooled record whose store is unconfirmed, the same record from another script is stored, and the held one is stored once the report closes'

    [IO.File]::WriteAllText($log,('x'*99+"`r`n")*3000)
    [IO.File]::WriteAllText($log+'.1',"previous`r`n")
    $at=([IO.FileInfo]::new($log)).Length
    [IO.File]::AppendAllText($log,(& $line 71)+"`r`n")
    $taking=& $seed ('hhhhhhhh.'+$at+'.taking') 71
    $reader=[IO.FileStream]::new($taking,'Open','Read','Read')
    try {Core 'governor-log-write' @{message=(& $line 72)} $script:claimsRules|Out-Null} finally {$reader.Dispose()}
    $kept=[IO.File]::ReadAllText($log+'.1') -ceq "previous`r`n"
    & $ingest
    Note 'spoolHeldRotation' ([ordered]@{previousKept=$kept;left=@(& $spooled).Count})
    Assert $kept 'A full governor log is not moved aside while a report reads a spooled record whose store is unconfirmed'

    $quote={param($Value) "'"+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Value)+"'"}
    $constrained=Join-Path $script:scenarioRoot ('constrained-'+[Guid]::NewGuid().ToString('N')+'.ps1')
    [IO.File]::WriteAllText($constrained,("`$ErrorActionPreference='Stop'`r`n`$ExecutionContext.SessionState.LanguageMode='ConstrainedLanguage'`r`n. "+(& $quote (Join-Path $scriptsRoot 'GovernorOwnership.Common.ps1'))+"`r`nWrite-RooIndustriesGovernorOwnershipLog "+(& $quote $script:claimsRules)+" 'Skipped damaged saved rules while checking which process settings the governor manages' ([ordered]@{rules=91;failures=@([ordered]@{exception='InvalidDataException';hResult=-2146233087;reason='EmptyDocument'})})`r`n`$ExecutionContext.SessionState.LanguageMode`r`n"),[Text.UTF8Encoding]::new($true))
    $output=@(& (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $constrained|ForEach-Object {[string]$_})
    $exit=$LASTEXITCODE
    $waiting=@(& $spooled).Count
    & $ingest
    Note 'spoolConstrained' ([ordered]@{exit=$exit;output=$output;waiting=$waiting;stored=(& $count 91)})
    Assert ($exit -eq 0 -and ($output -join "`n") -ceq 'ConstrainedLanguage' -and $waiting -eq 1 -and (& $count 91) -eq 1 -and @(& $spooled).Count -eq 0) 'A script in Constrained Language saves its record in the spool with no error, and the app''s log writer stores it once'

    $deep=$script:claimsData
    if($deep.Length -ge 226){throw 'The claims fixture folder leaves no room for the long-path record.'}
    while($deep.Length -lt 227){$rest=226-$deep.Length;$deep+='\'+('p'*$(if($rest -le 200){$rest}else{100}))}
    $longRoot=$deep+'\process-rules'
    if(($longRoot+'\logs\governor.log').Length -ne 259){throw 'The long-path fixture does not match the longest governor log path.'}
    [IO.Directory]::CreateDirectory($longRoot)|Out-Null
    $result=Invoke-ClaimsChild $body @{rules='95';rulesRoot=$longRoot}
    $waiting=@(& $spooled (Join-Path $longRoot 'logs'))
    Core 'governor-log-write' @{} $longRoot|Out-Null
    Note 'spoolLongPath' ([ordered]@{warnings=$result.warnings;waiting=$waiting;stored=(& $count 95 (Join-Path $longRoot 'logs'))})
    Assert (@($result.warnings).Count -eq 0 -and $waiting.Count -eq 1 -and (& $count 95 (Join-Path $longRoot 'logs')) -eq 1 -and @(& $spooled (Join-Path $longRoot 'logs')).Count -eq 0) 'A script saves its record in the spool when the governor log path is as long as Windows PowerShell allows, and the app''s log writer stores it once'
}
