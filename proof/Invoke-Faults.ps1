param([Parameter(Mandatory)][string]$Fault)
$ErrorActionPreference='Stop'
$iss='tools\release\RooIndustries.OptimizationSuite.iss'
$faults=@{
    'move-skipped'=@(,@($iss,'  Target := ExpandConstant(''{#SetupSetting','  exit; Target := ExpandConstant(''{#SetupSetting'))
    'protectable-ignored'=@(,@('backend\native\Optimizer.Core\PolicyRootSecurity.cs','if (asProtected) continue;','if (asProtected && root.Length < 0) continue;'))
    'records-carried'=@(@($iss,"procedure CurStepChanged(CurStep: TSetupStep);`r`nbegin","procedure CurStepChanged(CurStep: TSetupStep);`r`nvar Code: Integer;`r`nbegin"),@($iss,"    LogOldState(OldInstallFolder + '\backend\state');","    Exec(ExpandConstant('{sys}\robocopy.exe'), '""' + OldInstallFolder + '\backend\state"" ""' + ExpandConstant('{app}\backend\state') + '"" /E', '', SW_HIDE, ewWaitUntilTerminated, Code);"))
    'close-skipped'=@(,@($iss,"    RegisterExtraCloseApplicationsResource(False, OldInstallFolder + '\app\{#AppExe}');","    Log('');"))
    'task-left'=@(,@('backend\scripts\Invoke-GovernorSetup.ps1',"{`$action=New-RooIndustriesElevatedTaskAction (Join-Path `$AppRoot 'app\RooIndustries.OptimizationSuite.App.exe')","{continue;`$action=New-RooIndustriesElevatedTaskAction (Join-Path `$AppRoot 'app\RooIndustries.OptimizationSuite.App.exe')"))
    'timer-one-profile'=@(,@('backend\scripts\Invoke-GovernorSetup.ps1',"(Invoke-Host 'timer-refresh-profiles' '').messages","(Invoke-Host 'timer-refresh-installed' '').message"))
    'moved-kept'=@(,@($iss,"    RegDeleteValue(HKLM, 'Software\RooIndustries\OptimizationSuite', 'MovedFrom');`r`n    UninstallData :=","    UninstallData :="))
    'scheduler-family-skipped'=@(,@('backend\scripts\Invoke-GovernorSetup.ps1',"{`$null=Set-SessionRequestRoot `$task}","{continue}"))
    'retry-clean'=@(,@($iss,"  InstallFolderClean := Result and Clean and (MovedFrom = '');","  InstallFolderClean := Result and Clean and (OldInstallFolder = '');"))
    'parity-dropped'=@(,@('backend\scripts\Invoke-GovernorSetup.ps1',",'Performance Vertex Utility Saved Launch Settings *'",''))
    'second-root'=@(,@('backend\native\Optimizer.Core\TimerStartupControl.cs','.FirstOrDefault(root =>','.Where(_ => marked.Count() == 1).FirstOrDefault(root =>'))
}
foreach($pair in $faults[$Fault]){
    $file,$find,$replace=$pair
    $text=[IO.File]::ReadAllText((Resolve-Path $file))
    if(-not $text.Contains($find)){$find=$find.Replace("`r`n","`n");$replace=$replace.Replace("`r`n","`n")}
    if(-not $text.Contains($find)){throw ('Fault '+$Fault+' did not apply')}
    [IO.File]::WriteAllText((Resolve-Path $file),$text.Replace($find,$replace),[Text.UTF8Encoding]::new($text.StartsWith([char]0xFEFF)))
}
Write-Host ('Applied fault '+$Fault)
