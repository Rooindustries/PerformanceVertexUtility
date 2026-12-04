$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
. (Join-Path $PSScriptRoot 'ProcessProfile.Common.ps1')
. (Join-Path $PSScriptRoot 'UninstallCleanup.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.Process.ps1')
function Assert([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message};Write-Output ('PASS '+$Message)}
$root=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-operation-state-'+[Guid]::NewGuid().ToString('N'))
$writer=$null;$holder=$null;$watcher=$null
try {
    [IO.Directory]::CreateDirectory($root)|Out-Null
    $path=Join-Path $root 'state.json'
    Write-RooIndustriesOperationJson @{value=0} $path
    $readers=@('Read-RooIndustriesOperationJson','Read-RooIndustriesJsonFile')
    $readers+='Read-RooIndustriesUninstallJsonFile','Read-SetupJson'
    $common=Join-Path $PSScriptRoot 'OperationState.Common.ps1'
    $setupPath=Join-Path $PSScriptRoot 'Invoke-GovernorSetup.ps1'
    $setup=[Management.Automation.Language.Parser]::ParseFile($setupPath,[ref]$null,[ref]$null)
    $functions='Read-SetupJson','Read-SetupCopy'
    $named={param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -in $functions}
    $constrained=Join-Path $root 'constrained-reader.ps1'
    $catch='catch{$failures++;$failure=$_.Exception.Message}'
    $loop='while((Get-Date) -lt $end){try{$null=Read-SetupJson $args[0];$reads++}'+$catch+'}'
    $lines=@("`$ExecutionContext.SessionState.LanguageMode='ConstrainedLanguage'")
    $lines+=@($setup.FindAll($named,$true)|ForEach-Object {$_.Extent.Text})
    $lines+='$end=(Get-Date).AddSeconds(3);$reads=0;$failures=0;$failure=''''',$loop
    $lines+='[string]$ExecutionContext.SessionState.LanguageMode,$reads,$failures,$failure -join ''|'''
    [IO.File]::WriteAllLines($constrained,$lines)
    $shell="$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    foreach($reader in $readers){
        $ready=Join-Path $root ($reader+'.ready')
        $race="`$ErrorActionPreference='Stop'; . `$env:ROO_INDUSTRIES_STATE_COMMON; [IO.File]::WriteAllText(`$env:ROO_INDUSTRIES_STATE_READY,'ready')"
        $race+="; `$end=(Get-Date).AddSeconds(4); `$count=0; `$refused=0; `$why=''; while((Get-Date) -lt `$end){`$count++"
        $race+="; try{Write-RooIndustriesOperationJson @{value=`$count} `$env:ROO_INDUSTRIES_STATE_TARGET}"
        $race+="catch{`$refused++; `$why=`$_.Exception.Message}}; [string]`$count+'|'+`$refused+'|'+`$why"
        $raceStart=[Diagnostics.ProcessStartInfo]::new($shell,'-NoProfile -NonInteractive -EncodedCommand '+[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($race)))
        $raceStart.RedirectStandardOutput=$true
        $raceStart.RedirectStandardError=$true
        $raceStart.EnvironmentVariables['ROO_INDUSTRIES_STATE_COMMON']=$common
        $raceStart.EnvironmentVariables['ROO_INDUSTRIES_STATE_READY']=$ready
        $raceStart.EnvironmentVariables['ROO_INDUSTRIES_STATE_TARGET']=$path
        $writer=[RooIndustriesJobChild]::Start($raceStart)
        $clock=[Diagnostics.Stopwatch]::StartNew()
        while(-not(Test-Path -LiteralPath $ready) -and $clock.Elapsed.TotalSeconds -lt 30){Start-Sleep -Milliseconds 50}
        if(-not (Test-Path -LiteralPath $ready)){$writer.Stop("The concurrent writer for $reader did not start")}
        Assert (Test-Path -LiteralPath $ready) "The concurrent writer started for $reader"
        $reads=0;$failures=0;$failure=''
        if($reader -eq 'Read-SetupJson'){
            $language,$reads,$failures,$failure=(& $shell -NoProfile -File $constrained $path) -split '\|',4
            Assert ($language -eq 'ConstrainedLanguage') 'The setup reader runs in Constrained Language Mode'
            $reads=[int]$reads;$failures=[int]$failures
        }
        while($reader -ne 'Read-SetupJson' -and $writer.Running -and $clock.Elapsed.TotalSeconds -lt 40){
            try{$null=& $reader $path;$reads++}catch{$failures++;$failure=$_.Exception.Message}
        }
        $writer.Finish(60000,"The concurrent writer for $reader")
        if($writer.ExitCode -ne 0){throw ("The concurrent writer for $reader failed: "+$writer.Output+$writer.Error)}
        $writes,$refused,$why=$writer.Output.Trim() -split '\|',3
        $writer.Dispose()
        $writer=$null
        $counts='writes='+$writes+' refused='+$refused+' reads='+$reads+' failures='+$failures
        Write-Output ("Operation-state race, ${reader}: $counts $failure $why")
        $steady=[int]$writes -gt 50 -and [int]$refused -eq 0 -and $reads -gt 50 -and $failures -eq 0
        Assert $steady "$reader never fails or blocks a writer atomically replacing the same file"
    }
    $killed=Join-Path $root 'killed.json'
    Write-RooIndustriesOperationJson @{generation=0;check=0} $killed
    $write="Write-RooIndustriesOperationJson @{generation=`$n;check=`$n} `$env:ROO_INDUSTRIES_STATE_TARGET"
    $loop=". `$env:ROO_INDUSTRIES_STATE_COMMON; for(`$n=1;;`$n++){$write; if(`$n -eq 1){[Console]::Out.WriteLine('ready')}}"
    $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($loop))
    $samples=0;$absent=0;$kills=0;$unreadable=0;$lost=''
    for($attempt=0;$attempt -lt 60;$attempt++){
        $start=[Diagnostics.ProcessStartInfo]::new($shell,"-NoProfile -NonInteractive -EncodedCommand $encoded")
        $start.RedirectStandardOutput=$true
        $start.EnvironmentVariables['ROO_INDUSTRIES_STATE_COMMON']=$common
        $start.EnvironmentVariables['ROO_INDUSTRIES_STATE_TARGET']=$killed
        $child=[RooIndustriesJobChild]::Start($start)
        try {
            if($child.ReadLine(30000,'The killed writer') -ne 'ready'){$child.Stop('The killed writer never reached its loop')}
            $until=[DateTime]::UtcNow.AddMilliseconds((Get-Random -Minimum 1 -Maximum 200))
            while([DateTime]::UtcNow -lt $until){$samples++;if(-not [IO.File]::Exists($killed)){$absent++}}
        } finally {$child.Dispose()}
        $kills++
        try {
            $text=[IO.File]::ReadAllText($killed)
            if([string]::IsNullOrWhiteSpace($text)){throw 'The saved file is empty'}
            $saved=$text|ConvertFrom-Json
            if($null -eq $saved.generation -or [int]$saved.check -ne [int]$saved.generation){throw 'The saved generation is mixed'}
        } catch {$unreadable++;$lost=$_.Exception.Message}
    }
    Write-Output ('Killed writer: samples='+$samples+' absent='+$absent+' kills='+$kills+' unreadable='+$unreadable+' '+$lost)
    Assert ($samples -gt 1000 -and $absent -eq 0) 'A file being replaced by another process is never missing, even for an instant'
    Assert ($kills -eq 60 -and $unreadable -eq 0) 'A writer killed at any point of a replace leaves a whole readable generation'
    $missing=$false
    try{Read-RooIndustriesOperationJson (Join-Path $root 'absent.json')|Out-Null}catch{$missing=$true}
    Assert $missing 'A missing operation file still fails after its bounded wait'
    $empty=Join-Path $root 'empty.json'
    [IO.File]::WriteAllText($empty,'')
    foreach($reader in 'Read-RooIndustriesOperationJson','Read-RooIndustriesJsonFile','Read-RooIndustriesUninstallJsonFile'){
        $refused=$false
        try{& $reader $empty|Out-Null}catch{$refused=$true}
        Assert $refused ($reader+' refuses an empty file instead of reading it as no data')
    }
    $late=Join-Path $root 'late.json'
    [IO.File]::WriteAllText($late+'.'+[guid]::NewGuid().ToString('N')+'.tmp','{}')
    $script:waits=0
    function Start-Sleep { param([int]$Milliseconds) $script:waits++; if($script:waits -eq 3){[IO.File]::WriteAllText($late,'{"generation":2}')} }
    $generation=$null
    try{$generation=(Read-RooIndustriesOperationJson $late).data.generation}catch{}
    Remove-Item -LiteralPath Function:\Start-Sleep
    Assert ($generation -eq 2) 'A reader keeps waiting while an earlier version still writes the file under its old temporary name'
    $cased=Join-Path $root 'Journal.json'
    [IO.File]::WriteAllText((Join-Path $root ((Get-RooIndustriesTemporaryPrefix $cased)+'0000beef.tmp')),'{}')
    $script:waits=0
    function Start-Sleep { param([int]$Milliseconds) $script:waits++; if($script:waits -eq 3){[IO.File]::WriteAllText($cased,'{"generation":3}')} }
    $generation=$null
    try{$generation=(Read-RooIndustriesOperationJson (Join-Path $root 'journal.json')).data.generation}catch{}
    Remove-Item -LiteralPath Function:\Start-Sleep
    Assert ($generation -eq 3) 'A reader of journal.json keeps waiting while Journal.json, the same file on Windows, is still being written'
    $denied=Join-Path $root 'denied'
    [IO.File]::WriteAllBytes($denied+'.lock',[byte[]]@())
    $security=[IO.File]::GetAccessControl($denied+'.lock','Access')
    $user=[Security.Principal.WindowsIdentity]::GetCurrent().User
    $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($user,'ReadData,WriteData','Deny'))
    [IO.File]::SetAccessControl($denied+'.lock',$security)
    $failure=$null
    try{(Lock-RooIndustriesOperation $denied).Dispose()}catch{$failure=$_.Exception}
    if($failure -is [Management.Automation.MethodInvocationException]){$failure=$failure.InnerException}
    $refused=$failure -is [UnauthorizedAccessException] -and $failure.Message -like '*denied.lock*'
    Assert $refused ('A lock file the user may not open still fails with access denied: '+$failure.Message)
    $claim=Join-Path $root 'claim'
    $share=[IO.FileShare]::ReadWrite
    $options=[IO.FileOptions]::DeleteOnClose
    $holder=[IO.FileStream]::new($claim+'.lock',[IO.FileMode]::Create,[IO.FileAccess]::ReadWrite,$share,4096,$options)
    $watching=$share -bor [IO.FileShare]::Delete
    $watcher=[IO.FileStream]::new($claim+'.lock',[IO.FileMode]::Open,[IO.FileAccess]::Read,$watching)
    $holder.Dispose()
    $script:waits=0
    function Start-Sleep { param([int]$Milliseconds) $script:waits++; $watcher.Dispose() }
    $outcome='acquired'
    try{(Lock-RooIndustriesOperation $claim).Dispose()}catch{$outcome=$_.Exception.Message}
    Remove-Item -LiteralPath Function:\Start-Sleep
    $waited=$outcome -eq 'acquired' -and $script:waits -eq 1
    Assert $waited ('A lock released while another process still has its file open waits for the release: '+$outcome)
    $carried=Join-Path $root 'carried.json'
    Write-RooIndustriesOperationJson @{status='saved'} $carried
    $temporary=New-RooIndustriesTemporaryPath $carried
    [IO.File]::Move($carried,$temporary)
    [IO.File]::SetLastWriteTimeUtc($temporary,[DateTime]::UtcNow.AddSeconds(-30))
    $read=(Read-RooIndustriesOperationJson $carried).data.status
    Assert ($read -eq 'saved' -and -not [IO.File]::Exists($carried) -and [IO.File]::Exists($temporary)) 'A reader reads a record left under its temporary name where it lies and never publishes it'
    $plain=(Read-RooIndustriesJsonFile $carried).status
    Assert ($plain -eq 'saved' -and -not [IO.File]::Exists($carried)) 'The plain JSON reader reads that record where it lies too'
    Write-RooIndustriesOperationJson @{status='superseded'} $carried
    $older=New-RooIndustriesTemporaryPath $carried
    [IO.File]::Move($carried,$older)
    [IO.File]::SetLastWriteTimeUtc($older,[DateTime]::UtcNow.AddSeconds(-60))
    $lease=Lock-RooIndustriesOperation $carried
    try{
        $untouched=-not [IO.File]::Exists($carried)
        $held=(Read-RooIndustriesOperationJson $carried -Lease $lease).data.status
    }finally{$lease.Dispose()}
    Assert ($untouched -and $held -eq 'saved' -and [IO.File]::Exists($carried) -and -not [IO.File]::Exists($temporary) -and -not [IO.File]::Exists($older)) 'Taking the lock publishes nothing; a read under it publishes the newest record and clears the older one'
    $foreign=Lock-RooIndustriesOperation (Join-Path $root 'foreign.json')
    $refusal=$null
    try{$null=Read-RooIndustriesOperationJson $carried -Lease $foreign}catch{$refusal=$_.Exception.Message}finally{$foreign.Dispose()}
    Assert ($refusal -like '*Only the lock for*') 'Another file''s lock may not publish a record'
    $wide=Join-Path $root 'wide.json'
    @{status='wide'}|ConvertTo-Json|Out-File -LiteralPath $wide -Encoding Unicode
    Assert ((Read-RooIndustriesJsonFile $wide).status -eq 'wide' -and (Read-RooIndustriesUninstallJsonFile $wide).status -eq 'wide' -and (Read-RooIndustriesOperationJson $wide).data.status -eq 'wide') 'A record saved by Out-File as UTF-16 reads back'
    $fresh=Join-Path $root 'fresh.json'
    Write-RooIndustriesOperationJson @{status='writing'} $fresh
    $freshTemporary=New-RooIndustriesTemporaryPath $fresh
    [IO.File]::Move($fresh,$freshTemporary)
    $lease=Lock-RooIndustriesOperation $fresh
    try{$left=-not [IO.File]::Exists($fresh) -and [IO.File]::Exists($freshTemporary)}finally{$lease.Dispose()}
    Assert $left 'Taking the lock leaves a write that may still be finishing under its temporary name'
    $output=Join-Path $root 'output.json'
    Write-RooIndustriesOperationJson @{status='state'} $output
    $lease=Lock-RooIndustriesOperation $output
    $failure=$null
    try{$null=Write-RooIndustriesJsonOutput @{status='result'} $output}catch{$failure=$_.Exception.Message}finally{$lease.Dispose()}
    Assert ($failure -and (Read-RooIndustriesOperationJson $output).data.status -eq 'state') 'A result written over a state file never replaces it while its lock is held'
    foreach($route in @(@('Get-ProcessGovernorSessionStatus.ps1','process-governor-sessions'),@('Get-GameTuneSessionStatus.ps1','game-tune-sessions'),@('Get-ProcessPolicySessionStatus.ps1','process-policy-sessions'))){
        $stateRoot=Join-Path $root ('state-'+$route[1])
        $session=Join-Path (Join-Path (Join-Path $stateRoot $route[1]) 'carried') 'session.json'
        Write-RooIndustriesOperationJson ([ordered]@{sessionId='carried';profileId='carried';dryRun=$false;status='completed';sessionStatus='completed';restorable=$false;startedAtUtc='2026-01-02T00:00:00Z'}) $session
        $sessionTemporary=New-RooIndustriesTemporaryPath $session
        [IO.File]::Move($session,$sessionTemporary);[IO.File]::SetLastWriteTimeUtc($sessionTemporary,[DateTime]::UtcNow.AddSeconds(-30))
        $result=& (Join-Path $PSScriptRoot $route[0]) -StateRoot $stateRoot|ConvertFrom-Json
        Assert ($result.sessionId -eq 'carried' -and -not [IO.File]::Exists($session)) ($route[0]+' finds the latest session left under its temporary name')
    }
    $tuneRoot=Join-Path $root 'state-game-tune-sessions'
    $olderSession=Join-Path (Join-Path (Join-Path $tuneRoot 'game-tune-sessions') 'older') 'session.json'
    Write-RooIndustriesOperationJson ([ordered]@{sessionId='older';profileId='older';dryRun=$false;status='completed';sessionStatus='completed';restorable=$false;startedAtUtc='2026-01-01T00:00:00Z'}) $olderSession
    $scanned=& (Join-Path $PSScriptRoot 'Get-GameTuneSessionStatus.ps1') -StateRoot $tuneRoot -RecoverInterrupted|ConvertFrom-Json
    Assert ($scanned.sessionId -eq 'carried') 'Game Tune recovery scans a session left under its temporary name beside an older saved one'
    $locked=Join-Path $root 'locked-output.json'
    $inventory=Join-Path $root 'inventory.json'
    @{apps=@()}|ConvertTo-Json|Out-File -LiteralPath $inventory -Encoding Unicode
    foreach($output in @(@('Get-UpstreamSettingsCatalog.ps1',@{Limit=1}),@('Get-AppClassification.ps1',@{InventoryPath=$inventory}),@('Get-RooIndustriesCapabilityRegistry.ps1',@{}))){
        Write-RooIndustriesOperationJson @{status='state'} $locked
        $lease=Lock-RooIndustriesOperation $locked
        $arguments=$output[1]
        try{try{$null=& (Join-Path $PSScriptRoot $output[0]) @arguments -OutputPath $locked}catch{}}finally{$lease.Dispose()}
        Assert ((Read-RooIndustriesOperationJson $locked).data.status -eq 'state') ($output[0]+' never replaces a file whose lock is held')
    }
    foreach($status in 'Get-ProcessGovernorSessionStatus.ps1','Get-GameTuneSessionStatus.ps1','Get-ProcessPolicySessionStatus.ps1'){
        $session=Join-Path (Join-Path $root ([IO.Path]::GetFileNameWithoutExtension($status))) 'session.json'
        Write-RooIndustriesOperationJson ([ordered]@{sessionId='carried';profileId='carried';dryRun=$false;status='completed';sessionStatus='completed';restorable=$false}) $session
        $sessionTemporary=New-RooIndustriesTemporaryPath $session
        [IO.File]::Move($session,$sessionTemporary);[IO.File]::SetLastWriteTimeUtc($sessionTemporary,[DateTime]::UtcNow.AddSeconds(-30))
        $result=& (Join-Path $PSScriptRoot $status) -SessionPath $session|ConvertFrom-Json
        Assert ($result.sessionId -eq 'carried' -and $result.status -eq 'completed' -and -not [IO.File]::Exists($session)) ($status+' reads a session left under its temporary name where it lies')
    }
    $sessions=Join-Path $root 'fresh-sessions'
    $freshSession=Join-Path (Join-Path $sessions 'one') 'session.json'
    Write-RooIndustriesOperationJson @{sessionId='fresh'} $freshSession
    $freshTemporary=New-RooIndustriesTemporaryPath $freshSession
    [IO.File]::Move($freshSession,$freshTemporary);[IO.File]::SetLastWriteTimeUtc($freshTemporary,[DateTime]::UtcNow.AddSeconds(600))
    Assert (@(Get-RooIndustriesOperationRecords $sessions 'session.json'|ForEach-Object {$_.FullName}) -contains $freshSession) 'Saved sessions include one still being written under its temporary name'
    $partialSession=Join-Path (Join-Path $sessions 'two') 'session.json'
    [IO.Directory]::CreateDirectory((Split-Path $partialSession -Parent))|Out-Null
    $partialTemporary=New-RooIndustriesTemporaryPath $partialSession
    [IO.File]::WriteAllText($partialTemporary,'{"sessionId":');[IO.File]::SetLastWriteTimeUtc($partialTemporary,[DateTime]::UtcNow.AddSeconds(600))
    $partialRead=try{if($null -eq (Read-RooIndustriesOperationJson $partialSession -Optional)){'absent'}else{'read'}}catch{$_.Exception.Message}
    Assert (@(Get-RooIndustriesOperationRecords $sessions 'session.json'|ForEach-Object {$_.FullName}) -contains $partialSession -and @(Get-RooIndustriesOperationListing (Split-Path $partialSession -Parent) '*.json') -contains $partialSession -and $partialRead -like '*still finishing*') 'A record whose first write has only partial bytes is listed while that write is fresh, and reading it says it is still finishing'
    [IO.File]::SetLastWriteTimeUtc($partialTemporary,[DateTime]::UtcNow.AddSeconds(-30))
    Assert (@(Get-RooIndustriesOperationListing (Split-Path $partialSession -Parent) '*.json').Count -eq 0 -and $null -eq (Read-RooIndustriesOperationJson $partialSession -Optional)) 'Once that write is stale, its partial bytes are not a record'
    $longFolder=Join-Path $root ('long'+('l'*(200-$root.Length-6)))
    $longRecord=Join-Path $longFolder (('r'*(245-$longFolder.Length))+'.json')
    Write-RooIndustriesOperationJson @{status='long'} $longRecord
    $longTemporary=New-RooIndustriesTemporaryPath $longRecord
    [IO.File]::Move($longRecord,$longTemporary);[IO.File]::SetLastWriteTimeUtc($longTemporary,[DateTime]::UtcNow.AddSeconds(-30))
    Assert ($longRecord.Length -eq 251 -and @(Get-RooIndustriesOperationListing $longFolder '*.json') -contains $longRecord -and (Read-RooIndustriesOperationJson $longRecord).data.status -eq 'long') 'A record 251 characters long left under its temporary name is listed and read'
    $ownedRoot=Join-Path $root 'owned-data'
    $ruleFile=Join-Path $ownedRoot 'process-rules\rules\listed.json'
    Write-RooIndustriesOperationJson ([ordered]@{enabled=$true;matchMode='path';executablePath='C:\fixture\game.exe';controls=@{cpuPriority='High'}}) $ruleFile
    $ruleTemporary=New-RooIndustriesTemporaryPath $ruleFile
    [IO.File]::Move($ruleFile,$ruleTemporary);[IO.File]::SetLastWriteTimeUtc($ruleTemporary,[DateTime]::UtcNow.AddSeconds(-30))
    $owned=& {
        . (Join-Path $PSScriptRoot 'GovernorOwnership.Common.ps1')
        function Get-RooIndustriesLocalDataRoot {$ownedRoot}
        Get-RooIndustriesGovernorOwnership
    }
    Assert (@($owned.rules).Count -eq 1 -and @($owned.rules)[0].executablePath -eq 'C:\fixture\game.exe' -and -not $owned.failure) 'Governor ownership counts a saved rule left only under its temporary name'
    $longOwned=Join-Path $root ('long-owned\'+('o'*(190-$root.Length-12)))
    $longRule=Join-Path $longOwned ('process-rules\rules\'+('r'*(251-$longOwned.Length-26))+'.json')
    Write-RooIndustriesOperationJson ([ordered]@{enabled=$true;matchMode='path';executablePath='C:\fixture\long.exe';controls=@{cpuPriority='High'}}) $longRule
    $longTemporary=New-RooIndustriesTemporaryPath $longRule
    [IO.File]::Move($longRule,$longTemporary);[IO.File]::SetLastWriteTimeUtc($longTemporary,[DateTime]::UtcNow.AddSeconds(-30))
    $owned=& {
        . (Join-Path $PSScriptRoot 'GovernorOwnership.Common.ps1')
        function Get-RooIndustriesLocalDataRoot {$longOwned}
        Get-RooIndustriesGovernorOwnership
    }
    Assert ($longRule.Length -eq 251 -and @($owned.rules).Count -eq 1 -and @($owned.rules)[0].executablePath -eq 'C:\fixture\long.exe' -and -not $owned.failure) 'Governor ownership counts a saved rule 251 characters long left only under its temporary name'
    $finishingRoot=Join-Path $root 'finishing-data'
    $finishingRule=Join-Path $finishingRoot 'process-rules\rules\finishing.json'
    [IO.Directory]::CreateDirectory((Split-Path $finishingRule -Parent))|Out-Null
    $finishingTemporary=New-RooIndustriesTemporaryPath $finishingRule
    [IO.File]::WriteAllText($finishingTemporary,'{"enabled":');[IO.File]::SetLastWriteTimeUtc($finishingTemporary,[DateTime]::UtcNow.AddSeconds(600))
    $logged=New-Object System.Collections.Generic.List[string]
    $owned=& {
        . (Join-Path $PSScriptRoot 'GovernorOwnership.Common.ps1')
        function Get-RooIndustriesLocalDataRoot {$finishingRoot}
        function Write-RooIndustriesGovernorOwnershipLog([string]$Message) {$logged.Add($Message)}
        Get-RooIndustriesGovernorOwnership
    }
    Assert (@($owned.rules).Count -eq 0 -and ($logged -join ' ') -like '*unreadable*finishing.json*') 'Governor ownership waits for a saved rule still being written and reports it unreadable, never missing'
    $installed=Join-Path $env:SystemDrive ('RooIndustriesSetupFixture-'+[Guid]::NewGuid().ToString('N'))
    $security=[Security.AccessControl.DirectorySecurity]::new()
    $security.SetAccessRuleProtection($true,$false)
    $security.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    foreach($trustee in 'S-1-5-32-544','S-1-5-18'){$security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($trustee),'FullControl','ContainerInherit,ObjectInherit','None','Allow'))}
    [IO.Directory]::CreateDirectory($installed,$security)|Out-Null
    try{
        $repoRoot=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
        $dotnet=if($env:ROO_INDUSTRIES_DOTNET_EXE){$env:ROO_INDUSTRIES_DOTNET_EXE}else{(Get-Command dotnet.exe -ErrorAction Stop).Source}
        $null=& $dotnet publish (Join-Path $repoRoot 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release --self-contained false -o (Join-Path $installed 'backend\bin\optimizer') --disable-build-servers -p:UseSharedCompilation=false -nodeReuse:false --nologo
        Assert ($LASTEXITCODE -eq 0) 'The installed helper fixture builds'
        [IO.Directory]::CreateDirectory((Join-Path $installed 'backend\profiles'))|Out-Null
        Copy-Item -LiteralPath (Join-Path $repoRoot 'backend\profiles\protected-processes.json') -Destination (Join-Path $installed 'backend\profiles')
        Copy-Item -LiteralPath (Join-Path $installed 'backend\bin\optimizer\Optimizer.Host.exe') -Destination ([IO.Directory]::CreateDirectory((Join-Path $root 'backend\bin\optimizer')).FullName)
        $liveRules=Join-Path $root 'setup-rules-live'
        Write-RooIndustriesOperationJson @{enabled=$true} (Join-Path $liveRules 'live.json')
        $leftRules=Join-Path $root 'setup-rules-left'
        Write-RooIndustriesOperationJson @{enabled=$true} (Join-Path $leftRules 'left.json')
        $leftTemporary=New-RooIndustriesTemporaryPath (Join-Path $leftRules 'left.json')
        [IO.File]::Move((Join-Path $leftRules 'left.json'),$leftTemporary);[IO.File]::SetLastWriteTimeUtc($leftTemporary,[DateTime]::UtcNow.AddSeconds(-30))
        $writingRules=Join-Path $root 'setup-rules-writing'
        [IO.Directory]::CreateDirectory($writingRules)|Out-Null
        $writingTemporary=New-RooIndustriesTemporaryPath (Join-Path $writingRules 'writing.json')
        [IO.File]::WriteAllText($writingTemporary,'{"enabled":');[IO.File]::SetLastWriteTimeUtc($writingTemporary,[DateTime]::UtcNow.AddSeconds(600))
        $staleRules=Join-Path $root 'setup-rules-stale'
        [IO.Directory]::CreateDirectory($staleRules)|Out-Null
        $staleTemporary=New-RooIndustriesTemporaryPath (Join-Path $staleRules 'stale.json')
        [IO.File]::WriteAllText($staleTemporary,'{"enabled":');[IO.File]::SetLastWriteTimeUtc($staleTemporary,[DateTime]::UtcNow.AddSeconds(-30))
        $emptyRules=[IO.Directory]::CreateDirectory((Join-Path $root 'setup-rules-empty')).FullName
        $routes=foreach($app in $installed,$root){
            & {
                $AppRoot=$app;$hostExe=Join-Path $app 'backend\bin\optimizer\Optimizer.Host.exe';$script:SetupCommonLoaded=$true
                foreach($limit in $setup.FindAll({param($a) $a -is [Management.Automation.Language.AssignmentStatementAst] -and $a.Left.Extent.Text -cin '$hostDeadlineMilliseconds','$hostCleanupMilliseconds'},$true)){. ([scriptblock]::Create($limit.Extent.Text))}
                foreach($definition in $setup.FindAll({param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -in 'Test-SetupRules','Invoke-Host','Start-HostProcess','Wait-HostTask','Stop-HostTree'},$true)){. ([scriptblock]::Create($definition.Extent.Text))}
                $twin=${function:Get-RooIndustriesOperationListing};$script:twinUsed=$false
                function Get-RooIndustriesOperationListing {$script:twinUsed=$true;& $twin @args}
                [pscustomobject]@{live=(Test-SetupRules $liveRules);left=(Test-SetupRules $leftRules);writing=(Test-SetupRules $writingRules);stale=(Test-SetupRules $staleRules);empty=(Test-SetupRules $emptyRules);binary=-not $script:twinUsed}
            }
        }
        $states={param($route) $route.live -ceq 'present' -and $route.left -ceq 'present' -and $route.writing -ceq 'present' -and $route.stale -ceq 'none' -and $route.empty -ceq 'none'}
        Assert ($routes[0].binary -and (& $states $routes[0])) ('Setup asks the installed helper, which counts a saved rule, a rule left under its temporary name or one still being written, and not a stale partial one or an empty folder: '+($routes[0]|ConvertTo-Json -Compress))
        Assert (-not $routes[1].binary -and (& $states $routes[1])) ('A helper in a folder other users can change is never run, and the PowerShell copy gives the same answers: '+($routes[1]|ConvertTo-Json -Compress))
    } finally {Remove-Item -LiteralPath $installed -Recurse -Force -ErrorAction SilentlyContinue}
    Assert (-not (Test-Path -LiteralPath $installed)) 'The installed helper fixture is removed'
    $live='{"path":"C:\\rules\\live.json","state":"Live","source":"C:\\rules\\live.json","time":"2026-12-04T09:40:18.1234567Z","present":true}'
    $corrupt='{"path":"C:\\rules\\stale.json","state":"Corrupt","source":null,"time":"2026-12-04T09:40:18Z","present":false}'
    $missing='{"path":"C:\\rules\\gone.json","state":"Missing","source":null,"time":"0001-01-01T00:00:00","present":false}'
    $completed={param($data) '{"schemaVersion":1,"status":"completed","data":'+$data+'}'}
    $answers=[ordered]@{
        'no record list'=(& $completed '{}')
        'a null list'=(& $completed '{"records":null}')
        'a record without a present flag'=(& $completed '{"records":[{"path":"C:\\rules\\live.json"}]}')
        'a well-formed empty list'=(& $completed '{"records":[]}')
        'a well-formed live record'=(& $completed ('{"records":['+$live+']}'))
        'a well-formed corrupt record'=(& $completed ('{"records":['+$corrupt+']}'))
        'a live record marked not present'=(& $completed ('{"records":['+$live.Replace('"present":true','"present":false')+']}'))
        'a record with only a present flag'=(& $completed '{"records":[{"present":false}]}')
        'the same missing record twice'=(& $completed ('{"records":['+$missing+','+$missing+']}'))
        'an unknown state name'=(& $completed ('{"records":['+$corrupt.Replace('"Corrupt"','"Gone"')+']}'))
        'a time that is a number'=(& $completed ('{"records":['+$corrupt.Replace('"2026-12-04T09:40:18Z"','0')+']}'))
        'a record without a path'=(& $completed ('{"records":['+$corrupt.Replace('"path":"C:\\rules\\stale.json",','')+']}'))
        'a corrupt record with a source'=(& $completed ('{"records":['+$corrupt.Replace('"source":null','"source":"C:\\rules\\stale.json"')+']}'))
        'a missing record with a real time'=(& $completed ('{"records":['+$missing.Replace('"0001-01-01T00:00:00"','"2026-12-04T09:40:18Z"')+']}'))
        'a corrupt record with a blank path'=(& $completed ('{"records":['+$corrupt.Replace('"C:\\rules\\stale.json"','" "')+']}'))
        'a missing record with present given twice'=(& $completed ('{"records":['+$missing.Replace('"present":false','"present":true,"present":false')+']}'))
        'present given twice'=(& $completed '{"present":true,"present":false}')
        'present as text'=(& $completed '{"present":"true"}')
        'an answer with another field'=(& $completed '{"present":true,"records":[]}')
        'another answer version'='{"schemaVersion":2,"status":"completed","data":{"present":true}}'
        'a confirmed present rule'=(& $completed '{"present":true}')
        'a confirmed empty folder'=(& $completed '{"present":false}')
    }
    $unreadable='could not be read, so setup leaves the task as it was'
    $answer={param($reply,[int]$code=0) $result=$null;try {$result=$reply|ConvertFrom-Json} catch {};[pscustomobject]@{exitCode=$code;text=$reply;stderr='';result=$result}}
    $setupFunctions={param($names) foreach($definition in $setup.FindAll({param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -in $names},$true)){[scriptblock]::Create($definition.Extent.Text)}}
    $taskFixture={
        function Get-GovernorSources {@{taskName='OptimizationSuite.ProcessRules.Fixture';taskPath='\';description=('Governor | S-1-5-21-1-2-3-1001 | '+$root);disabled=$true}}
        function Get-UserLocalFolder {''}
        function Resolve-PathText([string]$Path) {$Path}
        function Get-GovernorProblem {$null}
        function Get-AdminOnlyProblem {$null}
        function Write-Log([string]$Text) {$log.Add($Text)}
    }
    $wrong=foreach($label in $answers.Keys){
        $reply=$answers[$label]
        $seen=& {
            $AppRoot=$root;$hostExe='Optimizer.Host.exe';$log=[Collections.Generic.List[string]]::new()
            foreach($definition in (& $setupFunctions 'Get-GovernorTasks','Test-SetupRules','Invoke-Host')){. $definition}
            . $taskFixture
            function Read-SetupJson {$null}
            function Start-HostProcess {& $answer $reply}
            [pscustomobject]@{enabled=@(Get-GovernorTasks)[0].enabled;unknown=($log -join ' ').Contains($unreadable)}
        }
        $expected=switch($label){'a confirmed present rule'{'True False'} 'a confirmed empty folder'{'False False'} default{'False True'}}
        if(([string]$seen.enabled+' '+[string]$seen.unknown) -ne $expected){$label+' gave enabled '+$seen.enabled+' and unreadable '+$seen.unknown}
    }
    Assert (@($wrong).Count -eq 0) ('A disabled governor task is turned on only by a confirmed present rule, and any answer the helper cannot write leaves it as it was, logged as unreadable: '+(@($wrong) -join '; '))
    $resumeRoot=[IO.Directory]::CreateDirectory((Join-Path $root 'setup-resume')).FullName
    [IO.File]::WriteAllText((Join-Path $resumeRoot 'Optimizer.Host.exe'),'')
    [IO.File]::WriteAllText((Join-Path $resumeRoot 'Invoke-ProcessPolicyWorker.ps1'),"'Sync'")
    $clauses=@{}
    foreach($clause in $setup.Find({param($a) $a -is [Management.Automation.Language.SwitchStatementAst] -and $a.Condition.Extent.Text -ceq '$Action'},$true).Clauses){$body=$clause.Item2.Extent.Text;$clauses[$clause.Item1.Value]=[scriptblock]::Create($body.Substring(1,$body.Length-2))}
    $scenarios=[ordered]@{
        'a helper that timed out'=[pscustomobject]@{exitCode=$null;text='';stderr='records-present gave no answer within 105 seconds, so setup ended it';result=$null}
        'an answer the helper cannot write'=(& $answer (& $completed '{"records":[{"present":false}]}'))
        'a failed helper call'=(& $answer '{"schemaVersion":1,"status":"failed","error":{"type":"IOException","message":"The rules folder could not be read."}}' 1)
        'a confirmed present rule'=(& $answer (& $completed '{"present":true}'))
    }
    $resumed=foreach($label in $scenarios.Keys){
        $reply=$scenarios[$label]
        $seen=& {
            $AppRoot=$resumeRoot;$hostExe=Join-Path $resumeRoot 'Optimizer.Host.exe';$workerScript=Join-Path $resumeRoot 'Invoke-ProcessPolicyWorker.ps1';$StatePath=Join-Path $resumeRoot 'setup-state.json';$me='S-1-5-21-1-2-3-1000'
            $log=[Collections.Generic.List[string]]::new();$state=@{saved='[]';registered=$null;removed=$false}
            foreach($definition in (& $setupFunctions 'Get-GovernorTasks','Test-SetupRules','Invoke-Host')){. $definition}
            . $taskFixture
            function Save-Records($Records) {$state.saved=ConvertTo-Json -InputObject @($Records.ToArray()) -Depth 5}
            function Read-SetupJson([string]$Path) {if($Path -eq $StatePath){ConvertFrom-Json $state.saved|ForEach-Object {$_}}}
            function Test-WatchdogRegistered {$true}
            function Disable-ScheduledTask {}
            function Stop-Governor {$null}
            function Stop-Leftovers {}
            function Get-RooIndustriesLocalDataRoot {$resumeRoot}
            function Register-OtherGovernor($Record) {$state.registered=[bool]$Record.enabled}
            function Remove-Watchdog {$state.removed=$true}
            function Start-HostProcess([string]$HostAction) {if($HostAction -like 'record*'){$reply}else{& $answer (& $completed '{"message":"The timer task is current."}')}}
            . $clauses['Suspend']
            . $clauses['Resume']
            [pscustomobject]@{registered=$state.registered;removed=$state.removed;unreadable=($log -join ' ').Contains($unreadable);missing=($log -join ' ').Contains('paused or missing')}
        }
        $expected=if($label -eq 'a confirmed present rule'){'True True False False'}else{'False True True False'}
        if(([string]$seen.registered+' '+$seen.removed+' '+$seen.unreadable+' '+$seen.missing) -ne $expected){$label+' gave '+($seen|ConvertTo-Json -Compress)}
    }
    Assert (@($resumed).Count -eq 0) ('Suspend and Resume leave a disabled governor task disabled when its rules cannot be read, log why, and still finish; a confirmed present rule turns it on: '+(@($resumed) -join '; '))
    $powershell=Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $helper={param([string]$Name,[string]$Script,[switch]$Detached,[switch]$Deaf)
        $folder=[IO.Directory]::CreateDirectory((Join-Path $root $Name)).FullName
        $command='"'+$powershell+'" -NoProfile -NonInteractive -Command "[IO.File]::WriteAllText('''+(Join-Path $folder 'child.id')+''',[string]$PID);'+$Script+'"'+$(if($Deaf){' <NUL'}else{''})
        [IO.File]::WriteAllText((Join-Path $folder 'Optimizer.Host.cmd'),$(if($Detached){'@start "" /b '+$command}else{'@'+$command}))
        $folder
    }
    $call={param([string]$Folder,[int]$Deadline,[int]$Cleanup,[string]$Json='{}',[switch]$NoListing)
        $hostExe=Join-Path $Folder 'Optimizer.Host.cmd';$hostDeadlineMilliseconds=$Deadline;$hostCleanupMilliseconds=$Cleanup;$nativeSystem=[Environment]::SystemDirectory
        foreach($definition in (& $setupFunctions 'Start-HostProcess','Wait-HostTask','Stop-HostTree')){. $definition}
        if($NoListing){function Get-CimInstance {throw 'The process list is not available.'}}
        $clock=[Diagnostics.Stopwatch]::StartNew()
        $run=Start-HostProcess 'records-present' $Json ''
        [pscustomobject]@{exitCode=$run.exitCode;stderr=$run.stderr;seconds=[Math]::Round($clock.Elapsed.TotalSeconds,1)}
    }
    $ended={param([string]$Folder) $id=Join-Path $Folder 'child.id';if(-not (Test-Path -LiteralPath $id)){return $false};$child=Get-Process -Id ([int][IO.File]::ReadAllText($id)) -ErrorAction SilentlyContinue;$null -eq $child -or $child.WaitForExit(2000)}
    try {
        $deaf=& $helper 'setup-helper-deaf' '[Threading.Thread]::Sleep(9000);''{}''' -Deaf
        $late=& $call $deaf 12000 6000 ('{"padding":"'+('x'*131072)+'"}')
        Assert ($null -eq $late.exitCode -and $late.stderr -like '*so setup ended it' -and $late.seconds -le 12 -and (& $ended $deaf)) ('A helper that does not read its input is ended once the deadline passes, and an answer it gives later never counts: '+($late|ConvertTo-Json -Compress))
        $orphan=& $helper 'setup-helper-orphan' '[Threading.Thread]::Sleep(-1)' -Detached
        $held=& $call $orphan 12000 6000
        Assert ($null -eq $held.exitCode -and $held.stderr -like '*so setup ended it' -and $held.seconds -le 12 -and (& $ended $orphan)) ('A helper whose process exits while a process it started holds the output is ended with that process within the deadline: '+($held|ConvertTo-Json -Compress))
        $unlisted=& $helper 'setup-helper-unlisted' '[Threading.Thread]::Sleep(-1)' -Detached
        $blind=& $call $unlisted 12000 6000 -NoListing
        Assert ($null -eq $blind.exitCode -and $blind.stderr -like '*could not confirm that it and the processes it started ended' -and $blind.seconds -le 12.5) ('When setup cannot end every process a helper started, the failed call says so and still returns by the deadline: '+($blind|ConvertTo-Json -Compress))
        $quick=[IO.Directory]::CreateDirectory((Join-Path $root 'setup-helper-quick')).FullName
        [IO.File]::WriteAllText((Join-Path $quick 'Optimizer.Host.cmd'),'@echo {"schemaVersion":1,"status":"completed","data":{}}')
        $counted=& {
            $hostExe=Join-Path $quick 'Optimizer.Host.cmd';$hostDeadlineMilliseconds=60000;$hostCleanupMilliseconds=10000
            foreach($definition in (& $setupFunctions 'Start-HostProcess','Wait-HostTask','Stop-HostTree')){. $definition}
            $calls={param([int]$Count) foreach($n in 1..$Count){(Start-HostProcess 'records-present' '{}' '').exitCode}}
            $null=& $calls 5
            $self=[Diagnostics.Process]::GetCurrentProcess()
            $quiet=$false;try {$quiet=[GC]::TryStartNoGCRegion(128MB)} catch {}
            try {$self.Refresh();$before=$self.HandleCount;$codes=@(& $calls 40);$self.Refresh();$after=$self.HandleCount}
            finally {if($quiet){try {[GC]::EndNoGCRegion()} catch {}}}
            [pscustomobject]@{answered=@($codes|Where-Object {$_ -eq 0}).Count;grew=$after-$before;quiet=$quiet}
        }
        Assert ($counted.answered -eq 40 -and $counted.grew -lt 40) ('Forty helper calls in a row close every handle they open: '+($counted|ConvertTo-Json -Compress))
        $hang=[IO.Directory]::CreateDirectory((Join-Path $root 'setup-helper-hang')).FullName
        $hangChild=Join-Path $hang 'child.id'
        [IO.File]::WriteAllText((Join-Path $hang 'Optimizer.Host.cmd'),('@"'+$powershell+'" -NoProfile -NonInteractive -Command "[IO.File]::WriteAllText('''+$hangChild+''',[string]$PID);[Threading.Thread]::Sleep(-1)"'))
        $hung=& {
            $AppRoot=$root;$hostExe=Join-Path $hang 'Optimizer.Host.cmd';$hostDeadlineMilliseconds=15000;$hostCleanupMilliseconds=5000;$nativeSystem=[Environment]::SystemDirectory;$log=[Collections.Generic.List[string]]::new()
            foreach($definition in (& $setupFunctions 'Get-GovernorTasks','Test-SetupRules','Invoke-Host','Start-HostProcess','Wait-HostTask','Stop-HostTree')){. $definition}
            . $taskFixture
            function Read-SetupJson {$null}
            $clock=[Diagnostics.Stopwatch]::StartNew()
            [pscustomobject]@{enabled=@(Get-GovernorTasks)[0].enabled;unreadable=($log -join ' ').Contains($unreadable);seconds=[Math]::Round($clock.Elapsed.TotalSeconds,1)}
        }
        Assert (-not $hung.enabled -and $hung.unreadable -and $hung.seconds -lt 16 -and (& $ended $hang)) ('A helper that never answers is ended with the process it started once its deadline passes, and the disabled governor task is left as it was: '+($hung|ConvertTo-Json -Compress))
    } finally {
        foreach($id in @(Get-ChildItem -LiteralPath $root -Filter 'child.id' -Recurse -File -ErrorAction SilentlyContinue)){
            $left=Get-Process -Id ([int][IO.File]::ReadAllText($id.FullName)) -ErrorAction SilentlyContinue
            if($left -and $left.StartTime -le $id.LastWriteTime){Stop-Process -InputObject $left -Force -ErrorAction SilentlyContinue}
        }
    }
    $name='Zo'+[char]0xEB
    $named=Join-Path $root 'named.json'
    Write-RooIndustriesOperationJson @{name=$name} $named
    Assert ((Read-RooIndustriesJsonFile $named).name -ceq $name) 'A saved file with non-English text reads back unchanged'
} catch {
    $said=[RooIndustriesJobChild]::Report()
    if($said){Write-Output ('Child output:'+$said)}
    throw
} finally {
    if($writer){$writer.Dispose()}
    foreach($handle in $holder,$watcher){if($handle){$handle.Dispose()}}
    if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}
}
Assert (-not(Test-Path -LiteralPath $root)) 'Operation-state validation removes its fixture'
