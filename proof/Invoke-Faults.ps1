param([Parameter(Mandatory)][string]$Fault)
$ErrorActionPreference='Stop'
$iss='tools\release\RooIndustries.OptimizationSuite.iss'
$igs='backend\scripts\Invoke-GovernorSetup.ps1'
$timer='backend\native\Optimizer.Core\TimerStartupControl.cs'
$test='backend\scripts\Test-InstallFolderRights.ps1'
$faults=@{
    'move-skipped'=@(,@($iss,'  Target := ExpandConstant(''{#SetupSetting','  exit; Target := ExpandConstant(''{#SetupSetting'))
    'protectable-ignored'=@(,@('backend\native\Optimizer.Core\PolicyRootSecurity.cs','if (asProtected) continue;','if (asProtected && root.Length < 0) continue;'))
    'records-carried'=@(@($iss,"procedure CurStepChanged(CurStep: TSetupStep);`r`nbegin","procedure CurStepChanged(CurStep: TSetupStep);`r`nvar Code: Integer;`r`nbegin"),@($iss,"    LogOldState(OldInstallFolder + '\backend\state');","    Exec(ExpandConstant('{sys}\robocopy.exe'), '""' + OldInstallFolder + '\backend\state"" ""' + ExpandConstant('{app}\backend\state') + '"" /E', '', SW_HIDE, ewWaitUntilTerminated, Code);"))
    'close-skipped'=@(,@($iss,"    RegisterExtraCloseApplicationsResource(False, OldInstallFolder + '\app\{#AppExe}');","    Log('');"))
    'task-left'=@(,@($igs,"{`$taskAction=New-RooIndustriesElevatedTaskAction (Join-Path `$AppRoot 'app\RooIndustries.OptimizationSuite.App.exe')","{continue;`$taskAction=New-RooIndustriesElevatedTaskAction (Join-Path `$AppRoot 'app\RooIndustries.OptimizationSuite.App.exe')"))
    'timer-one-profile'=@(,@($igs,"(Invoke-Host 'timer-refresh-profiles' '').messages","(Invoke-Host 'timer-refresh-installed' '').message"))
    'moved-kept'=@(,@($iss,"    RegDeleteValue(HKLM, 'Software\RooIndustries\OptimizationSuite', 'MovedFrom');`r`n    UninstallData :=","    UninstallData :="))
    'scheduler-family-skipped'=@(,@($igs,"{`$null=Set-SessionRequestRoot `$task}","{continue}"))
    'retry-clean'=@(,@($iss,"  InstallFolderClean := Result and Clean and (MovedFrom = '');","  InstallFolderClean := Result and Clean and (OldInstallFolder = '');"))
    'parity-dropped'=@(,@($igs,",'Performance Vertex Utility Saved Launch Settings *'",''))
    'second-root'=@(,@($timer,'.FirstOrDefault(root =>','.Where(_ => marked.Count() == 1).FirstOrDefault(root =>'))
    'listing-ignored'=@(,@($igs,"    if(`$script:SchtasksExit -ne 0){throw ('Task Scheduler could not list the tasks (exit '+`$script:SchtasksExit+')')}`r`n",''))
    'gate-open'=@(,@($igs,"so the move is not finished: '+`$_.Exception.Message);return `$true}","so the move is not finished: '+`$_.Exception.Message);return `$false}"))
    'enable-separate'=@(@($igs,"    if(`$Enabled -and `$xml -match '(?s)<Settings>.*?</Settings>'){`$xml=`$xml.Replace(`$Matches[0],`$Matches[0].Replace('<Enabled>false</Enabled>','<Enabled>true</Enabled>'))}`r`n",''),@($igs,"    if(`$code -ne 0){throw ('Task Scheduler could not register it again (exit '+`$code+')')}","    if(`$code -ne 0){throw ('Task Scheduler could not register it again (exit '+`$code+')')}`r`n    if(`$Enabled){Invoke-Schtasks /Change /TN `$Name /ENABLE|Out-Null;if(`$script:SchtasksExit -ne 0){Write-Log ('Could not enable '+`$Name)}}"),@($igs,'-Action $taskAction -Settings $settings|Out-Null','-Action $taskAction|Out-Null;Enable-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath|Out-Null'))
    'failure-uncounted'=@(@($igs,"`$script:failures++;Write-Log ('Left task","Write-Log ('Left task"),@($igs,"`$failures++;Write-Log ('Left ","Write-Log ('Left "))
    'receipt-stale'=@(,@($timer,'if (!written && !string.Equals(OperationFiles.Hash(bytes)','if (!string.Equals(OperationFiles.Hash(bytes)'))
    'receipt-any'=@(,@($timer,'if (!written && !string.Equals(OperationFiles.Hash(bytes)','if (false && !string.Equals(OperationFiles.Hash(bytes)'))
    'account-unresolved'=@(,@($igs,"if(`$LASTEXITCODE -eq 0 -and `$sid -match '^S-1-[0-9-]+`$'){return `$sid}","if(`$false){return `$sid}"))
    'wizard-unchecked'=@(,@($iss,'; Check: PayloadReady',''))
    'no-worker'=@(,@($test,"    `$started=@(Wait-Worker `$default 0)","    Disable-ScheduledTask -TaskName `$task|Out-Null;foreach(`$worker in @(Worker-Of `$default)){Stop-Process -Id `$worker.ProcessId -Force}`r`n    `$started=@(Wait-Worker `$default 0)"))
}
if(-not $faults.ContainsKey($Fault)){throw ('Unknown fault '+$Fault)}
foreach($pair in $faults[$Fault]){
    $file,$find,$replace=$pair
    $path=Join-Path $PSScriptRoot ('..\'+$file)
    $text=[IO.File]::ReadAllText($path)
    $bom=[IO.File]::ReadAllBytes($path)[0] -eq 0xEF
    if(-not $text.Contains($find)){$find=$find.Replace("`r`n","`n");$replace=$replace.Replace("`r`n","`n")}
    if(-not $text.Contains($find)){throw ('Fault '+$Fault+' did not apply')}
    [IO.File]::WriteAllText($path,$text.Replace($find,$replace),[Text.UTF8Encoding]::new($bom))
}
Write-Host ('Applied fault '+$Fault)
