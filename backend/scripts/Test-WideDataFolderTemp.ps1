param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference='Stop'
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
$security=[Security.AccessControl.DirectorySecurity]::new()
$security.SetSecurityDescriptorSddlForm('O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)')
$shell=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
$inner=Join-Path $root 'tools\validation\Release\Test-WideDataFolderTemp.ps1'
$journaled=$false
$owned=$false
$recorded=$false
$problems=[Collections.Generic.List[string]]::new()
function Get-Reasons{
    $result=Join-Path $out 'result.json'
    if(-not(Test-Path -LiteralPath $result)){return ''}
    try{
        $rows=Get-Content -LiteralPath $result -Raw|ConvertFrom-Json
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
function Complete-Journal{
    if(-not(Test-Path -LiteralPath $journal)){return}
    Assert-Journal
    $runFile=Join-Path $journal 'id'
    if(Test-Path -LiteralPath $runFile){
        $run=[IO.File]::ReadAllText($runFile)
        if($run -cnotmatch '^[0-9a-f]{32}$'){throw ($runFile+' does not hold a run id, so the check changed nothing. Delete '+$journal+', then try again.')}
        [IO.File]::Delete((Join-Path $out 'result.json'))
        & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $inner -Source $root -OutDir $out -DotNetPath $DotNetPath -Id $run -Journal $journal -Recover
        if($LASTEXITCODE -ne 0){throw ('The check did not remove what run '+$run+' left behind'+(Get-Reasons)+', so it kept '+$journal+'.')}
        $runOut=Join-Path $drive ('roo-industries-wide-temp-check-'+$run)
        if($run -ne $id -and (Test-Path -LiteralPath $runOut)){Remove-Item -LiteralPath $runOut -Recurse -Force}
        $sddlFile=Join-Path $journal 'sddl'
        $runAside=$suite+'-wide-temp-check-'+$run
        if(Test-Path -LiteralPath $runAside){
            if(Test-Path -LiteralPath $suite){throw ('Something recreated '+$suite+' while the original shared helper folder was at '+$runAside+', so both were kept. Move one of them away, then delete '+$journal+'.')}
            try{[IO.Directory]::Move($runAside,$suite)}catch{throw ('The shared helper folder was not put back from '+$runAside+' to '+$suite+': '+$_.Exception.Message)}
        }
        if((Test-Path -LiteralPath $sddlFile) -and (Test-Path -LiteralPath $suite)){
            $sddl=[IO.File]::ReadAllText($sddlFile)
            if((Get-Acl -LiteralPath $suite).Sddl -cne $sddl){
                try{$acl=Get-Acl -LiteralPath $suite;$acl.SetSecurityDescriptorSddlForm($sddl);Set-Acl -LiteralPath $suite -AclObject $acl}catch{throw ('The permissions of '+$suite+' were not put back to '+$sddl+': '+$_.Exception.Message+' The check kept '+$journal+'.')}
                if((Get-Acl -LiteralPath $suite).Sddl -cne $sddl){throw ('The permissions of '+$suite+' still differ from '+$sddl+', so the check kept '+$journal+'.')}
            }
        }
    }
    Remove-Item -LiteralPath $journal -Recurse -Force
}
function Complete-Runs{
    foreach($file in @(Get-ChildItem -LiteralPath $record -File -Force|Where-Object Name -cne $id)){
        if($file.Name -cnotmatch '^[0-9a-f]{32}$'){throw ($file.FullName+' is not a run record, so the check changed nothing. Delete it, then try again.')}
        $runOut=Join-Path $drive ('roo-industries-wide-temp-check-'+$file.Name)
        if(Test-Path -LiteralPath $runOut){Remove-Item -LiteralPath $runOut -Recurse -Force}
        $runMarker=Join-Path $suite ('wide-temp-check-'+$file.Name+'.marker')
        $marked=Test-Path -LiteralPath $runMarker
        if($marked){Remove-Item -LiteralPath $runMarker -Force}
        if($marked -and [IO.File]::ReadAllText($file.FullName) -ceq 'planted' -and (Test-Path -LiteralPath $suite) -and -not @(Get-ChildItem -LiteralPath $suite -Force).Count){[IO.Directory]::Delete($suite)}
        $file.Delete()
    }
}
try{
    if(-not $env:ROO_INDUSTRIES_WIDE_TEMP_HALT){
        $lock=[Threading.Mutex]::new($false,'Global\RooIndustriesWideDataFolderTempCheck')
        try{$owned=$lock.WaitOne(0)}catch [Threading.AbandonedMutexException]{$owned=$true}
        if(-not $owned){throw 'Another wide data folder temp check is running, so this one changed nothing.'}
        $null=[IO.Directory]::CreateDirectory($record,$security)
        Assert-Journal $record
        [IO.File]::WriteAllText((Join-Path $record $id),'')
        $recorded=$true
    }
    $null=[IO.Directory]::CreateDirectory($out,$security)
    Complete-Journal
    if($owned){Complete-Runs}
    if(-not $env:ROO_INDUSTRIES_WIDE_TEMP_HALT){
        if($(try{Assert-RooIndustriesDisposableMachine;$true}catch{$false})){
            $planted=-not(Test-Path -LiteralPath $suite)
            $survived=$false
            if($planted){[IO.File]::WriteAllText((Join-Path $record $id),'planted');$null=[IO.Directory]::CreateDirectory($suite,$security)}
            try{
                $marker=Join-Path $suite ('wide-temp-check-'+$id+'.marker')
                [IO.File]::WriteAllText($marker,$id)
                $halt=Join-Path $out 'halt'
                $start=[Diagnostics.ProcessStartInfo]::new($shell,('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "'+$PSCommandPath+'" -DotNetPath "'+$DotNetPath+'"'))
                $start.UseShellExecute=$false;$start.CreateNoWindow=$true;$start.RedirectStandardOutput=$true;$start.RedirectStandardError=$true
                $start.EnvironmentVariables['ROO_INDUSTRIES_WIDE_TEMP_HALT']=$halt
                foreach($name in 'ROO_INDUSTRIES_DEADLINE_RECORDS','ROO_INDUSTRIES_DEADLINE_SIGNAL'){$start.EnvironmentVariables.Remove($name)}
                $child=[Diagnostics.Process]::Start($start)
                try{
                    $text=$child.StandardOutput.ReadToEndAsync();$errors=$child.StandardError.ReadToEndAsync()
                    $until=[DateTime]::UtcNow.AddSeconds(300)
                    while(-not(Test-Path -LiteralPath $halt) -and -not $child.HasExited -and [DateTime]::UtcNow -lt $until){Start-Sleep -Milliseconds 200}
                    $null=cmd /c ("taskkill /PID "+$child.Id+" /T /F >nul 2>&1")
                    if(-not $child.WaitForExit(30000)){$survived=$true;throw 'The run the kill test stops was still running 30 seconds after taskkill.'}
                }finally{$child.Dispose()}
                if(-not(Test-Path -LiteralPath $halt)){throw ('The run the kill test stops did not reach the end of the check: '+$(if($text.Wait(10000)){$text.Result})+$(if($errors.Wait(10000)){$errors.Result}))}
                $killed=[IO.File]::ReadAllText($halt)
                if($killed -cnotmatch '^[0-9a-f]{32}$'){throw ('The run the kill test stops wrote no run id: '+$killed)}
                $user=@(Get-LocalUser|Where-Object Name -eq ('RooIndustries'+$killed.Substring(0,7)))[0]
                $profiles=if($user){"SID='"+$user.SID.Value+"'"}
                $wrong=@(@($(if(-not(Test-Path -LiteralPath (Join-Path $journal 'claimed'))){'no claimed shared folder in the journal'}),$(if((Test-Path -LiteralPath (Join-Path $journal 'account')) -and -not $user){'no standard account for the account the journal names'}),$(if(-not(Test-Path -LiteralPath ($suite+'-wide-temp-check-'+$killed))){'no moved-aside shared helper folder'}))|Where-Object {$_})
                Complete-Journal
                $wrong+=@(@($(if(-not(Test-Path -LiteralPath $marker)){'the shared helper folder was not put back'}),$(if(Test-Path -LiteralPath $journal){'the journal'}),$(if($planted -and (Test-Path -LiteralPath (Join-Path $suite 'temp'))){'the claimed shared temp folder'}),$(if(Test-Path -LiteralPath ($suite+'-wide-temp-check-'+$killed)){'the moved-aside copy'}),$(if(Test-Path -LiteralPath (Join-Path $drive ('roo-industries-wide-temp-check-'+$killed))){'the killed run''s check folder'}),$(if(Test-Path -LiteralPath ('HKLM:\Software\RooIndustriesWideTempFixture-'+$killed)){'the registry key'}),$(if(Get-ScheduledTask -TaskName ('RooIndustriesWideTempFixture-'+$killed) -ErrorAction SilentlyContinue){'the scheduled task'}),$(if(Test-Path -LiteralPath (Join-Path $drive ('roo-industries-wide-temp-task-'+$killed))){'the task folder'}),$(if(Test-Path -LiteralPath (Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-wide-temp-'+$killed))){'the data folder'}),$(if($user -and @(Get-LocalUser|Where-Object {$_.SID -eq $user.SID}).Count){'the standard account '+$user.Name}),$(if($user -and @(Get-CimInstance Win32_UserProfile -Filter $profiles).Count){'the profile of '+$user.SID.Value}))|Where-Object {$_})
                if($wrong.Count){throw ('The kill test failed: '+($wrong -join ', '))}
                'PASS The next start puts back a run killed after it moved the shared helper folder aside, claimed the shared temp folder'+$(if($user){' and created the standard account '+$user.Name})
            }finally{
                if(-not $survived){
                    try{Complete-Journal}catch{$problems.Add($_.Exception.Message)}
                    try{
                        if(Test-Path -LiteralPath $marker){Remove-Item -LiteralPath $marker -Force}
                        if($planted -and (Test-Path -LiteralPath $suite)){[IO.Directory]::Delete($suite)}
                    }catch{$problems.Add($_.Exception.Message)}
                }
            }
        }else{'SKIP The kill test moves the real shared helper folder, so it runs only on a GitHub-hosted runner, a Depot runner or a booked test VM'}
    }
    if(Test-Path -LiteralPath $suite){
        try{Assert-RooIndustriesDisposableMachine}catch{throw ('The shared helper folder '+$suite+' already exists. The check moves it aside only on a GitHub-hosted runner, a Depot runner or a booked test VM, so it changed nothing here.')}
        if(Test-Path -LiteralPath $aside){throw ('The shared helper folder '+$suite+' was not moved aside, because '+$aside+' already exists.')}
    }
    $null=[IO.Directory]::CreateDirectory($journal,$security)
    Assert-Journal
    $journaled=$true
    [IO.File]::WriteAllText((Join-Path $journal 'id'),$id)
    if(Test-Path -LiteralPath $suite){
        [IO.File]::WriteAllText((Join-Path $journal 'sddl'),(Get-Acl -LiteralPath $suite).Sddl)
        try{[IO.Directory]::Move($suite,$aside)}catch{throw ('The shared helper folder '+$suite+' could not be moved aside to '+$aside+': '+$_.Exception.Message)}
    }
    & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $inner -Source $root -OutDir $out -DotNetPath $DotNetPath -Id $id -Journal $journal
    $exit=$LASTEXITCODE
    if($exit -ne 0){
        $build=Join-Path $out 'build.log'
        if(Test-Path -LiteralPath $build){Get-Content -LiteralPath $build}
        $problems.Add('The wide data folder temp check failed with exit '+$exit+(Get-Reasons))
    }
}
catch{$problems.Add($_.Exception.Message)}
finally{
    if($journaled){try{Complete-Journal}catch{$problems.Add($_.Exception.Message)}}
    try{if(Test-Path -LiteralPath $out){Remove-Item -LiteralPath $out -Recurse -Force}}catch{$problems.Add('The check folder '+$out+' was not removed: '+$_.Exception.Message)}
    if($recorded -and -not $survived -and -not(Test-Path -LiteralPath $journal) -and -not(Test-Path -LiteralPath $out)){try{[IO.File]::Delete((Join-Path $record $id));if(-not @(Get-ChildItem -LiteralPath $record -Force).Count){[IO.Directory]::Delete($record)}}catch{$problems.Add('The run record in '+$record+' was not removed: '+$_.Exception.Message)}}
    if($owned){$lock.ReleaseMutex()}
    if($problems.Count){throw ($problems -join ' ')}
}
