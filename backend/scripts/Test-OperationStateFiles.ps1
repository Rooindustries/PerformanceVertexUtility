$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
. (Join-Path $PSScriptRoot 'ProcessProfile.Common.ps1')
. (Join-Path $PSScriptRoot 'UninstallCleanup.Common.ps1')
function Assert([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message};Write-Output ('PASS '+$Message)}
$root=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-operation-state-'+[Guid]::NewGuid().ToString('N'))
$writer=$null;$holder=$null;$watcher=$null
try {
    [IO.Directory]::CreateDirectory($root)|Out-Null
    $path=Join-Path $root 'state.json'
    Write-RooIndustriesOperationJson @{value=0} $path
    $ready=Join-Path $root 'writer.ready'
    $writer=Start-Job -ArgumentList (Join-Path $PSScriptRoot 'OperationState.Common.ps1'),$path,$ready -ScriptBlock {
        param($Common,$Target,$Ready)
        . $Common
        [IO.File]::WriteAllText($Ready,'ready')
        $end=(Get-Date).AddSeconds(4);$count=0
        while((Get-Date) -lt $end){$count++;Write-RooIndustriesOperationJson @{value=$count} $Target}
        $count
    }
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while(-not(Test-Path -LiteralPath $ready) -and $clock.Elapsed.TotalSeconds -lt 30){Start-Sleep -Milliseconds 50}
    Assert (Test-Path -LiteralPath $ready) 'The concurrent writer started'
    $reads=0;$failures=0;$failure=''
    while($writer.State -eq 'Running' -and $clock.Elapsed.TotalSeconds -lt 40){
        try{$null=Read-RooIndustriesOperationJson $path;$reads++}catch{$failures++;$failure=$_.Exception.Message}
    }
    $writes=[int](Receive-Job -Job $writer -Wait)
    Write-Output ('Operation-state race: writes='+$writes+' reads='+$reads+' failures='+$failures+' '+$failure)
    Assert ($writes -gt 50 -and $reads -gt 50 -and $failures -eq 0) 'PowerShell readers never fail while a writer atomically replaces the same file'
    $killed=Join-Path $root 'killed.json'
    Write-RooIndustriesOperationJson @{generation=0;check=0} $killed
    $common=(Join-Path $PSScriptRoot 'OperationState.Common.ps1').Replace("'","''")
    $target=$killed.Replace("'","''")
    $write="Write-RooIndustriesOperationJson @{generation=`$n;check=`$n} '$target'"
    $loop=". '$common'; for(`$n=1;;`$n++){$write; if(`$n -eq 1){[Console]::Out.WriteLine('ready')}}"
    $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($loop))
    $samples=0;$absent=0;$kills=0;$unreadable=0;$lost=''
    for($attempt=0;$attempt -lt 60;$attempt++){
        $shell="$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
        $start=[Diagnostics.ProcessStartInfo]::new($shell,"-NoProfile -NonInteractive -EncodedCommand $encoded")
        $start.UseShellExecute=$false;$start.RedirectStandardOutput=$true;$start.CreateNoWindow=$true
        $child=[Diagnostics.Process]::Start($start)
        try {
            if($child.StandardOutput.ReadLine() -ne 'ready'){throw 'The killed writer never reached its loop'}
            $until=[DateTime]::UtcNow.AddMilliseconds((Get-Random -Minimum 1 -Maximum 200))
            while([DateTime]::UtcNow -lt $until){$samples++;if(-not [IO.File]::Exists($killed)){$absent++}}
        } finally {if(-not $child.HasExited){$child.Kill()};$child.WaitForExit();$child.Dispose()}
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
    $lease=Lock-RooIndustriesOperation $carried
    try{$published=[IO.File]::Exists($carried) -and -not [IO.File]::Exists($temporary)}finally{$lease.Dispose()}
    Assert $published 'Taking the lock publishes the record left under its temporary name'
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
    foreach($status in 'Get-ProcessGovernorSessionStatus.ps1','Get-GameTuneSessionStatus.ps1','Get-ProcessPolicySessionStatus.ps1'){
        $session=Join-Path (Join-Path $root ([IO.Path]::GetFileNameWithoutExtension($status))) 'session.json'
        Write-RooIndustriesOperationJson ([ordered]@{sessionId='carried';profileId='carried';dryRun=$false;status='completed';sessionStatus='completed';restorable=$false}) $session
        $sessionTemporary=New-RooIndustriesTemporaryPath $session
        [IO.File]::Move($session,$sessionTemporary);[IO.File]::SetLastWriteTimeUtc($sessionTemporary,[DateTime]::UtcNow.AddSeconds(-30))
        $result=& (Join-Path $PSScriptRoot $status) -SessionPath $session|ConvertFrom-Json
        Assert ($result.sessionId -eq 'carried' -and $result.status -eq 'completed' -and -not [IO.File]::Exists($session)) ($status+' reads a session left under its temporary name where it lies')
    }
    $name='Zo'+[char]0xEB
    $named=Join-Path $root 'named.json'
    Write-RooIndustriesOperationJson @{name=$name} $named
    Assert ((Read-RooIndustriesJsonFile $named).name -ceq $name) 'A saved file with non-English text reads back unchanged'
} finally {
    if($writer){Remove-Job -Job $writer -Force}
    foreach($handle in $holder,$watcher){if($handle){$handle.Dispose()}}
    if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}
}
Assert (-not(Test-Path -LiteralPath $root)) 'Operation-state validation removes its fixture'
