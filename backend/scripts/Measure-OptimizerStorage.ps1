using module ..\..\tools\validation\SandboxVm\IsolationGuard.psm1
param(
    [Parameter(Mandatory=$true)][string]$DiskSpdPath,
    [Parameter(Mandatory=$true)][string]$OutputPath,
    [ValidateRange(1,30)][int]$Blocks=10,
    [ValidateRange(3,60)][int]$Seconds=9,
    [ValidateSet('Low','VeryLow')][string]$Priority='Low',
    [string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE
)
$ErrorActionPreference='Stop'
if(-not $DotNetPath){$DotNetPath=(Get-Command dotnet.exe -ErrorAction Stop).Source}
$env:DOTNET_ROOT=Split-Path $DotNetPath -Parent
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
& (Join-Path $PSScriptRoot 'Build-OptimizerHost.ps1') -DotNetPath $DotNetPath
if($LASTEXITCODE -ne 0){exit $LASTEXITCODE}
$value=if($Priority -eq 'Low'){1}else{0}
& $DotNetPath run --project (Join-Path $root 'tools\validation\OptimizerIoBench\OptimizerIoBench.csproj') --configuration Release -- $root $DotNetPath ([IO.Path]::GetFullPath($DiskSpdPath)) ([IO.Path]::GetFullPath($OutputPath)) $Blocks $Seconds $value
exit $LASTEXITCODE
