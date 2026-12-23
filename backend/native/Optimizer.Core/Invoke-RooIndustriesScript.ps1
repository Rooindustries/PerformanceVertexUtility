if($env:ROO_INDUSTRIES_TEST_LANGUAGE_MODE){$ExecutionContext.SessionState.LanguageMode=$env:ROO_INDUSTRIES_TEST_LANGUAGE_MODE}
. (Join-Path $PSScriptRoot 'FullLanguage.Common.ps1')
$rooIndustriesLocked=$ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage'
if(-not $rooIndustriesLocked -and [Management.Automation.Security.SystemPolicy]::GetSystemLockdownPolicy() -ne 'None'){
    try{
        $rooIndustriesFile=[IO.File]::Open($env:ROO_INDUSTRIES_VALUE_0,'Open','Read','ReadWrite,Delete')
        try{$rooIndustriesLocked=[Management.Automation.Security.SystemPolicy]::GetLockdownPolicy($env:ROO_INDUSTRIES_VALUE_0,$rooIndustriesFile.SafeFileHandle) -eq 'Enforce'}finally{$rooIndustriesFile.Dispose()}
    }catch{}
}
if($rooIndustriesLocked){$ErrorActionPreference='Stop';throw 'FULL_LANGUAGE_REQUIRED: Windows locks down PowerShell on this PC (Constrained Language mode), so this action can''t run. Nothing was changed.'}
$env:PSModulePath=(Join-Path $PSHOME 'Modules')+';'+(Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'WindowsPowerShell\Modules')
$ProgressPreference='SilentlyContinue'
$global:WarningPreference='SilentlyContinue'
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
$rooIndustriesValues=@(for($rooIndustriesIndex=0;$rooIndustriesIndex -lt [int]$env:ROO_INDUSTRIES_VALUE_COUNT;$rooIndustriesIndex++){
    [string][Environment]::GetEnvironmentVariable('ROO_INDUSTRIES_VALUE_'+$rooIndustriesIndex)
    [Environment]::SetEnvironmentVariable('ROO_INDUSTRIES_VALUE_'+$rooIndustriesIndex,[NullString]::Value)
})
$rooIndustriesLayout=[string]$env:ROO_INDUSTRIES_PARAMETERS
$env:ROO_INDUSTRIES_VALUE_COUNT=$null
$env:ROO_INDUSTRIES_PARAMETERS=$null
if($env:ROO_INDUSTRIES_TEST_MODULES){
    Import-Module ($env:ROO_INDUSTRIES_TEST_MODULES -split ';')
    $global:PSModuleAutoLoadingPreference='None'
    $env:PSModulePath=$env:ROO_INDUSTRIES_TEST_MODULE_PATH
}
$rooIndustriesCall=@{}
$rooIndustriesNext=1
foreach($rooIndustriesLine in @($rooIndustriesLayout -split "`n"|Where-Object {$_})){
    $rooIndustriesKind,$rooIndustriesName,$rooIndustriesCount=$rooIndustriesLine -split ' '
    if($rooIndustriesKind -eq 's'){$rooIndustriesCall[$rooIndustriesName]=$true;continue}
    if($rooIndustriesKind -eq 'v'){$rooIndustriesCall[$rooIndustriesName]=$rooIndustriesValues[$rooIndustriesNext];$rooIndustriesNext++;continue}
    $rooIndustriesCount=[int]$rooIndustriesCount
    $rooIndustriesCall[$rooIndustriesName]=[string[]]@(if($rooIndustriesCount -gt 0){$rooIndustriesValues[$rooIndustriesNext..($rooIndustriesNext+$rooIndustriesCount-1)]})
    $rooIndustriesNext+=$rooIndustriesCount
}
try{& $rooIndustriesValues[0] @rooIndustriesCall;if(-not $?){exit $(if($LASTEXITCODE){$LASTEXITCODE}else{1})}}catch{[Console]::Error.WriteLine($_.Exception.Message);exit 1}
