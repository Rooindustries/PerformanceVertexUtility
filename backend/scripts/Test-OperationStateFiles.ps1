$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
. (Join-Path $PSScriptRoot 'ProcessProfile.Common.ps1')
. (Join-Path $PSScriptRoot 'UninstallCleanup.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.Process.ps1')
function Assert([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message};Write-Output ('PASS '+$Message)}
$root=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-operation-state-'+[Guid]::NewGuid().ToString('N'))
$writer=$null;$setupReader=$null;$holder=$null;$watcher=$null
try {
    [IO.Directory]::CreateDirectory($root)|Out-Null
    $path=Join-Path $root 'state.json'
    $readers=@('Read-RooIndustriesOperationJson','Read-RooIndustriesJsonFile')
    $readers+='Read-RooIndustriesUninstallJsonFile','Read-SetupJson'
    $common=Join-Path $PSScriptRoot 'OperationState.Common.ps1'
    $setupPath=Join-Path $PSScriptRoot 'Invoke-GovernorSetup.ps1'
    $setup=[Management.Automation.Language.Parser]::ParseFile($setupPath,[ref]$null,[ref]$null)
    $functions='Read-SetupJson','Read-SetupCopy'
    $named={param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -in $functions}
    $constrained=Join-Path $root 'constrained-reader.ps1'
    $catch='catch{$failures++;$failure=$_.Exception.Message}'
    $loop='while($failures -eq 0 -and ($reads -le 50 -or $last-$first -le 50) -and -not(Test-Path -LiteralPath $args[1])){try{$value=(Read-SetupJson $args[0]).value'
    $loop+=';if($null -eq $value){throw ''The read returned no counter''};$last=[int]$value;if($reads -eq 0){$first=$last};$reads++}'+$catch+'}'
    $lines=@("`$ExecutionContext.SessionState.LanguageMode='ConstrainedLanguage'")
    $lines+=@($setup.FindAll($named,$true)|ForEach-Object {$_.Extent.Text})
    $lines+='$reads=0;$first=0;$last=0;$failures=0;$failure=''''',$loop
    $lines+='[string]$ExecutionContext.SessionState.LanguageMode,$reads,$first,$last,$failures,$failure -join ''|'''
    [IO.File]::WriteAllLines($constrained,$lines)
    $shell="$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    foreach($reader in $readers){
        Write-RooIndustriesOperationJson @{value=0} $path
        $ready=Join-Path $root ($reader+'.ready')
        $stop=Join-Path $root ($reader+'.stop')
        $race="`$ErrorActionPreference='Stop'; . `$env:ROO_INDUSTRIES_STATE_COMMON; [IO.File]::WriteAllText(`$env:ROO_INDUSTRIES_STATE_READY,'ready')"
        $race+="; `$count=0; `$refused=0; `$why=''; while(`$refused -eq 0 -and -not(Test-Path -LiteralPath `$env:ROO_INDUSTRIES_STATE_STOP)){`$count++"
        $race+="; try{Write-RooIndustriesOperationJson @{value=`$count} `$env:ROO_INDUSTRIES_STATE_TARGET}"
        $race+="catch{`$refused++; `$why=`$_.Exception.Message}}; [string]`$count+'|'+`$refused+'|'+`$why"
        $raceStart=[Diagnostics.ProcessStartInfo]::new($shell,'-NoProfile -NonInteractive -EncodedCommand '+[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($race)))
        $raceStart.RedirectStandardOutput=$true
        $raceStart.RedirectStandardError=$true
        $raceStart.EnvironmentVariables['ROO_INDUSTRIES_STATE_COMMON']=$common
        $raceStart.EnvironmentVariables['ROO_INDUSTRIES_STATE_READY']=$ready
        $raceStart.EnvironmentVariables['ROO_INDUSTRIES_STATE_TARGET']=$path
        $raceStart.EnvironmentVariables['ROO_INDUSTRIES_STATE_STOP']=$stop
        $writer=[RooIndustriesJobChild]::Start($raceStart)
        $clock=[Diagnostics.Stopwatch]::StartNew()
        while(-not(Test-Path -LiteralPath $ready) -and $clock.Elapsed.TotalMinutes -lt 5){Start-Sleep -Milliseconds 50}
        if(-not (Test-Path -LiteralPath $ready)){$writer.Stop("The concurrent writer for $reader did not start within 5 minutes: writes=0 reads=0")}
        Assert (Test-Path -LiteralPath $ready) "The concurrent writer started for $reader"
        $reads=0;$first=0;$last=0;$failures=0;$failure=''
        $clock.Restart()
        if($reader -eq 'Read-SetupJson'){
            $halt=Join-Path $root ($reader+'.halt')
            $setupStart=[Diagnostics.ProcessStartInfo]::new($shell,"-NoProfile -NonInteractive -File `"$constrained`" `"$path`" `"$halt`"")
            $setupStart.RedirectStandardOutput=$true
            $setupStart.RedirectStandardError=$true
            $setupStart.EnvironmentVariables['TEMP']=$root
            $setupStart.EnvironmentVariables['TMP']=$root
            $setupReader=[RooIndustriesJobChild]::Start($setupStart)
            while(-not $setupReader.TryFinish(50) -and $writer.Running -and $clock.Elapsed.TotalMinutes -lt 5){}
            [IO.File]::WriteAllText($halt,'stop')
            $published=try{[string](Read-RooIndustriesJsonFile $path).value}catch{'unknown'}
            $setupReader.Finish(60000,"The Constrained Language setup reader for $reader, told to stop when the writer stood at writes=$published,")
            $language,$reads,$first,$last,$failures,$failure=$setupReader.Output.Trim() -split '\|',6
            $setupReader.Dispose()
            $setupReader=$null
            Assert ($language -eq 'ConstrainedLanguage') 'The setup reader runs in Constrained Language Mode'
            $reads=[int]$reads;$first=[int]$first;$last=[int]$last;$failures=[int]$failures
        }
        while($reader -ne 'Read-SetupJson' -and $writer.Running -and $failures -eq 0 -and ($reads -le 50 -or $last-$first -le 50) -and $clock.Elapsed.TotalMinutes -lt 5){
            try{
                $read=& $reader $path
                if($reader -eq 'Read-RooIndustriesOperationJson'){$read=$read.data}
                if($null -eq $read.value){throw 'The read returned no counter'}
                $last=[int]$read.value;if($reads -eq 0){$first=$last};$reads++
            }catch{$failures++;$failure=$_.Exception.Message}
        }
        $advanced=$last-$first
        [IO.File]::WriteAllText($stop,'stop')
        $writer.Finish(60000,"The concurrent writer for $reader, told to stop after reads=$reads advanced=$advanced failures=$failures last value=$last,")
        if($writer.ExitCode -ne 0){throw ("The concurrent writer for $reader failed: "+$writer.Output+$writer.Error)}
        $writes,$refused,$why=$writer.Output.Trim() -split '\|',3
        $writer.Dispose()
        $writer=$null
        $counts='writes='+$writes+' refused='+$refused+' reads='+$reads+' advanced='+$advanced+' failures='+$failures
        Write-Output ("Operation-state race, ${reader}: $counts $failure $why")
        $wrote=[int]$writes-$first
        $stalled=@(if($reads -le 50){'reader'};if($wrote -le 50){'writer'})
        $side=if($stalled){($stalled -join ' and ')+" for $reader stalled"}else{"reader for $reader saw only $advanced of the $wrote replaces made while it read"}
        if([int]$refused -eq 0 -and $failures -eq 0 -and ($reads -le 50 -or $advanced -le 50)){throw "The concurrent $side in 5 minutes: $counts"}
        $steady=[int]$writes -gt 50 -and [int]$refused -eq 0 -and $reads -gt 50 -and $advanced -gt 50 -and $failures -eq 0
        Assert $steady "$reader never fails or blocks a writer atomically replacing the same file"
    }
    $killed=Join-Path $root 'killed.json'
    Write-RooIndustriesOperationJson @{generation=0;check=0} $killed
    function Read-Generation{$saved=(Read-RooIndustriesOperationJson $killed).data;if($null -eq $saved.generation){throw "The saved file has no generation: $killed"};[int]$saved.generation}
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
            $sofar="attempt $attempt after samples=$samples absent=$absent kills=$kills unreadable=$unreadable"
            if($child.ReadLine(300000,"The killed writer, $sofar,") -ne 'ready'){$child.Stop("The killed writer never reached its loop, $sofar")}
            $target=Get-Random -Minimum 20 -Maximum 8000
            $before=Read-Generation
            $taken=0;$seen=$before;$clock=[Diagnostics.Stopwatch]::StartNew()
            while($taken -lt $target -or $seen -le $before){
                if($clock.Elapsed.TotalMinutes -ge 5){
                    $side=if($taken -lt $target){"sampling reached only $taken of $target samples"}else{"the killed writer published nothing past generation $before"}
                    $child.Stop("The killed writer, $sofar, stalled for 5 minutes: $side")
                }
                $taken++;if(-not [IO.File]::Exists($killed)){$absent++}
                if($taken -ge $target){$seen=Read-Generation}
            }
            $samples+=$taken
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
    $name='Zo'+[char]0xEB
    $named=Join-Path $root 'named.json'
    Write-RooIndustriesOperationJson @{name=$name} $named
    Assert ((Read-RooIndustriesJsonFile $named).name -ceq $name) 'A saved file with non-English text reads back unchanged'
} catch {
    $said=[RooIndustriesJobChild]::Report()
    if($said){Write-Output ('Child output:'+$said)}
    throw
} finally {
    $left=$null
    foreach($handle in $writer,$setupReader,$holder,$watcher){if($handle){try{$handle.Dispose()}catch{if(-not $left){$left=$_}}}}
    if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}
    if($left){throw $left}
}
Assert (-not(Test-Path -LiteralPath $root)) 'Operation-state validation removes its fixture'
