$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
. (Join-Path $PSScriptRoot 'ProcessProfile.Common.ps1')
. (Join-Path $PSScriptRoot 'UninstallCleanup.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.Process.ps1')
function Assert([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message};Write-Output ('PASS '+$Message)}
$root=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-operation-state-'+[Guid]::NewGuid().ToString('N'))
$writer=$null;$holder=$null;$watcher=$null;$lockHolder=$null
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
    $locked=Join-Path $root 'locked.json'
    Write-RooIndustriesOperationJson @{generation=1} $locked
    $quoted=$locked.Replace("'","''")
    $held=@{}
    foreach($case in @(@{generation=2;hold=700},@{generation=3;hold=5000})){
        $code="`$s=[IO.File]::Open('$quoted','Open','Read','ReadWrite');[Console]::Out.WriteLine('held');Start-Sleep -Milliseconds $($case.hold);`$s.Dispose()"
        $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
        $start=[Diagnostics.ProcessStartInfo]::new($shell,"-NoProfile -NonInteractive -EncodedCommand $encoded")
        $start.RedirectStandardOutput=$true
        $lockHolder=[RooIndustriesJobChild]::Start($start)
        if($lockHolder.ReadLine(30000,'The lock holder') -ne 'held'){$lockHolder.Stop('The lock holder never held the file')}
        $clock=[Diagnostics.Stopwatch]::StartNew()
        $failure=$null
        try{Write-RooIndustriesOperationJson @{generation=$case.generation} $locked}catch{$failure=$_.Exception}
        $clock.Stop()
        $lockHolder.Finish(30000,'The lock holder')
        $lockHolder.Dispose()
        $lockHolder=$null
        $held[$case.hold]=@{elapsed=$clock.Elapsed;failure=$failure;saved=(Read-RooIndustriesJsonFile $locked).generation;left=@(Get-RooIndustriesOperationTemporaries $locked).Count}
        Write-Output ('PowerShell save under a '+$case.hold+' ms hold: '+[int]$clock.Elapsed.TotalMilliseconds+' ms '+$(if($failure){$failure.Message}))
    }
    $brief=$held[700]
    Assert ($null -eq $brief.failure -and $brief.saved -eq 2 -and $brief.left -eq 0 -and $brief.elapsed.TotalMilliseconds -ge 500) 'A PowerShell save waits out another program''s brief hold on the file and then replaces it'
    $long=$held[5000]
    $sharing=-2147024864
    $cause=if($long.failure){$long.failure.InnerException}
    $same=$cause -is [IO.IOException] -and $cause.HResult -eq $sharing -and $cause.Message -eq [Runtime.InteropServices.Marshal]::GetExceptionForHR($sharing).Message
    $bounded=$long.elapsed.TotalSeconds -ge 1.9 -and $long.elapsed.TotalSeconds -lt 3
    Assert ($same -and $bounded) ('A PowerShell save held past about 2 s fails with the same error as before ('+[int]$long.elapsed.TotalMilliseconds+' ms): '+$(if($long.failure){$long.failure.Message}))
    Assert ($long.saved -eq 2 -and $long.left -eq 0) 'A PowerShell save refused by a long hold leaves the saved file whole and removes its temporary file'
    [IO.File]::SetAttributes($locked,'ReadOnly')
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $failure=$null
    try{Write-RooIndustriesOperationJson @{generation=4} $locked}catch{$failure=$_.Exception}
    $clock.Stop()
    [IO.File]::SetAttributes($locked,'Normal')
    $denied=$failure -and $failure.InnerException -is [UnauthorizedAccessException]
    Assert ($denied -and (Read-RooIndustriesJsonFile $locked).generation -eq 2 -and $clock.ElapsedMilliseconds -lt 500) ('A PowerShell save denied access fails at once, never retried ('+$clock.ElapsedMilliseconds+' ms)')
    $name='Zo'+[char]0xEB
    $named=Join-Path $root 'named.json'
    Write-RooIndustriesOperationJson @{name=$name} $named
    Assert ((Read-RooIndustriesJsonFile $named).name -ceq $name) 'A saved file with non-English text reads back unchanged'
    $governor=Join-Path $root 'governor\RooIndustriesProcessGovernor.exe'
    $build=& (Join-Path $PSScriptRoot 'Build-NativeProcessGovernor.ps1') -OutputPath $governor -Force | ConvertFrom-Json
    Assert ($build.status -eq 'built') 'The governor builds for the left-behind temporary checks'
    $swept=Join-Path $root 'swept.json'
    $age='[IO.File]::SetLastWriteTimeUtc($args[0],[DateTime]::UtcNow.AddSeconds(-6));[IO.File]::SetLastWriteTimeUtc($args[1],[DateTime]::UtcNow.AddSeconds(-4))'
    $aged=[scriptblock]::Create($age)
    $method="GetType('RooIndustriesProcessGovernor').GetMethod('WriteJsonFile',[Reflection.BindingFlags]'NonPublic,Static')"
    $governed='$w=[Reflection.Assembly]::LoadFrom($args[2]).'+$method+';'+$age+';$null=$w.Invoke($null,@(@{generation=2},$args[3]))'
    $sweeps=[ordered]@{}
    foreach($writer in 'PowerShell','governor'){
        Write-RooIndustriesOperationJson @{generation=1} $swept
        $left=New-RooIndustriesTemporaryPath $swept
        $young=New-RooIndustriesTemporaryPath $swept
        foreach($file in $left,$young){[IO.File]::WriteAllText($file,'{"generation":0}')}
        if($writer -eq 'PowerShell'){& $aged $left $young;Write-RooIndustriesOperationJson @{generation=2} $swept}
        else{& $shell -NoProfile -NonInteractive -Command ([scriptblock]::Create($governed)) -args $left,$young,$governor,$swept;if($LASTEXITCODE){throw 'The governor save failed'}}
        $sweeps[$writer]=@{saved=(Read-RooIndustriesJsonFile $swept).generation -eq 2;left=[IO.File]::Exists($left);young=[IO.File]::Exists($young)}
        Write-Output ($writer+' save after a left-behind temporary file: left behind '+$(if($sweeps[$writer].left){'kept'}else{'removed'})+', 4 s old '+$(if($sweeps[$writer].young){'kept'}else{'removed'}))
        Remove-Item -LiteralPath $left,$young -Force -ErrorAction SilentlyContinue
    }
    foreach($writer in $sweeps.Keys){
        Assert ($sweeps[$writer].saved -and -not $sweeps[$writer].left) "The next successful $writer save removes the temporary file a failed save left behind"
        Assert $sweeps[$writer].young "A $writer save keeps a temporary file young enough that readers still wait on it"
    }
} catch {
    $said=[RooIndustriesJobChild]::Report()
    if($said){Write-Output ('Child output:'+$said)}
    throw
} finally {
    if($writer){$writer.Dispose()}
    foreach($handle in $holder,$watcher){if($handle){$handle.Dispose()}}
    if($lockHolder){$lockHolder.Dispose()}
    if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}
}
Assert (-not(Test-Path -LiteralPath $root)) 'Operation-state validation removes its fixture'
