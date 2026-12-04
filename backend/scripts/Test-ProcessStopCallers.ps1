$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
$failed=[Collections.Generic.List[string]]::new()
function Check([bool]$Passed,[string]$Message){if(-not $Passed){throw $Message};Write-Output ('PASS '+$Message)}
function Expect([bool]$Passed,[string]$Message){
    if($Passed){Write-Output ('PASS '+$Message);return}
    Write-Output ('FAIL '+$Message)
    $failed.Add($Message)
}
if(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){Write-Output 'SKIP Process stop checks need administrator rights';return}
$base=Join-Path (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Temp') ('roo-industries-process-stop-'+[Guid]::NewGuid().ToString('N'))
$validation=(Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..\tools\validation\ProcessOutput')).Path
$fixture=Join-Path $validation 'RooIndustriesProcessFixture.cs'
$stopSource=Join-Path (Split-Path $PSScriptRoot -Parent) 'native\ProcessOutput\RooIndustriesProcessStop.cs'
$stopHooks=Join-Path $validation 'RooIndustriesProcessStopHooks.cs'
if(-not (Test-Path -LiteralPath $stopSource)){$stopSource=''}
if(-not ('RooIndustriesProcessFixture' -as [type])){Add-Type -Path $fixture}
if($stopSource){Add-Type -Path $stopSource,$stopHooks}
$helpers=[IO.File]::ReadAllText((Join-Path $validation 'ProcessStopTest.Common.ps1'))
. ([scriptblock]::Create($helpers))
$job=[RooIndustriesProcessFixture]::Job()
$held=[Collections.Generic.List[Diagnostics.Process]]::new()
function Start-Held([string]$File,[string[]]$Arguments,[string]$Style='Hidden'){
    $started=Start-Process -FilePath $File -ArgumentList $Arguments -WindowStyle $Style -PassThru
    [RooIndustriesProcessFixture]::Assign($job,$started.get_Handle())
    $held.Add($started)
    Wait-Loaded $started
    $started
}
function Start-Windowed([string]$File){
    $started=Start-Held $File @('window') 'Minimized'
    $deadline=[DateTime]::UtcNow.AddSeconds(30)
    while($started.MainWindowHandle -eq 0){
        if([DateTime]::UtcNow -gt $deadline){throw 'A fixture window did not open'}
        Start-Sleep -Milliseconds 25
        $started.Refresh()
    }
    $started
}
function Link([string]$Target,[string]$Path){
    [void][IO.Directory]::CreateDirectory((Split-Path $Path))
    & fsutil.exe hardlink create $Path $Target|Out-Null
    if(-not (Test-Path -LiteralPath $Path)){throw 'A hard link fixture could not be made'}
    $Path
}
function Release($Process){[void]$held.Remove($Process);$Process.Dispose()}
function Identity($Process){
    [pscustomobject]@{
        processId=$Process.Id
        creationTimeFileTimeUtc=$Process.get_StartTime().ToUniversalTime().ToFileTimeUtc().ToString()
        executablePath=$Process.get_MainModule().get_FileName()
    }
}
function Deny($Process,[int]$Rights){[RooIndustriesProcessFixture]::Allow($Process.get_Handle(),$Rights)}
function Read-Function([string]$Script,[string[]]$Names){
    $tree=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot $Script),[ref]$null,[ref]$null)
    $found=$tree.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in $Names},$true)
    [scriptblock]::Create((@($found|ForEach-Object {$_.Extent.Text}) -join "`n"))
}
function Win32([object]$Thrown,[int]$Code){$Thrown -is [ComponentModel.Win32Exception] -and $Thrown.NativeErrorCode -eq $Code}
$debug=$null
try{
    [IO.Directory]::CreateDirectory($base)|Out-Null
    $standIn=Join-Path $base 'stand-in.exe'
    Add-Type -OutputType ConsoleApplication -OutputAssembly $standIn -TypeDefinition 'public static class StandIn { public static void Main() { System.Threading.Thread.Sleep(600000); } }'
    $hostExe=Join-Path $base 'Optimizer.Host.exe';Copy-Item -LiteralPath $standIn -Destination $hostExe
    $helper=Join-Path $base 'stand-in-helper.exe';Copy-Item -LiteralPath $standIn -Destination $helper
    $raced=[Collections.Generic.List[string]]::new()
    for($round=0;$round -lt 40;$round++){
        $actor=Start-Held $standIn @('wait')
        $handle=$null;$code=0
        $opened=[RooIndustries.Optimization.ProcessOutput.ProcessStop]::Open($actor.Id,$actor.get_StartTime().ToUniversalTime().ToFileTimeUtc(),1,$standIn,[ref]$handle,[ref]$code)
        if([string]$opened -ne 'Running'){$raced.Add(''+$round+': opened '+$opened+' '+$code);continue}
        try {
            $actor.Kill()
            $result=[RooIndustries.Optimization.ProcessOutput.ProcessStop]::Terminate($actor.Id,$handle,10000,[ref]$code)
            if([string]$result -notin 'Stopped','Gone' -or -not $actor.WaitForExit(10000)){$raced.Add(''+$round+': '+$result+' '+$code)}
        } finally {$handle.Dispose()}
    }
    Expect ($raced.Count -eq 0) ('A process another program is already ending counts as stopped by the shared stop in every one of 40 rounds: '+($raced -join ', '))
    . (Read-Function 'Invoke-GovernorSetup.ps1' 'Stop-GovernorIdentity','Stop-Leftovers','Get-Workers','Get-GovernorArguments')
    function Write-Log([string]$Text){}
    function Invoke-Schtasks{}
    $governorExe=$hostExe
    function Stop-Governed([int]$Id,$Created,[string]$Image){
        $parameters=(Get-Command Stop-GovernorIdentity).Parameters
        $alive={try{-not [Diagnostics.Process]::GetProcessById($Id).HasExited}catch{$false}}
        if($parameters.ContainsKey('Targets')){
            $attempt=@(Stop-GovernorIdentity @([pscustomobject]@{processId=$Id;created=$Created;precision=1;image=$Image}) 10000)[0]
            if($attempt.result -eq 'Stopped' -or $attempt.result -eq 'Gone'){return $attempt.result}
            if(& $alive){if($attempt.failure){throw $attempt.failure};throw 'still running'}
            return 'Gone'
        }
        if($parameters.ContainsKey('Alive')){return Stop-GovernorIdentity $Id $Created 1 $Image $alive 'still running'}
        if($parameters.ContainsKey('Image')){
            $attempt=Stop-GovernorIdentity $Id $Created 1 $Image
            if($attempt -is [string]){return $attempt}
            if($attempt.result -eq 'Stopped' -or $attempt.result -eq 'Gone'){return $attempt.result}
            if(& $alive){if($attempt.failure){throw $attempt.failure};throw 'still running'}
            return 'Gone'
        }
        $script:hostExe=$Image
        try{Stop-GovernorIdentity $Id $Created}finally{$script:hostExe=$governorExe}
    }
    $long=Join-Path $base 'image spelling folder with a long name'
    [IO.Directory]::CreateDirectory($long)|Out-Null
    $spelled=Join-Path $long 'spelling-probe.exe';Copy-Item -LiteralPath $standIn -Destination $spelled
    $files=New-Object -ComObject Scripting.FileSystemObject
    if($files.GetFolder($long).ShortPath -ieq $long){& fsutil.exe file setshortname $long RIPSPELL|Out-Null}
    $short=Join-Path $files.GetFolder($long).ShortPath 'spelling-probe.exe'
    $drive=@([char[]]'RSTUVWXYZ'|Where-Object {-not (Test-Path -LiteralPath ($_+':\'))})[0]
    & subst.exe ($drive+':') $long|Out-Null
    try{
        Check ($short -ine $spelled -and (Test-Path -LiteralPath ($drive+':\spelling-probe.exe'))) 'The probe image has a short-name path and a substituted-drive path'
        foreach($case in @(@('short name',$short,$spelled),@('substituted drive',($drive+':\spelling-probe.exe'),$spelled),@('long name, short expected',$spelled,$short))){
            $probe=Start-Held $case[1] @('wait')
            $created=$probe.get_StartTime().ToUniversalTime().ToFileTimeUtc()
            $thrown=$null;$result=$null
            try{$result=Stop-Governed $probe.Id $created $case[2]}catch{$thrown=$_.Exception}
            Expect ($null -eq $thrown -and $probe.WaitForExit(5000)) ('A process started through a '+$case[0]+' path matches its expected image ('+$thrown.Message+')')
        }
        $copyExe=Join-Path $long 'saved-settings-copy.exe'
        $savedCopy='public static class SavedCopy { public static void Main(string[] args) { if (args[0] == "window") '+
            'System.Windows.Forms.Application.Run(new System.Windows.Forms.Form()); '+
            'else System.Threading.Thread.Sleep(600000); } }'
        $compile=@{OutputType='WindowsApplication';OutputAssembly=$copyExe;ReferencedAssemblies='System.Windows.Forms'}
        Add-Type @compile -TypeDefinition $savedCopy
        $elsewhere=Join-Path $base 'elsewhere\saved-settings-copy.exe'
        [void][IO.Directory]::CreateDirectory((Split-Path $elsewhere))
        Copy-Item -LiteralPath $copyExe -Destination $elsewhere
        $visibleExe=Join-Path $base 'visible-stand-in.exe'
        Copy-Item -LiteralPath $copyExe -Destination $visibleExe
        $issPath=Join-Path $PSScriptRoot '..\..\tools\release\RooIndustries.OptimizationSuite.iss'
        $installer=[IO.File]::ReadAllText($issPath)
        $command=[regex]::Match($installer,'(?s)function CloseSavedSettingsCopy.*?-Command "(.*?)"'',').Groups[1].Value
        $command=[regex]::Replace($command,"'\s*\+\s*\r?\n\s*'",'')
        $command=$command.Replace("' + ChangeFileExt('{#AppExe}', '') + '",'saved-settings-copy')
        $command=$command.Replace("' + AppPath + '",$copyExe.Replace("'","''"))
        $command=$command.Replace("' + StopSource + '",'SAVED-STOP').Replace("''","'")
        $savedScript=Join-Path $base 'saved-copy.ps1'
        $savedParameters='param([string]$Order,[int]$Target,[int]$Other,[string]$StopSource,[string]$StopHooks,'+
            '[string]$Fixture)'
        $savedBody=@'
if($Order -notin 'closed','helper cannot load'){Add-Type -Path $StopSource,$StopHooks}
if($Order -eq 'stop refused'){Add-Type -Path $Fixture}
Set-StopHooks 0 $(if($Order -like '*after the check'){$Target}else{0}) 0
function Get-Process{
    $listed=@(Microsoft.PowerShell.Management\Get-Process @args)
    if($Order -eq 'stop refused'){[void][RooIndustriesProcessFixture]::SetDebug($false)}
    if($Order -eq 'ends before the check'){End-Target $Target}
    foreach($found in $listed){
        if($found.Id -ne $Target){$found;continue}
        $found=[psobject]$found
        if($Order -like '*while setup reads its window'){
            $read={End-Target $this.Id;[IntPtr]::Zero}
            Add-Member -InputObject $found -MemberType ScriptProperty -Name MainWindowHandle -Force -Value $read
        }
        if($Order -like '*ends after the check'){$found=Add-EndAtKill $found}
        if($Order -eq 'replaced after the check'){
            $kill={End-Target $this.Id;End-Target $Other}
            Add-Member -InputObject $found -MemberType ScriptMethod -Name Kill -Force -Value $kill
        }
        $found
    }
}
'@
        $shellExe=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
        $closing='closed','short name','substituted drive','short name, ends after the check','ends after the check',
            'replaced after the check'
        $orders=$closing+@('visible','outside','ends before the check','windowless, ends while setup reads its window',
            'windowed, ends while setup reads its window','helper cannot load','stop refused')
        $windowed='visible','windowed, ends while setup reads its window'
        foreach($order in $orders){
            $image=switch -Wildcard ($order){
                'outside' {$elsewhere}
                'short name*' {Join-Path $files.GetFolder($long).ShortPath 'saved-settings-copy.exe'}
                'substituted drive' {$drive+':\saved-settings-copy.exe'}
                default {$copyExe}
            }
            $copy=if($order -in $windowed){Start-Windowed $image}else{Start-Held $image @('wait')}
            $other=if($order -eq 'replaced after the check'){Start-Windowed $visibleExe}
            if($order -eq 'stop refused'){Deny $copy 0x101000}
            $stopFile=if($order -eq 'helper cannot load'){Join-Path $base 'missing-stop.cs'}else{$stopSource}
            $payload=$command.Replace('SAVED-STOP',$stopFile)
            Set-Content -LiteralPath $savedScript -Encoding ASCII -Value ($savedParameters,$helpers,$savedBody,$payload)
            $otherId=if($other){$other.Id}else{0}
            $savedArgs=@($order,$copy.Id,$otherId,$stopSource,$stopHooks,$fixture)
            & $shellExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $savedScript @savedArgs|Out-Null
            $code=$LASTEXITCODE
            $wanted=$order -in $closing
            $kept=switch($order){
                {$_ -in 'visible','outside','helper cannot load','stop refused'} {$copy}
                'replaced after the check' {$other}
            }
            $ended=-not ($wanted -or $order -like '*ends*') -or $copy.WaitForExit(5000)
            $label='Setup relaunches the saved-settings copy only when it closed that copy ('+$order+': exit '+$code+')'
            Expect (($code -eq 4097) -eq $wanted -and $ended -and (-not $kept -or -not $kept.HasExited)) $label
            foreach($started in @($copy,$other)){
                if($started -and -not $started.HasExited){$started.Kill();[void]$started.WaitForExit(5000)}
            }
        }
    }
    finally{& subst.exe ($drive+':') /d|Out-Null;$drive=$null}
    $identityProbe=Join-Path $base 'identity-probe.exe';Copy-Item -LiteralPath $standIn -Destination $identityProbe
    $probeLink=Link $identityProbe (Join-Path $base 'linked\identity-probe.exe')
    foreach($case in @(@('a different file',$spelled,0),@('a file that cannot be opened',(Join-Path $base 'missing-image.exe'),2),@('its own file whose identity read fails with Windows error 13',$probeLink,13))){
        $probe=Start-Held $identityProbe @('wait')
        $created=$probe.get_StartTime().ToUniversalTime().ToFileTimeUtc()
        $thrown=$null;$result=$null
        try{
            if($case[2] -eq 13){Set-IdentityFailure 13}
            $result=Stop-Governed $probe.Id $created $case[1]
        }
        catch{$thrown=$_.Exception}
        finally{Set-IdentityFailure 0}
        $reported=if($case[2]){Win32 $thrown $case[2]}else{$null -ne $thrown -and $thrown -isnot [ComponentModel.Win32Exception]}
        Expect ($reported -and -not $probe.WaitForExit(1000)) ('A live process checked against '+$case[0]+' keeps running and is reported as '+$(if($case[2]){'Windows error '+$case[2]}else{'a different process'})+' ('+$result+$thrown.Message+')')
    }


    $workerKill=(Read-Function 'Invoke-ProcessPolicyWorker.ps1' 'Stop-Worker').Ast.Find({param($n)$n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '& $same $status'},$true)
    $workerKill=[scriptblock]::Create($workerKill.Extent.Text)
    $same={param($Live) $Live.hostRunning -eq $true}
    function Invoke-Core([string]$CoreAction){$script:statusCalls++;if($script:statusFails){throw 'The governor helper returned a failed response.'};if($script:statusLies){return @{hostRunning=$false}};@{hostRunning=$script:stillListed -or -not ($script:workerGone -or $script:worker.HasExited)}}
    $ping=Join-Path ([Environment]::SystemDirectory) 'PING.EXE'
    $ping32=Join-Path $env:SystemRoot 'SysWOW64\PING.EXE'
    $treeSource=Join-Path (Split-Path $PSScriptRoot -Parent) 'native\ProcessOutput\RooIndustriesProcessTree.cs'
    if(-not ('RooIndustries.Optimization.ProcessOutput.Launch' -as [type])){Add-Type -Path $treeSource}
    foreach($order in 'gone','at open','at kill','not confirmed','not confirmed, still listed','not confirmed, status fails','different process','refused','32-bit','still starting','unverified'){
        $script:workerGone=$false;$launch=$null;$stranger=$null;$script:stillListed=$order -eq 'not confirmed, still listed';$script:statusFails=$order -eq 'not confirmed, status fails';$script:statusLies=$order -eq 'unverified';$script:statusCalls=0
        if($order -eq 'still starting'){
            $launch=[RooIndustries.Optimization.ProcessOutput.Launch]::Suspended($ping,'-n 300 127.0.0.1',$null)
            $script:worker=$launch
            $target=[pscustomobject]@{processId=$launch.Id;creationTimeFileTimeUtc=$launch.CreationTimeFileTimeUtc;executablePath=$ping}
        } else {
            $script:worker=Start-Held $(if($order -eq '32-bit'){$ping32}else{$helper}) @($(if($order -eq '32-bit'){'-n 300 127.0.0.1'}else{'wait'}))
            $target=Identity $script:worker
        }
        $found=Microsoft.PowerShell.Management\Get-Process -Id $target.processId
        switch($order){
            'gone' {End-Target $target.processId;Release $script:worker;$script:workerGone=$true;Wait-Gone $target.processId}
            'at open' {Set-StopHooks $target.processId 0 0}
            'at kill' {$found=Add-EndAtKill $found;Set-StopHooks 0 $target.processId 0}
            {$_ -like 'not confirmed*'} {$found=Add-NeverExits $found;Set-StopHooks 0 0 $target.processId}
            'different process' {
                $stranger=Start-Held $helper @('wait')
                $found=Microsoft.PowerShell.Management\Get-Process -Id $stranger.Id
                $target.processId=$stranger.Id
                End-Target $script:worker.Id
            }
            'refused' {Deny $script:worker 0;$debug=[RooIndustriesProcessFixture]::SetDebug($false)}
            'unverified' {$target.creationTimeFileTimeUtc=''}
        }
        function Get-Process([int]$Id,$ErrorAction){if($order -eq 'gone'){return Microsoft.PowerShell.Management\Get-Process -Id $Id -ErrorAction SilentlyContinue};if($order -eq 'at open'){End-Target $Id};$found}
        $status=@{hostRunning=$true};$thrown=$null
        try{& $workerKill}catch{$thrown=$_.Exception}
        finally{
            Remove-Item -LiteralPath Function:\Get-Process
            Set-StopHooks 0 0 0
            if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug);$debug=$null}
        }
        $script:stillListed=$false;$script:statusFails=$false;$script:statusLies=$false
        $label='The policy worker force stop ('+$order+'): '+$thrown.Message
        switch($order){
            'unverified' {Expect ($thrown.Message -eq 'The governor did not stop. Its recovery state was preserved.' -and $script:statusCalls -eq 0 -and -not $script:worker.HasExited) ('The policy worker keeps a governor it cannot verify and never asks the status call instead ('+$script:statusCalls+' status calls): '+$thrown.Message)}
            {$_ -like 'not confirmed*'} {Expect (Win32 $thrown 1460) $label}
            'refused' {Expect ((Win32 $thrown 5) -and -not $script:worker.HasExited) $label}
            'different process' {Expect ($null -eq $thrown -and -not $stranger.HasExited) $label}
            default {Expect ($null -eq $thrown -and ($script:workerGone -or $script:worker.HasExited)) $label}
        }
        if($launch){$launch.Dispose()}
    }

    $otherHost=Join-Path $base 'other-host\Optimizer.Host.exe';[void][IO.Directory]::CreateDirectory((Split-Path $otherHost));Copy-Item -LiteralPath $standIn -Destination $otherHost
    $linkedHost=Link $hostExe (Join-Path $base 'linked-host\Optimizer.Host.exe')
    foreach($order in 'at kill','not confirmed','different start','refused','different image','identity fails'){
        $governor=Start-Held $(switch($order){'different image'{$otherHost};'identity fails'{$linkedHost};default{$hostExe}}) @('wait')
        $created=(Identity $governor).creationTimeFileTimeUtc
        $found=Microsoft.PowerShell.Management\Get-Process -Id $governor.Id
        switch($order){
            'at kill' {$found=Add-EndAtKill $found;Set-StopHooks 0 $governor.Id 0}
            'not confirmed' {$found=Add-NeverExits $found;Set-StopHooks 0 0 $governor.Id}
            'different start' {$created=([long]$created+1).ToString()}
            'refused' {Deny $governor 0;$debug=[RooIndustriesProcessFixture]::SetDebug($false)}
        }
        function Get-Process([int]$Id,$ErrorAction){$found}
        $thrown=$null
        try{
            if($order -eq 'identity fails'){Set-IdentityFailure 13}
            [void](Stop-Governed $governor.Id $created $hostExe)
        }
        catch{$thrown=$_.Exception}
        finally{
            Set-IdentityFailure 0
            Remove-Item -LiteralPath Function:\Get-Process
            Set-StopHooks 0 0 0
            if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug);$debug=$null}
        }
        $label='Setup ends a governor that did not stop ('+$order+'): '+$thrown.Message
        switch($order){
            'refused' {Expect ((Win32 $thrown 5) -and -not $governor.HasExited) $label}
            'different start' {Expect ($null -eq $thrown -and -not $governor.HasExited) $label}
            'different image' {Expect ($null -ne $thrown -and $thrown -isnot [ComponentModel.Win32Exception] -and -not $governor.HasExited) $label}
            'identity fails' {Expect ((Win32 $thrown 13) -and -not $governor.HasExited) $label}
            default {Expect ($null -eq $thrown -and $governor.HasExited) $label}
        }
    }
    $forceStop=(Read-Function 'Invoke-GovernorSetup.ps1' 'Stop-Governor').Ast.Find({param($n)$n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -in '$alive -eq ''Running''','Test-Alive $state.host $Task.userSid'},$true)
    $forceStop=[scriptblock]::Create($forceStop.Extent.Text);$alive='Running'
    $olderHost=Join-Path $base 'older-host\dotnet.exe';[void][IO.Directory]::CreateDirectory((Split-Path $olderHost));Copy-Item -LiteralPath $standIn -Destination $olderHost
    function Test-Alive($Identity,[string]$OwnerSid){$script:aliveReads++;if($script:aliveAnswers){return $script:aliveAnswers[[Math]::Min($script:aliveReads,$script:aliveAnswers.Count)-1]};-not $script:otherGovernor.HasExited}
    foreach($order in 'older image','stale receipt','refused, then gone','refused, still alive'){
        $script:otherGovernor=Start-Held $olderHost @('wait')
        $receipt=Identity $script:otherGovernor
        if($order -eq 'stale receipt'){$receipt.creationTimeFileTimeUtc=([long]$receipt.creationTimeFileTimeUtc+1).ToString()}
        $script:aliveReads=0;$script:aliveAnswers=if($order -eq 'refused, then gone'){@($true,$false)}else{$null}
        if($order -like 'refused*'){Deny $script:otherGovernor 0x101000;$debug=[RooIndustriesProcessFixture]::SetDebug($false)}
        $state=[pscustomobject]@{host=$receipt};$Task=[pscustomobject]@{userSid='S-1-5-21-1-1-1-1001'}
        $thrown=$null
        try{& $forceStop}catch{$thrown=$_.Exception}
        finally{if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug);$debug=$null}}
        $label='Setup force-stops the governor of another Windows user by its recorded image ('+$order+'): '+$thrown.Message
        switch($order){
            'older image' {Expect ($null -eq $thrown -and $script:otherGovernor.WaitForExit(5000)) $label}
            'stale receipt' {Expect ($null -eq $thrown -and -not $script:otherGovernor.HasExited) $label}
            'refused, then gone' {Expect ((Win32 $thrown 5) -and -not $script:otherGovernor.HasExited -and $script:aliveReads -le 1) $label}
            'refused, still alive' {Expect ((Win32 $thrown 5) -and -not $script:otherGovernor.HasExited) $label}
        }
    }
    Remove-Item -LiteralPath Function:\Test-Alive
    . (Read-Function 'Invoke-GovernorSetup.ps1' 'Stop-Governor','Test-Alive')
    $me='S-1-5-18';$otherRoot=Join-Path $base 'other-rules';[void][IO.Directory]::CreateDirectory($otherRoot);Set-Content -LiteralPath (Join-Path $otherRoot 'host.json') -Value '{}'
    $otherTask=[pscustomobject]@{userSid='S-1-5-21-1-1-1-1001';policyRoot=$otherRoot;taskName='Rules';taskPath='\'}
    function Invoke-Host{[pscustomobject]@{secured=$true}}
    function Read-SetupJson{$script:crossState}
    function Save-SetupFile{$script:requests++}
    function Invoke-CimMethod{[pscustomobject]@{Sid=$otherTask.userSid}}
    foreach($order in 'start time unreadable','command line blank'){
        $crossGovernor=Start-Held $hostExe @('wait')
        $script:crossState=[pscustomobject]@{host=(Identity $crossGovernor);owner=[pscustomobject]@{machine='';userSid=$otherTask.userSid}}
        $script:cimCalls=0;$script:requests=0;$script:crossLine=('"'+$hostExe+'" policy-run request')
        if($order -eq 'command line blank'){$script:crossLine=$null}
        function Get-CimInstance{$script:cimCalls++;[pscustomobject]@{ProcessId=$script:crossState.host.processId;CommandLine=$(if($script:cimCalls -le 3){$script:crossLine}else{'"'+$hostExe+'" other'})}}
        if($order -eq 'start time unreadable'){Deny $crossGovernor 0x100001;$debug=[RooIndustriesProcessFixture]::SetDebug($false)}
        $thrown=$null;$outcome=$null
        try{$outcome=Stop-Governor $otherTask}catch{$thrown=$_.Exception}
        finally{
            Remove-Item -LiteralPath Function:\Get-CimInstance
            if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug);$debug=$null}
        }
        Expect ($thrown.Message -eq 'The governor did not stop and its process identity could not be confirmed for termination.' -and $script:requests -eq 0 -and $script:cimCalls -le 1 -and -not $crossGovernor.HasExited) ('Setup keeps the governor of another Windows user whose identity it cannot read as undecided ('+$order+', '+$script:cimCalls+' command-line reads, stop requests '+$script:requests+'): '+$thrown.Message+$(if($outcome){' was running '+$outcome.wasRunning}))
    }
    foreach($order in 'at kill','not confirmed','refused','no start time','gone, no start time','refused, then gone','no start time, then gone','refused, one error then gone','no start time, one error then gone'){
        $governor=Start-Held $hostExe @('wait')
        $row=Get-CimInstance Win32_Process -Filter ('ProcessId='+$governor.Id)
        $start=if($order -like '*no start time*'){$null}else{$row.CreationDate}
        $script:workerRow=[pscustomobject]@{ProcessId=$governor.Id;ExecutablePath=$hostExe;CommandLine=('"'+$hostExe+'" policy-run request');CreationDate=$start}
        $found=Microsoft.PowerShell.Management\Get-Process -Id $governor.Id
        switch($order){
            'at kill' {$found=Add-EndAtKill $found;Set-StopHooks 0 $governor.Id 0}
            'not confirmed' {$found=Add-NeverExits $found;Set-StopHooks 0 0 $governor.Id}
            {$_ -like 'refused*'} {Deny $governor 0;$debug=[RooIndustriesProcessFixture]::SetDebug($false)}
            'gone, no start time' {End-Target $governor.Id}
        }
        $script:listings=0;$script:emptyAfter=if($order -like '*one error then gone'){3}elseif($order -like '*, then gone'){2}else{0}
        function Get-Process([string]$Name,$ErrorAction){$found}
        function Get-CimInstance{$script:listings++;if($script:listings -gt 1){if($script:emptyAfter -and $script:listings -ge $script:emptyAfter){return};throw 'Windows could not list processes'};$script:workerRow}
        $thrown=$null
        try{Stop-Leftovers @()}catch{$thrown=$_.Exception}
        finally{
            Remove-Item -LiteralPath Function:\Get-Process,Function:\Get-CimInstance
            Set-StopHooks 0 0 0
            if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug);$debug=$null}
        }
        $label='Setup ends leftover governors while Windows stops listing processes ('+$order+'): '+$thrown.Message
        switch($order){
            'not confirmed' {Expect (Win32 $thrown 1460) $label}
            {$_ -like 'refused*'} {Expect ((Win32 $thrown 5) -and -not $governor.HasExited) $label}
            {$_ -like 'no start time*'} {Expect ($null -ne $thrown -and -not $governor.HasExited) $label}
            default {Expect ($null -eq $thrown -and $governor.HasExited) $label}
        }
    }
    . (Read-Function 'Invoke-GovernorSetup.ps1' 'Test-Alive')
    $governor=Start-Held $hostExe @('wait')
    $row=Get-CimInstance Win32_Process -Filter ('ProcessId='+$governor.Id)
    $script:workerRow=[pscustomobject]@{ProcessId=$governor.Id;ExecutablePath=$hostExe;CommandLine=('"'+$hostExe+'" policy-run request');CreationDate=$row.CreationDate}
    $script:listings=1
    function Get-CimInstance{$script:listings++;if($script:listings -eq 1){$script:workerRow}else{[pscustomobject]@{ProcessId=$script:workerRow.ProcessId;ExecutablePath=$hostExe;CommandLine=$null;CreationDate=$script:workerRow.CreationDate}}}
    $alive=Test-Alive (Identity $governor) ''
    Expect ([string]$alive -in 'True','Running') ('A live governor whose command line Windows returns blank still counts as alive: '+$alive)
    function Get-CimInstance{}
    $alive=Test-Alive (Identity $governor) ''
    Expect ([string]$alive -in 'True','Running') ('A live governor that Windows leaves out of its process list still counts as alive: '+$alive)
    Deny $governor 0
    foreach($lost in 'CommandLine','ExecutablePath'){
        $script:listings=0;$script:lost=$lost;$debug=[RooIndustriesProcessFixture]::SetDebug($false);$thrown=$null
        function Get-CimInstance{$script:listings++;$listed=$script:workerRow.PSObject.Copy();if($script:listings -gt 1){$listed.($script:lost)=$null};$listed}
        try{Stop-Leftovers @()}catch{$thrown=$_.Exception}
        finally{Remove-Item -LiteralPath Function:\Get-CimInstance;[RooIndustriesProcessFixture]::RestoreDebug($debug)}
        Expect ((Win32 $thrown 5) -and -not $governor.HasExited) ('A governor that refuses to stop and then lists without its '+$lost+' is still reported: '+$thrown.Message)
    }
    Add-Type 'public static class RooIndustriesEndLater { public static void After(System.Diagnostics.Process process, int milliseconds) { System.Threading.Tasks.Task.Delay(milliseconds).ContinueWith(_ => { try { process.Kill(); } catch (System.Exception) { } }); } }'
    $stop=[RooIndustries.Optimization.ProcessOutput.ProcessStop]
    $known=Start-Held $hostExe @('wait');$unread=Start-Held $hostExe @('wait')
    $script:rows=@(foreach($p in $known,$unread){$cim=CimCmdlets\Get-CimInstance Win32_Process -Filter ('ProcessId='+$p.Id);[pscustomobject]@{ProcessId=$p.Id;Name='Optimizer.Host.exe';ExecutablePath=$hostExe;CommandLine=('"'+$hostExe+'" policy-run request');CreationDate=$cim.CreationDate}})
    $script:rows[1].ExecutablePath=$null;$script:rows[1].CommandLine=$null
    $script:listings=0;$global:RooIndustriesKillTimes=@()
    function Get-CimInstance{$script:listings++;$script:rows}
    $stop::BeforeKillForTests=[Action[int]]{param($Id) $global:RooIndustriesKillTimes+=@($global:RooIndustriesLeftoverClock.ElapsedMilliseconds)}
    $script:schtasks=[Collections.Generic.List[string]]::new();$script:logged=[Collections.Generic.List[string]]::new()
    function Invoke-Schtasks{$script:schtasks.Add($args -join ' ');$script:SchtasksExit=1}
    function Write-Log([string]$Text){$script:logged.Add($Text)}
    $ruleTask=[pscustomobject]@{taskPath='\RooIndustries\';taskName='Rules'}
    $global:RooIndustriesLeftoverClock=[Diagnostics.Stopwatch]::StartNew();$thrown=$null
    try{Stop-Leftovers @($ruleTask)}catch{$thrown=$_.Exception}
    finally{$spent=$global:RooIndustriesLeftoverClock.ElapsedMilliseconds;Remove-Item -LiteralPath Function:\Get-CimInstance;Set-StopHooks 0 0 0}
    $first=@($global:RooIndustriesKillTimes)[0]
    $label='Setup stops a known leftover governor at once and leaves a row it cannot read alone: '+$script:listings+' listings, stop asked after '+$first+' ms, done in '+$spent+' ms '+$thrown.Message
    Expect ($null -eq $thrown -and $script:listings -eq 1 -and $first -lt 1000 -and $known.HasExited -and -not $unread.HasExited) $label
    Expect ($script:schtasks.Count -eq 0 -and @($script:logged|Where-Object {$_ -like '*may still be running*'}).Count -eq 1) ('A row setup cannot read never makes it end every governor task through Task Scheduler: '+($script:schtasks -join ' | '))
    $unread.Kill();[void]$unread.WaitForExit(5000);Release $known;Release $unread
    $script:schtasks.Clear();$script:logged.Clear()
    function Get-CimInstance{throw 'Windows could not list processes'}
    $thrown=$null
    try{Stop-Leftovers @($ruleTask)}catch{$thrown=$_.Exception}
    finally{Remove-Item -LiteralPath Function:\Get-CimInstance}
    Expect ($null -eq $thrown -and $script:schtasks.Count -eq 1 -and @($script:logged|Where-Object {$_ -like 'Ended governor task*'}).Count -eq 0 -and @($script:logged|Where-Object {$_ -eq 'Task Scheduler could not end governor task Rules (exit 1)'}).Count -eq 1) ('When Windows cannot list processes and Task Scheduler cannot end the task, setup logs that failure instead of an ended task: '+($script:logged -join ' | '))
    $unreadableStart=0L;$unreadableId=[RooIndustriesProcessFixture]::Unreadable([ref]$unreadableStart)
    Check ($unreadableId -gt 0) ('A running process whose start time reads but whose program path does not is available ('+$unreadableId+')')
    $known=Start-Held $hostExe @('wait')
    $cim=CimCmdlets\Get-CimInstance Win32_Process -Filter ('ProcessId='+$known.Id)
    $script:rows=@(1..11|ForEach-Object {[pscustomobject]@{ProcessId=$unreadableId;Name='Optimizer.Host.exe';ExecutablePath=$hostExe;CommandLine=('"'+$hostExe+'" policy-run request');CreationDate=[DateTime]::FromFileTimeUtc($unreadableStart-$unreadableStart%10)}})+@([pscustomobject]@{ProcessId=$known.Id;Name='Optimizer.Host.exe';ExecutablePath=$hostExe;CommandLine=('"'+$hostExe+'" policy-run request');CreationDate=$cim.CreationDate})
    function Get-CimInstance{$script:rows}
    $global:RooIndustriesKillTimes=@()
    $stop::BeforeKillForTests=[Action[int]]{param($Id) $global:RooIndustriesKillTimes+=@($global:RooIndustriesLeftoverClock.ElapsedMilliseconds)}
    $global:RooIndustriesLeftoverClock=[Diagnostics.Stopwatch]::StartNew();$thrown=$null
    try{Stop-Leftovers @()}catch{$thrown=$_.Exception}
    finally{$spent=$global:RooIndustriesLeftoverClock.ElapsedMilliseconds;Remove-Item -LiteralPath Function:\Get-CimInstance;Set-StopHooks 0 0 0}
    $knownAt=@($global:RooIndustriesKillTimes)[-1]
    Expect ($thrown -is [ComponentModel.Win32Exception] -and $knownAt -lt 1000 -and $spent -lt 10000 -and $known.HasExited) ('Setup asks a known leftover governor to stop at once while 11 rows it cannot identify wait together inside its ten seconds: stop asked after '+$knownAt+' ms, done in '+$spent+' ms: '+$thrown.Message)
    Release $known
    $crowd=@(1..63|ForEach-Object {Start-Held $hostExe @('wait')})
    $crowdStart=@($crowd|ForEach-Object {$_.get_StartTime().ToUniversalTime().ToFileTimeUtc()})
    foreach($refusing in $crowd){Deny $refusing 0x101000}
    $units='ends early','slow request','slow open','slow stop','64 refusals, one ending late'
    $unitWanted='Gone 0','Stopped 0','Stopped 0','Stopped 0','Error 5'
    $global:RooIndustriesSlowRequest=0
    $stop::BeforeKillForTests=[Action[int]]{param($Id) if($global:RooIndustriesEndAfter.ContainsKey($Id)){[RooIndustriesEndLater]::After($global:RooIndustriesEndAfter[$Id][0],$global:RooIndustriesEndAfter[$Id][1])};if($Id -eq $global:RooIndustriesSlowRequest){[Threading.Thread]::Sleep(1200)}}
    $stop::AfterOpenForTests=[Action[int]]{param($Id) if($Id -eq $global:RooIndustriesSlowOpen){[Threading.Thread]::Sleep(850)}}
    $crowded=[Collections.Generic.List[string]]::new();$crowdOrders=0
    $debug=[RooIndustriesProcessFixture]::SetDebug($false)
    try{
        for($n=0;$n -lt 3125;$n++){
            $order=@(0..4|ForEach-Object {[int][Math]::Floor($n/[Math]::Pow(5,$_))%5})
            if(@($order|Select-Object -Unique).Count -ne 5){continue}
            $crowdOrders++
            $started=@{};$created=@{}
            foreach($unit in 0..4){$started[$unit]=Start-Held $hostExe @('wait');$created[$unit]=$started[$unit].get_StartTime().ToUniversalTime().ToFileTimeUtc()}
            foreach($unit in 0,4){Deny $started[$unit] 0x101000}
            $global:RooIndustriesEndAfter=@{($started[0].Id)=@($started[0],300);($started[4].Id)=@($started[4],1500)}
            $global:RooIndustriesSlowRequest=$started[1].Id;$global:RooIndustriesSlowOpen=$started[2].Id
            $stop::SlowExitForTests[$started[3].Id]=1200
            $targets=@(foreach($unit in $order){
                if($unit -eq 4){for($i=0;$i -lt 63;$i++){[pscustomobject]@{processId=$crowd[$i].Id;created=$crowdStart[$i];precision=1;image=$hostExe;unit=4}}}
                [pscustomobject]@{processId=$started[$unit].Id;created=$created[$unit];precision=1;image=$hostExe;unit=$unit}
            })
            try{$outcomes=@(Stop-RooIndustriesProcesses $targets 10000)}
            finally{[void]$stop::SlowExitForTests.Remove($started[3].Id)}
            $wrong=@(for($i=0;$i -lt $targets.Count;$i++){$seen=$outcomes[$i].result+' '+$outcomes[$i].code;if($seen -ne $unitWanted[$targets[$i].unit]){$units[$targets[$i].unit]+' '+$seen}})
            if($wrong.Count){$crowded.Add((@($order|ForEach-Object {$units[$_]}) -join ' > ')+': '+(@($wrong|Select-Object -Unique) -join ', '))}
            foreach($unit in 0..4){if(-not $started[$unit].HasExited){$started[$unit].Kill()};[void]$started[$unit].WaitForExit(5000);Release $started[$unit]}
        }
    }
    finally{[RooIndustriesProcessFixture]::RestoreDebug($debug);$debug=$null;Set-StopHooks 0 0 0;$global:RooIndustriesSlowRequest=0}
    foreach($refusing in $crowd){$refusing.Kill();[void]$refusing.WaitForExit(5000);Release $refusing}
    Expect ($crowdOrders -eq 120 -and $crowded.Count -eq 0) ('In all '+$crowdOrders+' orders of a refusal that ends early, a slow request, a slow open, a slow stop and 64 refusals of which one ends 1.5 s later and the rest never, each result depends only on its own process ('+$crowded.Count+' wrong): '+(@($crowded|Select-Object -First 5) -join ' | '))
    $pair=@((Start-Held $hostExe @('wait')),(Start-Held $hostExe @('wait')))
    foreach($refusing in $pair){Deny $refusing 0x101000}
    $debug=[RooIndustriesProcessFixture]::SetDebug($false)
    try{$clock=[Diagnostics.Stopwatch]::StartNew();$outcomes=@(Stop-RooIndustriesProcesses @($pair|ForEach-Object {[pscustomobject]@{processId=$_.Id;created=$_.get_StartTime().ToUniversalTime().ToFileTimeUtc();precision=1;image=$hostExe}}) 10000);$spent=$clock.ElapsedMilliseconds}
    finally{[RooIndustriesProcessFixture]::RestoreDebug($debug)}
    Expect (@($outcomes|Where-Object {$_.result -eq 'Error' -and $_.code -eq 5}).Count -eq 2 -and @($pair|Where-Object {$_.HasExited}).Count -eq 0 -and $spent -lt 1800) ('Two processes that refuse to stop share one one-second wait for an exit: '+$spent+' ms, '+(@($outcomes|ForEach-Object {[string]$_.result+' '+$_.code}) -join ', '))
    $stopType='RooIndustries.Optimization.ProcessOutput.ProcessStop' -as [type]
    $timed=$stopType -and $stopType.GetField('SlowExitForTests') -and $stopType::SlowExitForTests -is [Collections.IDictionary]
    foreach($exits in @(@(3000,3000),@(25000,3000))){
        $pair=@((Start-Held $hostExe @('wait')),(Start-Held $hostExe @('wait')))
        $script:pairRows=@($pair|ForEach-Object {$cim=CimCmdlets\Get-CimInstance Win32_Process -Filter ('ProcessId='+$_.Id);[pscustomobject]@{ProcessId=$_.Id;Name='Optimizer.Host.exe';ExecutablePath=$hostExe;CommandLine=('"'+$hostExe+'" policy-run request');CreationDate=$cim.CreationDate}})
        $script:exits=$exits;$script:listings=0;$global:RooIndustriesKillTimes=@()
        function Get-Process([string]$Name,$ErrorAction){$pair|ForEach-Object {[Diagnostics.Process]::GetProcessById($_.Id)}}
        function Get-CimInstance{$script:listings++;if($script:listings -eq 1){return $script:pairRows};$spent=$script:leftoverClock.ElapsedMilliseconds;for($i=0;$i -lt 2;$i++){if($spent -lt $script:exits[$i]){$script:pairRows[$i]}}}
        if($timed){for($i=0;$i -lt 2;$i++){$stopType::SlowExitForTests[$pair[$i].Id]=$exits[$i]};$stopType::BeforeKillForTests=[Action[int]]{param($Id) $global:RooIndustriesKillTimes+=@([DateTime]::UtcNow)}}
        $script:leftoverClock=[Diagnostics.Stopwatch]::StartNew();$thrown=$null
        try{Stop-Leftovers @()}catch{$thrown=$_.Exception}
        finally{
            $script:leftoverClock.Stop()
            if($timed){$stopType::SlowExitForTests.Clear()}
            Remove-Item -LiteralPath Function:\Get-Process,Function:\Get-CimInstance
            Set-StopHooks 0 0 0
        }
        $spent=$script:leftoverClock.ElapsedMilliseconds
        $spread=if($global:RooIndustriesKillTimes.Count -eq 2){[int]($global:RooIndustriesKillTimes[1]-$global:RooIndustriesKillTimes[0]).TotalMilliseconds}else{0}
        if($exits[0] -eq 3000){Expect ($null -eq $thrown -and $spent -lt 4500 -and $spread -lt 1000 -and @($pair|Where-Object {-not $_.WaitForExit(5000)}).Count -eq 0) ('Setup asks every leftover governor to stop before it waits (two workers, each taking 3 s to exit): second request after '+$spread+' ms, done in '+$spent+' ms '+$thrown.Message)}
        else{Expect ($null -ne $thrown -and $spent -ge 9000 -and $spent -lt 11500 -and $spread -lt 1000) ('Setup gives leftover governors one ten-second wait in all (one still listed after 25 s): second request after '+$spread+' ms, gave up after '+$spent+' ms: '+$thrown.Message)}
    }
    $loadCheck=Join-Path $base 'stop-helper-load.ps1'
    Set-Content -LiteralPath $loadCheck -Encoding ASCII -Value @'
param([string]$Setup,[string]$Common,[string]$Scenario,[string]$Worker,[string]$Hooks,[string]$Fixture,[string]$Policy)
$ErrorActionPreference='Stop'
. $Common
if($Scenario -in 'refused','held-session'){Microsoft.PowerShell.Utility\Add-Type -Path $Fixture}
$ast=[Management.Automation.Language.Parser]::ParseFile($Setup,[ref]$null,[ref]$null)
foreach($node in $ast.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Stop-GovernorIdentity','Stop-GovernorProcess','Stop-Leftovers','Get-Workers','Get-GovernorArguments','Save-SetupFile','Save-SetupFileByMove'},$true)){
    $text=$node.Extent.Text
    . ([scriptblock]::Create($text))
}
$forceStop=[scriptblock]::Create($ast.Find({param($n)$n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -in '$alive -eq ''Running''','Test-Alive $state.host $Task.userSid'},$true).Extent.Text)
$alive='Running'
function Write-Log{}
function Invoke-Schtasks{}
$hostExe=$Worker
$Task=[pscustomobject]@{userSid='S-1-5-21-1-1-1-1001';policyRoot=(Join-Path ([IO.Path]::GetDirectoryName($Worker)) 'policy')}
[void][IO.Directory]::CreateDirectory($Task.policyRoot)
function Start-Worker{
    $p=Start-Process -FilePath $Worker -ArgumentList 'wait' -WindowStyle Hidden -PassThru
    [void]$p.Handle
    while(-not $p.MainModule.FileName){Microsoft.PowerShell.Utility\Start-Sleep -Milliseconds 25;$p.Refresh()}
    $p
}
function Row($p){$cim=CimCmdlets\Get-CimInstance Win32_Process -Filter ('ProcessId='+$p.Id);[pscustomobject]@{ProcessId=$p.Id;Name='Optimizer.Host.exe';ExecutablePath=$Worker;CommandLine=('"'+$Worker+'" policy-run request');CreationDate=$cim.CreationDate}}
function Receipt($p){[pscustomobject]@{processId=$p.Id;creationTimeFileTimeUtc=$p.StartTime.ToUniversalTime().ToFileTimeUtc().ToString();executablePath=$Worker}}
function Win32Code($record){$e=$record.Exception;while($e -and $e -isnot [ComponentModel.Win32Exception]){$e=$e.InnerException};if($e){$e.NativeErrorCode}else{-1}}
function Refusing($started,[bool]$Unheld){
    $double=[pscustomobject]@{Id=910003;StartTime=$started;Unheld=$Unheld}
    Add-Member -InputObject $double -MemberType ScriptProperty -Name Handle -Value {$script:calls.Add('Handle');if($this.Unheld){throw [ComponentModel.Win32Exception]::new(5)};[IntPtr]::new(1)}
    Add-Member -InputObject $double -MemberType ScriptMethod -Name get_Handle -Value {$script:calls.Add('Handle');if($this.Unheld){throw [ComponentModel.Win32Exception]::new(5)};[IntPtr]::new(1)}
    Add-Member -InputObject $double -MemberType ScriptMethod -Name get_StartTime -Value {$this.StartTime}
    Add-Member -InputObject $double -MemberType ScriptMethod -Name Kill -Value {$script:calls.Add('Kill');throw [ComponentModel.Win32Exception]::new(5)}
    Add-Member -InputObject $double -MemberType ScriptMethod -Name WaitForExit -Value {param($ms)$script:calls.Add('WaitForExit');if($this.Unheld){return $true};throw [ComponentModel.Win32Exception]::new(6)}
    Add-Member -InputObject $double -MemberType ScriptMethod -Name Dispose -Value {}
    $double
}
$out=[ordered]@{}
switch($Scenario){
    'gone' {
        function Add-Type{throw 'The compiler could not write its output'}
        function Start-Sleep{}
        function Get-Process{}
        $script:goneRow=[pscustomobject]@{ProcessId=999999;Name='Optimizer.Host.exe';ExecutablePath=$Worker;CommandLine=('"'+$Worker+'" policy-run request');CreationDate=[datetime]::Now}
        $script:listings=0
        function Get-CimInstance{$script:listings++;if($script:listings -eq 1){$script:goneRow}}
        $out.leftovers=try{Stop-Leftovers @();'completed after '+$script:listings+' listings'}catch{'threw '+$_.Exception.Message}
        $script:reads=0
        function Test-Alive{$script:reads++;$script:reads -eq 1}
        $state=[pscustomobject]@{host=[pscustomobject]@{processId=999999;creationTimeFileTimeUtc='133000000000000000';executablePath=$Worker}}
        $out.crossUser=try{& $forceStop;'completed after '+$script:reads+' liveness reads'}catch{'threw '+$_.Exception.Message}
    }
    {$_ -in 'verified','refused'} {
        function Add-Type{throw 'The compiler could not write its output'}
        foreach($path in 'leftovers','crossUser'){
            $script:fixtureProcess=Start-Worker
            $debug=$null
            if($Scenario -eq 'refused'){[RooIndustriesProcessFixture]::Allow($script:fixtureProcess.Handle,0x101000);$debug=[RooIndustriesProcessFixture]::SetDebug($false)}
            try{
                if($path -eq 'leftovers'){
                    $script:row=Row $script:fixtureProcess
                    function Get-CimInstance{if(-not $script:fixtureProcess.HasExited){$script:row}}
                    $out[$path]=try{Stop-Leftovers @();'completed'}catch{'threw '+$_.Exception.Message}
                } else {
                    function Test-Alive{-not $script:fixtureProcess.HasExited}
                    $state=[pscustomobject]@{host=(Receipt $script:fixtureProcess)}
                    $out[$path]=try{Save-SetupFile (Join-Path $Task.policyRoot 'stop.request') 'request';& $forceStop;'completed'}catch{'threw '+$_.Exception.Message}
                }
            } finally {if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug)}}
            $script:fixtureProcess.Refresh();$out[$path+'Ended']=$script:fixtureProcess.HasExited
            if(-not $script:fixtureProcess.HasExited){$script:fixtureProcess.Kill();[void]$script:fixtureProcess.WaitForExit(5000)}
            $script:fixtureProcess.Dispose()
        }
    }
    {$_ -in 'policy','policy-timeout'} {
        $policyAst=[Management.Automation.Language.Parser]::ParseFile($Policy,[ref]$null,[ref]$null)
        foreach($node in $policyAst.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Stop-Worker','Restore-Interrupted'},$true)){. ([scriptblock]::Create($node.Extent.Text))}
        $script:fixtureProcess=Start-Worker
        if($Scenario -eq 'policy'){function Add-Type{throw 'The compiler could not write its output'}}
        else {
            $global:RooIndustriesHooks=$Hooks;$global:RooIndustriesTimeoutWorker=$script:fixtureProcess.Id
            function Add-Type([string[]]$Path){Microsoft.PowerShell.Utility\Add-Type -Path (@($Path)+$global:RooIndustriesHooks);[RooIndustries.Optimization.ProcessOutput.ProcessStop]::TimeoutForTests=$global:RooIndustriesTimeoutWorker}
        }
        $script:recovered=0
        function Invoke-Core([string]$CoreAction,$Extra){
            switch($CoreAction){
                'policy-status' {
                    if($script:fixtureProcess.HasExited){[pscustomobject]@{hostRunning=$false;state=[pscustomobject]@{status='running'}}}
                    else{[pscustomobject]@{hostRunning=$true;state=[pscustomobject]@{status='running';host=(Receipt $script:fixtureProcess)}}}
                }
                'policy-summary' {[pscustomobject]@{secured=$true}}
                'policy-run' {$script:recovered++;[pscustomobject]@{}}
                default {[pscustomobject]@{}}
            }
        }
        $out.policy=try{Stop-Worker;'completed'}catch{'threw '+$_.Exception.Message}
        $script:fixtureProcess.Refresh();$out.ended=$script:fixtureProcess.HasExited;$out.recovered=$script:recovered
        if(-not $script:fixtureProcess.HasExited){$script:fixtureProcess.Kill();[void]$script:fixtureProcess.WaitForExit(5000)}
        $script:fixtureProcess.Dispose()
    }
    'slow' {
        $global:RooIndustriesHooks=$Hooks
        $script:fixtureProcess=Start-Worker
        $global:RooIndustriesSlowWorker=$script:fixtureProcess.Id
        function Add-Type([string[]]$Path){Microsoft.PowerShell.Utility\Start-Sleep -Milliseconds 1600;Microsoft.PowerShell.Utility\Add-Type -Path (@($Path)+$global:RooIndustriesHooks);[RooIndustries.Optimization.ProcessOutput.ProcessStop]::SlowExitForTests[$global:RooIndustriesSlowWorker]=25000}
        $script:row=Row $script:fixtureProcess
        $script:listed=$null
        function Get-CimInstance{if($null -eq $script:listed -or $script:listed.ElapsedMilliseconds -lt 25000){$script:row}}
        $script:listed=[Diagnostics.Stopwatch]::StartNew()
        try{Stop-Leftovers @();$out.leftovers='completed'}catch{$out.leftovers='threw '+$_.Exception.Message}
        $out.elapsed=$script:listed.ElapsedMilliseconds
        if(-not $script:fixtureProcess.HasExited){$script:fixtureProcess.Kill();[void]$script:fixtureProcess.WaitForExit(5000)}
        $script:fixtureProcess.Dispose()
    }
    'held-policy' {
        $script:calls=New-Object Collections.Generic.List[string]
        function Get-Process{Refusing ([datetime]::FromFileTimeUtc(133000000000000000)) $script:unheld}
        function Add-Type{throw 'The compiler could not write its output'}
        $validationAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path $Policy) 'Validation.Common.ps1'),[ref]$null,[ref]$null)
        foreach($node in $validationAst.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Stop-RooIndustriesValidationProcess','Wait-RooIndustriesValidationProcess'},$true)){. ([scriptblock]::Create($node.Extent.Text.Replace('[System.Diagnostics.Process]$Process','$Process')))}
        foreach($script:unheld in $false,$true){
            $prefix=if($script:unheld){'unheld'}else{''}
            $script:calls.Clear()
            $out[$prefix+'validationCode']=try{Stop-RooIndustriesValidationProcess (Get-Process);0}catch{Win32Code $_}
            $out[$prefix+'validationCalls']=@($script:calls)
        }
    }
    'held-session' {
        $script:calls=New-Object Collections.Generic.List[string]
        $script:fixtureProcess=Start-Worker
        [RooIndustriesProcessFixture]::Allow($script:fixtureProcess.Handle,0x101000);$debug=[RooIndustriesProcessFixture]::SetDebug($false)
        try{
            function Get-Process{Refusing $script:fixtureProcess.StartTime}
            $sessionAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path $Policy) 'Invoke-ProtectedGameSession.ps1'),[ref]$null,[ref]$null)
            $loop=$sessionAst.Find({param($n)$n -is [Management.Automation.Language.ForEachStatementAst] -and $n.Variable.VariablePath.UserPath -eq 'process' -and $n.Condition.Extent.Text -eq '$tree'},$true).Extent.Text
            $tree=@(CimCmdlets\Get-CimInstance Win32_Process -Filter ('ProcessId='+$script:fixtureProcess.Id))
            $failed=$false;$results=@();$appExe=$Worker
            . ([scriptblock]::Create($loop))
            $out.session=[string]@($results)[0].error
        } finally {[RooIndustriesProcessFixture]::RestoreDebug($debug)}
        $script:fixtureProcess.Refresh();$out.sessionAlive=-not $script:fixtureProcess.HasExited
        if(-not $script:fixtureProcess.HasExited){$script:fixtureProcess.Kill();[void]$script:fixtureProcess.WaitForExit(5000)}
        $script:fixtureProcess.Dispose()
        $script:fixtureProcess=Start-Worker
        $row=@(CimCmdlets\Get-CimInstance Win32_Process -Filter ('ProcessId='+$script:fixtureProcess.Id))[0]
        $tree=@([pscustomobject]@{ProcessId=$row.ProcessId;Name=$row.Name;ExecutablePath=$row.ExecutablePath;CreationDate=$null})
        $failed=$false;$results=@()
        . ([scriptblock]::Create($loop))
        $out.unverified=[string]@($results)[0].error
        $script:fixtureProcess.Refresh();$out.unverifiedAlive=-not $script:fixtureProcess.HasExited
        if(-not $script:fixtureProcess.HasExited){$script:fixtureProcess.Kill();[void]$script:fixtureProcess.WaitForExit(5000)}
        $script:fixtureProcess.Dispose()
    }
}
$out|ConvertTo-Json -Compress
'@
    $loadWorker=Join-Path $base 'load-host\Optimizer.Host.exe';[void][IO.Directory]::CreateDirectory((Split-Path $loadWorker));Copy-Item -LiteralPath $standIn -Destination $loadWorker
    function Invoke-LoadCheck([string]$Scenario){
        $text=(& $shellExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $loadCheck -Setup (Join-Path $PSScriptRoot 'Invoke-GovernorSetup.ps1') -Common (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1') -Scenario $Scenario -Worker $loadWorker -Hooks $stopHooks -Fixture $fixture -Policy (Join-Path $PSScriptRoot 'Invoke-ProcessPolicyWorker.ps1')) -join ''
        try{$text|ConvertFrom-Json}catch{[pscustomobject]@{leftovers=$text;crossUser=$text}}
    }
    $gone=Invoke-LoadCheck 'gone'
    Expect ([string]$gone.leftovers -eq 'threw The compiler could not write its output') ('Leftover cleanup whose stop helper cannot load reports that error instead of deciding a worker is gone on its own: '+$gone.leftovers)
    Expect ([string]$gone.crossUser -eq 'threw The compiler could not write its output') ('The other-user force-stop whose stop helper cannot load keeps that error, even when the next check finds the worker gone: '+$gone.crossUser)
    $verified=Invoke-LoadCheck 'verified'
    Expect ([string]$verified.leftovers -eq 'threw The compiler could not write its output' -and -not $verified.leftoversEnded) ('Leftover cleanup whose stop helper cannot load reports that error and leaves the governor running: '+$verified.leftovers+' (ended '+$verified.leftoversEnded+')')
    Expect ([string]$verified.crossUser -eq 'threw The compiler could not write its output' -and -not $verified.crossUserEnded) ('The other-user stop fails at the same compile as the stop request write: '+$verified.crossUser+' (ended '+$verified.crossUserEnded+')')
    $refused=Invoke-LoadCheck 'refused'
    Expect ([string]$refused.leftovers -like 'threw*' -and -not $refused.leftoversEnded -and [string]$refused.crossUser -like 'threw*' -and -not $refused.crossUserEnded) ('A governor that refuses to end while the stop helper cannot load is reported and left running: leftovers '+$refused.leftovers+', other user '+$refused.crossUser)
    $policy=Invoke-LoadCheck 'policy'
    Expect ([string]$policy.policy -eq 'threw The compiler could not write its output' -and -not $policy.ended -and $policy.recovered -eq 0) ('Without the stop helper, the policy worker reports that error and keeps its governor and recovery state: '+$policy.policy+' (ended '+$policy.ended+', recovery runs '+$policy.recovered+')')
    $policyTimeout=Invoke-LoadCheck 'policy-timeout'
    Expect ([string]$policyTimeout.policy -eq ('threw '+[ComponentModel.Win32Exception]::new(1460).Message) -and $policyTimeout.recovered -eq 0) ('A governor whose force-stop wait times out keeps that error and its recovery state, even when it exits just after: '+$policyTimeout.policy+' (ended '+$policyTimeout.ended+', recovery runs '+$policyTimeout.recovered+')')
    $heldPolicy=Invoke-LoadCheck 'held-policy'
    Expect ($heldPolicy.validationCode -eq 5 -and @($heldPolicy.validationCalls)[0] -eq 'Handle') ('The validation stop helper holds the handle before stopping a process and keeps the refusal when the wait fails: Windows error '+$heldPolicy.validationCode+' after '+(@($heldPolicy.validationCalls) -join ', '))
    Expect ($heldPolicy.unheldvalidationCode -eq 5 -and @($heldPolicy.unheldvalidationCalls) -notcontains 'WaitForExit' -and @($heldPolicy.unheldvalidationCalls) -notcontains 'Kill') ('The validation stop helper that cannot hold a process''s handle keeps that error and never waits by process ID: Windows error '+$heldPolicy.unheldvalidationCode+' after '+(@($heldPolicy.unheldvalidationCalls) -join ', '))
    $heldSession=Invoke-LoadCheck 'held-session'
    Expect ([string]$heldSession.session -eq [ComponentModel.Win32Exception]::new(5).Message -and $heldSession.sessionAlive) ('Uninstall cleanup stops the app''s processes through the shared stop and reports one that refuses with its own error: '+$heldSession.session)
    Expect ([string]$heldSession.unverified -eq 'Optimizer.Host.exe did not close.' -and $heldSession.unverifiedAlive) ('Uninstall cleanup leaves a live app process it cannot verify running and reports it as not closed: '+$heldSession.unverified)
    $slow=Invoke-LoadCheck 'slow'
    Expect ([string]$slow.leftovers -like 'threw*' -and $slow.elapsed -ge 9000 -and $slow.elapsed -lt 11100) ('Leftover cleanup counts the stop helper load inside its one ten-second wait (load takes 1.6 s, worker listed 25 s): gave up after '+$slow.elapsed+' ms: '+$slow.leftovers)
}
finally{
    if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug)}
    if($drive){& subst.exe ($drive+':') /d|Out-Null}
    [void][RooIndustriesProcessFixture]::CloseHandle($job)
    foreach($open in $held){[void]$open.WaitForExit(15000);$open.Dispose()}
    if(Test-Path -LiteralPath $base){Remove-Item -LiteralPath $base -Recurse -Force}
}
$left=@(Get-CimInstance Win32_Process|Where-Object {$_.ExecutablePath -and $_.ExecutablePath.StartsWith($base,[StringComparison]::OrdinalIgnoreCase)})
Check ($left.Count -eq 0 -and -not (Test-Path -LiteralPath $base)) ('Process stop checks leave no process and remove their folder ('+$left.Count+' left)')
if($failed.Count){throw ('Failed: '+($failed -join '; '))}
