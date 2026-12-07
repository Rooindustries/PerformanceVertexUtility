$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
$repoRoot=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$root=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-report-destinations-'+[Guid]::NewGuid().ToString('N'))
$missingState=Join-Path $repoRoot 'backend\state\missing-report-destinations'
$failures=[Collections.Generic.List[string]]::new()
function Assert([bool]$Condition,[string]$Message){if($Condition){Write-Output ('PASS '+$Message)}else{$failures.Add($Message);Write-Output ('FAIL '+$Message)}}
function Read-Result($Lines){return (@($Lines|Where-Object {$_ -isnot [Management.Automation.ErrorRecord]}) -join [Environment]::NewLine)|ConvertFrom-Json}
function New-Earlier([string]$Name){$path=Join-Path $root $Name;[IO.File]::WriteAllText($path,'earlier '+$Name);return $path}
function Test-Refused($Result,[string]$Path){return @($Result.errors)[0].code -eq 'REPORT_NOT_WRITTEN' -and [IO.File]::ReadAllText($Path) -ceq ('earlier '+(Split-Path $Path -Leaf))}
function Assert-Schema([string]$Definition,[string]$Path){
    & python (Join-Path $repoRoot 'tools\validation\check_report.py') $Definition $Path
    Assert ($LASTEXITCODE -eq 0) ('The '+$Definition+' report matches its published schema')
}
function Start-Writer([string]$Path,[string]$Mode,[string]$Gate=''){
    $info=[Diagnostics.ProcessStartInfo]::new('powershell.exe')
    $info.Arguments='-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "'+$writer+'" -Scripts "'+$PSScriptRoot+'" -Path "'+$Path+'" -Mode '+$Mode+' -Gate "'+$Gate+'"'
    $info.UseShellExecute=$false;$info.RedirectStandardOutput=$true
    return [Diagnostics.Process]::Start($info)
}
function Invoke-Outer([string]$Script,[string]$Arguments,[string]$Folder=$PSScriptRoot){
    $info=[Diagnostics.ProcessStartInfo]::new('powershell.exe')
    $info.Arguments='-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "'+(Join-Path $Folder $Script)+'" '+$Arguments
    $info.UseShellExecute=$false;$info.RedirectStandardOutput=$true;$info.RedirectStandardError=$true
    $process=[Diagnostics.Process]::Start($info);$null=$process.StandardError.ReadToEndAsync();$text=$process.StandardOutput.ReadToEnd();$process.WaitForExit()
    return [pscustomobject]@{exit=$process.ExitCode;result=@($text|ConvertFrom-Json)}
}
function Test-Collision($Lines,[string[]]$Absent){$code=$LASTEXITCODE;$result=Read-Result $Lines;return $code -ne 0 -and @($result.errors)[0].code -eq 'REPORT_NOT_WRITTEN' -and @($result.errors)[0].message -like 'This run writes or reads *' -and @($Absent|Where-Object {Test-Path -LiteralPath $_}).Count -eq 0}
function Test-Published($Lines,[string]$Path){$result=Read-Result $Lines;return @($result.errors|Where-Object {$_.code -eq 'REPORT_NOT_WRITTEN'}).Count -eq 0 -and (Test-Path -LiteralPath $Path)}
function Test-OuterRefused($Run,[string]$Path){return $Run.exit -ne 0 -and $Run.result.Count -eq 1 -and (Test-Refused $Run.result[0] $Path)}
function Complete-Writer($Process){$text=$Process.StandardOutput.ReadToEnd();$Process.WaitForExit();return [pscustomobject]@{exit=$Process.ExitCode;result=($text|ConvertFrom-Json)}}
try {
    [IO.Directory]::CreateDirectory($root)|Out-Null
    $status=Join-Path $PSScriptRoot 'Get-GameTuneSessionStatus.ps1'
    $dest=Join-Path $root 'status.json';$moved=Join-Path $root 'status-moved.json'
    foreach($forced in $false,$true){
        [IO.File]::WriteAllText($dest,'earlier status');Remove-Item -LiteralPath $moved -Force -ErrorAction SilentlyContinue
        $breakpoint=Set-PSBreakpoint -Command Exit-RooIndustriesReport -Action {if(Test-Path -LiteralPath $dest){Move-Item -LiteralPath $dest -Destination $moved};if($forced){function global:ConvertTo-Json{throw 'Forced failure after the start refusal.'}}}
        $caught=''
        try {$null=& $status -StateRoot $missingState -OutputPath $dest 2>&1}catch{$caught=$_.Exception.Message}finally{Remove-PSBreakpoint $breakpoint;Remove-Item function:ConvertTo-Json -ErrorAction SilentlyContinue}
        Assert (($caught -like 'Forced failure*') -eq $forced -and -not(Test-Path -LiteralPath $dest) -and (Test-Path -LiteralPath $moved) -and [IO.File]::ReadAllText($moved) -ceq 'earlier status') ('Game Tune status refused at the start writes nothing after its destination is moved away, forced failure: '+$forced)
    }
    $fresh=Join-Path $root 'status-fresh.json'
    $null=& $status -StateRoot $missingState -OutputPath $fresh
    Assert (Test-Path -LiteralPath $fresh) 'Game Tune status writes its report to a fresh path'
    Assert-Schema 'gameTuneSessionStatus' $fresh
    $first=[IO.File]::ReadAllText($fresh)
    $rerun=try{Read-Result (& $status -StateRoot $missingState -OutputPath $fresh 2>&1)}catch{$null}
    Assert ($LASTEXITCODE -ne 0 -and @($rerun.errors)[0].code -eq 'REPORT_NOT_WRITTEN' -and [IO.File]::ReadAllText($fresh) -ceq $first) 'A rerun on the same path refuses and keeps the report this build wrote'
    $raced=Join-Path $root 'status-intruder.json'
    $breakpoint=Set-PSBreakpoint -Command ConvertTo-Json -Action {if(-not(Test-Path -LiteralPath $raced)){[IO.File]::WriteAllText($raced,'intruder')}}
    try {$lost=Read-Result (& $status -StateRoot $missingState -OutputPath $raced 2>&1)}finally{Remove-PSBreakpoint $breakpoint}
    Assert (@($lost.errors)[0].code -eq 'REPORT_NOT_WRITTEN' -and [IO.File]::ReadAllText($raced) -ceq 'intruder') 'Game Tune status keeps a file that appears at its destination before publication'

    $cpu=New-Earlier 'cpu-preview.json';$request=Join-Path $root 'cpu-request.json'
    [IO.File]::WriteAllText($request,(@{schemaVersion=1;targetProcessId=$PID;resetDefault=$true;outputPath=$cpu}|ConvertTo-Json -Compress))
    $routed=Invoke-Outer 'Invoke-OptimizerRequest.ps1' ('-Feature CpuSets -Action Preview -RequestPath "'+$request+'"')
    Assert (Test-OuterRefused $routed $cpu) 'The request dispatcher refuses an existing CPU Set preview path with one stdout diagnostic and a nonzero exit, keeping it byte for byte'
    $dispatcher=Join-Path $PSScriptRoot 'Invoke-OptimizerRequest.ps1'
    $childLine=(Select-String -LiteralPath $dispatcher -SimpleMatch '$scriptName) @args').LineNumber
    foreach($handoff in @(
        @{feature='CpuSets';action='Preview';fields=@{targetProcessId=$PID;resetDefault=$true}},
        @{feature='BulkUninstall';action='Preview';fields=@{appIds=@('registry:roo-industries-missing');inventoryPath=(Join-Path $root 'missing-inventory.json')}},
        @{feature='BulkUninstall';action='Apply';fields=@{inputPath=(Join-Path $root 'missing-plan.json');reviewSha256=('0'*64);journalPath=(Join-Path $root 'handoff-journal.json')}})){
        $taken=New-Earlier ('handoff-'+$handoff.feature+'-'+$handoff.action+'.json');$aside=$taken+'.moved'
        $handoff.fields.schemaVersion=1;$handoff.fields.outputPath=$taken
        $handoffRequest=Join-Path $root 'handoff-request.json'
        [IO.File]::WriteAllText($handoffRequest,($handoff.fields|ConvertTo-Json -Compress))
        $moving=Set-PSBreakpoint -Script $dispatcher -Line $childLine -Action {if(Test-Path -LiteralPath $taken){Move-Item -LiteralPath $taken -Destination $aside}}
        try {$handed=Read-Result (& $dispatcher -Feature $handoff.feature -Action $handoff.action -RequestPath $handoffRequest 2>&1)}finally{Remove-PSBreakpoint $moving}
        $kept=if(Test-Path -LiteralPath $aside){-not(Test-Path -LiteralPath $taken) -and [IO.File]::ReadAllText($aside) -ceq ('earlier '+(Split-Path $taken -Leaf))}else{Test-Refused $handed $taken}
        Assert ($LASTEXITCODE -ne 0 -and @($handed.errors)[0].code -eq 'REPORT_NOT_WRITTEN' -and $kept) ('The request dispatcher refuses an existing '+$handoff.feature+' '+$handoff.action+' report path before it hands the request on, so moving the file away before the handoff leaves no new report there')
    }
    $probe=New-Earlier 'probe.json'
    $probed=Invoke-Outer 'Invoke-NvidiaNipElevatedReadOnlyProbeHelper.ps1' ('-NvpiExecutablePath "'+(Join-Path $root 'missing-nvpi.exe')+'" -ExportPath "'+(Join-Path $root 'probe-export.nip')+'" -OutputPath "'+$probe+'"')
    Assert (Test-OuterRefused $probed $probe) 'The elevated NVIDIA probe refuses an existing output path with one stdout diagnostic and a nonzero exit, keeping it byte for byte'
    $session=New-Earlier 'session-preview.json';$sessionArgs='-Action Preview -LauncherProcessId 1 -GamePath game.exe -ControlsPath controls.json -PreviewPath '
    $guarded=Invoke-Outer 'Invoke-ProtectedGameSession.ps1' ($sessionArgs+'"'+$session+'"')
    Assert (Test-OuterRefused $guarded $session) 'The protected-session wrapper refuses an existing preview path with one stdout diagnostic and a nonzero exit'
    $fakeHost=[IO.Directory]::CreateDirectory((Join-Path $root 'host')).FullName
    [IO.File]::WriteAllText((Join-Path $fakeHost 'Optimizer.Host.dll'),'')
    $refusingHost=Join-Path $fakeHost 'refuse.cmd'
    [IO.File]::WriteAllText($refusingHost,'@echo {"schemaVersion":1,"status":"failed","error":{"type":"ReportNotWrittenException","message":"Something is already saved at the output path, so nothing was changed."}}')
    $lateSession=Join-Path $root 'session-late.json'
    $hostRefused=Invoke-Outer 'Invoke-ProtectedGameSession.ps1' ($sessionArgs+'"'+$lateSession+'" -HostDirectory "'+$fakeHost+'" -DotNetPath "'+$refusingHost+'"')
    Assert ($hostRefused.exit -ne 0 -and $hostRefused.result.Count -eq 1 -and @($hostRefused.result[0].errors)[0].code -eq 'REPORT_NOT_WRITTEN' -and -not(Test-Path -LiteralPath $lateSession)) 'The protected-session wrapper passes the helper''s refusal to stdout and exits nonzero'
    foreach($name in 'Invoke-StutterOptimization.ps1','Invoke-StutterOptimizationRealExecutor.ps1'){
        $stutter=New-Earlier ($name+'.json')
        $refused=Read-Result (& (Join-Path $PSScriptRoot $name) -OptimizationId timer-resolution -OutputPath $stutter 2>&1)
        Assert (Test-Refused $refused $stutter) ($name+' refuses an existing output path and keeps it byte for byte')
    }
    $stutterLate=Join-Path $root 'stutter-late.json';$standIn=[IO.Directory]::CreateDirectory((Join-Path $root 'stutter')).FullName
    Copy-Item -Path (Join-Path $PSScriptRoot '*.Common.ps1'),(Join-Path $PSScriptRoot 'Invoke-StutterOptimization.ps1') -Destination $standIn
    $quote=[Management.Automation.Language.CodeGeneration];$late="'"+$quote::EscapeSingleQuotedStringContent($stutterLate)+"'"
    [IO.File]::WriteAllText((Join-Path $standIn 'Invoke-StutterOptimizationRealExecutor.ps1'),("[IO.File]::WriteAllText("+$late+",'earlier stutter-late.json')`r`n. '"+$quote::EscapeSingleQuotedStringContent((Join-Path $PSScriptRoot 'OperationState.Common.ps1'))+"'`r`nOpen-RooIndustriesReport "+$late),[Text.UTF8Encoding]::new($true))
    $childRefused=Invoke-Outer 'Invoke-StutterOptimization.ps1' ('-OptimizationId timer-resolution -OutputPath "'+$stutterLate+'"') $standIn
    Assert (Test-OuterRefused $childRefused $stutterLate) 'The stutter parent exits nonzero with its child''s refusal when the destination appears after the parent took it'
    $stutterFresh=Join-Path $root 'stutter-fresh.json'
    $forwarded=@(& (Join-Path $PSScriptRoot 'Invoke-StutterOptimization.ps1') -OptimizationId timer-resolution -OutputPath $stutterFresh 2>&1) -join "`n"
    Assert ((Test-Path -LiteralPath $stutterFresh) -and $null -ne ([IO.File]::ReadAllText($stutterFresh)|ConvertFrom-Json).schemaVersion -and $forwarded -notlike '*REPORT_NOT_WRITTEN*') 'The stutter parent and its child write one report to a fresh path'
    $cpuFresh=Join-Path $root 'cpu-fresh.json';$freshRequest=Join-Path $root 'cpu-fresh-request.json'
    [IO.File]::WriteAllText($freshRequest,(@{schemaVersion=1;targetProcessId=$PID;resetDefault=$true;outputPath=$cpuFresh}|ConvertTo-Json -Compress))
    $wrapped=@(
        @{name='The request dispatcher';script='Invoke-OptimizerRequest.ps1';args=@{Feature='CpuSets';Action='Preview';RequestPath=$freshRequest};path=$cpuFresh},
        @{name='The elevated NVIDIA probe';script='Invoke-NvidiaNipElevatedReadOnlyProbeHelper.ps1';args=@{NvpiExecutablePath=(Join-Path $root 'missing-nvpi.exe');ExportPath=(Join-Path $root 'stale-export.nip');OutputPath=(Join-Path $root 'probe-fresh.json')}},
        @{name='The stutter parent';script='Invoke-StutterOptimization.ps1';args=@{OptimizationId='timer-resolution';OutputPath=(Join-Path $root 'stutter-stale.json')}})
    $stale=Set-PSBreakpoint -Command Write-RooIndustriesReport,Write-RooIndustriesJsonOutput -Action {& cmd.exe /c exit 7}
    try {
        foreach($case in $wrapped){
            $given=$case.args;$path=$(if($case.path){$case.path}else{$given.OutputPath})
            $lines=& (Join-Path $PSScriptRoot $case.script) @given 2>&1;$case.ok=$?;$case.result=Read-Result $lines;$case.exit=$LASTEXITCODE;$case.written=$path
        }
    } finally {Remove-PSBreakpoint $stale}
    foreach($case in $wrapped){
        Assert ($case.ok -and $case.exit -eq 7 -and $case.result.status -ne 'failed' -and (Test-Path -LiteralPath $case.written)) ($case.name+' exits 0 with its child''s report after the child ran a native command that failed')
    }
    $entryFolder=[IO.Directory]::CreateDirectory((Join-Path $root 'entry-folder')).FullName;$laterFolder=[IO.Directory]::CreateDirectory((Join-Path $root 'later-folder')).FullName
    $twiceRequest=Join-Path $root 'handoff-relative-request.json'
    [IO.File]::WriteAllText($twiceRequest,(@{schemaVersion=1;appIds=@('registry:roo-industries-twice','registry:roo-industries-twice');inventoryPath=(Join-Path $root 'missing-inventory.json');outputPath='handed-report.json'}|ConvertTo-Json -Compress))
    $stutterParent=Join-Path $PSScriptRoot 'Invoke-StutterOptimization.ps1';$probeHelper=Join-Path $PSScriptRoot 'Invoke-NvidiaNipElevatedReadOnlyProbeHelper.ps1'
    foreach($handoff in @(
        @{name='The request dispatcher';script=$dispatcher;line=$childLine;args=@{Feature='BulkUninstall';Action='Preview';RequestPath=$twiceRequest}},
        @{name='The stutter parent';script=$stutterParent;line=@(Select-String -LiteralPath $stutterParent -SimpleMatch 'RealExecutor.ps1'') @realParams')[0].LineNumber;args=@{OptimizationId='timer-resolution';OutputPath='handed-report.json'}},
        @{name='The elevated NVIDIA probe';script=$probeHelper;line=@(Select-String -LiteralPath $probeHelper -SimpleMatch 'Invoke-NvidiaNipCapabilityProbe.ps1')[0].LineNumber;args=@{NvpiExecutablePath=(Join-Path $root 'missing-nvpi.exe');ExportPath=(Join-Path $root 'handoff-export.nip');OutputPath='handed-report.json'}})){
        $given=$handoff.args;$handed=Join-Path $entryFolder 'handed-report.json'
        $moving=Set-PSBreakpoint -Script $handoff.script -Line $handoff.line -Action {Set-Location -LiteralPath $laterFolder}
        Push-Location -LiteralPath $entryFolder
        try {$null=& $handoff.script @given 2>&1}finally{Remove-PSBreakpoint $moving;Pop-Location}
        Assert ((Test-Path -LiteralPath $handed) -and @(Get-ChildItem -LiteralPath $laterFolder -Force).Count -eq 0) ($handoff.name+' hands its child the report path it decided at entry, so the report lands there after PowerShell''s folder changes')
        Remove-Item -LiteralPath $handed
    }

    $measure=Join-Path $PSScriptRoot 'Measure-RooIndustriesBackendFootprint.ps1';$ready=Join-Path $root 'host-ready.json';$budget=Join-Path $root 'budget-profile.json'
    Assert (Test-Collision (& $measure -ProcessId $PID -ReadyPath $ready -OutputPath $ready 2>&1) $ready) 'The footprint measure refuses a report path that names the ready file it writes for a named governor before it starts'
    Assert (Test-Collision (& $measure -BudgetProfilePath $budget -OutputPath $budget 2>&1) $budget) 'The footprint measure refuses a report path that names the budget profile it reads before it starts'
    Assert (Test-Published (& $measure -ReadyPath $ready -OutputPath $ready 2>&1) $ready) 'The footprint measure with no governor publishes its report at the ready path it never writes'
    $build=Join-Path $PSScriptRoot 'Build-StandbyMemoryHelper.ps1';$helper=Join-Path $root 'standby-helper.exe'
    Assert (Test-Collision (& $build -Build -HelperOutputPath $helper -OutputPath $helper 2>&1) $helper) 'The standby helper build refuses a report path that names the helper it compiles before it starts'
    Assert (Test-Published (& $build -HelperOutputPath $helper -OutputPath $helper 2>&1) $helper) 'The standby helper preview publishes its report at the helper path it never writes'
    foreach($status in 'Get-GameTuneSessionStatus.ps1','Get-ProcessGovernorSessionStatus.ps1'){
        $statusFolder=Join-Path $root ($status+'-session');$statusSession=Join-Path $statusFolder 'session.json';$statusEvents=Join-Path $statusFolder 'events.jsonl'
        Assert (Test-Collision (& (Join-Path $PSScriptRoot $status) -StateRoot $missingState -SessionPath $statusSession -OutputPath $statusSession 2>&1) @($statusSession,$statusEvents)) ($status+' refuses a report path that names the session.json it reads')
        Assert (Test-Published (& (Join-Path $PSScriptRoot $status) -StateRoot $missingState -SessionPath $statusSession -OutputPath $statusEvents 2>&1) $statusEvents) ($status+' publishes its report at the events.jsonl of a session it does not find, as main does')
    }
    $tuneFolder=[IO.Directory]::CreateDirectory((Join-Path $root 'tune-session')).FullName;$tuneBackup=Join-Path $root 'tune-backup.json';$tuneSession=Join-Path $tuneFolder 'session.json'
    [IO.File]::WriteAllText($tuneBackup,(@{actionId='performance.gameTune.startSession';dryRun=$false;sessionId='report-events';profileId='report-events';snapshots=@()}|ConvertTo-Json -Compress))
    [IO.File]::WriteAllText($tuneSession,(@{sessionId='report-events';profileId='report-events';backupManifestPath=$tuneBackup}|ConvertTo-Json -Compress))
    $governorFolder=[IO.Directory]::CreateDirectory((Join-Path $root 'governor-session')).FullName;$governorBackup=Join-Path $root 'governor-backup.json';$governorSession=Join-Path $governorFolder 'session.json'
    [IO.File]::WriteAllText($governorBackup,(@{actionId='performance.governor.startSession';dryRun=$false;sessionId='report-events';profileId='report-events';snapshots=@()}|ConvertTo-Json -Compress))
    [IO.File]::WriteAllText($governorSession,(@{sessionId='report-events';profileId='report-events';backupManifestPath=$governorBackup}|ConvertTo-Json -Compress))
    $policyFolder=[IO.Directory]::CreateDirectory((Join-Path $root 'policy-session')).FullName;$policyBackup=Join-Path $root 'policy-backup.json';$policySession=Join-Path $policyFolder 'session.json';$policyState=Join-Path $root 'policy-state'
    [IO.File]::WriteAllText($policyBackup,(@{sessionId='report-audit';profileId='report-audit';snapshots=@()}|ConvertTo-Json -Compress))
    [IO.File]::WriteAllText($policySession,(@{sessionId='report-audit';profileId='report-audit';backupManifestPath=$policyBackup}|ConvertTo-Json -Compress))
    foreach($own in @(
        @{name='Game Tune restore';script='Stop-GameTuneSession.ps1';args=@{SessionPath=$tuneSession}},
        @{name='Governor restore';script='Stop-ProcessGovernorSession.ps1';args=@{SessionPath=$governorSession}},
        @{name='The persistent policy restore';script='Stop-ProcessPolicySession.ps1';args=@{SessionPath=$policySession}})){
        $given=$own.args;$log=Join-Path (Split-Path $given.SessionPath -Parent) 'events.jsonl'
        Assert (Test-Collision (& (Join-Path $PSScriptRoot $own.script) @given -ConfirmApply -OutputPath $log 2>&1) $log) ('A confirmed '+$own.name+' refuses a report path that names the log it appends to before it starts')
        Assert (Test-Published (& (Join-Path $PSScriptRoot $own.script) @given -OutputPath $log 2>&1) $log) ('A '+$own.name+' preview publishes its report at the log path it never touches')
    }
    $audit=Join-Path $policyState 'process-policy-audit\audit.jsonl'
    Assert (Test-Published (& (Join-Path $PSScriptRoot 'Stop-ProcessPolicySession.ps1') -BackupPath $policyBackup -StateRoot $policyState -ConfirmApply -OutputPath $audit 2>&1) $audit) 'A confirmed persistent policy restore with nothing to restore publishes its report at the audit path it never appends to'
    $standInName='RooIndustriesReportStandIn.exe';$standInExe=Join-Path $root $standInName
    Copy-Item -LiteralPath (Join-Path $PSHOME 'powershell.exe') -Destination $standInExe
    $standIn=Start-Process -FilePath $standInExe -ArgumentList '-NoProfile','-Command','Start-Sleep -Seconds 120' -WindowStyle Hidden -PassThru
    try {
        foreach($start in @(
            @{script='Start-GameTuneSession.ps1';folder='game-tune-sessions';profile='game-session.profile.json';args=@{TargetGameProcessName=$standInName};narrow={param($p)$p.foregroundGame.processNames=@($standInName);$p.targetGames=@();$p.safeCandidates=@();$p.rules=@()}},
            @{script='Start-ProcessGovernorSession.ps1';folder='process-governor-sessions';profile='probalance-governor.profile.json';args=@{ForegroundProcessId=$standIn.Id};narrow={param($p)$p.governor.candidateSelectors=@($p.governor.candidateSelectors[0]);$p.governor.candidateSelectors[0].match=[pscustomobject]@{processNames=@($standInName)}}},
            @{script='Start-ProcessPolicySession.ps1';folder='process-policy-sessions';profile='persistent-policy.profile.json';args=@{};narrow={param($p)$p.policy.rules=@($p.policy.rules[0]);$p.policy.rules[0].match=[pscustomobject]@{processNames=@($standInName)}}})){
            $startState=Join-Path $root ('start-'+$start.folder);$sessionRoot=Join-Path $startState $start.folder;$given=$start.args
            $standInProfile=[IO.File]::ReadAllText((Join-Path $repoRoot ('backend\profiles\'+$start.profile)))|ConvertFrom-Json
            & $start.narrow $standInProfile;$standInProfile.protectedCatalogPath=Join-Path $repoRoot 'backend\profiles\protected-processes.json'
            $given.ProfilePath=Join-Path $root ('stand-in-'+$start.profile);[IO.File]::WriteAllText($given.ProfilePath,($standInProfile|ConvertTo-Json -Depth 16))
            Assert (Test-Collision (& (Join-Path $PSScriptRoot $start.script) @given -StateRoot $startState -MaxDurationSeconds 1 -PollIntervalSeconds 1 -ConfirmApply -OutputPath (Join-Path $sessionRoot 'report.json') 2>&1) $sessionRoot) ($start.script+' refuses a report path inside the session root it writes its new session into, before it creates a session')
        }
        $applyProfile=@{ProfilePath=(Join-Path $root 'stand-in-game-session.profile.json');StateRoot=(Join-Path $root 'profile-state')}
        $journalFolder=Join-Path $root 'profile-journal';$generation=[Guid]::NewGuid().ToString('N');$applyJournal=Join-Path $journalFolder 'apply-journal.json'
        $promised=Join-Path $journalFolder ('process-profile-backups\'+$generation+'\backup.json')
        Write-RooIndustriesOperationJson @{generation=$generation;path=$promised} $applyJournal
        Assert (Test-Collision (& (Join-Path $PSScriptRoot 'Apply-ProcessProfile.ps1') @applyProfile -RecoveryJournal $applyJournal -RecoveryGeneration $generation -ConfirmApply -OutputPath $promised 2>&1) @((Split-Path $promised -Parent),($applyJournal+'.lock'))) 'A confirmed process profile apply refuses a report path that names the backup its journal promises, before it takes the journal lock or changes a process'
        $backups=Join-Path $applyProfile.StateRoot 'process-profile-backups'
        Assert (Test-Collision (& (Join-Path $PSScriptRoot 'Apply-ProcessProfile.ps1') @applyProfile -ConfirmApply -OutputPath (Join-Path $backups 'report.json') 2>&1) $backups) 'A confirmed process profile apply refuses a report path inside the backup folder it writes, before it changes a process'
        Assert (Test-Published (& (Join-Path $PSScriptRoot 'Apply-ProcessProfile.ps1') @applyProfile -OutputPath (Join-Path $backups 'report.json') 2>&1) (Join-Path $backups 'report.json')) 'A process profile preview publishes its report inside the backup folder it never writes'
    } finally {if(-not $standIn.HasExited){$standIn.Kill();$null=$standIn.WaitForExit(10000)}}
    $exitName='RooIndustriesPolicyExit'+[Guid]::NewGuid().ToString('N');$exitExe=Join-Path $root ($exitName+'.exe')
    Copy-Item -LiteralPath (Join-Path $PSHOME 'powershell.exe') -Destination $exitExe
    $exiting=Start-Process -FilePath $exitExe -ArgumentList '-NoProfile','-Command','Start-Sleep -Seconds 120' -WindowStyle Hidden -PassThru
    $exitState=Join-Path $root 'policy-exit-state';$exitBackup=Join-Path $root 'policy-exit-backup.json'
    [IO.File]::WriteAllText($exitBackup,(@{sessionId='report-exit';profileId='report-exit';snapshots=@(@{processId=$exiting.Id;processName=$exitName;ruleId='report-exit'})}|ConvertTo-Json -Depth 4 -Compress))
    function global:Get-Process{[CmdletBinding()]param([int[]]$Id,[string[]]$Name);if((Get-PSCallStack)[1].Command -eq 'Stop-ProcessPolicySession.ps1' -and $Id -contains $exiting.Id -and -not $exiting.HasExited){$exiting.Kill();$null=$exiting.WaitForExit(10000)};Microsoft.PowerShell.Management\Get-Process @PSBoundParameters}
    try {$exited=Read-Result (& (Join-Path $PSScriptRoot 'Stop-ProcessPolicySession.ps1') -BackupPath $exitBackup -StateRoot $exitState -ConfirmApply 2>&1)}finally{Remove-Item function:global:Get-Process;if(-not $exiting.HasExited){$exiting.Kill();$null=$exiting.WaitForExit(10000)}}
    $exitAudit=Join-Path $exitState 'process-policy-audit\audit.jsonl';$exitRows=@(if(Test-Path -LiteralPath $exitAudit){Get-Content -LiteralPath $exitAudit|ConvertFrom-Json})
    Assert ($exited.status -eq 'failed' -and @($exited.skippedItems).Count -eq 1 -and @($exited.skippedItems)[0].reason -eq 'Process exited before persistent policy restore.' -and $exitRows.Count -eq 1 -and $exitRows[0].outcome -eq 'skipped') 'A confirmed persistent policy restore records an entry with nothing to restore whose process exits after the preview as one skip and one audit row, as main does'
    $restoreRoot=Join-Path $root 'restore-target';$restoreTarget=Join-Path $restoreRoot 'cache\kept.bin';$restoreManifest=Join-Path $root 'restore-manifest.json'
    [IO.File]::WriteAllText($restoreManifest,(@{fixtureRoot=$restoreRoot;fileBackups=@(@{source=$restoreTarget;backupPath=(Join-Path $root 'restore-backup.bin');copied=$true})}|ConvertTo-Json -Compress))
    foreach($restore in 'Restore-StutterOptimization.ps1','Restore-UninstallCleanupExecution.ps1'){
        Assert (Test-Collision (& (Join-Path $PSScriptRoot $restore) -RollbackManifestPath $restoreManifest -ConfirmApply -OutputPath $restoreTarget 2>&1) $restoreRoot) ('A confirmed '+$restore+' refuses a report path that names a file it restores before it copies anything')
    }
    $cpuJournal=Join-Path $root 'cpu-journal.json'
    Assert (Test-Published (& (Join-Path $PSScriptRoot 'Invoke-ProcessCpuSets.ps1') -Action Preview -TargetProcessId $PID -ResetDefault -JournalPath $cpuJournal -OutputPath ($cpuJournal+'.lock') 2>&1) ($cpuJournal+'.lock')) 'A CPU Set preview publishes its report at the journal lock path it never takes'

    $tools=[IO.Directory]::CreateDirectory((Join-Path $root 'utilities')).FullName
    $cleanupFacts=Join-Path $PSScriptRoot 'Get-CleanupToolFacts.ps1';$systemFacts=Join-Path $PSScriptRoot 'Get-SystemOptimizationFacts.ps1'
    foreach($run in @(@{script=$cleanupFacts;args=@{UtilitiesRoot=$tools};fail=@{UtilitiesRoot="bad`0root"}},@{script=$systemFacts;args=@{};fail=@{};shadow='ForEach-Object'})){
        $name=Split-Path $run.script -Leaf;$facts=$run.args
        $once=Join-Path $root ($name+'.json')
        $text=@(& $run.script @facts -OutputPath $once 2>&1) -join "`n"
        Assert ((Test-Path -LiteralPath $once) -and $text -notlike '*REPORT_NOT_WRITTEN*') ($name+' publishes its result once on success')
        $first=[IO.File]::ReadAllText($once)
        $again=Read-Result (& $run.script @facts -OutputPath $once 2>&1)
        Assert (@($again.errors)[0].code -eq 'REPORT_NOT_WRITTEN' -and [IO.File]::ReadAllText($once) -ceq $first) ($name+' refuses a rerun on the same path')
        $failed=Join-Path $root ($name+'-failed.json');$fail=$run.fail
        if($run.shadow){Set-Item "function:global:$($run.shadow)" {throw 'Forced failure inside the facts run.'}}
        try {$text=@(& $run.script @fail -OutputPath $failed 2>&1) -join "`n"}finally{if($run.shadow){Remove-Item "function:$($run.shadow)"}}
        Assert ((Test-Path -LiteralPath $failed) -and ([IO.File]::ReadAllText($failed)|ConvertFrom-Json).status -eq 'failed' -and $text -notlike '*REPORT_NOT_WRITTEN*') ($name+' publishes its failure once when its try fails')
    }
    $factsHome=[IO.Directory]::CreateDirectory((Join-Path $root 'facts-home\Utilities')).Parent.FullName
    [IO.File]::WriteAllText((Join-Path $factsHome 'Utilities\autoruns.exe'),'disposable marker')
    $dotNetBefore=[Environment]::CurrentDirectory
    New-PSDrive -Name FactsHome -PSProvider FileSystem -Root $factsHome|Out-Null
    Push-Location -LiteralPath $factsHome
    try {
        foreach($spelling in 'Utilities','FactsHome:\Utilities','Env:\TEMP'){
            $factsReport=Join-Path $root ('facts-'+[Guid]::NewGuid().ToString('N')+'.json')
            [Environment]::CurrentDirectory=$root
            $null=& $cleanupFacts -UtilitiesRoot $spelling -OutputPath $factsReport 2>&1
            $facts=[IO.File]::ReadAllText($factsReport)|ConvertFrom-Json
            if($spelling -like 'Env:*'){
                Assert ($facts.status -eq 'failed' -and @($facts.errors)[0].message -ceq ('The path must be a file system path: '+$spelling)) 'Cleanup tool facts refuse a utilities folder named through the Env provider'
            } else {
                Assert ($facts.status -eq 'completed' -and $facts.summary.presentCount -eq 1 -and $facts.utilitiesRoot -eq (Join-Path $factsHome 'Utilities')) ('Cleanup tool facts read the utilities folder PowerShell names as '+$spelling)
            }
        }
    } finally {[Environment]::CurrentDirectory=$dotNetBefore;Pop-Location;Remove-PSDrive FactsHome}

    New-PSDrive -Name ReviewReport -PSProvider FileSystem -Root $root|Out-Null
    try {
        foreach($given in 'ReviewReport:\drive-facts.json','relative-facts.json'){
            $written=Join-Path $root (Split-Path $given -Leaf)
            Push-Location -LiteralPath $root
            try {$null=& $systemFacts -OutputPath $given;$first=if(Test-Path -LiteralPath $written){[IO.File]::ReadAllText($written)};$again=Read-Result (& $systemFacts -OutputPath $given 2>&1)}finally{Pop-Location}
            Assert ($first -and $null -ne ($first|ConvertFrom-Json) -and @($again.errors)[0].code -eq 'REPORT_NOT_WRITTEN' -and [IO.File]::ReadAllText($written) -ceq $first) ('System facts publish to the PowerShell path '+$given+' and refuse it once it exists')
        }
    } finally {Remove-PSDrive ReviewReport}

    [IO.File]::WriteAllText((Join-Path $root $RooIndustriesFixtureMarker),'')
    $scan=Join-Path $root 'leftover-scan.json'
    $null=& (Join-Path $PSScriptRoot 'Preview-LeftoverScan.ps1') -InventoryPath (Join-Path $repoRoot 'backend\samples\installed-app-inventory.sample.json') -AppId 'registry:overwolf' -OutputPath $scan
    Assert-Schema 'leftoverScanResult' $scan
    $deletion=Join-Path $root 'cleanup-manifest.json'
    $null=& (Join-Path $PSScriptRoot 'New-CleanupDeletionManifest.ps1') -ScanPath $scan -FixtureDataRoot $root -AllowFixtureExecution -OutputPath $deletion
    Assert-Schema 'cleanupDeletionManifest' $deletion

    $writer=Join-Path $root 'writer.ps1'
    [IO.File]::WriteAllText($writer,@'
param([string]$Scripts,[string]$Path,[string]$Mode,[string]$Gate)
$ErrorActionPreference='Stop'
. (Join-Path $Scripts 'OperationState.Common.ps1')
. (Join-Path $Scripts 'BrandCompatibility.Common.ps1')
Open-RooIndustriesReport $Path
if($Mode -eq 'race'){[IO.File]::WriteAllText($Gate+'.'+$PID,'');while(-not(Test-Path -LiteralPath $Gate)){Start-Sleep -Milliseconds 20}}
if($Mode -eq 'intrude'){$null=Set-PSBreakpoint -Command New-RooIndustriesTemporaryFile -Action {[IO.File]::WriteAllText($Path,'intruder')}}
if($Mode -eq 'fail'){function New-RooIndustriesTemporaryFile{throw 'Injected publication failure.'}}
if($Mode -eq 'interrupt'){
    $common=Join-Path $Scripts 'OperationState.Common.ps1';$line=(Select-String -LiteralPath $common -SimpleMatch '$file.Publish($false)').LineNumber
    $null=Set-PSBreakpoint -Script $common -Line $line -Column ((Get-Content -LiteralPath $common)[$line-1].IndexOf('$file.Publish')+1) -Action {$file.Stream.Flush($true);[Environment]::Exit(42)}
}
Write-RooIndustriesReport ([ordered]@{schemaVersion=1;status='completed';writer=$PID;rows=@(1..2000)}) $Path
'@,[Text.UTF8Encoding]::new($true))
    foreach($mode in 'intrude','fail'){
        $folder=[IO.Directory]::CreateDirectory((Join-Path $root $mode)).FullName
        $target=Join-Path $folder 'report.json'
        $done=Complete-Writer (Start-Writer $target $mode)
        $left=@(Get-ChildItem -LiteralPath $folder -Force)
        $kept=$(if($mode -eq 'intrude'){$left.Count -eq 1 -and [IO.File]::ReadAllText($target) -ceq 'intruder'}else{$left.Count -eq 0})
        Assert ($done.exit -ne 0 -and @($done.result.errors)[0].code -eq 'REPORT_NOT_WRITTEN' -and $done.result.report.status -eq 'completed' -and $kept) ('Publication '+$mode+': the work''s result reaches stdout, no partial report or temporary is left and nothing is replaced')
    }
    $folder=[IO.Directory]::CreateDirectory((Join-Path $root 'interrupt')).FullName
    $target=Join-Path $folder 'report.json'
    $interrupted=Start-Writer $target 'interrupt';$interrupted.WaitForExit()
    $stranded=@(Get-ChildItem -LiteralPath $folder -Force)
    foreach($file in $stranded){$file.LastWriteTimeUtc=[DateTime]::UtcNow.AddSeconds(-10)}
    $adopted=$true;try{$null=Read-RooIndustriesOperationJson $target}catch{$adopted=$false}
    Assert ($interrupted.ExitCode -eq 42 -and $stranded.Count -eq 1 -and $stranded[0].Length -gt 0 -and -not $adopted -and -not(Test-Path -LiteralPath $target) -and @(Get-ChildItem -LiteralPath $folder -Force).Count -eq 1) 'A report publication interrupted after its flush leaves a temporary the operation reader never adopts'
    $folder=[IO.Directory]::CreateDirectory((Join-Path $root 'race')).FullName
    $target=Join-Path $folder 'report.json';$gate=Join-Path $root 'race-gate'
    $racers=@((Start-Writer $target 'race' $gate),(Start-Writer $target 'race' $gate))
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while(@(Get-ChildItem -LiteralPath $root -Filter 'race-gate.*').Count -lt 2 -and $clock.Elapsed.TotalSeconds -lt 60){Start-Sleep -Milliseconds 50}
    [IO.File]::WriteAllText($gate,'')
    $finished=@($racers|ForEach-Object {Complete-Writer $_})
    $winner=@($finished|Where-Object {$_.exit -eq 0})
    $saved=[IO.File]::ReadAllText($target)|ConvertFrom-Json
    Assert ($winner.Count -eq 1 -and @($finished|Where-Object {@($_.result.errors)[0].code -eq 'REPORT_NOT_WRITTEN'}).Count -eq 1 -and $saved.writer -eq $winner[0].result.writer -and @($saved.rows).Count -eq 2000 -and @(Get-ChildItem -LiteralPath $folder -Force).Count -eq 1) 'Two writers racing for one path: one complete report is published and the other refuses'
} finally {
    if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}
}
Assert (-not(Test-Path -LiteralPath $root)) 'The report destination scenarios remove their folder'
if($failures.Count){throw ('Report destination checks failed: '+($failures -join '; '))}
