param([Parameter(Mandatory)][string]$Fault)
$ErrorActionPreference='Stop'
$iss='tools\release\RooIndustries.OptimizationSuite.iss'
$common='backend\scripts\BrandCompatibility.Common.ps1'
$native='backend\native\Optimizer.Core\PolicyRootSecurity.cs'
$faults=@{
    'clm-refuses'=@(,@($common,'if($code -eq 0 -and $text -clike "pass`n*"){return ''''}','if($false){return ''''}'))
    'clm-allows'=@(,@($common,'if($code -eq 0 -and $text -clike "pass`n*"){return ''''}','return '''''))
    'ps-pass-skipped'=@(,@($common,'if($code -eq 0 -and $text -clike "pass`n*"){return ''''}','if($code -eq 0){return ''''}'))
    'setup-pass-skipped'=@(,@($iss,'  Result := Passed and (Copy(Text, 1, 5) = ''pass'' + #10);','  Result := Passed;'))
    'root-allow'=@(,@($native,'!rule.IsInherited && !(top && Prescribed(rule))','!rule.IsInherited && !top'))
    'deny-accepted'=@(,@($native,'if (rule.AccessControlType == AccessControlType.Deny || !rule.IsInherited && !(top && Prescribed(rule))) return','if (rule.AccessControlType == AccessControlType.Deny) continue; if (!rule.IsInherited && !(top && Prescribed(rule))) return'))
    'recovery-armed'=@(,@($iss,'    DisarmRecovery;',''))
    'uninstall-log-runs'=@(@($iss,'      Abort;','      exit;'),@($iss,'[UninstallDelete]',"[UninstallDelete]`nType: filesandordirs; Name: ""{app}\setup"""))
    'records-kept'=@(,@($iss,'(Clean or DropOldState(ExpandConstant(''{app}'')))','True'))
    'resume-early'=@(@($iss,'InstallFolderTrusted and InstallFolderClean then','InstallFolderClean then'),@($iss,'  InstallFolderClean := Result and Clean;','  InstallFolderClean := Clean;'))
    'suspend-failure-kept'=@(@($iss,'    InstallFolderTrusted := False;',''),@($iss,'    InstallFolderClean := False;',''))
    'relaunch-default'=@(,@($iss,'  WaitForUpdateApp;','  WaitForUpdateApp; PayloadInstalled := True;'))
    'worker-from-app'=@(,@('backend\scripts\Invoke-GovernorSetup.ps1','$workerScript=Join-Path $HostRoot ''backend\scripts\Invoke-ProcessPolicyWorker.ps1''','$workerScript=Join-Path $AppRoot ''backend\scripts\Invoke-ProcessPolicyWorker.ps1'''))
    'deleted-before-copy'=@(@($iss,'[Dirs]',"[InstallDelete]`nType: filesandordirs; Name: ""{app}\backend\bin\optimizer""`nType: filesandordirs; Name: ""{app}\backend\scripts""`n[Dirs]"),@($iss,'; BeforeInstall: SetAsideOldProgram',''))
    'aside-kept'=@(,@($iss,"    if GetArrayLength(SetAside) > 0 then`n      DelTree(AsidePath(''), True, True, True);`n",''))
    'launcher-from-copy'=@(,@('backend\scripts\Invoke-ProcessPolicyWorker.ps1',"if(`$AppRoot){`$script:RooIndustriesInstallRoot=`$AppRoot}",''))
    'family-left-out'=@(,@($iss,'Roo Protected Session |',''))
    'other-root-kept'=@(,@('backend\scripts\Invoke-GovernorSetup.ps1','$script:RooIndustriesInstallRoot=$appRootPath',''))
    'held-widened'=@(,@($native,'string.Equals(entry.FullName, exempt, StringComparison.OrdinalIgnoreCase)','exempt is not null'))
    'cleanup'=@(,@('backend\scripts\Test-InstallFolderRights.ps1','$uninstaller=Join-Path $App ''unins000.exe''','throw (''uninstall fault for ''+$App)'))
    'test-writes-shared'=@(,@('backend\scripts\Test-InstallFolderRights.ps1','    New-ItemProperty -LiteralPath (''HKLM:\''+$markerKey) -Name $marker -Value $otherSid -PropertyType String|Out-Null',"    New-ItemProperty -LiteralPath ('HKLM:\'+`$markerKey) -Name `$marker -Value `$otherSid -PropertyType String|Out-Null`n    if(-not (Test-Path -LiteralPath `$shared)){New-Item -Path `$shared|Out-Null}`n    New-ItemProperty -LiteralPath `$shared -Name `$marker -Value `$otherSid -PropertyType String -Force|Out-Null"))
    'scheduler-failure-removed'=@(@($iss,"        AddLeft(Result, 'the scheduled task ' + Names[Index] + ' (exit ' + IntToStr(Code) + ')');","        Log('Removed the scheduled task ' + Names[Index] + '.');"),@($iss,"    AddLeft(Result, 'any scheduled task of the app, because Task Scheduler could not list them (exit ' + IntToStr(Code) + ')');","    Log('Task Scheduler could not list the scheduled tasks (exit ' + IntToStr(Code) + ').');"))
    'recovery-list-as-absent'=@(,@($iss,"  if ListRootTasks(Names, Code) then`n  begin`n    Index","  ListRootTasks(Names, Code);`n  begin`n    Index"))
}
if(-not $faults.ContainsKey($Fault)){throw ('Unknown fault '+$Fault)}
foreach($change in $faults[$Fault]){
    $file,$find,$replace=$change
    $text=[IO.File]::ReadAllText((Resolve-Path $file))
    if(-not $text.Contains($find)){throw ('Fault '+$Fault+' did not apply to '+$file)}
    [IO.File]::WriteAllText((Resolve-Path $file),$text.Replace($find,$replace),[Text.UTF8Encoding]::new($text.StartsWith([char]0xFEFF)))
}
Write-Host ('Applied fault '+$Fault)
