param([Parameter(Mandatory=$true)][string]$OutDir,[string]$Source='',[ValidateSet('All','locked-middle','killed-middle','killed-last','two-setups','put-back-fails')][string]$Scenario='All')
$ErrorActionPreference='Stop'
if(-not $Source){$Source=Join-Path $PSScriptRoot '..\..\..'}
. (Join-Path $PSScriptRoot 'Harness.Common.ps1')
. (Join-Path $PSScriptRoot '..\Shared\RegistryRedirect.ps1')
Assert-RooIndustriesDisposableMachine
if((Get-Process -Id $PID).SessionId -eq 0){throw 'This check needs an administrator desktop session.'}
$Source=Get-HarnessPlainPath $Source
$OutDir=Get-HarnessPlainPath $OutDir
if(Test-HarnessPath $OutDir){throw 'OutDir must be a new folder.'}
$null=[IO.Directory]::CreateDirectory($OutDir)
$id=[Guid]::NewGuid().ToString().ToUpperInvariant()
$name='RooIndustriesSetupCheck-'+$id.Substring(0,8)
$app=Join-Path $env:ProgramFiles $name
$group=Join-Path ([Environment]::GetFolderPath('CommonPrograms')) $name
$key='SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{'+$id+'}_is1'
$opened=Join-Path $OutDir 'opened.txt'
$signal=Join-Path $OutDir 'signal'
$installers=@{}
$stages=@{}
$failed=0
$runs=0

function Check([bool]$Passed,[string]$Text){
    if(-not $Passed){$script:failed++}
    Write-Output ($(if($Passed){'PASS '}else{'FAIL '})+$current+': '+$Text)
}
function Wait-For([scriptblock]$Test,[int]$Seconds){
    $end=[DateTime]::UtcNow.AddSeconds($Seconds)
    while([DateTime]::UtcNow -lt $end){if(& $Test){return $true};Start-Sleep -Milliseconds 200}
    return $false
}
function New-Installer([string]$Kind,[string]$Version){
    $stage=Join-Path $OutDir $Kind
    foreach($folder in 'app','assets\brand\roo-industries','backend\scripts','backend\native\Storage','backend\native\ProcessOutput','tools'){
        $null=[IO.Directory]::CreateDirectory((Join-Path $stage $folder))
    }
    foreach($file in 'LICENSE.txt','README-BETA.txt','app\one.txt','app\two.txt',('app\'+$Kind+'-only.txt'),'tools\last.txt'){
        [IO.File]::WriteAllText((Join-Path $stage $file),$Kind+' '+$file)
    }
    $shared='assets\brand\roo-industries\favicon.ico','backend\scripts\Invoke-GovernorSetup.ps1','backend\scripts\BrandCompatibility.Common.ps1',
        'backend\native\Storage\RooIndustriesPublication.cs','backend\native\ProcessOutput\RooIndustriesProcessStop.cs'
    foreach($file in $shared){[IO.File]::Copy((Join-Path $Source $file),(Join-Path $stage $file))}
    $code='static class '+$Kind+'App{static void Main(){System.IO.File.AppendAllText(@"'+$opened+'","'+$Kind+'\r\n");}}'
    Add-Type -TypeDefinition $code -OutputType ConsoleApplication -OutputAssembly (Join-Path $stage 'app\RooIndustries.OptimizationSuite.App.exe')
    $text=[IO.File]::ReadAllText((Join-Path $Source 'tools\release\RooIndustries.OptimizationSuite.iss'))
    $edits=[ordered]@{
        'AppId={{746C4DD8-B7BA-48CD-9FFA-0C378F19368A}'='AppId={{'+$id+'}'
        'DefaultDirName={autopf}\Roo Industries\Optimization Suite'='DefaultDirName={autopf}\'+$name
        'DefaultGroupName=Performance Vertex Utility'='DefaultGroupName='+$name
        'Flags: ignoreversion recursesubdirs createallsubdirs'='Flags: ignoreversion recursesubdirs createallsubdirs; AfterInstall: PauseAfterFile'
        'Name: "{group}\Beta tester guide"; Filename: "{app}\README-BETA.txt"'='Name: "{group}\Beta tester guide"; Filename: "{app}\README-BETA.txt"; BeforeInstall: PauseAt(''icons'')'
    }
    foreach($edit in $edits.GetEnumerator()){
        if(-not $text.Contains($edit.Key)){throw ('The setup script no longer contains: '+$edit.Key)}
        $text=$text.Replace($edit.Key,$edit.Value)
    }
    $text+=@'

procedure PauseAt(const Step: String);
var
  Signal: String;
begin
  Signal := ExpandConstant('{param:PauseSignal}');
  if (Signal = '') or (CompareText(ExpandConstant('{param:PauseStep}'), Step) <> 0) then
    exit;
  SaveStringToFile(Signal, Step, False);
  while FileExists(Signal) do
    Sleep(50);
end;

procedure PauseAfterFile;
begin
  PauseAt(Copy(ExpandConstant(CurrentFilename), Length(ExpandConstant('{app}\')) + 1, 260));
end;
'@
    $script=Join-Path $OutDir ($Kind+'.iss')
    [IO.File]::WriteAllText($script,$text,[Text.UTF8Encoding]::new($false))
    $iscc=@((Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'),(Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'),(Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe'))|
        Where-Object {Test-HarnessPath $_}|Select-Object -First 1
    if(-not $iscc){throw 'Inno Setup 6 was not found.'}
    $hashes=@{GovernorSetupHash=$shared[1];GovernorSetupCommonHash=$shared[2];PublicationHash=$shared[3];ProcessStopHash=$shared[4]}
    $arguments=@('/Q',('/DAppVersion='+$Version),('/DAppNumericVersion='+$Version+'.0'),('/DSourceDir='+$stage),('/DOutputDir='+$OutDir),('/DOutputName='+$name+'-'+$Kind))
    foreach($hash in $hashes.GetEnumerator()){$arguments+='/D'+$hash.Key+'='+(Get-HarnessFileSha256 (Join-Path $stage $hash.Value))}
    & $iscc @arguments $script
    if($LASTEXITCODE -ne 0){throw ('The '+$Kind+' fixture installer could not be built.')}
    $installers[$Kind]=Join-Path $OutDir ($name+'-'+$Kind+'.exe')
    $stages[$Kind]=$stage
}
function Get-Files([string]$Root){
    $files=@{}
    foreach($file in Get-HarnessTree $Root -FilesOnly){
        $relative=$file.FullName.Substring($Root.Length+1)
        if($relative -notmatch '^(previous|setup)\\' -and $relative -notmatch '(^|\\)is-[^\\]+\.tmp$'){$files[$relative]=Get-HarnessFileSha256 $file.FullName}
    }
    return $files
}
function Get-Difference($Expected,$Actual,[string]$Ignore='^$'){
    @(@($Expected.Keys)+@($Actual.Keys)|Sort-Object -Unique|Where-Object {$_ -notmatch $Ignore -and $Expected[$_] -cne $Actual[$_]})
}
function Check-Files($Expected,[string]$Text,[string]$Ignore='^$'){
    $difference=@(Get-Difference $Expected (Get-Files $app) $Ignore)
    Check (-not $difference.Count) ($Text+$(if($difference.Count){' (differs: '+($difference -join ', ')+')'}))
}
function Start-Setup([string]$Kind,[string]$Arguments=''){
    $script:runs++
    $script:log=Join-Path $OutDir ('{0:d2}-{1}-{2}.log' -f $script:runs,$current,$Kind)
    $run=Start-Process -FilePath $installers[$Kind] -ArgumentList ('/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /CLOSEAPPLICATIONS /LOG="'+$script:log+'" '+$Arguments) -PassThru
    $null=$run.Handle
    return $run
}
function Wait-Setup($Run){
    if(-not $Run.WaitForExit(240000)){throw ('Setup did not finish in '+$current+'.')}
    return $Run.ExitCode
}
function Start-PausedSetup([string]$Step,[string]$Arguments=''){
    $run=Start-Setup 'new' ('/PauseStep="'+$Step+'" /PauseSignal="'+$signal+'" '+$Arguments)
    if(-not (Wait-For {Test-HarnessPath $signal} 120)){throw ('Setup did not reach '+$Step+'.')}
    return $run
}
function Resume-Setup{[IO.File]::Delete($signal)}
function Get-SetupProcesses{@(Get-CimInstance Win32_Process|Where-Object {$_.CommandLine -and $_.CommandLine.Contains($name+'-') -and $_.Name -match '\.(exe|tmp)$' -and $_.ProcessId -ne $PID})}
function Stop-Setups{
    foreach($process in Get-SetupProcesses){Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue}
    if(-not (Wait-For {-not (Get-SetupProcesses).Count} 30)){throw 'A fixture setup could not be stopped.'}
    Resume-Setup
}
function Hold-File([string]$Relative){
    $path=Join-Path $app $Relative
    $code='$file=[IO.File]::Open("'+$path+'","Open","Read","Read");Start-Sleep 600'
    $argument='-NoProfile -EncodedCommand '+[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
    $null=Register-ScheduledTask -TaskName $name -Principal (New-ScheduledTaskPrincipal -UserId 'SYSTEM') -Action (New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argument)
    Start-ScheduledTask -TaskName $name
    if(-not (Wait-For {try{[IO.File]::Open($path,'Open','ReadWrite','ReadWrite').Dispose();$false}catch{$true}} 60)){throw ('The other session did not hold '+$Relative+'.')}
}
function Clear-Hold{
    Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue
}
function Remove-App{
    Clear-Hold
    Stop-Setups
    foreach($path in $app,$group){if(Test-HarnessPath $path){Remove-HarnessDirectory $path}}
    [IO.File]::Delete($opened)
    [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($key,$false)
}
function Install-Old{
    Remove-App
    if((Wait-Setup (Start-Setup 'old')) -ne 0){throw 'The old fixture could not be installed.'}
    $script:old=Get-Files $app
}
function Test-Mark{Test-HarnessPath (Join-Path $app 'previous\ready')}
function Test-Log([string]$Path,[string]$Text){
    if(-not (Test-HarnessPath $Path)){return $false}
    $reader=[IO.StreamReader]::new([IO.File]::Open($Path,'Open','Read','ReadWrite'))
    try{$reader.ReadToEnd().Contains($Text)}finally{$reader.Dispose()}
}
function Complete-Update{
    Check ((Wait-Setup (Start-Setup 'new')) -eq 0) 'the next setup installs'
    Check-Files (Get-Files $stages.new) 'the next setup leaves exactly the new version' '^unins000\.'
    Check (-not (Test-HarnessPath (Join-Path $app 'previous'))) 'no saved copy is left'
}

$scenarios=[ordered]@{
    'locked-middle'={
        $run=Start-PausedSetup 'app\one.txt'
        Hold-File 'tools\last.txt'
        Resume-Setup
        Check ((Wait-Setup $run) -ne 0) 'setup stops when a file is locked while copying'
        Check-Files $old 'the old version is back, file for file'
        Check (-not (Test-HarnessPath (Join-Path $app 'previous'))) 'the saved copy is removed'
    }
    'killed-middle'={
        $null=Start-PausedSetup 'app\RooIndustries.OptimizationSuite.App.exe'
        Stop-Setups
        Check (Test-Mark) 'the saved copy is marked complete after the kill'
        $killed=Get-Files $app
        Hold-File 'app\one.txt'
        Check ((Wait-Setup (Start-Setup 'new')) -ne 0) 'the next setup stops while a new file is held'
        Check-Files $killed 'it changes no file before it stops'
        Clear-Hold
        Hold-File 'tools\last.txt'
        Check ((Wait-Setup (Start-Setup 'new')) -ne 0) 'the next setup stops while an unchanged file is held'
        Check-Files $old 'the old version is back, file for file' '^app\\new-only\.txt$'
        Check (Test-Log $log 'so nothing new was installed') 'its message does not say that nothing was changed'
    }
    'killed-last'={
        $null=Start-PausedSetup 'icons'
        Stop-Setups
        $killed=Get-Files $app
        Check-Files (Get-Files $stages.new) 'every new file is in place at the kill' '^unins000\.'
        Hold-File 'tools\last.txt'
        Check ((Wait-Setup (Start-Setup 'new')) -ne 0) 'the next setup stops while a file is held'
        Check-Files $killed 'the new version stays, file for file'
    }
    'two-setups'={
        $first=Start-PausedSetup 'app\one.txt'
        $second=Start-Setup 'new' '/ROORELAUNCH=1'
        $refusal=$log
        Check (Wait-For {Test-Log $refusal 'Another setup of this app is still open'} 60) 'the second setup is refused'
        Start-Sleep 3
        Check (-not (Test-HarnessPath $opened)) 'the app is not opened while the first setup copies'
        Resume-Setup
        Check ((Wait-Setup $first) -eq 0) 'the first setup finishes'
        Check ((Wait-Setup $second) -eq 7) 'the second setup ends with the exit code of a refusal'
        Check-Files (Get-Files $stages.new) 'exactly the new version is installed' '^unins000\.'
        Check (Wait-For {(Test-HarnessPath $opened) -and [IO.File]::ReadAllText($opened) -ceq "new`r`n"} 20) 'the second setup opens the new version once, after the first'
    }
    'put-back-fails'={
        $run=Start-PausedSetup 'app\one.txt' '/ROORELAUNCH=1'
        $blocked=Join-Path $app 'app\two.txt\block'
        $null=[IO.Directory]::CreateDirectory($blocked)
        Resume-Setup
        Check ((Wait-Setup $run) -ne 0) 'setup reports that it failed'
        Check (Test-Mark) 'the saved copy stays for the next setup'
        Check (Test-Log $log 'the app may be incomplete. Run setup again to fix it.') 'the log says the app may be incomplete'
        Check (Wait-For {(Get-SetupProcesses).Count -gt 0} 20) 'setup opens again in a window'
        Check (-not (Test-HarnessPath $opened)) 'the incomplete app is not opened'
        Stop-Setups
        Remove-HarnessDirectory (Split-Path $blocked -Parent)
    }
}

$current='build'
try {
    [IO.File]::Copy((Join-Path $Source 'tools\release\SetupProcess.iss'),(Join-Path $OutDir 'SetupProcess.iss'))
    New-Installer 'old' '0.0.1'
    New-Installer 'new' '0.0.2'
    foreach($current in @($scenarios.Keys)){
        if($Scenario -notin 'All',$current){continue}
        Install-Old
        . $scenarios[$current]
        Clear-Hold
        Complete-Update
    }
} finally {
    Remove-App
}
exit $failed
