param([Parameter(Mandatory)][string]$Fault)
$ErrorActionPreference='Stop'
$iss='tools\release\RooIndustries.OptimizationSuite.iss'
$faults=@{
    'delete-elevated'=@(,@($iss,'    Dropped := ImpersonateLoggedOnUser(Token);','    Dropped := True;'))
    'junction-followed'=@(,@($iss,' and ((Info.Attributes and $400) = 0)',''))
    'cleanup-early'=@(,@($iss,"    GovernorResumed := RunGovernorSetup('Resume', ExpandConstant('{app}'), '');","    if MovedFrom <> '' then DeleteWithoutAdminRights(MovedFrom); GovernorResumed := RunGovernorSetup('Resume', ExpandConstant('{app}'), '');"))
    'refused-kept'=@(,@($iss,"      if CompareText(Registered, ExpandConstant('{app}')) = 0 then","      if False then"))
}
foreach($pair in $faults[$Fault]){
    $file,$find,$replace=$pair
    $text=[IO.File]::ReadAllText((Resolve-Path $file))
    if(-not $text.Contains($find)){throw ('Fault '+$Fault+' did not apply')}
    [IO.File]::WriteAllText((Resolve-Path $file),$text.Replace($find,$replace),[Text.UTF8Encoding]::new($text.StartsWith([char]0xFEFF)))
}
Write-Host ('Applied fault '+$Fault)
