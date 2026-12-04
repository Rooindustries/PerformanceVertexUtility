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
