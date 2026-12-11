$proofSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$proofSystem=[Environment]::GetFolderPath('System');$proofWindows=[Environment]::GetFolderPath('Windows')
function Get-ProofHash([string]$Text){[BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.UTF8Encoding]::new($false).GetBytes($Text))).Replace('-','')}
function Get-ProofGovernorName([string]$Policy){'RooIndustriesOptimizationSuite.ProcessRules.'+(Get-ProofHash ($proofSid+'|'+$Policy.ToUpperInvariant())).Substring(0,20)}
function Get-ProofTimerName{'RooIndustries.Timer.'+(Get-ProofHash $proofSid).Substring(0,16)}
function Register-ProofGovernor([string]$TaskPath,[string]$App,[string]$Policy,[string]$RunLevel='Highest') {
    $arguments='--headless "'+(Join-Path $proofSystem 'cmd.exe')+'" /d /e:on /v:off /c set "SystemRoot='+$proofWindows+'"&call "'+(Join-Path $App 'backend\scripts\Start-RooIndustriesHelper.cmd')+'" " ?'+(Join-Path $App 'backend\bin\optimizer\Optimizer.Host.exe')+'?policy-run?'+(Join-Path $Policy 'worker-request.json')+'"'
    $execute=New-ScheduledTaskAction -Execute (Join-Path $proofSystem 'conhost.exe') -Argument $arguments -WorkingDirectory (Join-Path $App 'backend\bin\optimizer')
    $principal=New-ScheduledTaskPrincipal -UserId $proofSid -LogonType Interactive -RunLevel $RunLevel
    $settings=New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Priority 6
    $settings.Enabled=$false
    $clock=New-ScheduledTaskTrigger -Once -At ([DateTime]::Now) -RepetitionInterval (New-TimeSpan -Minutes 1)
    $logon=New-ScheduledTaskTrigger -AtLogOn -User $proofSid
    $logon.Repetition=$clock.Repetition
    Register-ScheduledTask -TaskName (Get-ProofGovernorName $Policy) -TaskPath $TaskPath -Description ('Roo Industries process rules | '+$proofSid+' | '+$Policy) -Action $execute -Principal $principal -Settings $settings -Trigger @($logon,$clock) -Force|Out-Null
}
function Register-ProofTimer([string]$TaskPath,[string]$Script,[string]$Policy) {
    $parts=@('--headless',(Join-Path $proofSystem 'WindowsPowerShell\v1.0\powershell.exe'),'-WindowStyle','Hidden','-NoLogo','-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',$Script)|ForEach-Object {if($_.Contains(' ')){'"'+$_+'"'}else{$_}}
    $root=-join([Text.Encoding]::BigEndianUnicode.GetBytes($Policy)|ForEach-Object {$_.ToString('X2')})
    $execute=New-ScheduledTaskAction -Execute (Join-Path $proofSystem 'conhost.exe') -Argument (($parts -join ' ')+' '+$root)
    $principal=New-ScheduledTaskPrincipal -UserId $proofSid -LogonType Interactive -RunLevel Limited
    $settings=New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    $settings.Enabled=$false
    Register-ScheduledTask -TaskName (Get-ProofTimerName) -TaskPath $TaskPath -Action $execute -Principal $principal -Settings $settings -Trigger (New-ScheduledTaskTrigger -AtLogOn -User $proofSid) -Force|Out-Null
}
