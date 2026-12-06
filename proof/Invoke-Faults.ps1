param([Parameter(Mandatory)][string]$Fault)
$ErrorActionPreference='Stop'
$iss='tools\release\RooIndustries.OptimizationSuite.iss'
$faults=@{
    'move-skipped'=@(,@($iss,'  Target := ExpandConstant(''{#SetupSetting','  exit; Target := ExpandConstant(''{#SetupSetting'))
    'protectable-ignored'=@(,@('backend\native\Optimizer.Core\PolicyRootSecurity.cs','if (asProtected) continue;','if (asProtected && root.Length < 0) continue;'))
    'records-carried'=@(@($iss,"procedure CurStepChanged(CurStep: TSetupStep);`r`nbegin","procedure CurStepChanged(CurStep: TSetupStep);`r`nvar Code: Integer;`r`nbegin"),@($iss,"    LogOldState(OldInstallFolder + '\backend\state');","    Exec(ExpandConstant('{sys}\robocopy.exe'), '""' + OldInstallFolder + '\backend\state"" ""' + ExpandConstant('{app}\backend\state') + '"" /E', '', SW_HIDE, ewWaitUntilTerminated, Code);"))
    'close-skipped'=@(,@($iss,"    RegisterExtraCloseApplicationsResource(False, OldInstallFolder + '\app\{#AppExe}');","    Log('');"))
}
foreach($pair in $faults[$Fault]){
    $file,$find,$replace=$pair
    $text=[IO.File]::ReadAllText((Resolve-Path $file))
    if(-not $text.Contains($find)){$find=$find.Replace("`r`n","`n");$replace=$replace.Replace("`r`n","`n")}
    if(-not $text.Contains($find)){throw ('Fault '+$Fault+' did not apply')}
    [IO.File]::WriteAllText((Resolve-Path $file),$text.Replace($find,$replace),[Text.UTF8Encoding]::new($text.StartsWith([char]0xFEFF)))
}
Write-Host ('Applied fault '+$Fault)
