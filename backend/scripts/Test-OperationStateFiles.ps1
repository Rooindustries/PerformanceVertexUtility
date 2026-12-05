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
    $setupFunctions={param($names) foreach($definition in $setup.FindAll({param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] -and @($names|Where-Object {$a.Name -like $_}).Count},$true)){[scriptblock]::Create($definition.Extent.Text)}}
    $everyone=[Security.Principal.SecurityIdentifier]::new('S-1-1-0')
    $locks=[Collections.Generic.List[object]]::new()
    $deny={param([string]$Rules,[switch]$Seen)
        foreach($lock in $(if($Seen){@{path=$Rules;rights='ListDirectory'}}else{@{path=$Rules;rights='ListDirectory, ReadAttributes'},@{path=(Split-Path $Rules -Parent);rights='ListDirectory'}})){
            $folder=[IO.DirectoryInfo]::new($lock.path);$acl=$folder.GetAccessControl('Access');$rule=[Security.AccessControl.FileSystemAccessRule]::new($everyone,$lock.rights,'Deny')
            $acl.AddAccessRule($rule);$folder.SetAccessControl($acl);$locks.Add(@{folder=$folder;rule=$rule})
        }
    }
    $release={foreach($lock in @($locks)){$acl=$lock.folder.GetAccessControl('Access');[void]$acl.RemoveAccessRule($lock.rule);$lock.folder.SetAccessControl($acl)};$locks.Clear()}
    $arrange={param([string]$Policy,[string]$Kind)
        & $release
        $rules=Join-Path $Policy 'rules'
        if(Test-Path -LiteralPath $rules){Remove-Item -LiteralPath $rules -Recurse -Force}
        if($Kind -ceq 'gone'){return}
        [IO.Directory]::CreateDirectory($rules)|Out-Null
        if($Kind -cne 'none'){Write-RooIndustriesOperationJson @{enabled=$true} (Join-Path $rules 'rule.json')}
        if($Kind -ceq 'denied'){& $deny $rules}elseif($Kind -ceq 'unlisted'){& $deny $rules -Seen}
    }
    try {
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
        $missingRules=Join-Path $root 'setup-rules-missing'
        $lockedRules=Join-Path $root 'setup-rules-locked\rules'
        Write-RooIndustriesOperationJson @{enabled=$true} (Join-Path $lockedRules 'locked.json')
        & $deny $lockedRules
        $routes=foreach($common in $true,$false){
            & {
                $script:SetupCommonLoaded=$common;$log=[Collections.Generic.List[string]]::new()
                foreach($definition in (& $setupFunctions 'Test-SetupRules')){. $definition}
                function Write-Log([string]$Text) {$log.Add($Text)}
                [pscustomobject]@{live=(Test-SetupRules $liveRules);left=(Test-SetupRules $leftRules);writing=(Test-SetupRules $writingRules);stale=(Test-SetupRules $staleRules);empty=(Test-SetupRules $emptyRules);missing=(Test-SetupRules $missingRules);locked=(Test-SetupRules $lockedRules);reason=($log -join ' ').Contains('Setup could not read the governor rules in '+$lockedRules)}
            }
        }
        & $release
        Assert ($routes[0].live -ceq 'present' -and $routes[0].left -ceq 'present' -and $routes[0].writing -ceq 'present' -and $routes[0].stale -ceq 'none' -and $routes[0].empty -ceq 'none' -and $routes[0].missing -ceq 'none' -and $routes[0].locked -ceq 'unknown' -and $routes[0].reason) ('Setup reads the rules with the PowerShell classifier: a saved rule, a rule left under its temporary name or one still being written count, a stale partial rule, an empty folder or a missing one give none, and a folder it cannot list reads as unknown with the reason logged: '+($routes[0]|ConvertTo-Json -Compress))
        Assert ($routes[1].live -ceq 'present' -and $routes[1].empty -ceq 'none' -and $routes[1].missing -ceq 'none' -and $routes[1].locked -ceq 'unknown') ('The Task Scheduler-only listing counts a saved rule, gives none only for an empty or missing folder, and unknown for one it cannot list: '+($routes[1]|ConvertTo-Json -Compress))
        $unreadable='could not be read, so setup leaves the task as it was'
        $resumeRoot=[IO.Directory]::CreateDirectory((Join-Path $root 'setup-resume')).FullName
        [IO.File]::WriteAllText((Join-Path $resumeRoot 'Optimizer.Host.exe'),'')
        [IO.File]::WriteAllText((Join-Path $resumeRoot 'Invoke-ProcessPolicyWorker.ps1'),"'Sync'")
        $worker=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Invoke-ProcessPolicyWorker.ps1'),[ref]$null,[ref]$null)
        $sync=[scriptblock]::Create($worker.Find({param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -ceq 'Sync-Governor'},$true).Extent.Text)
        $clauses=@{}
        foreach($clause in $setup.Find({param($a) $a -is [Management.Automation.Language.SwitchStatementAst] -and $a.Condition.Extent.Text -ceq '$Action'},$true).Clauses){$body=$clause.Item2.Extent.Text;$clauses[$clause.Item1.Value]=[scriptblock]::Create(($body.Substring(1,$body.Length-2) -replace '\bexit (\d)','return $1'))}
        $body=$setup.Find({param($a) $a -is [Management.Automation.Language.IfStatementAst] -and $a.Clauses[0].Item1.Extent.Text -clike '*-not $full -or $null -eq $visible*'},$true).Clauses[0].Item2.Extent.Text
        $clauses['Scheduler']=[scriptblock]::Create(($body.Substring(1,$body.Length-2) -replace '\bexit (\d)','return $1'))
        $unread=[pscustomobject]@{secured=$true;paused=$false;rules=0;enabledRules=0;rulesError='The rules folder could not be read.';unreadableRules=@()}
        $read=[pscustomobject]@{secured=$true;paused=$false;rules=1;enabledRules=1;rulesError=$null;unreadableRules=@()}
        $scenarios=[ordered]@{
            'both readings denied'=@{suspend='denied';resume='denied';summary=$unread}
            'a confirmed present rule'=@{suspend='present';resume='present';summary=$read}
            'an empty folder, then rules the worker cannot read'=@{suspend='none';resume='present';summary=$unread}
            'confirmed rules, then the folder is denied'=@{suspend='present';resume='denied';summary=$unread}
            'confirmed rules, then the worker cannot read them'=@{suspend='present';resume='present';summary=$unread}
        }
        $unknown='synced=False registered=False enabled=False started=False removed=False unreadable=True missing=False enables=0'
        $registered='synced=False registered=True enabled=False started=False removed=True unreadable=False missing=False enables=0'
        $present='synced=True registered=False enabled=True started=True removed=True unreadable=False missing=False enables=0'
        $refused='synced=True registered=False enabled=False started=False removed=False unreadable=False missing=False enables=0'
        $switched='synced=False registered=False enabled=True started=False removed=True unreadable=False missing=False enables=0'
        $outcomes=@{}
        foreach($label in 'a confirmed present rule','an empty folder, then rules the worker cannot read','confirmed rules, then the worker cannot read them'){
            $outcomes['full|other|'+$label]=$registered
            $outcomes['full|current|'+$label]=$(if($label -eq 'a confirmed present rule'){$present}else{$refused})
            $outcomes['scheduler|current|'+$label]=$switched
        }
        $cycle={param([string]$Sid,[string]$Route,$Scenario,[string]$Rules='',[switch]$Unsaved,[hashtable]$With=@{})
            if(-not $Rules){$Rules=[IO.Directory]::CreateDirectory((Join-Path $root ('setup-cycle-'+[Guid]::NewGuid().ToString('N').Substring(0,8)))).FullName}
            $AppRoot=$resumeRoot;$hostExe=Join-Path $resumeRoot 'Optimizer.Host.exe';$workerScript=$(if($With.worker){$With.worker}else{Join-Path $resumeRoot 'Invoke-ProcessPolicyWorker.ps1'});$StatePath=Join-Path $resumeRoot 'setup-state.json';$me=$Sid
            $SetupProcessId=0;$full=$true;$script:SetupCommonLoaded=$true;$schtasks='schtasks.exe';$watchdog='RooIndustriesOptimizationSuite.GovernorSetupWatchdog'
            $log=[Collections.Generic.List[string]]::new();$state=@{saved='[]';synced=$false;registered=$false;enabled=[bool]$With.on;started=$false;removed=$false;enables=0}
            foreach($definition in (& $setupFunctions 'Get-GovernorTasks','Test-SetupRules','Test-WatchdogRegistered','Register-Watchdog','ConvertTo-XmlText')){. $definition}
            . $sync
            function Get-UserLocalFolder {''}
            function Resolve-PathText([string]$Path) {$Path}
            function Get-GovernorProblem {$null}
            function Write-Log([string]$Text) {$log.Add($Text)}
            function Get-GovernorSources {@{taskName='OptimizationSuite.ProcessRules.Fixture';taskPath='\';description=('Governor | S-1-5-21-1-2-3-1001 | '+$Rules);disabled=-not $state.enabled}}
            function Save-Records($Records) {$state.saved=ConvertTo-Json -InputObject @($Records.ToArray()) -Depth 5}
            function Save-SetupFile([string]$Path,[string]$Text) {$state.saved=$Text}
            function Read-SetupJson([string]$Path) {if($Path -eq $StatePath){ConvertFrom-Json $state.saved|ForEach-Object {$_}}elseif($With.paused -and $Path -like '*governor.json'){[pscustomobject]@{paused=$true}}}
            function Invoke-Schtasks {
                if($args -ccontains '/Create'){$state.enables=([regex]::Matches([IO.File]::ReadAllText($args[4]),'/ENABLE')).Count}
                if($args -ccontains '/ENABLE'){$state.enabled=$true}
                if($args -ccontains '/DISABLE'){$state.enabled=$false}
                $script:SchtasksExit=[int]($With.refuse -and $args -ccontains '/Create')
            }
            function Get-CimInstance {throw 'Windows could not list processes'}
            function Get-ScheduledTask {[pscustomobject]@{State=$(if($state.enabled){'Ready'}else{'Disabled'})}}
            function Disable-ScheduledTask {$state.enabled=$false}
            function Enable-ScheduledTask {$state.enabled=$true}
            function Stop-Governor {if($With.running){[pscustomobject]@{wasRunning=$true;state=$null}}}
            function Stop-Leftovers {}
            function Get-RooIndustriesLocalDataRoot {$resumeRoot}
            function Register-OtherGovernor($Record) {$state.registered=$true}
            function Remove-Watchdog {$state.removed=$true}
            function Invoke-Host {[pscustomobject]@{message='The timer task is current.'}}
            function Invoke-Worker([string]$WorkerAction,[string]$PolicyRoot) {$state.synced=$true;Sync-Governor;[pscustomobject]@{data=[pscustomobject]@{registered=$true;enabled=$state.enabled;paused=$false;worker=[pscustomobject]@{hostRunning=$state.started}}}}
            function Invoke-Core([string]$CoreAction) {if($CoreAction -eq 'policy-summary'){$Scenario.summary}else{[pscustomobject]@{hostRunning=$false}}}
            function Get-GovernorTask {[pscustomobject]@{State=$(if($state.enabled){'Ready'}else{'Disabled'})}}
            function Register-Governor([switch]$Disabled) {$state.enabled=-not $Disabled}
            function Start-Governor {$state.started=$true}
            function Stop-Worker {}
            function Remove-Governor {$state.enabled=$false}
            try {
                if(-not $Unsaved){& $arrange $Rules $Scenario.suspend;if($Route -eq 'full'){$null=. $clauses['Suspend']}else{$Action='Suspend';$null=. $clauses['Scheduler']}}
                & $arrange $Rules $Scenario.resume
                if($Route -eq 'full'){$null=. $clauses['Resume']}else{$Action='Resume';$null=. $clauses['Scheduler']}
                'synced='+$state.synced+' registered='+$state.registered+' enabled='+$state.enabled+' started='+$state.started+' removed='+$state.removed+' unreadable='+($log -join ' ').Contains($unreadable)+' missing='+($log -join ' ').Contains('paused or missing')+' enables='+$state.enables
            } catch {'threw '+$_.Exception.Message} finally {& $arrange $Rules 'gone'}
        }
        $resumed=foreach($run in @{route='full';user='other';sid='S-1-5-21-1-2-3-1000'},@{route='full';user='current';sid='S-1-5-21-1-2-3-1001'},@{route='scheduler';user='current';sid='S-1-5-21-1-2-3-1001'}){
            foreach($label in $scenarios.Keys){
                $seen=& $cycle $run.sid $run.route $scenarios[$label]
                $key=$run.route+'|'+$run.user+'|'+$label
                $expected=if($outcomes.ContainsKey($key)){$outcomes[$key]}else{$unknown}
                if($seen -ne $expected){$run.route+' route, '+$run.user+' user, '+$label+': '+$seen}
            }
        }
        Assert (@($resumed).Count -eq 0) ('Suspend and Resume leave a governor task as it was saved, start nothing and keep setup recovery when either rules reading is unknown, for this Windows user and another and on the Task Scheduler-only route; Suspend saves and protects a task as it found it, so a task that was off is never turned on by recovery; confirmed rules still turn it on: '+(@($resumed) -join '; '))
        $discoveryRoot=Join-Path $resumeRoot 'process-rules'
        $unlisted=foreach($probe in @{label='another Windows user''s disabled task';sid='S-1-5-21-1-2-3-1000';with=@{};unsaved=$true},@{label='this user''s disabled task outside the app''s rules folder';sid='S-1-5-21-1-2-3-1001';with=@{};unsaved=$true},@{label='this user''s task after setup refused to suspend';sid='S-1-5-21-1-2-3-1001';with=@{refuse=$true};unsaved=$false}){
            $seen=& $cycle $probe.sid 'full' @{suspend='denied';resume='denied';summary=$read} -Unsaved:$probe.unsaved -With $probe.with
            if($seen -ne $unknown){$probe.label+': '+$seen}
        }
        Assert (@($unlisted).Count -eq 0) ('Resume leaves every listed governor task whose rules it cannot read as found, starts nothing and keeps setup recovery, also with no setup record for it and after setup refused to suspend: '+(@($unlisted) -join '; '))
        $savedOn='synced=False registered=False enabled=True started=False removed=False unreadable=True missing=False enables=1'
        $turnedOn=foreach($run in @{route='full';user='other';sid='S-1-5-21-1-2-3-1000'},@{route='full';user='current';sid='S-1-5-21-1-2-3-1001'},@{route='scheduler';user='current';sid='S-1-5-21-1-2-3-1001'}){
            $seen=& $cycle $run.sid $run.route @{suspend='present';resume='denied';summary=$read} -With @{on=$true;running=$true}
            if($seen -ne $savedOn){$run.route+' route, '+$run.user+' user: '+$seen}
        }
        Assert (@($turnedOn).Count -eq 0) ('Resume puts a running task Suspend saved as on back on when its rules folder has become unreadable, starts nothing itself and keeps setup recovery, for this Windows user and another and on the Task Scheduler-only route: '+(@($turnedOn) -join '; '))
        $older=[IO.Directory]::CreateDirectory((Join-Path $root 'setup-older-worker')).FullName
        $olderWorker=Join-Path $older 'Invoke-ProcessPolicyWorker.ps1'
        [IO.File]::WriteAllText($olderWorker,'param([string]$Action,[string]$PolicyRoot,[switch]$ConfirmApply) Add-Content -LiteralPath (Join-Path $PSScriptRoot ''starts.txt'') -Value $Action')
        $starts=foreach($probe in @{label='a paused task with rules confirmed present';with=@{worker=$olderWorker;running=$true;paused=$true};rules='present';expected=0},@{label='a task saved off with rules confirmed absent';with=@{worker=$olderWorker;running=$true};rules='none';expected=0},@{label='a task saved on with rules confirmed present';with=@{worker=$olderWorker;running=$true;on=$true};rules='present';expected=1}){
            [IO.File]::WriteAllText((Join-Path $older 'starts.txt'),'')
            $seen=& $cycle 'S-1-5-21-1-2-3-1001' 'full' @{suspend=$probe.rules;resume=$probe.rules;summary=$read} -With $probe.with
            $count=@([IO.File]::ReadAllLines((Join-Path $older 'starts.txt'))|Where-Object {$_}).Count
            if($count -ne $probe.expected){$probe.label+': '+$count+' starts, '+$seen}
        }
        Assert (@($starts).Count -eq 0) ('Resume with a worker from before Sync starts the governor only when the saved state, the pause and the rules allow it: '+(@($starts) -join '; '))
        $discovered=foreach($probe in @{label='a rules folder setup can see but cannot list, then a worker summary with an enabled rule';scenario=@{resume='unlisted';summary=$read};expected=$unknown},@{label='a confirmed present rule';scenario=@{resume='present';summary=$read};expected=$present}){
            $seen=& $cycle 'S-1-5-21-1-2-3-1001' 'full' $probe.scenario $discoveryRoot -Unsaved
            if($seen -ne $probe.expected){$probe.label+': '+$seen}
        }
        Assert (@($discovered).Count -eq 0) ('Resume with no setup record, as after an incomplete Suspend, carries the rules reading it already made for the live task: unknown leaves it as found, starts nothing and keeps setup recovery: '+(@($discovered) -join '; '))
    } finally {& $release}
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
