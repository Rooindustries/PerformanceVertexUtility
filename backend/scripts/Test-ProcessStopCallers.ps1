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
    if($stopSource){
        $ender=Join-Path $base 'stand-in-ender.exe'
        Add-Type -OutputType ConsoleApplication -OutputAssembly $ender -TypeDefinition 'public static class Ender { public static void Main(string[] args) { using (var go = System.Threading.EventWaitHandle.OpenExisting(args[0])) go.WaitOne(); System.Threading.Thread.Sleep(int.Parse(args[1])); } }'
        $stopType=[RooIndustries.Optimization.ProcessOutput.ProcessStop]
        $refusalHook=$null -ne $stopType.GetField('AfterRefusalForTests')
        $pauseHook=$null -ne $stopType.GetField('RefusalWaitPauseForTests')
        foreach($case in @(@('is already ending',0,0,'Gone 0'),@('ends 300 ms later',300,0,'Gone 0'),@('ends 1.5 s later',1500,0,'Error 5'),@('keeps running',-1,0,'Error 5'),
            @('ends 300 ms later and the stop looks 2 s after the refusal',300,2000,'Error 5'),@('ends 1.5 s later and the stop looks 2 s after the refusal',1500,2000,'Error 5'),
            @('ends 1.2 s later and the stop pauses 1.3 s before it waits',1200,0,'Error 5',1300))){
            $signal='roo-industries-refusal-'+[Guid]::NewGuid().ToString('N')
            $go=[Threading.EventWaitHandle]::new($false,[Threading.EventResetMode]::ManualReset,$signal)
            $actor=Start-Held $ender @($signal,[Math]::Max(0,$case[1]))
            $handle=$null;$code=0;$result='not opened'
            try{
                $opened=$stopType::Open($actor.Id,$actor.get_StartTime().ToUniversalTime().ToFileTimeUtc(),1,$ender,[ref]$handle,[ref]$code)
                if($opened -eq 'Running' -and ($case[2] -eq 0 -or $refusalHook) -and (-not $case[4] -or $pauseHook)){
                    Deny $actor 0
                    if($case[4]){$stopType::RefusalWaitPauseForTests=$case[4]}
                    $debug=[RooIndustriesProcessFixture]::SetDebug($false)
                    $stopType::BeforeKillForTests=[Action[int]]{param($Id) if($case[1] -eq 0){$actor.Kill()}elseif($case[1] -gt 0){[void]$go.Set()}}
                    if($refusalHook){$stopType::AfterRefusalForTests=[Action[int]]{param($Id) Start-Sleep -Milliseconds $case[2]}}
                    $result=[string]$stopType::Terminate($actor.Id,$handle,10000,[ref]$code)+' '+$code
                }elseif($opened -eq 'Running'){$result='no test hook'}
            }finally{
                $stopType::BeforeKillForTests=$null
                if($pauseHook){$stopType::RefusalWaitPauseForTests=0}
                if($refusalHook){$stopType::AfterRefusalForTests=$null}
                if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug);$debug=$null}
                if($handle){$handle.Dispose()}
            }
            $running=-not $actor.HasExited
            if($running){$actor.Kill()}
            [void]$actor.WaitForExit(5000);$go.Dispose();Release $actor
            Expect ($result -eq $case[3] -and ($case[1] -ge 0 -or $running)) ('A process that refuses the stop with Access is denied and '+$case[0]+' is reported as '+$case[3]+$(if($case[1] -lt 0){' and left running'})+': '+$result+$(if($running){', running'}))
        }
    }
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
        $issPath=Join-Path $PSScriptRoot '..\..\tools\release\SetupProcess.iss'
        $installer=[IO.File]::ReadAllText($issPath)
        $command=[regex]::Match($installer,'(?s)function CloseWindowlessCopy.*?-Command "(.*?)"'',').Groups[1].Value
        $command=[regex]::Replace($command,"'\s*\+\s*\r?\n\s*'",'').Replace("''","'")
        $savedScript=Join-Path $base 'saved-copy.ps1'
        $savedParameters='param([string]$Order,[int]$Target,[int]$Other,[string]$StopSource,[string]$StopHooks,'+
            '[string]$Fixture)'
        $savedBody=@'
if($Order -notin 'closed','helper cannot load'){Add-Type -Path $StopSource,$StopHooks}
if($Order -eq 'stop refused'){Add-Type -Path $Fixture}
Set-StopHooks 0 $(if($Order -like '*after the check'){$Target}else{0}) 0
if($Order -like 'listed slowly*'){[RooIndustries.Optimization.ProcessOutput.ProcessStop]::SlowExitForTests[$Target]=13000}
function Get-Process{
    if($Order -like 'listed slowly*'){Start-Sleep -Milliseconds 2700}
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
            'replaced after the check','listed slowly, ends 13 s after the request'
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
            Set-Content -LiteralPath $savedScript -Encoding ASCII -Value ($savedParameters,$helpers,$savedBody,$command)
            $otherId=if($other){$other.Id}else{0}
            $savedArgs=@($order,$copy.Id,$otherId,$stopSource,$stopHooks,$fixture)
            $env:ROO_INDUSTRIES_SETUP_APP=$copyExe
            $env:ROO_INDUSTRIES_SETUP_STOP=$stopFile
            try{& $shellExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $savedScript @savedArgs|Out-Null;$code=$LASTEXITCODE}
            finally{Remove-Item Env:\ROO_INDUSTRIES_SETUP_APP,Env:\ROO_INDUSTRIES_SETUP_STOP -ErrorAction SilentlyContinue}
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
    function Invoke-Core([string]$CoreAction){if($script:statusFails){throw 'The governor helper returned a failed response.'};@{hostRunning=$script:stillListed -or -not ($script:workerGone -or $script:worker.HasExited)}}
    $ping=Join-Path ([Environment]::SystemDirectory) 'PING.EXE'
    $ping32=Join-Path $env:SystemRoot 'SysWOW64\PING.EXE'
    $treeSource=Join-Path (Split-Path $PSScriptRoot -Parent) 'native\ProcessOutput\RooIndustriesProcessTree.cs'
    if(-not ('RooIndustries.Optimization.ProcessOutput.Launch' -as [type])){Add-Type -Path $treeSource}
    foreach($order in 'gone','at open','at kill','not confirmed','not confirmed, still listed','not confirmed, status fails','different process','refused','32-bit','still starting'){
        $script:workerGone=$false;$launch=$null;$stranger=$null;$script:stillListed=$order -eq 'not confirmed, still listed';$script:statusFails=$order -eq 'not confirmed, status fails'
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
        }
        function Get-Process([int]$Id,$ErrorAction){if($order -eq 'gone'){return Microsoft.PowerShell.Management\Get-Process -Id $Id -ErrorAction SilentlyContinue};if($order -eq 'at open'){End-Target $Id};$found}
        $status=@{hostRunning=$true};$thrown=$null
        try{& $workerKill}catch{$thrown=$_.Exception}
        finally{
            Remove-Item -LiteralPath Function:\Get-Process
            Set-StopHooks 0 0 0
            if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug);$debug=$null}
        }
        $script:stillListed=$false;$script:statusFails=$false
        $label='The governor fallback stop ('+$order+'): '+$thrown.Message
        switch($order){
            {$_ -in 'not confirmed, still listed','not confirmed, status fails'} {Expect (Win32 $thrown 1460) $label}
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
    . (Read-Function 'Invoke-GovernorSetup.ps1' 'Stop-Governors')
    function Request-GovernorStop($Stop){$Stop.state=$state;$Stop.wasRunning=$true;$Stop.clock=[pscustomobject]@{Elapsed=[TimeSpan]::FromSeconds(30)}}
    $forceStop={$stop=@(Stop-Governors @($Task))[0];if($stop.failure){throw $stop.failure}}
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
            'refused, then gone' {Expect ($null -eq $thrown -and $script:aliveReads -eq 2) $label}
            'refused, still alive' {Expect ((Win32 $thrown 5) -and -not $script:otherGovernor.HasExited) $label}
        }
    }
    Remove-Item -LiteralPath Function:\Test-Alive
    foreach($order in 'at kill','not confirmed','refused','already ending','no start time','gone, no start time','refused, then gone','no start time, then gone','refused, one error then gone','no start time, one error then gone'){
        $governor=Start-Held $hostExe @('wait')
        $row=Get-CimInstance Win32_Process -Filter ('ProcessId='+$governor.Id)
        $start=if($order -like '*no start time*'){$null}else{$row.CreationDate}
        $script:workerRow=[pscustomobject]@{ProcessId=$governor.Id;ExecutablePath=$hostExe;CommandLine=('"'+$hostExe+'" policy-run request');CreationDate=$start}
        $found=Microsoft.PowerShell.Management\Get-Process -Id $governor.Id
        switch($order){
            'at kill' {$found=Add-EndAtKill $found;Set-StopHooks 0 $governor.Id 0}
            'not confirmed' {$found=Add-NeverExits $found;Set-StopHooks 0 0 $governor.Id}
            {$_ -like 'refused*'} {Deny $governor 0;$debug=[RooIndustriesProcessFixture]::SetDebug($false)}
            'already ending' {
                Deny $governor 0x101000;$debug=[RooIndustriesProcessFixture]::SetDebug($false)
                $stopType::BeforeKillForTests=[Action[int]]{param($Id) if($Id -eq $governor.Id){$governor.Kill()}}
            }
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
            'refused' {Expect ((Win32 $thrown 5) -and -not $governor.HasExited) $label}
            'no start time' {Expect ($null -ne $thrown -and -not $governor.HasExited) $label}
            {$_ -like '*then gone'} {Expect ($null -eq $thrown) $label}
            default {Expect ($null -eq $thrown -and $governor.HasExited) $label}
        }
    }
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
    if($timed){
        $enderHost=Join-Path $base 'ender-host\Optimizer.Host.exe';[void][IO.Directory]::CreateDirectory((Split-Path $enderHost));Copy-Item -LiteralPath $ender -Destination $enderHost
        $signals=@(1,2|ForEach-Object {'roo-industries-mixed-'+[Guid]::NewGuid().ToString('N')})
        $events=@($signals|ForEach-Object {[Threading.EventWaitHandle]::new($false,[Threading.EventResetMode]::ManualReset,$_)})
        $refuser=Start-Held $enderHost @($signals[0],1200)
        $accepter=Start-Held $enderHost @($signals[1],0)
        $script:pairRows=@($refuser,$accepter|ForEach-Object {$cim=CimCmdlets\Get-CimInstance Win32_Process -Filter ('ProcessId='+$_.Id);[pscustomobject]@{ProcessId=$_.Id;Name='Optimizer.Host.exe';ExecutablePath=$enderHost;CommandLine=('"'+$enderHost+'" policy-run request');CreationDate=$cim.CreationDate}})
        $script:listings=0;$global:RooIndustriesKillTimes=@{}
        function Get-Process([string]$Name,$ErrorAction){$refuser,$accepter|ForEach-Object {[Diagnostics.Process]::GetProcessById($_.Id)}}
        function Get-CimInstance{
            $script:listings++
            if($script:listings -eq 1){return $script:pairRows}
            if(-not $refuser.HasExited){$script:pairRows[0]}
            $asked=$global:RooIndustriesKillTimes[$accepter.Id]
            if($null -eq $asked -or $script:leftoverClock.ElapsedMilliseconds-$asked -lt 9300){$script:pairRows[1]}
        }
        Deny $refuser 0x101000;$debug=[RooIndustriesProcessFixture]::SetDebug($false)
        $stopType::SlowExitForTests[$accepter.Id]=9300
        $stopType::BeforeKillForTests=[Action[int]]{param($Id) $global:RooIndustriesKillTimes[$Id]=$script:leftoverClock.ElapsedMilliseconds;if($Id -eq $refuser.Id){[void]$events[0].Set()}}
        $shippedHost=$hostExe;$hostExe=$enderHost
        $script:leftoverClock=[Diagnostics.Stopwatch]::StartNew();$thrown=$null
        try{Stop-Leftovers @()}catch{$thrown=$_.Exception}
        finally{
            $script:leftoverClock.Stop();$hostExe=$shippedHost
            $stopType::SlowExitForTests.Clear()
            Remove-Item -LiteralPath Function:\Get-Process,Function:\Get-CimInstance
            Set-StopHooks 0 0 0
            [RooIndustriesProcessFixture]::RestoreDebug($debug);$debug=$null
        }
        $spent=$script:leftoverClock.ElapsedMilliseconds
        $times=@($refuser,$accepter|ForEach-Object {$global:RooIndustriesKillTimes[$_.Id]})
        $spread=if($null -notin $times){[int]($times[1]-$times[0])}else{-1}
        Expect ($null -eq $thrown -and $spread -ge 0 -and $spread -lt 500 -and $accepter.HasExited -and $refuser.WaitForExit(5000)) ('A refused stop does not hold up the next one (one refuses and exits 1.2 s later, the other exits 9.3 s after its request): second request after '+$spread+' ms, done in '+$spent+' ms '+$thrown.Message)
        foreach($started in $refuser,$accepter){if(-not $started.HasExited){$started.Kill()};[void]$started.WaitForExit(5000);Release $started}
        $events|ForEach-Object {$_.Dispose()}
        $refusers=@(1..11|ForEach-Object {Start-Held $standIn @('wait')})
        $targets=@($refusers|ForEach-Object {[pscustomobject]@{processId=$_.Id;created=$_.StartTime;precision=1;image=$standIn}})
        $refusers|ForEach-Object {Deny $_ 0x101000}
        $debug=[RooIndustriesProcessFixture]::SetDebug($false)
        $clock=[Diagnostics.Stopwatch]::StartNew()
        try{$outcomes=@(Stop-RooIndustriesProcesses $targets 10000)}
        finally{$clock.Stop();[RooIndustriesProcessFixture]::RestoreDebug($debug);$debug=$null}
        $refused=@($outcomes|Where-Object {$_.result -eq 'Error' -and $_.code -eq 5}).Count
        $running=@($refusers|Where-Object {-not $_.HasExited}).Count
        Expect ($refused -eq 11 -and $running -eq 11 -and $clock.ElapsedMilliseconds -lt 3000) ('Eleven processes that each keep refusing the stop come back as eleven errors after one shared wait: '+$refused+' errors, '+$running+' still running, '+$clock.ElapsedMilliseconds+' ms')
        foreach($started in $refusers){$started.Kill();[void]$started.WaitForExit(5000);Release $started}
        $lateSignal='roo-industries-late-'+[Guid]::NewGuid().ToString('N')
        $lateGo=[Threading.EventWaitHandle]::new($false,[Threading.EventResetMode]::ManualReset,$lateSignal)
        $latePair=@((Start-Held $ender @($lateSignal,800)),(Start-Held $standIn @('wait')))
        $targets=@($latePair|ForEach-Object {[pscustomobject]@{processId=$_.Id;created=$_.StartTime;precision=1;image=$_.Path}})
        $latePair|ForEach-Object {Deny $_ 0x101000}
        $debug=[RooIndustriesProcessFixture]::SetDebug($false)
        $stopType::AfterOpenForTests=[Action[int]]{param($Id) if($Id -eq $latePair[0].Id){Start-Sleep -Milliseconds 700}}
        $stopType::BeforeKillForTests=[Action[int]]{param($Id) if($Id -eq $latePair[0].Id){[void]$lateGo.Set()}}
        try{$outcomes=@(Stop-RooIndustriesProcesses $targets 1000)}
        finally{$stopType::AfterOpenForTests=$null;$stopType::BeforeKillForTests=$null;[RooIndustriesProcessFixture]::RestoreDebug($debug);$debug=$null}
        $results=@($outcomes|ForEach-Object {[string]$_.result+' '+$_.code})
        Expect ($results[0] -eq 'Gone 0' -and $results[1] -eq 'Error 5' -and -not $latePair[1].HasExited) ('A refusal keeps its own second after the batch spent its wait before the request (one exits 0.8 s after refusing, one keeps running): '+($results -join ', '))
        foreach($started in $latePair){if(-not $started.HasExited){$started.Kill()};[void]$started.WaitForExit(5000);Release $started}
        $lateGo.Dispose()
        $setupTree=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Invoke-GovernorSetup.ps1'),[ref]$null,[ref]$null)
        $setupFunctions=@($setupTree.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst]},$false)|ForEach-Object {$_.Extent.Text}) -join "`n"
        $setupActions=$setupTree.Find({param($n)$n -is [Management.Automation.Language.SwitchStatementAst] -and $n.Condition.Extent.Text -eq '$Action'},$true)
        foreach($first in 'another Windows user','the current Windows user'){foreach($action in 'Suspend','Remove'){
            $body=@($setupActions.Clauses|Where-Object {$_.Item1.Value -eq $action})[0].Item2.Extent.Text
            $users=@(1,2|ForEach-Object {
                $governor=Start-Held $hostExe @('wait')
                $root=Join-Path $base ('user-'+$action+'-'+$_);[void][IO.Directory]::CreateDirectory($root)
                [IO.File]::WriteAllText((Join-Path $root 'host.json'),(@{owner=@{machine='';userSid=''};host=(Identity $governor)}|ConvertTo-Json))
                [pscustomobject]@{governor=$governor;task=[pscustomobject]@{taskName=('governor-'+$_);taskPath='\';description='';userSid=('S-1-5-21-1-1-1-100'+$_);policyRoot=$root;enabled=$true;trusted=$true}}
            })
            $me='S-1-5-21-1-1-1-500';$own=$first -eq 'the current Windows user'
            if($own){$users[0].task.userSid=$me}
            $ownHost=Identity $users[0].governor
            $log=[Collections.Generic.List[string]]::new();$reads=@{};$script:taskReads=0;$script:statusReads=0;$script:usersClock=[Diagnostics.Stopwatch]::StartNew();$global:RooIndustriesKillTimes=@{}
            Deny $users[0].governor 0x101000;$debug=[RooIndustriesProcessFixture]::SetDebug($false)
            $stopType::BeforeKillForTests=[Action[int]]{param($Id) $global:RooIndustriesKillTimes[$Id]=$script:usersClock.ElapsedMilliseconds}
            try{
                & {
                    . ([scriptblock]::Create($setupFunctions))
                    $hostExe=if($own){$standIn}else{Join-Path $base 'no-host.exe'};$workerScript=$hostExe
                    function Write-Log([string]$Text){$log.Add($Text)}
                    function Get-GovernorTasks{$script:taskReads++;if($script:taskReads -eq 1){$users.task}}
                    function Test-WatchdogRegistered{$true}
                    function Save-Records{}
                    function Save-SetupFile{}
                    function Disable-ScheduledTask($TaskName,$TaskPath){}
                    function Stop-ScheduledTask($TaskName,$TaskPath,$ErrorAction){}
                    function Get-ScheduledTask($TaskName,$TaskPath,$ErrorAction){}
                    function Invoke-Host([string]$HostAction){
                        if($HostAction -eq 'policy-status'){$script:statusReads++}
                        [pscustomobject]@{secured=$true;messages=@();hostRunning=($HostAction -eq 'policy-status' -and $script:statusReads -eq 1);state=[pscustomobject]@{status='running';host=$ownHost}}
                    }
                    function Invoke-Worker([string]$WorkerAction,[string]$PolicyRoot){[void](Stop-RooIndustriesProcess $ownHost.processId $ownHost.creationTimeFileTimeUtc 1 $ownHost.executablePath 10000)}
                    function Read-SetupJson([string]$Path){[IO.File]::ReadAllText($Path)|ConvertFrom-Json}
                    function Test-Alive($Identity){$id=[int]$Identity.processId;$reads[$id]=1+$reads[$id];$reads[$id] -ne $(if($own -and $id -eq $users[0].governor.Id){1}else{2}) -and @($users.governor|Where-Object {$_.Id -eq $id -and -not $_.HasExited}).Count -gt 0}
                    function Stop-Leftovers{}
                    function Remove-Watchdog{}
                    function Get-Workers{}
                    . ([scriptblock]::Create($body.Substring(1,$body.Length-2)))
                }
            }
            finally{
                $script:usersClock.Stop();$stopType::BeforeKillForTests=$null
                [RooIndustriesProcessFixture]::RestoreDebug($debug);$debug=$null
            }
            $times=@($users.governor|ForEach-Object {$global:RooIndustriesKillTimes[$_.Id]})
            $spread=if($null -notin $times){[int]($times[1]-$times[0])}else{-1}
            $failures=@($log|Where-Object {$_ -like 'Could not stop the governor*'}).Count
            Expect ($spread -ge 0 -and $spread -lt 300 -and $failures -eq 1 -and $users[1].governor.WaitForExit(5000) -and -not $users[0].governor.HasExited) ('Setup asks every governor to stop before it settles a refusal ('+$action+', '+$first+' refuses first): second request after '+$spread+' ms, '+$failures+' reported')
            foreach($started in $users.governor){if(-not $started.HasExited){$started.Kill()};[void]$started.WaitForExit(5000);Release $started}
        }}
    }
    $loadCheck=Join-Path $base 'stop-helper-load.ps1'
    Set-Content -LiteralPath $loadCheck -Encoding ASCII -Value @'
param([string]$Setup,[string]$Common,[string]$Scenario,[string]$Worker,[string]$Hooks,[string]$Fixture,[string]$Policy)
$ErrorActionPreference='Stop'
. $Common
if($Scenario -eq 'refused'){Microsoft.PowerShell.Utility\Add-Type -Path $Fixture}
$ast=[Management.Automation.Language.Parser]::ParseFile($Setup,[ref]$null,[ref]$null)
foreach($node in $ast.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Stop-GovernorIdentity','Stop-GovernorProcess','Stop-Leftovers','Get-Workers','Get-GovernorArguments','Save-SetupFile','Save-SetupFileByMove','Stop-Governors'},$true)){
    $text=$node.Extent.Text
    if($Scenario -eq 'two-slow'){$text=$text.Replace('[Diagnostics.Process]::GetProcessById(','Get-FixtureProcess (')}
    . ([scriptblock]::Create($text))
}
function Request-GovernorStop($Stop){$Stop.state=$state;$Stop.wasRunning=$true;$Stop.clock=[pscustomobject]@{Elapsed=[TimeSpan]::FromSeconds(30)}}
$forceStop={$stop=@(Stop-Governors @($Task))[0];if($stop.failure){throw $stop.failure}}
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
    'two-slow' {
        function Add-Type{throw 'The compiler could not write its output'}
        $script:clock=[Diagnostics.Stopwatch]::StartNew();$script:kills=@();$script:doubles=@{}
        $now=[datetime]::Now.Ticks;$script:fixtureStart=[datetime]::new($now-($now%10000),[DateTimeKind]::Local);$script:fixturePath=$Worker
        foreach($id in 910001,910002){
            $double=[pscustomobject]@{Id=$id;ProcessName='Optimizer.Host';Path=$script:fixturePath;StartTime=$script:fixtureStart;Handle=[IntPtr]::new(1);KilledAt=$null}
            Add-Member -InputObject $double -MemberType ScriptMethod -Name Kill -Value {$this.KilledAt=$script:clock.ElapsedMilliseconds;$script:kills+=@($script:clock.ElapsedMilliseconds)}
            Add-Member -InputObject $double -MemberType ScriptMethod -Name WaitForExit -Value {param($ms)
                if($null -eq $this.KilledAt){Microsoft.PowerShell.Utility\Start-Sleep -Milliseconds $ms;return $false}
                $left=$this.KilledAt+5800-$script:clock.ElapsedMilliseconds
                if($left -le 0){return $true}
                if($left -gt $ms){Microsoft.PowerShell.Utility\Start-Sleep -Milliseconds $ms;return $false}
                Microsoft.PowerShell.Utility\Start-Sleep -Milliseconds $left;$true}
            Add-Member -InputObject $double -MemberType ScriptMethod -Name Dispose -Value {}
            $script:doubles[$id]=$double
        }
        function Get-FixtureProcess([int]$Id){if(-not $script:doubles.ContainsKey($Id)){throw [ArgumentException]::new('No process')};$script:doubles[$Id]}
        function Get-Process{$script:doubles.Values}
        function Get-CimInstance{foreach($d in $script:doubles.Values){if($null -eq $d.KilledAt -or $script:clock.ElapsedMilliseconds-$d.KilledAt -lt 5800){[pscustomobject]@{ProcessId=$d.Id;Name='Optimizer.Host.exe';ExecutablePath=$script:fixturePath;CommandLine=('"'+$script:fixturePath+'" policy-run request');CreationDate=$script:fixtureStart}}}}
        $script:clock.Restart()
        $out.leftovers=try{Stop-Leftovers @();'completed'}catch{'threw '+$_.Exception.Message}
        $out.elapsed=$script:clock.ElapsedMilliseconds
        $out.kills=@($script:kills)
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
}
$out|ConvertTo-Json -Compress
'@
    $loadWorker=Join-Path $base 'load-host\Optimizer.Host.exe';[void][IO.Directory]::CreateDirectory((Split-Path $loadWorker));Copy-Item -LiteralPath $standIn -Destination $loadWorker
    function Invoke-LoadCheck([string]$Scenario){
        $text=(& $shellExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $loadCheck -Setup (Join-Path $PSScriptRoot 'Invoke-GovernorSetup.ps1') -Common (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1') -Scenario $Scenario -Worker $loadWorker -Hooks $stopHooks -Fixture $fixture -Policy (Join-Path $PSScriptRoot 'Invoke-ProcessPolicyWorker.ps1')) -join ''
        try{$text|ConvertFrom-Json}catch{[pscustomobject]@{leftovers=$text;crossUser=$text}}
    }
    $gone=Invoke-LoadCheck 'gone'
    Expect ([string]$gone.leftovers -like 'completed*') ('Leftover cleanup whose stop helper cannot load still decides from the next listing: '+$gone.leftovers)
    Expect ([string]$gone.crossUser -like 'completed*') ('The other-user force-stop whose stop helper cannot load still rechecks the worker: '+$gone.crossUser)
    $verified=Invoke-LoadCheck 'verified'
    Expect ([string]$verified.leftovers -eq 'completed' -and $verified.leftoversEnded) ('Leftover cleanup still ends a verified governor when the stop helper cannot load: '+$verified.leftovers+' (ended '+$verified.leftoversEnded+')')
    Expect ([string]$verified.crossUser -eq 'threw The compiler could not write its output' -and -not $verified.crossUserEnded) ('The other-user stop fails at the same compile as the stop request write: '+$verified.crossUser+' (ended '+$verified.crossUserEnded+')')
    $refused=Invoke-LoadCheck 'refused'
    Expect ([string]$refused.leftovers -like 'threw*' -and -not $refused.leftoversEnded -and [string]$refused.crossUser -like 'threw*' -and -not $refused.crossUserEnded) ('A governor that refuses to end while the stop helper cannot load is reported and left running: leftovers '+$refused.leftovers+', other user '+$refused.crossUser)
    $twoSlow=Invoke-LoadCheck 'two-slow'
    $killSpread=if(@($twoSlow.kills).Count -eq 2){[int]($twoSlow.kills[1]-$twoSlow.kills[0])}else{-1}
    Expect ([string]$twoSlow.leftovers -eq 'completed' -and $twoSlow.elapsed -lt 7500 -and $killSpread -ge 0 -and $killSpread -lt 500) ('Without the stop helper, leftover cleanup asks both governors to end before it waits (each takes 5.8 s): second kill after '+$killSpread+' ms, done in '+$twoSlow.elapsed+' ms: '+$twoSlow.leftovers)
    $policy=Invoke-LoadCheck 'policy'
    Expect ([string]$policy.policy -eq 'completed' -and $policy.ended -and $policy.recovered -eq 1) ('Without the stop helper, the policy worker still ends its governor and restores settings: '+$policy.policy+' (ended '+$policy.ended+', recovery runs '+$policy.recovered+')')
    $policyTimeout=Invoke-LoadCheck 'policy-timeout'
    Expect ([string]$policyTimeout.policy -eq 'completed' -and $policyTimeout.ended -and $policyTimeout.recovered -eq 1) ('A governor that exits just after the force-stop wait times out still gets its settings restored once: '+$policyTimeout.policy+' (ended '+$policyTimeout.ended+', recovery runs '+$policyTimeout.recovered+')')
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
