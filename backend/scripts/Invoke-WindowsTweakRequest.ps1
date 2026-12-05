param(
    [Parameter(Mandatory=$true)][ValidateSet('Preview','Apply','Restore')][string]$Action,
    [string]$RequestPath='', [switch]$ConfirmApply, [string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE,
    [string]$FixturePath='', [switch]$AllowFixtureExecution
)
$ErrorActionPreference='Stop'
$root=(Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
if($FixturePath -and -not $AllowFixtureExecution){throw 'FixturePath requires AllowFixtureExecution.'}
Use-RooIndustriesFixtureData -Fixture:([bool]$FixturePath) -AllowFixtureExecution:$AllowFixtureExecution -DotNetPath $DotNetPath
if(-not $RequestPath){
    if($Action -ne 'Preview'){throw 'RequestPath is required.'}
    & (Join-Path $PSScriptRoot 'Invoke-WindowsTweaks.ps1') -Action Catalog -DotNetPath $DotNetPath -FixturePath $FixturePath -AllowFixtureExecution:$AllowFixtureExecution
    return
}
if($Action -ne 'Preview' -and -not $ConfirmApply){throw 'This action requires ConfirmApply.'}
$RequestPath=$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RequestPath)
if($FixturePath){$FixturePath=$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($FixturePath)}
$hostPath=Join-Path $root 'backend/bin/optimizer/Optimizer.Host.dll'
if(-not(Test-Path $hostPath)){throw 'Build the optimizer helper with backend/scripts/Build-OptimizerHost.ps1 first.'}
$hostCommand=Get-RooIndustriesHostCommand (Split-Path $hostPath -Parent) $DotNetPath
$DotNetPath=$hostCommand.Path;$hostArgs=$hostCommand.Arguments
$OutputEncoding=[Text.UTF8Encoding]::new($false)
$body=[IO.File]::ReadAllText($RequestPath,[Text.UTF8Encoding]::new($false)).TrimStart()
$fields=@(($body|ConvertFrom-Json).PSObject.Properties.Name)
if($fields -contains 'fixturePath'){throw 'Pass the fixture with FixturePath, not inside the request.'}
if($FixturePath){
    $fixtureField='"fixturePath":'+(ConvertTo-Json $FixturePath)+$(if($fields.Count){','})
    $body='{'+$fixtureField+$body.Substring(1)
}
$body|& $DotNetPath @hostArgs ('tweak-'+$Action.ToLowerInvariant()) '-' $root
if($LASTEXITCODE -ne 0){exit $LASTEXITCODE}
