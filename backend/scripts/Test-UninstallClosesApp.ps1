$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
$failed=[Collections.Generic.List[string]]::new()
function Check([bool]$Passed,[string]$Message){if(-not $Passed){throw $Message};Write-Output ('PASS '+$Message)}
function Expect([bool]$Passed,[string]$Message){
    if($Passed){Write-Output ('PASS '+$Message);return}
    Write-Output ('FAIL '+$Message)
    $failed.Add($Message)
}
# Uninstall cleanup (Invoke-ProtectedGameSession.ps1 -Action RemoveAll) closes the app and the helpers it runs its scripts with,
# and leaves alone programs the user opened from it. A disposable install folder holds a stand-in app that starts a PowerShell
# helper, a helper inside the install folder and a tool outside it.
if(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){Write-Output 'SKIP Uninstall cleanup needs administrator rights';return}
$hostDirectory=Join-Path (Split-Path $PSScriptRoot -Parent) 'bin\optimizer'
if(-not (Test-Path -LiteralPath (Join-Path $hostDirectory 'Optimizer.Host.dll'))){Write-Output 'SKIP The native helper is not built; run Build-OptimizerHost.ps1 first';return}
$base=Join-Path (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Temp') ('roo-industries-uninstall-close-'+[Guid]::NewGuid().ToString('N'))
$install=Join-Path $base 'install';$outside=Join-Path $base 'tool';$operations=Join-Path $base 'operations'
$validation=(Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..\tools\validation\ProcessOutput')).Path
$fixture=Join-Path $validation 'RooIndustriesProcessFixture.cs'
$stopSource=Join-Path (Split-Path $PSScriptRoot -Parent) 'native\ProcessOutput\RooIndustriesProcessStop.cs'
$stopHooks=Join-Path $validation 'RooIndustriesProcessStopHooks.cs'
if(-not (Test-Path -LiteralPath $stopSource)){$stopSource=''}
if(-not ('RooIndustriesProcessFixture' -as [type])){Add-Type -Path $fixture}
if($stopSource){Add-Type -Path $stopSource,$stopHooks}
$helpers=[IO.File]::ReadAllText((Join-Path $validation 'ProcessStopTest.Common.ps1'))
. ([scriptblock]::Create($helpers))
# Each process is held open while the check runs, so its number can't go to another program before cleanup.
$job=[RooIndustriesProcessFixture]::Job()
$held=[Collections.Generic.List[Diagnostics.Process]]::new()
function Start-Held([string]$File,[string[]]$Arguments){
    $started=Start-Process -FilePath $File -ArgumentList $Arguments -WindowStyle Hidden -PassThru
    [RooIndustriesProcessFixture]::Assign($job,$started.get_Handle())
    $held.Add($started)
    Wait-Loaded $started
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
    foreach($folder in (Join-Path $install 'backend\scripts'),(Join-Path $install 'app'),$outside,$operations){[IO.Directory]::CreateDirectory($folder)|Out-Null}
    foreach($script in 'Invoke-ProtectedGameSession.ps1','BrandCompatibility.Common.ps1'){Copy-Item -LiteralPath (Join-Path $PSScriptRoot $script) -Destination (Join-Path $install ('backend\scripts\'+$script))}
    if($stopSource){
        $nativeCopy=Join-Path $install 'backend\native\ProcessOutput'
        [IO.Directory]::CreateDirectory($nativeCopy)|Out-Null
        Copy-Item -LiteralPath $stopSource -Destination $nativeCopy
    }
    $standIn=Join-Path $base 'stand-in.exe'
    Add-Type -OutputType ConsoleApplication -OutputAssembly $standIn -TypeDefinition @'
using System; using System.Diagnostics; using System.IO;
public static class StandIn {
    static void Start(string file, string arguments) { Process.Start(new ProcessStartInfo(file, arguments) { UseShellExecute = false, CreateNoWindow = true }).Dispose(); }
    public static void Main(string[] args) {
        if (args.Length < 3) { System.Threading.Thread.Sleep(600000); return; }
        while (!File.Exists(args[1])) System.Threading.Thread.Sleep(20);
        Start(Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe"), "-NoProfile -NonInteractive -Command Start-Sleep -Seconds 600");
        for (int i = 2; i < args.Length; i++) Start(args[i], "wait");
        File.WriteAllText(args[0], "ready");
        System.Threading.Thread.Sleep(600000);
    }
}
'@
    $app=Join-Path $install 'app\RooIndustries.OptimizationSuite.App.exe';$helper=Join-Path $install 'app\stand-in-helper.exe';$tool=Join-Path $outside 'stand-in-tool.exe'
    $orders=[ordered]@{'listed'='helper-listed.exe';'opened'='helper-opened.exe';'ending'='helper-ending.exe'}
    foreach($copy in @($app,$helper,$tool)+@($orders.Values|ForEach-Object {Join-Path $install ('app\'+$_)})){Copy-Item -LiteralPath $standIn -Destination $copy}
    $ready=Join-Path $base 'ready.txt';$go=Join-Path $base 'go.txt';$helperCount=10
    $children=@(@($helper)*$helperCount)+@($orders.Values|ForEach-Object {Join-Path $install ('app\'+$_)})+@($tool)
    $process=Start-Held $app (@('"'+$ready+'"','"'+$go+'"')+@($children|ForEach-Object {'"'+$_+'"'}))
    [IO.File]::WriteAllText($go,'go')
    $deadline=[DateTime]::UtcNow.AddSeconds(30);while(-not (Test-Path -LiteralPath $ready) -and [DateTime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 200}
    Check (Test-Path -LiteralPath $ready) 'The stand-in app started its helpers and the tool'
    function Hold($Child){
        if(-not $Child){return $null}
        try{$open=[Diagnostics.Process]::GetProcessById([int]$Child.ProcessId);[void]$open.get_Handle()}catch{return $null}
        $live=$open.get_StartTime().ToUniversalTime().ToFileTimeUtc()
        if($live-$live%10 -ne $Child.CreationDate.ToUniversalTime().ToFileTimeUtc()){$open.Dispose();return $null}
        $held.Add($open);return $open
    }
    $rows=@(Get-CimInstance Win32_Process -Filter ('ParentProcessId='+$process.Id))
    $shell=Hold @($rows|Where-Object {$_.Name -eq 'powershell.exe'})[0];$outsideTool=Hold @($rows|Where-Object {$_.ExecutablePath -ieq $tool})[0]
    $samples=@($rows|Where-Object {$_.ExecutablePath -ieq $helper}|ForEach-Object {Hold $_})
    $targets=[ordered]@{}
    foreach($order in $orders.Keys){$targets[$order]=@($rows|Where-Object {$_.Name -eq $orders[$order]})[0]}
    Check ($shell -and $outsideTool -and $samples.Count -eq $helperCount -and @($targets.Values|Where-Object {-not $_}).Count -eq 0) 'The stand-in app has a PowerShell helper, its helpers in the install folder and a tool outside it'
    $strangers=@(50,1000|ForEach-Object {[pscustomobject]@{offset=$_;process=(Start-Held $helper @('wait'))}})
    $race=Join-Path $base 'exit-race.ps1'
    $raceParameters='param([string]$Script,[string]$Fixture,[string]$StopSource,[string]$StopHooks,[int]$Listed,[int]$Opened,[int]$Ending,[int]$AppId,[string]$Strangers,[string]$Operations,[string]$HostDirectory)'
    $raceBody=@'
Add-Type -Path $Fixture
if($StopSource){Add-Type -Path $StopSource,$StopHooks}
Set-StopHooks $Opened $Ending 0
$shifted=@($Strangers -split ','|ForEach-Object {$pair=$_ -split ':';@{id=[int]$pair[0];offset=[int]$pair[1]}})
function Get-CimInstance {
    $rows=@(CimCmdlets\Get-CimInstance @args)
    if($Listed){End-Target $Listed;Wait-Gone $Listed}
    $rows|Where-Object {$_.ProcessId -notin $shifted.id}
    foreach($stranger in $shifted){
        $real=@($rows|Where-Object {$_.ProcessId -eq $stranger.id})[0]
        [pscustomobject]@{ProcessId=$real.ProcessId;ParentProcessId=$AppId;CreationDate=$real.CreationDate.AddMilliseconds(-$stranger.offset);ExecutablePath=$real.ExecutablePath;Name=$real.Name;CommandLine=$real.CommandLine}
    }
}
function Get-Process([int]$Id,$ErrorAction) {
    $found=Microsoft.PowerShell.Management\Get-Process -Id $Id -ErrorAction SilentlyContinue
    if($found -and $Id -eq $Opened){End-Target $Id}
    if($found -and $Id -eq $Ending){$found=Add-EndAtKill $found}
    $found
}
& $Script -Action RemoveAll -OperationsRoot $Operations -HostDirectory $HostDirectory -ConfirmApply
'@
    Set-Content -LiteralPath $race -Encoding ASCII -Value ($raceParameters,$helpers,$raceBody)
    $cleanup=Join-Path $install 'backend\scripts\Invoke-ProtectedGameSession.ps1'
    $shellExe=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    $strangerList=@($strangers|ForEach-Object {[string]$_.process.Id+':'+$_.offset}) -join ','
    $stopArgs=if($stopSource){@('-StopSource',$stopSource,'-StopHooks',$stopHooks)}else{@()}
    $raceArgs=@('-Fixture',$fixture)+$stopArgs+@('-Listed',$targets['listed'].ProcessId,'-Opened',$targets['opened'].ProcessId,'-Ending',$targets['ending'].ProcessId)
    $raceArgs+=@('-AppId',$process.Id,'-Strangers',$strangerList,'-Operations',$operations,'-HostDirectory',$hostDirectory)
    $output=@(& $shellExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $race -Script $cleanup @raceArgs) -join "`n"
    $exit=$LASTEXITCODE
    $result=$output|ConvertFrom-Json
    $refused=@($result.data.sessions|Where-Object {$_.status -eq 'failed'})
    Expect ($process.WaitForExit(15000) -and @($refused|Where-Object {$_.process -eq 'RooIndustries.OptimizationSuite.App.exe'}).Count -eq 0) 'Uninstall cleanup closes the app'
    Expect ($shell.WaitForExit(15000)) 'It closes the PowerShell helper the app started'
    foreach($order in $orders.Keys){
        $name=$orders[$order];$entry=@($refused|Where-Object {$_.process -eq $name})
        Expect ($entry.Count -eq 0 -and [RooIndustriesProcessFixture]::Gone($targets[$order].ProcessId)) ('A helper that ends by itself '+$order+' counts as closed ('+(@($entry.error) -join '; ')+')')
    }
    $open=@($samples|Where-Object {-not $_.WaitForExit(15000)})
    Expect ($open.Count -eq 0 -and @($refused|Where-Object {$_.process -eq 'stand-in-helper.exe'}).Count -eq 0) ('Each helper matches its listed creation time and image, and is closed ('+$open.Count+' left)')
    foreach($stranger in $strangers){Expect (-not $stranger.process.HasExited) ('A different process holding a helper ID, started '+$stranger.offset+' ms later, is left running')}
    Expect (-not $outsideTool.HasExited) 'It leaves a program the user opened from the app running'
    Expect ($exit -eq 0 -and $result.status -eq 'completed') ('Uninstall cleanup completes (exit '+$exit+': '+(@($result.data.sessions)|ConvertTo-Json -Compress -Depth 5)+')')

    $iss=[IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\tools\release\RooIndustries.OptimizationSuite.iss'))
    $text=[regex]::Match($iss,"(?s)function CloseSavedSettingsCopy.*?-Command `"(.*?)`"',").Groups[1].Value
    $text=$text.Replace("' + ChangeFileExt('{#AppExe}', '') + '",'SAVED-NAME').Replace("' + AppPath + '",'SAVED-PATH').Replace("' + StopSource + '",'SAVED-STOP').Replace('{#AppExe}','saved-settings-copy.exe').Replace("''","'")
    $copyExe=Join-Path $base 'saved-settings-copy.exe';Copy-Item -LiteralPath $standIn -Destination $copyExe
    $savedScript=Join-Path $base 'saved-copy.ps1'
    $elsewhere=Join-Path $base 'elsewhere\saved-settings-copy.exe';[void][IO.Directory]::CreateDirectory((Split-Path $elsewhere));Copy-Item -LiteralPath $standIn -Destination $elsewhere
    $linked=Link $copyExe (Join-Path $base 'linked\saved-settings-copy.exe')
    $savedParameters='param([string]$Order,[int]$Target,[int]$Other,[string]$Fixture,[string]$StopSource,[string]$StopHooks,[string]$StopFile)'
    $savedBody=@'
if($Order -in 'refused','unreadable'){Add-Type -Path $Fixture;[void][RooIndustriesProcessFixture]::SetDebug($false)}
if($StopSource -and $Order -notin 'production loader','missing loader'){Add-Type -Path $StopSource,$StopHooks}
if($Order -eq 'identity fails'){[RooIndustries.Optimization.ProcessOutput.ProcessStop]::IdentityFailureForTests=13}
Set-StopHooks $(if($Order -in 'outside vanishes','gone at open'){$Target}else{0}) $(if($Order -eq 'ends at kill'){$Target}else{0}) $(if($Order -eq 'not confirmed'){$Target}else{0})
$candidates=@($Target)+@(if($Other){$Other})
function Get-CimInstance{
    foreach($id in $candidates){
        $row=CimCmdlets\Get-CimInstance Win32_Process -Filter ('ProcessId='+$id)
        if($id -ne $Target -or $Order -notin 'no start time','no image','reused'){$row;continue}
        $image=if($Order -eq 'no image'){$null}else{$row.ExecutablePath}
        $start=switch($Order){'no start time'{$null};'reused'{$row.CreationDate.AddSeconds(-5)};default{$row.CreationDate}}
        [pscustomobject]@{ProcessId=$row.ProcessId;Name=$row.Name;ExecutablePath=$image;CreationDate=$start}
    }
}
function Get-Process([string]$Name,[int]$Id,$ErrorAction){
    if($Id){return Microsoft.PowerShell.Management\Get-Process -Id $Id -ErrorAction SilentlyContinue}
    foreach($id in $candidates){
        $candidate=[Diagnostics.Process]::GetProcessById($id)
        if($Order -eq 'ends at kill'){$candidate=Add-EndAtKill $candidate}
        if($Order -eq 'not confirmed'){$candidate=Add-NeverExits $candidate}
        $candidate
    }
}
'@
    $payload=$text.Replace('SAVED-PATH',$copyExe).Replace("'SAVED-STOP'",'$StopFile')
    Set-Content -LiteralPath $savedScript -Encoding ASCII -Value ($savedParameters,$helpers,$savedBody,$payload)
    $counted=$iss.Contains('(Code >= 4096)')
    function Closed([long]$Code){if(-not $counted){return $Code -gt 0};$Code -ge 4096 -and ($Code-4096)%256 -gt 0 -and [Math]::Floor(($Code-4096)/256) -eq 0}
    foreach($order in 'closed','production loader','missing loader','outside vanishes','gone at open','reused','ends at kill','no start time','no image','refused','not confirmed','unreadable','outside live','identity fails'){
        $copy=Start-Held $(if($order -eq 'outside vanishes'){$elsewhere}else{$copyExe}) @('wait');$other=$null
        if($order -eq 'refused'){Deny $copy 0x101410}
        if($order -eq 'unreadable'){$other=$copy;Deny $other 0;$copy=Start-Held $copyExe @('wait')}
        if($order -eq 'no image'){$other=Start-Held $copyExe @('wait')}
        if($order -eq 'outside live'){$other=Start-Held $elsewhere @('wait')}
        if($order -eq 'identity fails'){$other=Start-Held $linked @('wait')}
        $savedArgs=@('-Order',$order,'-Target',$copy.Id,'-Other',$(if($other){$other.Id}else{0}),'-Fixture',$fixture)+$stopArgs
        $stopFile=if($order -eq 'missing loader'){Join-Path $base 'missing-loader.cs'}else{$stopSource}
        if($stopFile){$savedArgs+=@('-StopFile',$stopFile)}
        $ErrorActionPreference='Continue'
        try{& $shellExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $savedScript @savedArgs 2>$null|Out-Null;$code=$LASTEXITCODE}
        finally{$ErrorActionPreference='Stop'}
        $wanted=$order -in 'closed','production loader','gone at open','reused','ends at kill','no image','outside live'
        $kept=switch($order){{$_ -in 'missing loader','reused','no start time'}{$copy};{$_ -in 'outside live','identity fails'}{$other};default{$null}}
        $exactCode=switch($order){'outside vanishes'{4096};{$_ -in 'gone at open','reused','outside live'}{4097};'identity fails'{4353};default{$null}}
        $ended=-not $wanted -or (($copy -eq $kept -or $copy.WaitForExit(5000)) -and (-not $other -or $other -eq $kept -or $other.WaitForExit(5000)))
        $exact=(-not $kept -or -not $kept.HasExited) -and ($null -eq $exactCode -or $code -eq $exactCode)
        Expect ((Closed $code) -eq $wanted -and $ended -and $exact) ('Setup counts the saved-settings copy as closed only when it ended ('+$order+': exit '+$code+')')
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
            try{$result=Stop-RooIndustriesProcess $probe.Id $created 1 $case[2] 10000}catch{$thrown=$_.Exception}
            Expect ($null -eq $thrown -and [string]$result -eq 'Stopped' -and $probe.WaitForExit(5000)) ('A process started through a '+$case[0]+' path matches its expected image ('+$thrown.Message+')')
        }
    }
    finally{& subst.exe ($drive+':') /d|Out-Null;$drive=$null}
    $identityProbe=Join-Path $base 'identity-probe.exe';Copy-Item -LiteralPath $standIn -Destination $identityProbe
    $probeLink=Link $identityProbe (Join-Path $base 'linked\identity-probe.exe')
    foreach($case in @(@('a different file',$spelled,0),@('a file that cannot be opened',(Join-Path $base 'missing-image.exe'),2),@('its own file whose identity read fails with Windows error 13',$probeLink,13))){
        $probe=Start-Held $identityProbe @('wait')
        $created=$probe.get_StartTime().ToUniversalTime().ToFileTimeUtc()
        $thrown=$null;$result=$null;$failing=$false
        try{
            if($case[2] -eq 13){[RooIndustries.Optimization.ProcessOutput.ProcessStop]::IdentityFailureForTests=13;$failing=$true}
            $result=Stop-RooIndustriesProcess $probe.Id $created 1 $case[1] 10000
        }
        catch{$thrown=$_.Exception}
        finally{if($failing){[RooIndustries.Optimization.ProcessOutput.ProcessStop]::IdentityFailureForTests=0}}
        $reported=if($case[2]){Win32 $thrown $case[2]}else{$null -eq $thrown -and [string]$result -eq 'Different'}
        Expect ($reported -and -not $probe.HasExited) ('A live process checked against '+$case[0]+' keeps running and is reported as '+$(if($case[2]){'Windows error '+$case[2]}else{'a different process'})+' ('+$result+$thrown.Message+')')
    }

    $workerKill=(Read-Function 'Invoke-ProcessPolicyWorker.ps1' 'Stop-Worker').Ast.Find({param($n)$n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '& $same $status'},$true)
    $workerKill=[scriptblock]::Create($workerKill.Extent.Text)
    $same={param($Live) $Live.hostRunning -eq $true}
    function Invoke-Core([string]$CoreAction){@{hostRunning=-not ($script:workerGone -or $script:worker.HasExited)}}
    $ping=Join-Path ([Environment]::SystemDirectory) 'PING.EXE'
    $ping32=Join-Path $env:SystemRoot 'SysWOW64\PING.EXE'
    $treeSource=Join-Path (Split-Path $PSScriptRoot -Parent) 'native\ProcessOutput\RooIndustriesProcessTree.cs'
    if(-not ('RooIndustries.Optimization.ProcessOutput.Launch' -as [type])){Add-Type -Path $treeSource}
    foreach($order in 'gone','at open','at kill','not confirmed','different process','refused','32-bit','still starting'){
        $script:workerGone=$false;$launch=$null;$stranger=$null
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
            'not confirmed' {$found=Add-NeverExits $found;Set-StopHooks 0 0 $target.processId}
            'different process' {
                $stranger=Start-Held $helper @('wait')
                $found=Microsoft.PowerShell.Management\Get-Process -Id $stranger.Id
                $target.processId=$stranger.Id
                End-Target $script:worker.Id
            }
            'refused' {Deny $script:worker 0;$debug=[RooIndustriesProcessFixture]::SetDebug($false)}
        }
        function Get-Process([int]$Id,$ErrorAction){if($order -eq 'at open'){End-Target $Id};$found}
        $status=@{hostRunning=$true};$thrown=$null
        try{& $workerKill}catch{$thrown=$_.Exception}
        finally{
            Remove-Item -LiteralPath Function:\Get-Process
            Set-StopHooks 0 0 0
            if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug);$debug=$null}
        }
        $label='The governor fallback stop ('+$order+'): '+$thrown.Message
        switch($order){
            'not confirmed' {Expect (Win32 $thrown 1460) $label}
            'refused' {Expect ((Win32 $thrown 5) -and -not $script:worker.HasExited) $label}
            'different process' {Expect ($null -eq $thrown -and -not $stranger.HasExited) $label}
            default {Expect ($null -eq $thrown -and ($script:workerGone -or $script:worker.HasExited)) $label}
        }
        if($launch){$launch.Dispose()}
    }

    $hostExe=Join-Path $base 'Optimizer.Host.exe';Copy-Item -LiteralPath $standIn -Destination $hostExe
    . (Read-Function 'Invoke-GovernorSetup.ps1' 'Stop-GovernorIdentity','Stop-Leftovers','Get-Workers','Get-GovernorArguments')
    function Write-Log([string]$Text){}
    function Invoke-Schtasks{}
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
        $thrown=$null;$failing=$false
        try{
            if($order -eq 'identity fails'){[RooIndustries.Optimization.ProcessOutput.ProcessStop]::IdentityFailureForTests=13;$failing=$true}
            [void](Stop-GovernorIdentity $governor.Id $created)
        }
        catch{$thrown=$_.Exception}
        finally{
            if($failing){[RooIndustries.Optimization.ProcessOutput.ProcessStop]::IdentityFailureForTests=0}
            Remove-Item -LiteralPath Function:\Get-Process
            Set-StopHooks 0 0 0
            if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug);$debug=$null}
        }
        $label='Setup ends a governor that did not stop ('+$order+'): '+$thrown.Message
        switch($order){
            'not confirmed' {Expect (Win32 $thrown 1460) $label}
            'refused' {Expect ((Win32 $thrown 5) -and -not $governor.HasExited) $label}
            {$_ -in 'different start','different image'} {Expect ($null -eq $thrown -and -not $governor.HasExited) $label}
            'identity fails' {Expect ((Win32 $thrown 13) -and -not $governor.HasExited) $label}
            default {Expect ($null -eq $thrown -and $governor.HasExited) $label}
        }
    }
    foreach($order in 'at kill','not confirmed','refused','no start time','gone, no start time'){
        $governor=Start-Held $hostExe @('wait')
        $row=Get-CimInstance Win32_Process -Filter ('ProcessId='+$governor.Id)
        $start=if($order -like '*no start time'){$null}else{$row.CreationDate}
        $script:workerRow=[pscustomobject]@{ProcessId=$governor.Id;ExecutablePath=$hostExe;CommandLine=('"'+$hostExe+'" policy-run request');CreationDate=$start}
        $found=Microsoft.PowerShell.Management\Get-Process -Id $governor.Id
        switch($order){
            'at kill' {$found=Add-EndAtKill $found;Set-StopHooks 0 $governor.Id 0}
            'not confirmed' {$found=Add-NeverExits $found;Set-StopHooks 0 0 $governor.Id}
            'refused' {Deny $governor 0;$debug=[RooIndustriesProcessFixture]::SetDebug($false)}
            'gone, no start time' {End-Target $governor.Id}
        }
        $script:listings=0
        function Get-Process([string]$Name,$ErrorAction){$found}
        function Get-CimInstance{$script:listings++;if($script:listings -gt 1){throw 'Windows could not list processes'};$script:workerRow}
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
            default {Expect ($null -eq $thrown -and $governor.HasExited) $label}
        }
    }
}
finally{
    if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug)}
    if($drive){& subst.exe ($drive+':') /d|Out-Null}
    [void][RooIndustriesProcessFixture]::CloseHandle($job)
    foreach($open in $held){[void]$open.WaitForExit(15000);$open.Dispose()}
    if(Test-Path -LiteralPath $base){Remove-Item -LiteralPath $base -Recurse -Force}
}
$left=@(Get-CimInstance Win32_Process|Where-Object {$_.ExecutablePath -and $_.ExecutablePath.StartsWith($base,[StringComparison]::OrdinalIgnoreCase)})
Check ($left.Count -eq 0 -and -not (Test-Path -LiteralPath $base)) ('Uninstall cleanup check leaves no process and removes its folder ('+$left.Count+' left)')
if($failed.Count){throw ('Failed: '+($failed -join '; '))}
