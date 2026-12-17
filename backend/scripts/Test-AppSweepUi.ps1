param([string]$DotNetPath = $env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$createdGovernorRoots = @(Get-RooIndustriesGovernorRootsCreatedLevels)
$governorRootsFailure = $null
$governorRootsCleanupProblems = 0
try {
if ([string]::IsNullOrWhiteSpace($DotNetPath)) { $DotNetPath = (Get-Command dotnet.exe -ErrorAction Stop).Source }
& $DotNetPath run --project (Join-Path $root 'tools\validation\AppSweepUi\AppSweepUi.csproj') --configuration Release | Tee-Object -Variable answer
if ($LASTEXITCODE -ne 0 -or -not (@($answer) -match '^Completed [1-9]\d* app sweep UI checks\.$')) { throw 'The app sweep UI checks did not pass' }
} catch {$governorRootsFailure = $_} finally {
    $governorRootsCleanupProblems=Get-RooIndustriesGovernorRootsCleanupProblemCount $createdGovernorRoots
    if($governorRootsCleanupProblems -gt 0){Write-Output ('FAIL GovernorRoots cleanup count='+$governorRootsCleanupProblems);if(-not $governorRootsFailure){throw 'GovernorRoots created-level cleanup failed.'}}
}
if($governorRootsFailure){throw $governorRootsFailure}
