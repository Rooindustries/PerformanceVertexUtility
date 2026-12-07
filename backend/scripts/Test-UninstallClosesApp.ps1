$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
function Check([bool]$Passed,[string]$Message){if(-not $Passed){throw $Message};Write-Output ('PASS '+$Message)}
# Uninstall cleanup (Invoke-ProtectedGameSession.ps1 -Action RemoveAll) closes the app and the helpers it runs its scripts with,
# and leaves alone programs the user opened from it. A disposable install folder holds a stand-in app that starts a PowerShell
# helper, a helper inside the install folder and a tool outside it.
if(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){Write-Output 'SKIP Uninstall cleanup needs administrator rights';return}
$hostDirectory=Join-Path (Split-Path $PSScriptRoot -Parent) 'bin\optimizer'
& (Join-Path $PSScriptRoot 'Build-OptimizerHost.ps1') -OutputPath $hostDirectory
if($LASTEXITCODE -ne 0){throw 'The optimizer helper did not build'}
$base=Join-Path (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Temp') ('roo-industries-uninstall-close-'+[Guid]::NewGuid().ToString('N'))
$install=Join-Path $base 'install';$outside=Join-Path $base 'tool';$operations=Join-Path $base 'operations'
# Each process is held open while the check runs, so its number can't go to another program before cleanup.
$held=[Collections.Generic.List[Diagnostics.Process]]::new()
try{
    foreach($folder in (Join-Path $install 'backend\scripts'),(Join-Path $install 'app'),$outside,$operations){[IO.Directory]::CreateDirectory($folder)|Out-Null}
    foreach($script in 'Invoke-ProtectedGameSession.ps1','BrandCompatibility.Common.ps1'){Copy-Item -LiteralPath (Join-Path $PSScriptRoot $script) -Destination (Join-Path $install ('backend\scripts\'+$script))}
    $standIn=Join-Path $base 'stand-in.exe'
    Add-Type -OutputType ConsoleApplication -OutputAssembly $standIn -TypeDefinition @'
using System; using System.Diagnostics; using System.IO; using System.Threading;
public static class StandIn {
    static void Start(string file, string arguments, bool pipe) {
        var process = Process.Start(new ProcessStartInfo(file, arguments) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = pipe, RedirectStandardError = pipe });
        if (pipe) { process.OutputDataReceived += (s, e) => { }; process.ErrorDataReceived += (s, e) => { }; process.BeginOutputReadLine(); process.BeginErrorReadLine(); }
    }
    public static void Main(string[] args) {
        if (args.Length == 1 && args[0] == "wait") { Thread.Sleep(600000); return; }
        if (args[0] == "tweak-apply") {
            File.WriteAllText(Path.Combine(args[2], "host-started.txt"), "x");
            while (!File.Exists(Path.Combine(args[2], "release.txt"))) Thread.Sleep(100);
            for (var line = 0; line < 2000; line++) Console.WriteLine("change output " + line);
            File.WriteAllText(Path.Combine(args[2], "host-done.txt"), "x");
            return;
        }
        var shell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
        Start(shell, "-NoProfile -NonInteractive -Command Start-Sleep -Seconds 600", false);
        Start(args[0], "wait", false);
        Start(args[1], "wait", false);
        var change = Path.Combine(args[3], "change.txt");
        if (File.Exists(Path.Combine(args[3], "host.txt"))) Start(args[4], "tweak-apply - \"" + args[3] + "\"", true);
        if (File.Exists(change)) Start(shell, "-NoProfile -NonInteractive -EncodedCommand " + File.ReadAllText(change), true);
        File.WriteAllText(args[2], "ready");
        Thread.Sleep(600000);
    }
}
'@
    $app=Join-Path $install 'app\RooIndustries.OptimizationSuite.App.exe';$helper=Join-Path $install 'app\stand-in-helper.exe';$tool=Join-Path $outside 'stand-in-tool.exe'
    $changeHost=Join-Path $install 'backend\bin\optimizer\Optimizer.Host.exe'
    [IO.Directory]::CreateDirectory((Split-Path $changeHost -Parent))|Out-Null
    foreach($copy in $app,$helper,$tool,$changeHost){Copy-Item -LiteralPath $standIn -Destination $copy}
    $shellPath=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    $cleanup=Join-Path $install 'backend\scripts\Invoke-ProtectedGameSession.ps1'
    function Hold($Child){
        if(-not $Child){return $null}
        try{$open=[Diagnostics.Process]::GetProcessById([int]$Child.ProcessId);$null=$open.Handle}catch{return $null}
        if([Math]::Abs(($open.StartTime-$Child.CreationDate).TotalSeconds) -ge 1){$open.Dispose();return $null}
        $held.Add($open);return $open
    }
    function Wait-File([string]$Path){$deadline=[DateTime]::UtcNow.AddSeconds(60);while(-not (Test-Path -LiteralPath $Path) -and [DateTime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 100};Test-Path -LiteralPath $Path}
    function Start-App([string]$Work,[string[]]$Changes){
        [IO.Directory]::CreateDirectory($Work)|Out-Null
        if($Changes -contains 'host'){[IO.File]::WriteAllText((Join-Path $Work 'host.txt'),'x')}
        if($Changes -contains 'shell'){
            $script="& { param([switch]`$ConfirmApply) Set-Content -LiteralPath '$Work\shell-started.txt' x; while(-not (Test-Path -LiteralPath '$Work\release.txt')){Start-Sleep -Milliseconds 100}; 1..2000|ForEach-Object {'change output '+`$_}; [Console]::Error.WriteLine('change error output'); Set-Content -LiteralPath '$Work\shell-done.txt' x } -ConfirmApply"
            [IO.File]::WriteAllText((Join-Path $Work 'change.txt'),[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script)))
        }
        $ready=Join-Path $Work 'ready.txt'
        $process=Start-Process -FilePath $app -ArgumentList @('"'+$helper+'"','"'+$tool+'"','"'+$ready+'"','"'+$Work+'"','"'+$changeHost+'"') -WindowStyle Hidden -PassThru
        $null=$process.Handle;$held.Add($process)
        Check (Wait-File $ready) 'The stand-in app started its helpers and the tool'|Write-Host
        $children=@(Get-CimInstance Win32_Process -Filter ('ParentProcessId='+$process.Id))
        $shells=@($children|Where-Object {$_.Name -eq 'powershell.exe'})
        $started=@{app=$process;shell=(Hold @($shells|Where-Object {$_.CommandLine -notmatch 'EncodedCommand'})[0]);inside=(Hold @($children|Where-Object {$_.ExecutablePath -ieq $helper})[0]);tool=(Hold @($children|Where-Object {$_.ExecutablePath -ieq $tool})[0])}
        Check ($started.shell -and $started.inside -and $started.tool) 'The stand-in app has a PowerShell helper, a helper in its install folder and a tool outside it'|Write-Host
        foreach($kind in $Changes){
            $started[('change'+$kind)]=Hold @(if($kind -eq 'shell'){$shells|Where-Object {$_.CommandLine -match 'EncodedCommand'}}else{$children|Where-Object {$_.ExecutablePath -ieq $changeHost}})[0]
            Check ($started[('change'+$kind)] -and (Wait-File (Join-Path $Work ($kind+'-started.txt')))) ('The stand-in app is in the middle of a '+$kind+' change')|Write-Host
        }
        $started
    }
    function Start-Cleanup([int]$WaitSeconds){
        $start=[Diagnostics.ProcessStartInfo]::new($shellPath)
        $start.Arguments='-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "'+$cleanup+'" -Action RemoveAll -OperationsRoot "'+$operations+'" -HostDirectory "'+$hostDirectory+'" -ChangeWaitSeconds '+$WaitSeconds+' -ConfirmApply'
        $start.UseShellExecute=$false;$start.RedirectStandardOutput=$true;$start.RedirectStandardError=$true
        $run=[Diagnostics.Process]::Start($start);$held.Add($run)
        @{process=$run;output=$run.StandardOutput.ReadToEndAsync()}
    }
    function Finish($Cleanup){Check ($Cleanup.process.WaitForExit(120000) -and $Cleanup.output.Wait(15000)) 'Uninstall cleanup finishes'|Write-Host;$Cleanup.process.WaitForExit();@{exit=$Cleanup.process.ExitCode;output=$Cleanup.output.Result}}

    $plain=Start-App (Join-Path $base 'plain') @()
    $done=Finish (Start-Cleanup 30)
    $result=$done.output|ConvertFrom-Json
    Check ($done.exit -eq 0 -and $result.status -eq 'completed') ('Uninstall cleanup completes (exit '+$done.exit+': '+(@($result.data.sessions)|ConvertTo-Json -Compress -Depth 5)+')')
    Check ($plain.app.WaitForExit(15000)) 'Uninstall cleanup closes the app'
    Check ($plain.shell.WaitForExit(15000) -and $plain.inside.WaitForExit(15000)) 'It closes the PowerShell helper the app started and the helper in its install folder'
    Check (-not $plain.tool.HasExited) 'It leaves a program the user opened from the app running'

    foreach($kind in 'host','shell'){
        $work=Join-Path $base ('stopped-'+$kind);$stopped=Start-App $work @($kind);$change=$stopped[('change'+$kind)]
        $cause=if($kind -eq 'host'){'tweak-apply'}else{'a PowerShell settings change'}
        $done=Finish (Start-Cleanup 2)
        Check ($done.exit -eq 5 -and $done.output -match ('Uninstall stopped: A change the app started is still running \('+[regex]::Escape($cause)+'\)\.')) ('A '+$kind+' change still running past the bound stops uninstall with exit 5 and its cause (exit '+$done.exit+': '+$done.output.Trim()+')')
        Check (-not ($stopped.app.HasExited -or $stopped.shell.HasExited -or $stopped.inside.HasExited -or $change.HasExited)) ('Stopping ends nothing: the app, its helpers and the '+$kind+' change keep running')
        New-Item -ItemType File -Path (Join-Path $work 'release.txt')|Out-Null
        Check ($change.WaitForExit(60000) -and $change.ExitCode -eq 0 -and (Test-Path -LiteralPath (Join-Path $work ($kind+'-done.txt')))) ('The '+$kind+' change finishes after the stopped uninstall')
        $stopped.app.Kill();[void]$stopped.app.WaitForExit(15000)
    }

    $work=Join-Path $base 'waited';$waited=Start-App $work @('host','shell')
    $cleanupRun=Start-Cleanup 120
    $waiting=$cleanupRun.process.StandardError.ReadLineAsync()
    Check ($waiting.Wait(60000) -and $waiting.Result -match '^Waiting for a change the app started to finish \(') 'Uninstall cleanup says it waits for the running change'
    Check (-not ($waited.app.HasExited -or $waited.shell.HasExited -or $waited.inside.HasExited)) 'While it waits, nothing the app started has been closed'
    New-Item -ItemType File -Path (Join-Path $work 'release.txt')|Out-Null
    $done=Finish $cleanupRun
    $result=$done.output|ConvertFrom-Json
    Check ($done.exit -eq 0 -and $result.status -eq 'completed') ('Uninstall cleanup completes once the change finished (exit '+$done.exit+')')
    Check ((Test-Path -LiteralPath (Join-Path $work 'shell-done.txt')) -and (Test-Path -LiteralPath (Join-Path $work 'host-done.txt')) -and $waited.changeShell.WaitForExit(15000) -and $waited.changeShell.ExitCode -eq 0) 'Both changes finished before the app was closed'
    Check ($waited.app.WaitForExit(15000) -and $waited.shell.WaitForExit(15000) -and $waited.inside.WaitForExit(15000) -and -not $waited.tool.HasExited) 'Then it closes the app and its helpers and leaves the tool running'

    $work=Join-Path $base 'orphaned';$orphaned=Start-App $work @('host','shell')
    $orphaned.app.Kill()
    Check ($orphaned.app.WaitForExit(15000) -and -not $orphaned.changeShell.HasExited -and -not $orphaned.changeHost.HasExited) 'Closing the app in the middle of a change leaves the change running'
    New-Item -ItemType File -Path (Join-Path $work 'release.txt')|Out-Null
    Check ($orphaned.changeShell.WaitForExit(60000) -and $orphaned.changeShell.ExitCode -eq 0 -and (Test-Path -LiteralPath (Join-Path $work 'shell-done.txt'))) 'A PowerShell change whose app closed writes past its lost output and records its result'
    Check ($orphaned.changeHost.WaitForExit(60000) -and $orphaned.changeHost.ExitCode -eq 0 -and (Test-Path -LiteralPath (Join-Path $work 'host-done.txt'))) 'A helper in the install folder whose app closed writes past its lost output and records its result'
}
finally{
    foreach($open in $held){try{if(-not $open.HasExited){$open.Kill();[void]$open.WaitForExit(15000)}}catch{};$open.Dispose()}
    if(Test-Path -LiteralPath $base){Remove-Item -LiteralPath $base -Recurse -Force}
}
Check (-not (Test-Path -LiteralPath $base)) 'Uninstall cleanup check removes its folder'
