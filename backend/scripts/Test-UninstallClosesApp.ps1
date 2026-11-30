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
$fixture=Join-Path $PSScriptRoot '..\..\tools\validation\ProcessOutput\RooIndustriesProcessFixture.cs'
if(-not ('RooIndustriesProcessFixture' -as [type])){Add-Type -Path $fixture}
$waitGone=@'
function Wait-Gone([int]$Id){
    $deadline=[DateTime]::UtcNow.AddSeconds(30)
    while(-not [RooIndustriesProcessFixture]::Gone($Id)){
        if([DateTime]::UtcNow -gt $deadline){throw 'An ended process is still open elsewhere'}
        Start-Sleep -Milliseconds 50
    }
}
function Add-EndAtKill($Process){
    $wrapped=[psobject]$Process
    Add-Member -InputObject $wrapped -MemberType ScriptMethod -Name Kill -Force -Value {
        $end=[Diagnostics.Process]::GetProcessById($this.Id)
        $end.Kill()
        $end.WaitForExit()
        $end.Dispose()
        $real=[Diagnostics.Process].GetMethod('Kill',[Type[]]@())
        try{[void]$real.Invoke($this.psobject.BaseObject,@())}catch{throw $_.Exception.GetBaseException()}
    }
    $wrapped
}
'@
. ([scriptblock]::Create($waitGone))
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
function Wait-Loaded($Process){
    $deadline=[DateTime]::UtcNow.AddSeconds(30)
    while(-not $Process.MainModule.FileName){
        if([DateTime]::UtcNow -gt $deadline){throw 'A fixture did not finish starting'}
        Start-Sleep -Milliseconds 25
        $Process.Refresh()
    }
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
$debug=$null
try{
    foreach($folder in (Join-Path $install 'backend\scripts'),(Join-Path $install 'app'),$outside,$operations){[IO.Directory]::CreateDirectory($folder)|Out-Null}
    foreach($script in 'Invoke-ProtectedGameSession.ps1','BrandCompatibility.Common.ps1'){Copy-Item -LiteralPath (Join-Path $PSScriptRoot $script) -Destination (Join-Path $install ('backend\scripts\'+$script))}
    $standIn=Join-Path $base 'stand-in.exe'
    Add-Type -OutputType ConsoleApplication -OutputAssembly $standIn -TypeDefinition @'
using System; using System.Diagnostics; using System.IO;
public static class StandIn {
    static void Start(string file, string arguments) { Process.Start(new ProcessStartInfo(file, arguments) { UseShellExecute = false, CreateNoWindow = true }); }
    public static void Main(string[] args) {
        if (args.Length < 5) { System.Threading.Thread.Sleep(600000); return; }
        while (!File.Exists(args[3])) System.Threading.Thread.Sleep(20);
        Start(Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe"), "-NoProfile -NonInteractive -Command Start-Sleep -Seconds 600");
        for (int i = int.Parse(args[4]); i > 0; i--) Start(args[0], "wait");
        Start(args[1], "wait");
        File.WriteAllText(args[2], "ready");
        System.Threading.Thread.Sleep(600000);
    }
}
'@
    $app=Join-Path $install 'app\RooIndustries.OptimizationSuite.App.exe';$helper=Join-Path $install 'app\stand-in-helper.exe';$tool=Join-Path $outside 'stand-in-tool.exe'
    foreach($copy in $app,$helper,$tool){Copy-Item -LiteralPath $standIn -Destination $copy}
    $ready=Join-Path $base 'ready.txt';$go=Join-Path $base 'go.txt';$helperCount=10
    $process=Start-Held $app @('"'+$helper+'"','"'+$tool+'"','"'+$ready+'"','"'+$go+'"',$helperCount)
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
    $children=@(Get-CimInstance Win32_Process -Filter ('ParentProcessId='+$process.Id))
    $helperRows=@($children|Where-Object {$_.ExecutablePath -ieq $helper})
    $shell=Hold @($children|Where-Object {$_.Name -eq 'powershell.exe'})[0];$outsideTool=Hold @($children|Where-Object {$_.ExecutablePath -ieq $tool})[0]
    $ending=$helperRows[0];$helpers=@($helperRows|Select-Object -Skip 1|ForEach-Object {Hold $_})
    Check ($shell -and $outsideTool -and $ending -and $helpers.Count -eq $helperCount-1 -and @($helpers|Where-Object {-not $_}).Count -eq 0) 'The stand-in app has a PowerShell helper, its helpers in the install folder and a tool outside it'
    $strangers=@(50,1000|ForEach-Object {[pscustomobject]@{offset=$_;process=(Start-Held $helper @('wait'))}})
    $race=Join-Path $base 'exit-race.ps1'
    $raceParameters='param([string]$Script,[string]$Fixture,[int]$EndsUnopened,[int]$EndsAtKill,[int]$AppId,[string]$Strangers,[string]$Operations,[string]$HostDirectory)'
    $raceBody=@'
Add-Type -Path $Fixture
$shifted=@($Strangers -split ','|ForEach-Object {$pair=$_ -split ':';@{id=[int]$pair[0];offset=[int]$pair[1]}})
function Get-CimInstance {
    $rows=@(CimCmdlets\Get-CimInstance @args)
    $rows|Where-Object {$_.ProcessId -notin $shifted.id}
    foreach($stranger in $shifted){
        $real=@($rows|Where-Object {$_.ProcessId -eq $stranger.id})[0]
        [pscustomobject]@{ProcessId=$real.ProcessId;ParentProcessId=$AppId;CreationDate=$real.CreationDate.AddMilliseconds(-$stranger.offset);ExecutablePath=$real.ExecutablePath;Name=$real.Name;CommandLine=$real.CommandLine}
    }
}
function Get-Process([int]$Id,$ErrorAction) {
    $found=Microsoft.PowerShell.Management\Get-Process -Id $Id -ErrorAction SilentlyContinue
    if($found -and $Id -eq $EndsUnopened){
        $end=[Diagnostics.Process]::GetProcessById($Id)
        $end.Kill()
        $end.WaitForExit()
        $end.Dispose()
        Wait-Gone $Id
    }
    if($found -and $Id -eq $EndsAtKill){$found=Add-EndAtKill $found}
    $found
}
& $Script -Action RemoveAll -OperationsRoot $Operations -HostDirectory $HostDirectory -ConfirmApply
'@
    Set-Content -LiteralPath $race -Encoding ASCII -Value ($raceParameters,$waitGone,$raceBody)
    $cleanup=Join-Path $install 'backend\scripts\Invoke-ProtectedGameSession.ps1'
    $shellExe=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    $strangerList=@($strangers|ForEach-Object {[string]$_.process.Id+':'+$_.offset}) -join ','
    $raceArgs=@('-Fixture',(Resolve-Path -LiteralPath $fixture).Path,'-EndsUnopened',$ending.ProcessId,'-EndsAtKill',$helpers[0].Id,'-AppId',$process.Id,'-Strangers',$strangerList)
    $output=@(& $shellExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $race -Script $cleanup @raceArgs -Operations $operations -HostDirectory $hostDirectory) -join "`n"
    $exit=$LASTEXITCODE
    $result=$output|ConvertFrom-Json
    Expect ($exit -eq 0 -and $result.status -eq 'completed') ('Uninstall cleanup completes (exit '+$exit+': '+(@($result.data.sessions)|ConvertTo-Json -Compress -Depth 5)+')')
    Expect ($process.WaitForExit(15000)) 'Uninstall cleanup closes the app'
    Expect ($shell.WaitForExit(15000)) 'It closes the PowerShell helper the app started'
    Expect ([RooIndustriesProcessFixture]::Gone($ending.ProcessId)) 'A helper that ends by itself right after it is looked up counts as closed'
    Expect ($helpers[0].WaitForExit(15000)) 'A helper that ends by itself just before it is ended counts as closed'
    $open=@($helpers|Select-Object -Skip 1|Where-Object {-not $_.WaitForExit(15000)})
    Expect ($open.Count -eq 0) ('Each helper matches its listed creation time and image, and is closed ('+$open.Count+' left)')
    foreach($stranger in $strangers){Expect (-not $stranger.process.HasExited) ('A different process holding a helper ID, started '+$stranger.offset+' ms later, is left running')}
    Expect (-not $outsideTool.HasExited) 'It leaves a program the user opened from the app running'

    $iss=[IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\tools\release\RooIndustries.OptimizationSuite.iss'))
    $text=[regex]::Match($iss,"(?s)function CloseSavedSettingsCopy.*?-Command `"(.*?)`"',").Groups[1].Value
    $text=$text.Replace("' + ChangeFileExt('{#AppExe}', '') + '",'SAVED-NAME').Replace("' + AppPath + '",'SAVED-PATH').Replace("''","'")
    $copyExe=Join-Path $base 'saved-settings-copy.exe';Copy-Item -LiteralPath $standIn -Destination $copyExe
    $savedScript=Join-Path $base 'saved-copy.ps1'
    $savedBody=@'
param([int]$Target,[string]$Order,[string]$Fixture)
if($Order -eq 'refused'){Add-Type -Path $Fixture;[void][RooIndustriesProcessFixture]::SetDebug($false)}
function Get-Process([string]$Name,$ErrorAction){
    $candidate=[Diagnostics.Process]::GetProcessById($Target)
    if($Order -eq 'ends at kill'){$candidate=Add-EndAtKill $candidate}
    if($Order -eq 'not confirmed'){Add-Member -InputObject $candidate -MemberType ScriptMethod -Name WaitForExit -Force -Value {param($Milliseconds) $false}}
    $candidate
}
'@
    Set-Content -LiteralPath $savedScript -Encoding ASCII -Value ($savedBody,$waitGone,$text.Replace('SAVED-PATH',$copyExe))
    foreach($order in 'closed','ends at kill','refused','not confirmed'){
        $copy=Start-Held $copyExe @('wait')
        if($order -eq 'refused'){Deny $copy 0x100410;$debug=[RooIndustriesProcessFixture]::SetDebug($false)}
        try{& $shellExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $savedScript -Target $copy.Id -Order $order -Fixture (Resolve-Path -LiteralPath $fixture).Path|Out-Null;$code=$LASTEXITCODE}
        finally{if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug);$debug=$null}}
        $wanted=if($order -in 'closed','ends at kill'){1}else{256}
        Expect ($code -eq $wanted) ('Setup counts the saved-settings copy as closed only when it ended ('+$order+': '+$code+')')
    }

    $workerKill=(Read-Function 'Invoke-ProcessPolicyWorker.ps1' 'Stop-Worker').Ast.Find({param($n)$n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '& $same $status'},$true)
    $workerKill=[scriptblock]::Create($workerKill.Extent.Text)
    $same={param($Live) $Live.hostRunning -eq $true}
    function Invoke-Core([string]$CoreAction){@{hostRunning=-not ($script:workerGone -or $script:worker.HasExited)}}
    foreach($order in 'gone','ends at kill','different process','refused'){
        $script:worker=Start-Held $helper @('wait');$script:workerGone=$order -eq 'gone'
        $target=Identity $script:worker
        $found=[Diagnostics.Process]::GetProcessById($script:worker.Id)
        if($order -eq 'gone'){$script:worker.Kill();[void]$script:worker.WaitForExit(15000);Release $script:worker;Wait-Gone $target.processId}
        if($order -eq 'ends at kill'){$found=Add-EndAtKill $found}
        if($order -eq 'different process'){$stranger=Start-Held $helper @('wait');$found=[Diagnostics.Process]::GetProcessById($stranger.Id);$script:worker.Kill();[void]$script:worker.WaitForExit(15000)}
        if($order -eq 'refused'){Deny $script:worker 0;$debug=[RooIndustriesProcessFixture]::SetDebug($false)}
        function Get-Process([int]$Id,$ErrorAction){$found}
        $status=@{hostRunning=$true};$thrown=$null
        try{& $workerKill}catch{$thrown=$_.Exception}
        finally{
            Remove-Item -LiteralPath Function:\Get-Process
            if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug);$debug=$null}
        }
        if($order -eq 'refused'){Expect ($thrown -is [ComponentModel.Win32Exception] -and $thrown.NativeErrorCode -eq 5 -and -not $script:worker.HasExited) ('A governor that refuses to end keeps its own Windows error ('+$thrown.Message+')')}
        elseif($order -eq 'different process'){Expect ($null -eq $thrown -and -not $stranger.HasExited) ('A different process holding the governor ID is left running ('+$thrown.Message+')')}
        else{Expect ($null -eq $thrown) ('A governor that ends by itself while it is stopped counts as stopped ('+$order+': '+$thrown.Message+')')}
    }

    $hostExe=Join-Path $base 'Optimizer.Host.exe';Copy-Item -LiteralPath $standIn -Destination $hostExe
    . (Read-Function 'Invoke-GovernorSetup.ps1' 'Stop-GovernorIdentity','Stop-Leftovers','Get-Workers','Get-GovernorArguments')
    function Write-Log([string]$Text){}
    function Invoke-Schtasks{}
    foreach($order in 'ends at kill','different start','refused'){
        $governor=Start-Held $hostExe @('wait')
        $created=(Identity $governor).creationTimeFileTimeUtc
        $found=[Diagnostics.Process]::GetProcessById($governor.Id)
        if($order -eq 'ends at kill'){$found=Add-EndAtKill $found}
        if($order -eq 'different start'){$created=([long]$created+1).ToString()}
        if($order -eq 'refused'){Deny $governor 0;$debug=[RooIndustriesProcessFixture]::SetDebug($false)}
        function Get-Process([int]$Id,$ErrorAction){$found}
        $thrown=$null;$ended=$null
        try{$ended=Stop-GovernorIdentity $governor.Id $created}catch{$thrown=$_.Exception}
        finally{
            Remove-Item -LiteralPath Function:\Get-Process
            if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug);$debug=$null}
        }
        if($order -eq 'refused'){Expect ($thrown -is [ComponentModel.Win32Exception] -and $thrown.NativeErrorCode -eq 5 -and -not $governor.HasExited) ('Setup keeps the Windows error of a governor that refuses to end ('+$thrown.Message+')')}
        elseif($order -eq 'different start'){Expect ($null -eq $thrown -and $ended -eq $false -and -not $governor.HasExited) ('Setup leaves a process with a different start time running ('+$thrown.Message+')')}
        else{Expect ($null -eq $thrown -and $ended -eq $true) ('Setup counts a governor that ends by itself while it is ended as ended ('+$thrown.Message+')')}
    }
    foreach($order in 'ends at kill','refused'){
        $governor=Start-Held $hostExe @('wait')
        $row=Get-CimInstance Win32_Process -Filter ('ProcessId='+$governor.Id)
        $script:workerRow=[pscustomobject]@{ProcessId=$governor.Id;ExecutablePath=$hostExe;CommandLine=('"'+$hostExe+'" policy-run request');CreationDate=$row.CreationDate}
        $found=[Diagnostics.Process]::GetProcessById($governor.Id)
        if($order -eq 'ends at kill'){$found=Add-EndAtKill $found}
        if($order -eq 'refused'){Deny $governor 0;$debug=[RooIndustriesProcessFixture]::SetDebug($false)}
        $script:listings=0
        function Get-Process([string]$Name,$ErrorAction){$found}
        function Get-CimInstance{$script:listings++;if($script:listings -gt 1){throw 'Windows could not list processes'};$script:workerRow}
        $thrown=$null
        try{Stop-Leftovers @()}catch{$thrown=$_.Exception}
        finally{
            Remove-Item -LiteralPath Function:\Get-Process,Function:\Get-CimInstance
            if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug);$debug=$null}
        }
        if($order -eq 'refused'){Expect ($null -ne $thrown -and -not $governor.HasExited) ('Setup does not pass a governor it could not end when Windows stops listing processes ('+$thrown.Message+')')}
        else{Expect ($null -eq $thrown -and $governor.HasExited) ('Setup counts a governor that ends by itself as ended when Windows stops listing processes ('+$thrown.Message+')')}
    }
}
finally{
    if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug)}
    [void][RooIndustriesProcessFixture]::CloseHandle($job)
    foreach($open in $held){[void]$open.WaitForExit(15000);$open.Dispose()}
    if(Test-Path -LiteralPath $base){Remove-Item -LiteralPath $base -Recurse -Force}
}
$left=@(Get-CimInstance Win32_Process|Where-Object {$_.ExecutablePath -and $_.ExecutablePath.StartsWith($base,[StringComparison]::OrdinalIgnoreCase)})
Check ($left.Count -eq 0 -and -not (Test-Path -LiteralPath $base)) ('Uninstall cleanup check leaves no process and removes its folder ('+$left.Count+' left)')
if($failed.Count){throw ('Failed: '+($failed -join '; '))}
