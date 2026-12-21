param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE,[string]$Halt,[string]$HaltAt,[switch]$Recover,[string]$Keep)
$ErrorActionPreference='Stop'
$env:ROO_INDUSTRIES_WIDE_TEMP_HALT=$Halt
$env:ROO_INDUSTRIES_WIDE_TEMP_HALT_AT=$HaltAt
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $root 'tools\validation\Shared\RegistryRedirect.ps1')
if(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw 'Run the check as an administrator.'}
if(-not $DotNetPath){$DotNetPath=(Get-Command dotnet.exe -ErrorAction Stop).Source}
$id=[Guid]::NewGuid().ToString('N')
$drive=[IO.Path]::GetPathRoot([Environment]::SystemDirectory)
$out=Join-Path $drive ('roo-industries-wide-temp-check-'+$id)
$suite=Join-Path (Get-RooIndustriesProgramData) 'RooIndustriesOptimizationSuite'
$aside=$suite+'-wide-temp-check-'+$id
$journal=$suite+'-wide-temp-check-journal'
$record=$suite+'-wide-temp-check-runs'
$adminOnly='O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)'
$security=[Security.AccessControl.DirectorySecurity]::new()
$security.SetSecurityDescriptorSddlForm($adminOnly)
$outIdentity=$null
$planted=$null;$plantedIdentity=$null
$shell=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
$inner=Join-Path $root 'tools\validation\Release\Test-WideDataFolderTemp.ps1'
$journaled=$false
$owned=$false
$stepOwned=$false
$recorded=$false
$problems=[Collections.Generic.List[string]]::new()
function Get-Reasons([string]$Folder=$out){
    $result=Join-Path $Folder 'result.json'
    if(-not(Test-Path -LiteralPath $result)){return ''}
    try{
        $rows=[IO.File]::ReadAllText($result)|ConvertFrom-Json
        $reasons=@($rows|Where-Object {-not $_.passed}|ForEach-Object {$_.check+$(if($_.detail){' :: '+$_.detail})}) -join '; '
        if($reasons){': '+$reasons}else{''}
    }
    catch{' and its result.json could not be read: '+$_.Exception.Message}
}
function Assert-Journal([string]$Path=$journal){
    $item=Get-Item -LiteralPath $Path -Force
    $acl=Get-Acl -LiteralPath $Path
    if(($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin 'S-1-5-32-544','S-1-5-18' -or @($acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])|Where-Object {$_.IdentityReference.Value -notin 'S-1-5-18','S-1-5-32-544'}).Count){throw ($Path+' is not owned by and open only to administrators and SYSTEM, so the check did not trust it and changed nothing. Delete it, then try again.')}
}
function Read-Lines([string]$Path){$final=if(Test-Path -LiteralPath $Path){[IO.File]::ReadAllText($Path)};$next=if(Test-Path -LiteralPath ($Path+'.next') -PathType Leaf){[IO.File]::ReadAllText($Path+'.next')};if($null -ne $next -and ($null -eq $final -or $next.StartsWith($final,[StringComparison]::Ordinal))){$next -split "`n"}elseif($null -ne $final){$final -split "`n"}}
function Assert-PlainSuite{if((Get-RooIndustriesItemIdentity $suite) -and ([IO.File]::GetAttributes($suite) -band [IO.FileAttributes]'Directory,ReparsePoint') -ne [IO.FileAttributes]::Directory){throw ($suite+' is not a plain folder, so the check changed nothing.')}}
function Assert-Aside{
    Assert-PlainSuite
    if(Test-Path -LiteralPath $suite){
        try{Assert-RooIndustriesDisposableMachine}catch{throw ('The shared helper folder '+$suite+' already exists. The check moves it aside only on a GitHub-hosted runner, a Depot runner or a booked test VM, so it did not run here.')}
        if(-not(Test-RooIndustriesTrustedOwner $suite)){throw ('The shared helper folder '+$suite+' is not owned by administrators, SYSTEM or this account, so the check did not move it aside.')}
        if(Test-Path -LiteralPath $aside){throw ('The shared helper folder '+$suite+' was not moved aside, because '+$aside+' already exists.')}
    }
}
function Remove-RunOut([string]$Run,[string]$Saved,[string]$Proof){
    $runOut=Join-Path $drive ('roo-industries-wide-temp-check-'+$Run)
    $now=Get-RooIndustriesItemIdentity $runOut
    if(-not $now){return}
    if($(if($Saved){$now -cne $Saved}else{-not(Test-RooIndustriesTrustedOwner $runOut) -or @(Get-ChildItem -LiteralPath $runOut -Force).Count})){throw ($runOut+' is not the folder run '+$Run+' made, so the check kept it and '+$Proof+'. Delete it if nothing else made it, then try again.')}
    [IO.Directory]::Delete($runOut,$true)
}
function Read-JournalRun{
    Assert-Journal
    $runFile=Join-Path $journal 'id'
    if(-not(Test-Path -LiteralPath $runFile)){return}
    $run=[IO.File]::ReadAllText($runFile)
    if($run -cnotmatch '^[0-9a-f]{32}$'){throw ($runFile+' does not hold a run id, so the check changed nothing. Delete '+$journal+', then try again.')}
    $run
}
function Complete-Journal{
    if(-not(Test-Path -LiteralPath $journal)){return}
    $run=Read-JournalRun
    if($run){
        [IO.File]::Delete((Join-Path $journal 'result.json'))
        & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $inner -Source $root -OutDir $journal -DotNetPath $DotNetPath -Id $run -Journal $journal -Recover
        $runAside=$suite+'-wide-temp-check-'+$run
        $left=if($LASTEXITCODE -ne 0){'The check did not remove what run '+$run+' left behind'+(Get-Reasons $journal)+', so it kept '+$journal+' and any shared helper folder moved aside, at '+$runAside+'.'}
        if($left -and (Test-Path -LiteralPath (Join-Path $journal 'claimed'))){throw $left}
        $sddlFile=Join-Path $journal 'sddl'
        $saved=@(Read-Lines (Join-Path $journal 'aside'))[0]
        $asideMarker='wide-temp-check-'+$run+'.aside'
        if(Get-RooIndustriesItemIdentity $runAside){
            $found=Join-Path $runAside $asideMarker
            if(-not $saved -or (Get-RooIndustriesItemIdentity $runAside) -cne $saved -or -not(Test-Path -LiteralPath $found -PathType Leaf) -or -not $run.StartsWith([IO.File]::ReadAllText($found),[StringComparison]::Ordinal)){throw ($runAside+' is not the folder run '+$run+' moved aside from '+$suite+', so the check kept both and '+$journal+'.')}
            if(Test-Path -LiteralPath $suite){throw ('Something recreated '+$suite+' while the original shared helper folder was at '+$runAside+', so both were kept. Move '+$suite+' away, then try again to put the original back.'+$(if($left){' '+$left}))}
            try{[IO.Directory]::Move($runAside,$suite)}catch{throw ('The shared helper folder was not put back from '+$runAside+' to '+$suite+': '+$_.Exception.Message+$(if($left){' '+$left}))}
        }
        if($saved -and (Get-RooIndustriesItemIdentity $suite) -ceq $saved){
            if(Test-Path -LiteralPath $sddlFile){
                $sddl=[IO.File]::ReadAllText($sddlFile)
                if((Get-Acl -LiteralPath $suite).Sddl -cne $sddl){
                    try{$acl=Get-Acl -LiteralPath $suite;$acl.SetSecurityDescriptorSddlForm($sddl);Set-Acl -LiteralPath $suite -AclObject $acl}catch{throw ('The permissions of '+$suite+' were not put back to '+$sddl+': '+$_.Exception.Message+' The check kept '+$journal+'.'+$(if($left){' '+$left}))}
                    if((Get-Acl -LiteralPath $suite).Sddl -cne $sddl){throw ('The permissions of '+$suite+' still differ from '+$sddl+', so the check kept '+$journal+'.'+$(if($left){' '+$left}))}
                }
            }
            $marker=Join-Path $suite $asideMarker
            foreach($pending in $marker,($marker+'.next')){if((Test-Path -LiteralPath $pending -PathType Leaf) -and $run.StartsWith([IO.File]::ReadAllText($pending),[StringComparison]::Ordinal)){[IO.File]::Delete($pending)}}
        }
        if($left){throw $left}
        if($run -ne $id){Remove-RunOut $run @(Read-Lines (Join-Path $journal 'out'))[0] $journal}
    }
    [IO.Directory]::Delete($journal,$true)
}
function Complete-Runs{
    if(-not(Test-Path -LiteralPath $record)){return}
    Assert-Journal $record
    Assert-PlainSuite
    foreach($next in @(Get-ChildItem -LiteralPath $record -File -Force|Where-Object {$_.Name -cmatch '^[0-9a-f]{32}\.next$'})){
        $final=Join-Path $record $next.BaseName
        $written=[IO.File]::ReadAllText($next.FullName)
        $prior=if(Test-Path -LiteralPath $final -PathType Leaf){[IO.File]::ReadAllText($final)}
        if($next.BaseName -cne $id -and $next.BaseName -cne $Keep -and $null -ne $prior -and $written.StartsWith($prior,[StringComparison]::Ordinal)){Save-RooIndustriesFile $final $written}else{$next.Delete()}
    }
    foreach($file in @(Get-ChildItem -LiteralPath $record -File -Force|Where-Object {$_.Name -cne $id -and $_.Name -cne $Keep})){
        if($file.Name -cnotmatch '^[0-9a-f]{32}$'){throw ($file.FullName+' is not a run record, so the check changed nothing. Delete it, then try again.')}
        $lines=@(Read-Lines $file.FullName)
        Remove-RunOut $file.Name $lines[0] $file.FullName
        $runMarker=Join-Path $suite ('wide-temp-check-'+$file.Name+'.marker')
        foreach($pending in $runMarker,($runMarker+'.next')){
            if(-not(Test-Path -LiteralPath $pending)){continue}
            if(-not $lines[2] -or (Get-RooIndustriesItemIdentity $suite) -cne $lines[2] -or -not(Test-Path -LiteralPath $pending -PathType Leaf) -or -not $file.Name.StartsWith([IO.File]::ReadAllText($pending),[StringComparison]::Ordinal)){throw ($pending+' is not the marker run '+$file.Name+' wrote in the shared helper folder it recorded, so the check kept it and '+$file.FullName+'.')}
            [IO.File]::Delete($pending)
        }
        $now=Get-RooIndustriesItemIdentity $suite
        if($lines[1] -ceq 'planted' -and $now){
            if(-not $lines[2] -or $now -cne $lines[2]){throw ($suite+' is not a folder run '+$file.Name+' recorded as planted, so the check kept it and '+$file.FullName+'. Delete it if no app made it, then try again.')}
            $left=@(Get-ChildItem -LiteralPath $suite -Force|ForEach-Object Name)
            if($left.Count){throw ($suite+' holds '+($left -join ', ')+', which run '+$file.Name+' did not make, so the check kept it and '+$file.FullName+'. Move those items out, then try again.')}
            [IO.Directory]::Delete($suite)
        }
        $file.Delete()
    }
}
function Invoke-Recovery{
    $start=[Diagnostics.ProcessStartInfo]::new($shell,('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "'+$PSCommandPath+'" -Recover -Keep '+$id))
    $start.UseShellExecute=$false;$start.CreateNoWindow=$true;$start.RedirectStandardOutput=$true;$start.RedirectStandardError=$true
    $start.EnvironmentVariables['ROO_INDUSTRIES_DOTNET_EXE']=$DotNetPath;foreach($name in 'ROO_INDUSTRIES_DEADLINE_RECORDS','ROO_INDUSTRIES_DEADLINE_SIGNAL'){$start.EnvironmentVariables.Remove($name)}
    $script:stepOwned=$false;$step.ReleaseMutex();$script:owned=$false;$lock.ReleaseMutex()
    $process=$null
    try{$process=[Diagnostics.Process]::Start($start);$output=$process.StandardOutput.ReadToEndAsync();$errors=$process.StandardError.ReadToEndAsync();if(-not $process.WaitForExit(300000)){$null=cmd /c ("taskkill /PID "+$process.Id+" /T /F >nul 2>&1")};$text=$(if($output.Wait(10000)){$output.Result})+$(if($errors.Wait(10000)){$errors.Result});$null=$process.WaitForExit(10000);$exit=$(if($process.HasExited){$process.ExitCode}else{-1})}finally{if($process){$process.Dispose()};try{$script:owned=$lock.WaitOne(30000)}catch [Threading.AbandonedMutexException]{$script:owned=$true};try{$script:stepOwned=$step.WaitOne(30000)}catch [Threading.AbandonedMutexException]{$script:stepOwned=$true}}
    if(-not($owned -and $stepOwned)){throw 'Another wide data folder temp check took the lock or the step while the recovery ran, so the check stopped.'}
    @{exit=$exit;text=$text}
}
try{
    if(-not $env:ROO_INDUSTRIES_WIDE_TEMP_HALT){
        $lock=[Threading.Mutex]::new($false,'Global\RooIndustriesWideDataFolderTempCheck')
        try{$owned=$lock.WaitOne(0)}catch [Threading.AbandonedMutexException]{$owned=$true}
        if(-not $owned){throw 'Another wide data folder temp check is running, so this one changed nothing.'}
    }
    $step=[Threading.Mutex]::new($false,'Global\RooIndustriesWideDataFolderTempStep')
    try{$stepOwned=$step.WaitOne(0)}catch [Threading.AbandonedMutexException]{$stepOwned=$true}
    if(-not $stepOwned){throw 'Another wide data folder temp check is running, so this one changed nothing.'}
    if(Test-Path -LiteralPath $journal){$null=Read-JournalRun}elseif(-not $Recover){Assert-Aside}
    try{$null=Test-RooIndustriesStandInAccount}catch{throw ($_.Exception.Message+$(if(Test-Path -LiteralPath $journal){' An earlier run left '+$journal+'. Run the check again on a disposable machine, or from an account Windows gives a non-elevated token, to put back what that run changed.'}))}
    if(-not $env:ROO_INDUSTRIES_WIDE_TEMP_HALT){Complete-Journal}
    if($owned){Complete-Runs}
    if($Recover){return}
    Assert-Aside
    if(-not $env:ROO_INDUSTRIES_WIDE_TEMP_HALT){
        $null=[IO.Directory]::CreateDirectory($record,$security)
        Assert-Journal $record
        Save-RooIndustriesFile (Join-Path $record $id) ''
        $recorded=$true
    }
    $outIdentity=New-RooIndustriesOwnedFolder $out $adminOnly
    if($recorded){Save-RooIndustriesFile (Join-Path $record $id) $outIdentity}
    if(-not $env:ROO_INDUSTRIES_WIDE_TEMP_HALT){
        if($(try{Assert-RooIndustriesDisposableMachine;$true}catch{$false})){
            $kept=$problems.Count
            foreach($point in 'task','helper'){
                if(-not $stepOwned -or $problems.Count -gt $kept){break}
                Assert-Aside
                $beforeIdentity=Get-RooIndustriesItemIdentity $suite;$planted=-not $beforeIdentity
                Save-RooIndustriesFile (Join-Path $record $id) ($outIdentity+$(if($planted){"`nplanted"}else{"`n`n"+$beforeIdentity}))
                if($planted){$plantedIdentity=New-RooIndustriesOwnedFolder $suite $adminOnly;$beforeIdentity=$plantedIdentity;Save-RooIndustriesFile (Join-Path $record $id) ($outIdentity+"`nplanted`n"+$plantedIdentity)}
                $beforeSddl=(Get-Acl -LiteralPath $suite).Sddl
                try{
                    $marker=Join-Path $suite ('wide-temp-check-'+$id+'.marker')
                    Save-RooIndustriesFile $marker $id
                    $haltFile=Join-Path $out ('halt-'+$point)
                    $start=[Diagnostics.ProcessStartInfo]::new($shell,('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "'+$PSCommandPath+'" -DotNetPath "'+$DotNetPath+'" -Halt "'+$haltFile+'" -HaltAt '+$point))
                    $start.UseShellExecute=$false;$start.CreateNoWindow=$true;$start.RedirectStandardOutput=$true;$start.RedirectStandardError=$true
                    foreach($name in 'ROO_INDUSTRIES_DEADLINE_RECORDS','ROO_INDUSTRIES_DEADLINE_SIGNAL'){$start.EnvironmentVariables.Remove($name)}
                    $stepOwned=$false;$step.ReleaseMutex()
                    $child=[Diagnostics.Process]::Start($start)
                    try{
                        $text=$child.StandardOutput.ReadToEndAsync();$errors=$child.StandardError.ReadToEndAsync()
                        $until=[DateTime]::UtcNow.AddSeconds(300)
                        while(-not(Test-Path -LiteralPath $haltFile) -and -not $child.HasExited -and [DateTime]::UtcNow -lt $until){Start-Sleep -Milliseconds 200}
                        $null=cmd /c ("taskkill /PID "+$child.Id+" /T /F >nul 2>&1")
                        if(-not $child.WaitForExit(30000)){throw 'The run the kill test stops was still running 30 seconds after taskkill.'}
                        try{$stepOwned=$step.WaitOne(30000)}catch [Threading.AbandonedMutexException]{$stepOwned=$true}
                        if(-not $stepOwned){throw 'Another wide data folder temp check took the step the kill test stopped.'}
                    }finally{$child.Dispose()}
                    if(-not(Test-Path -LiteralPath $haltFile)){throw ('The run the kill test stops did not reach the end of the check: '+$(if($text.Wait(10000)){$text.Result})+$(if($errors.Wait(10000)){$errors.Result}))}
                    $killed=[IO.File]::ReadAllText($haltFile)
                    if($killed -cnotmatch '^[0-9a-f]{32}$'){throw ('The run the kill test stops wrote no run id: '+$killed)}
                    $accountEntry=@(Read-Lines (Join-Path $journal 'account'))
                    $user=if($accountEntry.Count -gt 1 -and $accountEntry[1]){@(Get-LocalUser|Where-Object {$_.SID.Value -eq $accountEntry[1]})[0]}
                    $profiles=if($user){"SID='"+$user.SID.Value+"'"}
                    $claimedEntry=@(Read-Lines (Join-Path $journal 'claimed'))
                    $wrong=@(@($(if(-not(Test-Path -LiteralPath (Join-Path $journal 'claimed'))){'no claimed shared folder in the journal'}),$(if($claimedEntry[2] -cne 'started' -or $claimedEntry[1] -cne (Get-RooIndustriesItemIdentity $suite)){'the journal does not show the run stopped in the step it had open for the shared helper folder'}),$(if(-not(Get-RooIndustriesItemIdentity $suite)){'no shared helper folder the app made'}),$(if(($namedRunner=@(Read-Lines (Join-Path $journal 'runner'))[0]) -cne ($runnerFolder=Join-Path $drive ('roo-industries-wide-temp-check-'+$killed+'\runner'))){'the journal names the runner folder '+$namedRunner+', not the stopped run''s '+$runnerFolder}),$(if($point -ceq 'helper' -and (Get-RooIndustriesItemIdentity $suite) -cnotin @(Read-Lines (Join-Path $journal 'made'))){'the journal does not record that the run made the shared helper folder it stopped in'}),$(if($accountEntry.Count -and -not $user){'no standard account with the SID the journal names'}),$(if(-not(Test-Path -LiteralPath ($suite+'-wide-temp-check-'+$killed))){'no moved-aside shared helper folder'}))|Where-Object {$_})
                    $recovery=Invoke-Recovery
                    $wrong+=@(@($(if($recovery.exit -ne 0){'the recovery exited '+$recovery.exit}),$(if($recovery.text -cmatch '(?m)^(PASS|FAIL|SKIP) (?!The check (removed|ended|listed|found))'){'the recovery ran a check besides its cleanup'}),$(if(Test-Path -LiteralPath $journal){'the journal'}),$(if((Get-RooIndustriesItemIdentity $suite) -cne $beforeIdentity -or (Get-Acl -LiteralPath $suite).Sddl -cne $beforeSddl){'the shared helper folder was not put back with its identity and permissions'}),$(if(-not(Test-Path -LiteralPath $marker)){'the shared helper folder was not put back'}),$(if(Test-Path -LiteralPath ($suite+'-wide-temp-check-'+$killed)){'the moved-aside copy'}),$(if(Test-Path -LiteralPath (Join-Path $suite 'temp')){'the claimed shared temp folder'}),$(if(Test-Path -LiteralPath (Join-Path $drive ('roo-industries-wide-temp-check-'+$killed))){'the killed run''s check folder'}),$(if(Test-Path -LiteralPath ('HKLM:\Software\RooIndustriesWideTempFixture-'+$killed)){'the registry key'}),$(try{if(@(Get-ScheduledTask -ErrorAction Stop|Where-Object TaskName -eq ('RooIndustriesWideTempFixture-'+$killed)).Count){'the scheduled task'}}catch{'a scheduled task it could not rule out: '+$_.Exception.Message}),$(if(Test-Path -LiteralPath (Join-Path $drive ('roo-industries-wide-temp-task-'+$killed))){'the task folder'}),$(if(Test-Path -LiteralPath (Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-wide-temp-'+$killed))){'the data folder'}),$(if($user -and @(Get-LocalUser|Where-Object {$_.SID -eq $user.SID}).Count){'the standard account '+$user.Name}),$(if($user -and @(Get-CimInstance Win32_UserProfile -Filter $profiles).Count){'the profile of '+$user.SID.Value}))|Where-Object {$_})
                    if($wrong.Count){throw ('The kill test failed: '+($wrong -join ', '))}
                    'PASS A new process given -Recover after a run was killed at the '+$(if($point -ceq 'task'){'SYSTEM task'}else{'shared helper folder'})+' halt puts back what that run changed, the shared helper folder with its identity and permissions included, and runs no other check'
                }finally{
                    if($stepOwned){
                        try{Complete-Journal}catch{$problems.Add($_.Exception.Message)}
                        try{
                            foreach($pending in $marker,($marker+'.next')){if((Test-Path -LiteralPath $pending -PathType Leaf) -and $id.StartsWith([IO.File]::ReadAllText($pending),[StringComparison]::Ordinal)){if((Get-RooIndustriesItemIdentity $suite) -cne $beforeIdentity){throw ($suite+' is not the shared helper folder this run recorded, so the check kept it and '+$pending+'.')};[IO.File]::Delete($pending)}}
                            if($planted -and (Get-RooIndustriesItemIdentity $suite)){
                                if(-not $plantedIdentity -or (Get-RooIndustriesItemIdentity $suite) -cne $plantedIdentity){$problems.Add($suite+' is not the folder this run planted, so the check kept it.')}
                                else{$left=@(Get-ChildItem -LiteralPath $suite -Force|ForEach-Object Name);if($left.Count){$problems.Add($suite+' holds '+($left -join ', ')+', which this run did not make, so the check kept it.')}else{[IO.Directory]::Delete($suite)}}
                            }
                        }catch{$problems.Add($_.Exception.Message)}
                    }else{$problems.Add('This run could not take the step back from the halt run, so the next start removes what the kill test left once the halt run ends. Until then the shared helper folder may be moved aside as '+$suite+'-wide-temp-check-<the id in '+(Join-Path $journal 'id')+'>, and '+$journal+' puts it back.')}
                }
            }
            foreach($saved in '','0000'){
                if(-not $stepOwned -or $problems.Count -gt $kept){break}
                $plantRun=[Guid]::NewGuid().ToString('N');$plantRecord=Join-Path $record $plantRun;$madeIdentity=$null
                $case=if($saved){'saved another folder''s identity'}else{'saved no identity'}
                try{
                    if(-not(Get-RooIndustriesItemIdentity $suite)){$madeIdentity=New-RooIndustriesOwnedFolder $suite $adminOnly}
                    $suiteBefore=Get-RooIndustriesItemIdentity $suite
                    Save-RooIndustriesFile $plantRecord ("`nplanted"+$(if($saved){"`n"+$saved}))
                    $recovery=Invoke-Recovery
                    $wrong=@($(if($recovery.exit -eq 0){'it exited 0'}),$(if(-not $recovery.text.Contains('recorded as planted')){'it did not refuse the record: '+$recovery.text}),$(if((Get-RooIndustriesItemIdentity $suite) -cne $suiteBefore){'it changed '+$suite}),$(if(-not(Test-Path -LiteralPath $plantRecord)){'it deleted the record of run '+$plantRun}))|Where-Object {$_}
                    if($wrong.Count){$problems.Add('A new process given -Recover did not refuse a planted record that '+$case+' for the shared helper folder: '+($wrong -join ', '))}
                    else{'PASS A new process given -Recover keeps the shared helper folder and the record when a run recorded it as planted but '+$case}
                }finally{
                    if(Test-Path -LiteralPath $plantRecord){[IO.File]::Delete($plantRecord)}
                    if($stepOwned -and $madeIdentity -and (Get-RooIndustriesItemIdentity $suite) -ceq $madeIdentity -and -not @(Get-ChildItem -LiteralPath $suite -Force).Count){[IO.Directory]::Delete($suite)}
                }
            }
        }else{'SKIP The kill test moves the real shared helper folder, so it runs only on a GitHub-hosted runner, a Depot runner or a booked test VM'}
        if($stepOwned){
            $leftRun=[Guid]::NewGuid().ToString('N');$leftOut=Join-Path $drive ('roo-industries-wide-temp-check-'+$leftRun)
            $leftIdentity=$null
            try{
                Save-RooIndustriesFile (Join-Path $record $leftRun) ''
                $leftIdentity=New-RooIndustriesOwnedFolder $leftOut $adminOnly
                $recovery=Invoke-Recovery
                $wrong=@($(if($recovery.exit -ne 0){'it exited '+$recovery.exit+': '+$recovery.text}),$(if(Test-Path -LiteralPath $leftOut){'it kept '+$leftOut}),$(if(Test-Path -LiteralPath (Join-Path $record $leftRun)){'it kept the record of run '+$leftRun}))|Where-Object {$_}
                if($wrong.Count){$problems.Add('A new process given -Recover did not remove what a run stopped before it saved its check folder''s identity left: '+($wrong -join ', '))}
                else{'PASS A new process given -Recover removes the empty check folder a run stopped before it saved that folder''s identity left, with the run''s record'}
            }finally{
                if($leftIdentity -and (Get-RooIndustriesItemIdentity $leftOut) -ceq $leftIdentity -and -not @(Get-ChildItem -LiteralPath $leftOut -Force).Count){[IO.Directory]::Delete($leftOut)}
                if(-not(Get-RooIndustriesItemIdentity $leftOut)){foreach($left in (Join-Path $record $leftRun),(Join-Path $record ($leftRun+'.next'))){if(Test-Path -LiteralPath $left){[IO.File]::Delete($left)}}}
            }
        }
    }
    if(-not $stepOwned){throw 'This run did not get the step back after the kill test, so it skipped the real check.'}
    Assert-Aside
    $null=[IO.Directory]::CreateDirectory($journal,$security)
    Assert-Journal
    $journaled=$true
    Save-RooIndustriesFile (Join-Path $journal 'out') $outIdentity
    Save-RooIndustriesFile (Join-Path $journal 'id') $id
    if(Test-Path -LiteralPath $suite){
        Assert-Aside
        Save-RooIndustriesFile (Join-Path $journal 'sddl') (Get-Acl -LiteralPath $suite).Sddl
        Save-RooIndustriesFile (Join-Path $journal 'aside') (Get-RooIndustriesItemIdentity $suite)
        Save-RooIndustriesFile (Join-Path $suite ('wide-temp-check-'+$id+'.aside')) $id
        try{[IO.Directory]::Move($suite,$aside)}catch{throw ('The shared helper folder '+$suite+' could not be moved aside to '+$aside+': '+$_.Exception.Message)}
    }
    & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $inner -Source $root -OutDir $out -DotNetPath $DotNetPath -Id $id -Journal $journal
    $exit=$LASTEXITCODE
    if($exit -ne 0){
        $build=Join-Path $out 'build.log'
        if(Test-Path -LiteralPath $build){[IO.File]::ReadAllText($build)}
        $problems.Add('The wide data folder temp check failed with exit '+$exit+(Get-Reasons))
    }
    if(-not $env:ROO_INDUSTRIES_WIDE_TEMP_HALT){
        $earlier=Join-Path $out 'earlier-journal';$direct=Join-Path $out 'direct'
        $null=New-Item -ItemType Directory -Path $earlier,$direct
        $earlierAccount='RooIndustries'+[Guid]::NewGuid().ToString('N').Substring(0,7)
        Save-RooIndustriesFile (Join-Path $earlier 'account') $earlierAccount
        $text=& $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $inner -Source $root -OutDir $direct -DotNetPath $DotNetPath -Id ([Guid]::NewGuid().ToString('N')) -Journal $earlier|Out-String
        $wrong=@($(if($LASTEXITCODE -eq 0){'it exited 0'}),$(if(-not $text.Contains($earlier+' holds an earlier run''s entries')){'it did not refuse the earlier journal'}),$(if(@(Get-ChildItem -LiteralPath $direct -Force).Count){'it wrote to '+$direct}),$(if(@(Get-ChildItem -LiteralPath $earlier -Force).Count -ne 1 -or [IO.File]::ReadAllText((Join-Path $earlier 'account')) -cne $earlierAccount){'it changed the earlier journal'}))|Where-Object {$_}
        if($wrong.Count){$problems.Add('A direct run given an earlier run''s journal did not refuse before its first change: '+($wrong -join ', ')+'. Its output: '+$text)}
        else{'PASS A direct run given an earlier run''s journal refuses before its first change, runs no cleanup and writes no result'}
    }
}
catch{$problems.Add($_.Exception.Message)}
finally{
    if($journaled -and -not $env:ROO_INDUSTRIES_WIDE_TEMP_HALT){try{Complete-Journal}catch{$problems.Add($_.Exception.Message)}}
    try{if($outIdentity -and (Get-RooIndustriesItemIdentity $out)){if((Get-RooIndustriesItemIdentity $out) -ceq $outIdentity){[IO.Directory]::Delete($out,$true)}else{$problems.Add($out+' is not the folder this run made, so the check kept it. Delete it if nothing else made it.')}}}catch{$problems.Add('The check folder '+$out+' was not removed: '+$_.Exception.Message)}
    if($recorded -and $stepOwned -and -not(Test-Path -LiteralPath $journal) -and -not(Test-Path -LiteralPath $out) -and -not($planted -and (Get-RooIndustriesItemIdentity $suite)) -and -not($marker -and ((Test-Path -LiteralPath $marker) -or (Test-Path -LiteralPath ($marker+'.next'))))){try{[IO.File]::Delete((Join-Path $record $id));if(-not @(Get-ChildItem -LiteralPath $record -Force).Count){[IO.Directory]::Delete($record)}}catch{$problems.Add('The run record in '+$record+' was not removed: '+$_.Exception.Message)}}
    if($stepOwned){$step.ReleaseMutex()}
    if($owned){$lock.ReleaseMutex()}
    if($problems.Count){throw ($problems -join ' ')}
}
