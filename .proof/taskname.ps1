$ErrorActionPreference='Stop'
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'backend\scripts\OperationState.Common.ps1')
$app=[IO.Path]::Combine([IO.Path]::GetDirectoryName([IO.Path]::Combine($env:LOCALAPPDATA,'RooIndustries\OptimizationSuite','operations')),'process-rules')
$cases=[ordered]@{
    'app'=$app
    'scenario-folder'=(Join-Path $env:RUNNER_TEMP 'governor-scenario\process-rules')
    'short-name-temp'=(Join-Path $env:TEMP 'process-rules')
    'trailing-separator'=$app+'\'
    'forward-slashes'=$app.Replace('\','/')
    'lower-case-drive'=$app.Substring(0,1).ToLowerInvariant()+$app.Substring(1)
    'unc-admin-share'='\\localhost\'+$app.Substring(0,1)+'$'+$app.Substring(2)
    'dot-segments'=(Split-Path $app -Parent)+'\.\x\..\process-rules'
    'doubled-separator'=(Split-Path $app -Parent)+'\\process-rules'
    'setup-recorded'=[IO.Path]::GetFullPath($app.Replace('/','\'))
}
try {$cases['scripts-data-root']=Join-Path (Get-RooIndustriesLocalDataRoot) 'process-rules'} catch {Write-Output ('TASKNAME scripts-data-root unavailable: '+$_.Exception.Message)}
$sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
function Identity([string]$Root){
    $hash=[Security.Cryptography.SHA256]::Create()
    try {$suffix=([BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($sid+'|'+$Root.ToUpperInvariant())))).Replace('-','').Substring(0,20)} finally {$hash.Dispose()}
    return @{root=$Root;name='RooIndustriesOptimizationSuite.ProcessRules.'+$suffix;legacy=$script:RooIndustriesLegacyIdentity.policyTask+$suffix;description='Roo Industries process rules | '+$sid+' | '+$Root;legacyDescription=$script:RooIndustriesLegacyIdentity.policyDescription+$sid+' | '+$Root}
}
$failed=0
foreach($case in $cases.Keys){
    $old=Identity ([IO.Path]::GetFullPath($cases[$case]))
    $new=Identity (Resolve-RooIndustriesPath $cases[$case])
    if(Get-ScheduledTask -TaskName $old.name,$old.legacy -ErrorAction SilentlyContinue){throw ('A task named '+$old.name+' already exists on this PC')}
    Register-ScheduledTask -TaskName $old.name -Description $old.description -Action (New-ScheduledTaskAction -Execute 'cmd.exe' -Argument '/c exit 0') -Settings (New-ScheduledTaskSettingsSet -Disable)|Out-Null
    try {
        try {$task=Find-RooIndustriesCompatibleTask $new.name $new.legacy $new.description $new.legacyDescription;$found=[string]($null -ne $task -and $task.TaskName -ceq $old.name)}
        catch {$found='refused ('+$_.Exception.Message+')'}
    } finally {Unregister-ScheduledTask -TaskName $old.name -Confirm:$false}
    $sameName=$new.name -ceq $old.name
    if(-not $sameName -or $found -ne 'True'){$failed++}
    Write-Output ('TASKNAME '+$case+' nameSame='+$sameName+' foundAsOurs='+$found+' descriptionSame='+($new.description -ceq $old.description)+' input='+$cases[$case]+' old='+$old.root+' new='+$new.root)
}
Write-Output ('TASKNAME failed '+$failed)
exit $failed
