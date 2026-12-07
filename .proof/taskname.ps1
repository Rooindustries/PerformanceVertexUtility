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
$different=0
foreach($name in $cases.Keys){
    $old=[IO.Path]::GetFullPath($cases[$name])
    try {$new=Resolve-RooIndustriesPath $cases[$name]} catch {$new='ERROR '+$_.Exception.Message}
    $same=$new -ceq $old
    if(-not $same){$different++}
    Write-Output ('TASKNAME '+$name+' same='+$same+' hashSame='+($new.ToUpperInvariant() -ceq $old.ToUpperInvariant())+' input='+$cases[$name]+' old='+$old+' new='+$new)
}
Write-Output ('TASKNAME different '+$different)
exit $different
