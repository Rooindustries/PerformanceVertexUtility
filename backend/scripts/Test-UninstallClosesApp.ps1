$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
function Check([bool]$Passed,[string]$Message){if(-not $Passed){throw $Message};Write-Output ('PASS '+$Message)}
$failed=[Collections.Generic.List[string]]::new()
function Expect([bool]$Passed,[string]$Message){
    $verdict=if($Passed){'PASS '}else{'FAIL '}
    Write-Output ($verdict+$Message)
    if(-not $Passed){$failed.Add($Message)}
}
# Uninstall cleanup (Invoke-ProtectedGameSession.ps1 -Action RemoveAll) closes the app and the helpers it runs its scripts with,
# and leaves alone programs the user opened from it. A disposable install folder holds a stand-in app that starts a PowerShell
# helper, a helper inside the install folder and a tool outside it.
if(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){Write-Output 'SKIP Uninstall cleanup needs administrator rights';return}
$hostDirectory=Join-Path (Split-Path $PSScriptRoot -Parent) 'bin\optimizer'
if(-not (Test-Path -LiteralPath (Join-Path $hostDirectory 'Optimizer.Host.dll'))){Write-Output 'SKIP The native helper is not built; run Build-OptimizerHost.ps1 first';return}
$base=Join-Path (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Temp') ('roo-industries-uninstall-close-'+[Guid]::NewGuid().ToString('N'))
$install=Join-Path $base 'install';$outside=Join-Path $base 'tool';$operations=Join-Path $base 'operations'
# Each process is held open while the check runs, so its number can't go to another program before cleanup.
$held=[Collections.Generic.List[Diagnostics.Process]]::new()
try{
    $folders=@('backend\scripts','backend\native\ProcessOutput','app'|ForEach-Object {Join-Path $install $_})
    foreach($folder in $folders+$outside+$operations){[IO.Directory]::CreateDirectory($folder)|Out-Null}
    foreach($script in 'Invoke-ProtectedGameSession.ps1','BrandCompatibility.Common.ps1'){Copy-Item -LiteralPath (Join-Path $PSScriptRoot $script) -Destination (Join-Path $install ('backend\scripts\'+$script))}
    $stopSource='native\ProcessOutput\RooIndustriesProcessStop.cs'
    $stopCopy=Join-Path $install ('backend\'+$stopSource)
    Copy-Item -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) $stopSource) -Destination $stopCopy
    $standIn=Join-Path $base 'stand-in.exe'
    Add-Type -OutputType ConsoleApplication -OutputAssembly $standIn -TypeDefinition @'
using System; using System.Diagnostics; using System.IO;
public static class StandIn {
    static void Start(string file, string arguments) { Process.Start(new ProcessStartInfo(file, arguments) { UseShellExecute = false, CreateNoWindow = true }); }
    public static void Main(string[] args) {
        if (args.Length == 1 && args[0] == "wait") { System.Threading.Thread.Sleep(600000); return; }
        Start(Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe"), "-NoProfile -NonInteractive -Command Start-Sleep -Seconds 600");
        Start(args[0], "wait");
        Start(args[1], "wait");
        File.WriteAllText(args[2], "ready");
        System.Threading.Thread.Sleep(600000);
    }
}
'@
    $app=Join-Path $install 'app\RooIndustries.OptimizationSuite.App.exe';$helper=Join-Path $install 'app\stand-in-helper.exe';$tool=Join-Path $outside 'stand-in-tool.exe'
    foreach($copy in $app,$helper,$tool){Copy-Item -LiteralPath $standIn -Destination $copy}
    function Hold($Child){
        if(-not $Child){return $null}
        try{$open=[Diagnostics.Process]::GetProcessById([int]$Child.ProcessId);$null=$open.Handle}catch{return $null}
        if([Math]::Abs(($open.StartTime-$Child.CreationDate).TotalSeconds) -ge 1){$open.Dispose();return $null}
        $held.Add($open);return $open
    }
    function Start-App{
        $ready=Join-Path $base ('ready-'+[Guid]::NewGuid().ToString('N')+'.txt')
        $arguments=@('"'+$helper+'"','"'+$tool+'"','"'+$ready+'"')
        $process=Start-Process -FilePath $app -ArgumentList $arguments -WindowStyle Hidden -PassThru
        $null=$process.Handle
        $held.Add($process)
        $deadline=[DateTime]::UtcNow.AddSeconds(30)
        while(-not (Test-Path -LiteralPath $ready) -and [DateTime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 200}
        Check (Test-Path -LiteralPath $ready) 'The stand-in app started its helpers and the tool'
        $children=@(Get-CimInstance Win32_Process -Filter ('ParentProcessId='+$process.Id))
        $shell=Hold @($children|Where-Object {$_.Name -eq 'powershell.exe'})[0]
        $inside=Hold @($children|Where-Object {$_.ExecutablePath -ieq $helper})[0]
        $user=Hold @($children|Where-Object {$_.ExecutablePath -ieq $tool})[0]
        $started=[pscustomobject]@{process=$process;shell=$shell;inside=$inside;tool=$user}
        $message='The stand-in app has a PowerShell helper, a helper in its install folder and a tool outside it'
        Check ($shell -and $inside -and $user) $message
        $started
    }
    function Start-Older{
        $sleep='"'+$shellExe+'" -NoProfile -NonInteractive -Command Start-Sleep -Seconds 600'
        $cmd=Join-Path ([Environment]::SystemDirectory) 'cmd.exe'
        $older=Start-Process -FilePath $cmd -ArgumentList '/d','/c',$sleep -WindowStyle Hidden -PassThru
        $null=$older.Handle
        $held.Add($older)
        $deadline=[DateTime]::UtcNow.AddSeconds(30)
        $filter='ParentProcessId='+$older.Id
        $shellOf={@(Get-CimInstance Win32_Process -Filter $filter|Where-Object {$_.Name -eq 'powershell.exe'})[0]}
        while(-not ($child=Hold (& $shellOf)) -and [DateTime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 200}
        Check ([bool]$child) 'An older program with a PowerShell child of its own is running'
        [pscustomobject]@{process=$older;child=$child}
    }
    function Get-CimInstance{
        $rows=@(CimCmdlets\Get-CimInstance @args)
        if($args[0] -ne 'Win32_Process' -or -not $global:RooIndustriesInventoryChange){return $rows}
        foreach($cim in $rows){
            $row=[pscustomobject]@{ProcessId=$cim.ProcessId;ParentProcessId=$cim.ParentProcessId;
                CreationDate=$cim.CreationDate;ExecutablePath=$cim.ExecutablePath;Name=$cim.Name}
            & $global:RooIndustriesInventoryChange $row
            $row
        }
    }
    function Invoke-RemoveAll([scriptblock]$Change){
        $global:RooIndustriesInventoryChange=$Change
        $global:LASTEXITCODE=0
        try{$output=@(& $removeAll @removeArguments) -join "`n"}
        finally{$global:RooIndustriesInventoryChange=$null}
        [pscustomobject]@{exit=$LASTEXITCODE;result=($output|ConvertFrom-Json)}
    }
    function Failed($Run,[string]$Name){
        @($Run.result.data.sessions|Where-Object {$_.process -eq $Name -and $_.status -eq 'failed'}).Count -gt 0
    }
    function Sessions($Result){
        ' (exit '+$Result.exit+': '+(@($Result.result.data.sessions)|ConvertTo-Json -Compress -Depth 5)+')'
    }
    function End-Case{
        foreach($open in $held){
            if($open.HasExited){continue}
            $open.Kill()
            [void]$open.WaitForExit(15000)
        }
    }
    $shellExe=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    $removeAll=Join-Path $install 'backend\scripts\Invoke-ProtectedGameSession.ps1'
    $removeArguments=@{Action='RemoveAll';OperationsRoot=$operations;HostDirectory=$hostDirectory;ConfirmApply=$true}
    $started=Start-App
    $shellArguments=@('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',$removeAll)
    $shellArguments+=@('-Action','RemoveAll','-OperationsRoot',$operations)
    $shellArguments+=@('-HostDirectory',$hostDirectory,'-ConfirmApply')
    $output=@(& $shellExe @shellArguments) -join "`n"
    $first=[pscustomobject]@{exit=$LASTEXITCODE;result=($output|ConvertFrom-Json)}
    $completed=$first.exit -eq 0 -and $first.result.status -eq 'completed'
    Check $completed ('Uninstall cleanup completes'+(Sessions $first))
    Check ($started.process.WaitForExit(15000)) 'Uninstall cleanup closes the app'
    $helpersClosed=$started.shell.WaitForExit(15000) -and $started.inside.WaitForExit(15000)
    Check $helpersClosed 'It closes the PowerShell helper the app started and the helper in its install folder'
    Check (-not $started.tool.HasExited) 'It leaves a program the user opened from the app running'
    End-Case
    $started=Start-App
    $change={param($Row) if($Row.ProcessId -eq $started.shell.Id){$Row.CreationDate=$null}}
    $run=Invoke-RemoveAll $change.GetNewClosure()
    $reported=$run.exit -eq 1 -and $run.result.status -eq 'failed' -and (Failed $run 'powershell.exe')
    $passed=$reported -and -not $started.shell.HasExited -and $started.process.WaitForExit(15000)
    $message='A helper with no start time is left running and reported, and the app still closes'
    Expect $passed ($message+(Sessions $run))
    End-Case
    $older=Start-Older
    $started=Start-App
    $change={param($Row)
        if($Row.ProcessId -eq $started.process.Id){$Row.CreationDate=$null}
        if($Row.ProcessId -eq $older.process.Id){$Row.ParentProcessId=$started.process.Id}
    }
    $run=Invoke-RemoveAll $change.GetNewClosure()
    $reported=$run.exit -eq 1 -and (Failed $run 'RooIndustries.OptimizationSuite.App.exe') -and (Failed $run 'cmd.exe')
    $ended=$older.process.HasExited -or $older.child.HasExited -or
        $started.process.HasExited -or $started.shell.HasExited
    $message='With no app start time, an older program left with the app''s ID as its parent '+
        'keeps running and is reported, and so is the app'
    Expect ($reported -and -not $ended) ($message+(Sessions $run))
    End-Case
    $older=Start-Older
    $started=Start-App
    $change={param($Row) if($Row.ProcessId -eq $older.process.Id){$Row.ParentProcessId=$started.process.Id}}
    $run=Invoke-RemoveAll $change.GetNewClosure()
    $closed=$run.exit -eq 0 -and $run.result.status -eq 'completed' -and $started.process.WaitForExit(15000) -and
        $started.shell.WaitForExit(15000)
    $passed=$closed -and -not ($older.process.HasExited -or $older.child.HasExited)
    $message='An older program left with the app''s ID as its parent keeps running while the app closes'
    Expect $passed ($message+(Sessions $run))
    End-Case
    $started=Start-App
    $change={param($Row)
        if($Row.ProcessId -ne $PID){return}
        $Row.CreationDate=$null
        $Row.ParentProcessId=$started.process.Id
    }
    $run=Invoke-RemoveAll $change.GetNewClosure()
    $reported=$run.exit -eq 1 -and (Failed $run 'RooIndustries.OptimizationSuite.App.exe')
    $passed=$reported -and -not $started.process.HasExited
    Expect $passed ('An app that may have started the cleanup is left running and reported'+(Sessions $run))
}
finally{
    foreach($open in $held){try{if(-not $open.HasExited){$open.Kill();[void]$open.WaitForExit(15000)}}catch{};$open.Dispose()}
    if(Test-Path -LiteralPath $base){Remove-Item -LiteralPath $base -Recurse -Force}
}
Check (-not (Test-Path -LiteralPath $base)) 'Uninstall cleanup check removes its folder'
if($failed.Count){throw ('Failed: '+($failed -join '; '))}
