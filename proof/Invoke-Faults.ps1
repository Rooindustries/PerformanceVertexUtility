param([Parameter(Mandatory)][string]$Fault)
$ErrorActionPreference='Stop'
$iss='tools\release\RooIndustries.OptimizationSuite.iss'
$faults=@{
    'delete-elevated'=@(,@($iss,'      Dropped := ImpersonateLoggedOnUser(Token);','      Dropped := True;'))
    'junction-followed'=@(,@($iss,'if ((Info.Attributes and FILE_ATTRIBUTE_DIRECTORY) <> 0) and ((Info.Attributes and $400) = 0) then','if (Info.Attributes and FILE_ATTRIBUTE_DIRECTORY) <> 0 then'))
    'cleanup-early'=@(,@($iss,"    GovernorResumed := RunGovernorSetup('Resume', ExpandConstant('{app}'), '');","    if MovedFrom <> '' then DeleteWithoutAdminRights(MovedFrom, False); GovernorResumed := RunGovernorSetup('Resume', ExpandConstant('{app}'), '');"))
    'refused-kept'=@(,@($iss,"      if DeleteWithoutAdminRights(ExpandConstant('{app}'), True) then","      if False then"))
    'ancestor-followed'=@(,@($iss,'  Result := Result and ((Info.Attributes and $400) = 0) and (CompareText(PlainPath(HandlePath(Handle)), Path) = 0);','  Result := True;'))
    'uninstall-unchecked'=@(,@($iss,"    if CompareText(Registered, ExpandConstant('{app}')) <> 0 then","    if False then"))
    'token-high'=@(,@($iss,'  Result := SetTokenLabel(Token, 25, Lowered, 8);','  Result := True;'))
    'old-uninstaller-kept'=@(,@($iss,"  if not FileExists(Folder + '\unins000.dat') then","  if True then"))
    'uninstaller-by-path'=@(,@($iss,"      Passed := DeleteHeld(Logged, Physical + '\unins000.dat', Problem)","      begin CloseHandle(Logged); Logged := -1; Passed := DeleteFile(Physical + '\unins000.dat'); end"))
    'uninstaller-links'=@(,@($iss,'  else if Info.Links <> 1 then','  else if False then'))
    'uninstaller-unpaired'=@(,@($iss,"  if Passed and FileExists(Physical + '\unins000.exe') then","  if FileExists(Physical + '\unins000.exe') then"))
}
foreach($pair in $faults[$Fault]){
    $file,$find,$replace=$pair
    $text=[IO.File]::ReadAllText((Resolve-Path $file))
    if(-not $text.Contains($find)){throw ('Fault '+$Fault+' did not apply')}
    [IO.File]::WriteAllText((Resolve-Path $file),$text.Replace($find,$replace),[Text.UTF8Encoding]::new($text.StartsWith([char]0xFEFF)))
}
Write-Host ('Applied fault '+$Fault)
