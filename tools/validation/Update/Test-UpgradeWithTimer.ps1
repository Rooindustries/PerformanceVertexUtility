param([Parameter(Mandatory=$true)][string]$OldInstaller,[Parameter(Mandatory=$true)][string]$NewInstaller,[Parameter(Mandatory=$true)][string]$OutDir)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Harness.Common.ps1')
. (Join-Path $PSScriptRoot '..\Shared\RegistryRedirect.ps1')
Assert-RooIndustriesDisposableMachine
$app=Join-Path $env:ProgramFiles 'Roo Industries\Optimization Suite'
$gui=Join-Path $app 'app\RooIndustries.OptimizationSuite.App.exe'
$hostExe=Join-Path $app 'backend\bin\optimizer\Optimizer.Host.exe'
if(Test-HarnessPath $app){throw 'The app is already installed; this check needs a machine without it.'}
$null=New-Item -ItemType Directory -Path $OutDir -Force
$failed=0
$lockTask='upgrade-check-'+[Guid]::NewGuid().ToString('N')
function Check([bool]$Passed,[string]$Name){if(-not $Passed){$script:failed++};Write-Output ($(if($Passed){'PASS '}else{'FAIL '})+$Name)}
function Invoke-Setup([string]$File,[string]$Arguments,[string]$Log){
    $run=Start-Process -FilePath $File -ArgumentList ('/VERYSILENT /SUPPRESSMSGBOXES /NORESTART '+$Arguments+' /LOG="'+(Join-Path $OutDir $Log)+'"') -PassThru
    if(-not $run.WaitForExit(240000)){throw ('Setup did not finish: '+$Log)}
    return $run.ExitCode
}
function Invoke-Helper([string]$Action,[hashtable]$Fields){
    $json=(@{schemaVersion=1;repoRoot=$app;confirm=$true}+$Fields)|ConvertTo-Json -Depth 6 -Compress
    $reply=(@($json|& $hostExe $Action '-') -join "`n")|ConvertFrom-Json
    if($reply.status -cne 'completed'){throw ($Action+': '+$reply.error.message)}
}
function Set-Timer($Selections){
    $preview=Join-Path $OutDir ([Guid]::NewGuid().ToString('N')+'.json')
    Invoke-Helper 'tweak-preview' @{profileId='upgrade-timer-check';selections=@($Selections);outputPath=$preview}
    Invoke-Helper 'tweak-apply' @{previewPath=$preview;reviewHash=(Get-HarnessFileSha256 $preview)}
}
function Get-AppFiles{@(Get-HarnessTree $app -FilesOnly|ForEach-Object {$_.FullName+' '+(Get-HarnessFileSha256 $_.LongPath)}|Sort-Object) -join "`n"}
function Get-Timer{@(Get-CimInstance Win32_Process -Filter "Name='Optimizer.Host.exe'"|Where-Object {$_.ExecutablePath -ieq $hostExe -and $_.CommandLine -match '--timer-worker'})}
if((Invoke-Setup $OldInstaller '' 'old.log') -ne 0){throw 'The old version could not be installed.'}
$oldVersion=(Get-HarnessItem $gui).VersionInfo.ProductVersion
try {
    Set-Timer @{settingId='windows.14ff050f1e4e53b5';optionId='choice-88665aca77848447'}
    $before=@(Get-Timer)
    Check ($before.Count -eq 1) 'The timer runs before the update'
    $ended=Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\cmd.exe') -ArgumentList '/c exit' -WindowStyle Hidden -PassThru
    $ended.WaitForExit()
    $code=Invoke-Setup $NewInstaller ('/CLOSEAPPLICATIONS /ROORELAUNCH=1 /ROOWAITPID='+$ended.Id) 'new.log'
    Check ($code -eq 0) ('The update installs while the timer runs: exit '+$code)
    Check ((Get-HarnessItem $gui).VersionInfo.ProductVersion -ne $oldVersion) ('The version changed from '+$oldVersion)
    $after=@(Get-Timer)
    Check ($after.Count -eq 1 -and $after[0].ProcessId -ne $before[0].ProcessId) 'The timer runs again after the update'
    $record=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SOFTWARE\RooIndustries\OptimizationSuite\SuspendedForMove')
    Check (-not $record -or $record.ValueCount -eq 0) 'Setup left no record of a timer it still has to start'
    Get-Process|Where-Object {$_.Path -ieq $gui}|Stop-Process -Force
    $files=Get-AppFiles
    $hold='$file=[IO.File]::Open("'+$hostExe.Replace('.exe','.dll')+'","Open","Read","Read");Start-Sleep 600'
    $hold=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($hold))
    $null=Register-ScheduledTask -TaskName $lockTask -Principal (New-ScheduledTaskPrincipal -UserId 'SYSTEM') -Action (New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -EncodedCommand '+$hold))
    Start-ScheduledTask -TaskName $lockTask
    Start-Sleep 8
    $code=Invoke-Setup $NewInstaller '/CLOSEAPPLICATIONS' 'locked.log'
    Check ($code -ne 0) ('Setup stops while another Windows session holds an app file: exit '+$code)
    Check ((Get-AppFiles) -ceq $files) 'Every installed file is unchanged after setup stopped'
} finally {
    Stop-ScheduledTask -TaskName $lockTask -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $lockTask -Confirm:$false -ErrorAction SilentlyContinue
    Get-Process|Where-Object {$_.Path -ieq $gui}|Stop-Process -Force -ErrorAction SilentlyContinue
    Set-Timer @()
}
exit $failed
