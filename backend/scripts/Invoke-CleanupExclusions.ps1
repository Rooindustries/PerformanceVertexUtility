param(
    [ValidateSet('Status','Save','Check')][string]$Action='Status',
    [string]$InputPath='',
    [string]$ExpectedRevision,
    [string[]]$FileTarget=@(),
    [string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE,
    [switch]$ConfirmApply
)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
if($Action -eq 'Save' -and -not $ConfirmApply){throw 'Confirm the new cleanup exclusion list before saving it.'}
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
if(-not (Get-Command Test-RooIndustriesDevelopment -ErrorAction SilentlyContinue)){throw 'App files are missing or damaged: BrandCompatibility.Common.ps1 does not match the installed app. Install the app again.'}
$launch=Get-RooIndustriesHostLaunch (Join-Path $root 'backend\bin\optimizer') $DotNetPath 'Build the cleanup host with backend\scripts\Build-OptimizerHost.ps1 before using exclusions.'
$DotNetPath=$launch.path;$hostArgs=$launch.arguments
$request=@{schemaVersion=1;repoRoot=$root}
$coreAction='cleanup-exclusions-'+$Action.ToLowerInvariant()
if($Action -eq 'Save'){
    if(-not $InputPath){throw 'Provide a JSON file containing explicit paths and registry lists.'}
    $request.exclusions=(Read-RooIndustriesOperationJson $InputPath).data
    $request.expectedRevision=if($ExpectedRevision){$ExpectedRevision}else{$null}
    $request.confirm=$true
}
if($Action -eq 'Check'){$request.fileTargets=@($FileTarget)}
$OutputEncoding=[Text.UTF8Encoding]::new($false)
$previousRoot=[Environment]::GetEnvironmentVariable('DOTNET_ROOT','Process')
try {
    if($hostArgs.Count -gt 0){$env:DOTNET_ROOT=Split-Path $DotNetPath -Parent}
    if(-not (Test-RooIndustriesDevelopment)){Assert-RooIndustriesBundledProgram $DotNetPath}
    $output=@(($request|ConvertTo-Json -Depth 32)|& $DotNetPath @hostArgs $coreAction '-') -join "`n"
    $code=$LASTEXITCODE
} finally {if($hostArgs.Count -gt 0){[Environment]::SetEnvironmentVariable('DOTNET_ROOT',$previousRoot,'Process')}}
$result=$output|ConvertFrom-Json
if($code -ne 0 -or $result.status -ne 'completed'){if($result.error.message){throw [string]$result.error.message};throw ('Cleanup exclusions failed (exit '+$code+').')}
$output
