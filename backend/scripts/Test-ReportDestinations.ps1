$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
$repoRoot=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$root=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-report-destinations-'+[Guid]::NewGuid().ToString('N'))
$missingState=Join-Path $repoRoot 'backend\state\missing-report-destinations'
$failures=[Collections.Generic.List[string]]::new()
function Assert([bool]$Condition,[string]$Message){if(-not $Condition){$failures.Add($Message);Write-Output ('FAIL '+$Message)}else{Write-Output ('PASS '+$Message)}}
function Test-Kept([string]$Taken,[string]$Aside){
    if(Test-Path -LiteralPath $Aside){return -not(Test-Path -LiteralPath $Taken) -and [IO.File]::ReadAllText($Aside) -ceq ('earlier '+(Split-Path $Taken -Leaf))}
    return [IO.File]::ReadAllText($Taken) -ceq ('earlier '+(Split-Path $Taken -Leaf))
}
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
        Assert ($LASTEXITCODE -ne 0 -and @($handed.errors)[0].code -eq 'REPORT_NOT_WRITTEN' -and (Test-Kept $taken $aside)) ('The request dispatcher refuses an existing '+$handoff.feature+' '+$handoff.action+' report path before it hands the request on, so moving the file away before the handoff leaves no new report there')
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
    [IO.File]::WriteAllText((Join-Path $standIn 'Invoke-StutterOptimizationRealExecutor.ps1'),("[IO.File]::WriteAllText('"+$stutterLate+"','earlier stutter-late.json')`r`n. '"+(Join-Path $PSScriptRoot 'OperationState.Common.ps1')+"'`r`nOpen-RooIndustriesReport '"+$stutterLate+"'"))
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

    $queueHome=[IO.Directory]::CreateDirectory((Join-Path $root 'queue-home')).FullName;$queueLater=[IO.Directory]::CreateDirectory((Join-Path $root 'queue-later')).FullName
    $bulk=Join-Path $PSScriptRoot 'Invoke-BulkUninstall.ps1';$queueRefusal='OutputPath cannot replace queue control files.'
    Push-Location -LiteralPath $queueHome
    try {
        foreach($control in 'queue.json.cancel','queue.json.lock'){
            $refused=Read-Result (& $bulk -Action Status -JournalPath 'queue.json/.' -OutputPath $control 2>&1)
            Assert (@($refused.errors)[0].message -ceq $queueRefusal -and @(Get-ChildItem -LiteralPath $queueHome -Force).Count -eq 0) ('The bulk queue refuses '+$control+' as its report when its journal is spelled queue.json/.')
        }
    } finally {Pop-Location}
    $queueRequest=Join-Path $root 'queue-request.json'
    [IO.File]::WriteAllText($queueRequest,(@{schemaVersion=1;inputPath=(Join-Path $root 'missing-plan.json');reviewSha256=('0'*64);journalPath=(Join-Path $queueHome 'queue.json');outputPath='queue.json.cancel'}|ConvertTo-Json -Compress))
    foreach($runner in @(
        @{name='The bulk queue';script=$bulk;args=@{Action='Status';JournalPath=(Join-Path $queueHome 'queue.json');OutputPath='queue.json.cancel'}},
        @{name='The request dispatcher';script=$dispatcher;args=@{Feature='BulkUninstall';Action='Apply';RequestPath=$queueRequest}})){
        $given=$runner.args
        for($step=1;;$step++){
            $pathStep=@{at=$step;hits=0}
            $moving=Set-PSBreakpoint -Command Resolve-RooIndustriesPath,Get-RooIndustriesPathKey -Action {$pathStep.hits++;if($pathStep.hits -eq $pathStep.at){Set-Location -LiteralPath $queueLater}}
            Push-Location -LiteralPath $queueHome
            try {$ran=Read-Result (& $runner.script @given 2>&1)}finally{Remove-PSBreakpoint $moving;Pop-Location}
            $landed=Test-Path -LiteralPath (Join-Path $queueLater 'queue.json.cancel')
            Assert (@(Get-ChildItem -LiteralPath $queueHome -Force).Count -eq 0 -and ($landed -or @($ran.errors)[0].message -ceq $queueRefusal)) ($runner.name+' never publishes its report as the queue''s cancel file when PowerShell''s folder changes at path step '+$step)
            Get-ChildItem -LiteralPath $queueLater -Force|Remove-Item -Force
            if($pathStep.hits -lt $step){break}
        }
    }

    $sessionScript=Join-Path $PSScriptRoot 'Invoke-ProtectedGameSession.ps1'
    $sessionHome=[IO.Directory]::CreateDirectory((Join-Path $root 'session-home')).FullName;$sessionPreview=Join-Path $sessionHome 'preview.json'
    $hostLog=Join-Path $root 'host-requests.txt';$previewHost=Join-Path $fakeHost 'preview-host.ps1'
    [IO.File]::WriteAllText($previewHost,@'
$request=(@($input) -join "`n")|ConvertFrom-Json
[IO.File]::AppendAllText('HOST_LOG',$request.outputPath+"`n")
[IO.File]::WriteAllText($request.outputPath,'{}')
'{"schemaVersion":1,"status":"completed","data":{}}'
exit 0
'@.Replace('HOST_LOG',$hostLog))
    $sessionGiven=@{Action='Preview';LauncherProcessId=1;GamePath=(Join-Path $root 'game.exe');ControlsPath=(Join-Path $root 'controls.json');PreviewPath='preview.json';HostDirectory=$fakeHost;DotNetPath=$previewHost}
    for($step=1;;$step++){
        $pathStep=@{at=$step;hits=0}
        $moving=Set-PSBreakpoint -Command Resolve-RooIndustriesPath -Action {$pathStep.hits++;if($pathStep.hits -eq $pathStep.at){Set-Location Env:}}
        Push-Location -LiteralPath $sessionHome
        $caught='';$ran=$null
        try {$ran=Read-Result (& $sessionScript @sessionGiven 2>&1)}catch{$caught=$_.Exception.Message}finally{Remove-PSBreakpoint $moving;Pop-Location}
        $hosted=@(if(Test-Path -LiteralPath $hostLog){[IO.File]::ReadAllLines($hostLog)})
        $published=$ran.status -eq 'completed' -and $ran.data.previewPath -ceq $sessionPreview -and $hosted.Count -eq 1 -and $hosted[0] -ceq $sessionPreview -and (Test-Path -LiteralPath $sessionPreview)
        $refused=@($ran.errors)[0].code -eq 'REPORT_NOT_WRITTEN' -and $hosted.Count -eq 0 -and -not(Test-Path -LiteralPath $sessionPreview)
        Assert (-not $caught -and ($published -or $refused)) ('The protected-session preview takes its report path once, so moving PowerShell to another drive at path step '+$step+' refuses before the helper runs or publishes where it decided '+$caught)
        Remove-Item -LiteralPath $hostLog,$sessionPreview -Force -ErrorAction SilentlyContinue
        if($pathStep.hits -lt $step){break}
    }

    $unmapped=@([char[]](68..90)|Where-Object {-not(Test-Path -LiteralPath ([string]$_+':\'))})[-1]
    $common=Join-Path $PSScriptRoot 'OperationState.Common.ps1'
    $resolveLine=(Select-String -LiteralPath $common -SimpleMatch 'if ([string]::IsNullOrWhiteSpace($Path)) { $Path = $DefaultPath }').LineNumber
    foreach($elsewhere in ([string]$unmapped+':\missing\input.json'),'Env:\TEMP'){
        $elsewhereRequest=Join-Path $root 'elsewhere-request.json'
        foreach($run in @(
            @{script='Invoke-OptimizerRequest.ps1';args=@{Feature='BulkUninstall';Action='Preview';RequestPath=$elsewhereRequest}},
            @{script='Invoke-NvidiaNipExecutor.ps1';args=@{CatalogPath=$elsewhere}},
            @{script='Restore-NvidiaNipProfile.ps1';args=@{CatalogPath=$elsewhere}},
            @{script='Invoke-BulkUninstall.ps1';args=@{Action='Status';JournalPath=(Join-Path $root 'absent-journal.json');InputPath=$elsewhere}})){
            $lookupMove=@{unrelated=$elsewhere;taken=(New-Earlier 'elsewhere-report.json');aside=(Join-Path $root 'elsewhere-report.moved')}
            Remove-Item -LiteralPath $lookupMove.aside -Force -ErrorAction SilentlyContinue
            [IO.File]::WriteAllText($elsewhereRequest,(@{schemaVersion=1;appIds=@('registry:roo-industries-missing');inventoryPath=$elsewhere;outputPath=$lookupMove.taken}|ConvertTo-Json -Compress))
            $given=$run.args;if($run.script -ne 'Invoke-OptimizerRequest.ps1'){$given.OutputPath=$lookupMove.taken}
            $moving=Set-PSBreakpoint -Script $common -Line $resolveLine -Action {if($Path -ceq $lookupMove.unrelated -and (Test-Path -LiteralPath $lookupMove.taken)){Move-Item -LiteralPath $lookupMove.taken -Destination $lookupMove.aside}}
            try {$ran=Read-Result (& (Join-Path $PSScriptRoot $run.script) @given 2>&1)}finally{Remove-PSBreakpoint $moving}
            Assert ($LASTEXITCODE -ne 0 -and (Test-Refused $ran $lookupMove.taken) -and -not(Test-Path -LiteralPath $lookupMove.aside)) ($run.script+' refuses its occupied report path without looking up '+$elsewhere+', so the occupied file stays where it was')
        }
    }
    $rollbackTaken=New-Earlier 'rollback-report.json';$rollbackFile=Join-Path $root 'rollback-manifest.json'
    $rollbackText=@{exportPath=(Join-Path $root 'rollback-export.nip')}|ConvertTo-Json -Compress
    $nvidiaRoutes=@(@{script='Invoke-NvidiaNipExecutor.ps1';args=@{Operation='Restore'}},@{script='Restore-NvidiaNipProfile.ps1';args=@{}})
    foreach($route in $nvidiaRoutes){
        foreach($elsewhere in ([string]$unmapped+':\missing\rollback.json'),'Env:\TEMP'){
            foreach($name in 'RollbackManifestPath','ExportPath'){
                [IO.File]::WriteAllText($rollbackFile,$rollbackText)
                $given=$route.args.Clone();$given.OutputPath=$rollbackTaken;$given.RollbackManifestPath=$rollbackFile;$given[$name]=$elsewhere
                $ran=try{Read-Result (& (Join-Path $PSScriptRoot $route.script) @given 2>&1)}catch{$null}
                Assert ($LASTEXITCODE -ne 0 -and (Test-Refused $ran $rollbackTaken)) ($route.script+' keeps its occupied report refusal when its '+$name+' '+$elsewhere+' cannot be looked up')
            }
        }
        foreach($rollbackTurn in @(@{name='unreadable';text='not JSON'},@{name='naming another export';text=(@{exportPath=(Join-Path $root 'other-export.nip')}|ConvertTo-Json -Compress)})){
            $misses=@()
            for($step=1;;$step++){
                [IO.File]::WriteAllText($rollbackFile,$rollbackText)
                $rollbackStep=@{at=$step;hits=0}
                $changing=Set-PSBreakpoint -Command Resolve-RooIndustriesPath,Get-RooIndustriesPathKey,Read-RooIndustriesJsonFile,Test-Path -Action {$rollbackStep.hits++;if($rollbackStep.hits -eq $rollbackStep.at){[IO.File]::WriteAllText($rollbackFile,$rollbackTurn.text)}}
                $given=$route.args.Clone();$given.OutputPath=$rollbackTaken;$given.RollbackManifestPath=$rollbackFile
                try{$ran=try{Read-Result (& (Join-Path $PSScriptRoot $route.script) @given 2>&1)}catch{$null}}finally{Remove-PSBreakpoint $changing}
                if(-not($LASTEXITCODE -ne 0 -and (Test-Refused $ran $rollbackTaken))){$misses+=$step}
                if($rollbackStep.hits -lt $step){break}
            }
            Assert ($misses.Count -eq 0) ($route.script+' keeps its occupied report refusal and the occupied file when its rollback manifest turns '+$rollbackTurn.name+' at any lookup or read; missed at step '+($misses -join ', '))
        }
    }

    $onceHome=[IO.Directory]::CreateDirectory((Join-Path $root 'once-home')).FullName;$onceRequest=Join-Path $onceHome 'once-request.json'
    [IO.File]::WriteAllText($onceRequest,(@{schemaVersion=1;inputPath='once-plan.json';reviewSha256=('0'*64);journalPath='once-queue.json';outputPath='once-report.json'}|ConvertTo-Json -Compress))
    $onceSeen=@{given=[Collections.Generic.List[string]]::new();made=[Collections.Generic.List[string]]::new()}
    $resolverLine=(Select-String -LiteralPath $common -SimpleMatch 'GetUnresolvedProviderPathFromPSPath($Path').LineNumber
    $decidedLine=(Select-String -LiteralPath $common -SimpleMatch '$RooIndustriesDecidedPaths.Add($full)').LineNumber
    $counting=@((Set-PSBreakpoint -Script $common -Line $resolverLine -Action {$onceSeen.given.Add($Path)}),(Set-PSBreakpoint -Script $common -Line $decidedLine -Action {$onceSeen.made.Add($full)}))
    Push-Location -LiteralPath $onceHome
    try{$null=& $dispatcher -Feature BulkUninstall -Action Apply -RequestPath $onceRequest 2>&1}finally{Remove-PSBreakpoint $counting;Pop-Location}
    $again=@($onceSeen.given|Where-Object {$onceSeen.made -ccontains $_})
    Assert ($onceSeen.made -ccontains (Join-Path $onceHome 'once-queue.json') -and $onceSeen.made -ccontains (Join-Path $onceHome 'once-report.json') -and $onceSeen.made -ccontains (Join-Path $onceHome 'once-plan.json') -and $again.Count -eq 0) ('The request dispatcher and bulk removal resolve each path of a relative request once and pass that full path on, resolved again: '+($again -join ', '))

    $startHome=[IO.Directory]::CreateDirectory((Join-Path $root 'start-home')).FullName;$startSession=Join-Path $root 'start-session'
    $startLog=Join-Path $root 'start-host.txt';$startHost=Join-Path $fakeHost 'start-host.ps1'
    [IO.Directory]::CreateDirectory((Join-Path $fakeHost 'session'))|Out-Null
    [IO.File]::WriteAllText((Join-Path $fakeHost 'session\RooIndustries.SessionHost.exe'),'')
    [IO.File]::WriteAllText($startHost,@'
$request=(@($input) -join "`n")|ConvertFrom-Json
if($args[1] -eq 'protected-session-check'){[IO.File]::AppendAllText('START_LOG',$request.previewPath+"`n")}
'{"schemaVersion":1,"status":"completed","data":{"cancelled":true}}'
exit 0
'@.Replace('START_LOG',$startLog))
    function Get-ScheduledTask{[CmdletBinding()]param([string[]]$TaskName)}
    function Register-ScheduledTask{[CmdletBinding()]param([string]$TaskName,[string]$Description,$Action,$Principal,$Settings,$Trigger,[switch]$Force)}
    function Start-ScheduledTask{[CmdletBinding()]param([string]$TaskName);throw 'The stand-in scheduler starts nothing.'}
    function Unregister-ScheduledTask{[CmdletBinding()]param([string]$TaskName,[switch]$Confirm)}
    Push-Location -LiteralPath $startHome
    $caught=''
    try {$null=& $sessionScript -Action Start -PreviewPath 'start-preview.json' -ReviewHash ('0'*64) -SessionRoot $startSession -HostDirectory $fakeHost -DotNetPath $startHost -ConfirmApply 2>&1}catch{$caught=$_.Exception.Message}
    finally{Pop-Location;Remove-Item function:Get-ScheduledTask,function:Register-ScheduledTask,function:Start-ScheduledTask,function:Unregister-ScheduledTask}
    $startPreview=Join-Path $startHome 'start-preview.json';$workerRequest=Join-Path $startSession 'worker-request.json'
    $checked=@(if(Test-Path -LiteralPath $startLog){[IO.File]::ReadAllLines($startLog)})
    $handed=if(Test-Path -LiteralPath $workerRequest){([IO.File]::ReadAllText($workerRequest)|ConvertFrom-Json).previewPath}
    Assert ($caught -like '*The stand-in scheduler starts nothing.*' -and $checked.Count -eq 1 -and $checked[0] -ceq $startPreview -and $handed -ceq $startPreview) ('The protected-session Start hands the preview it resolved at entry to both the review check and the worker request '+$caught)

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
'@)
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
if($failures.Count){throw ('Report destination checks failed: '+($failures -join ' | '))}
