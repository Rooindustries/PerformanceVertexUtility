param([string]$DotNetPath = $env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$createdGovernorRoots = @(Get-RooIndustriesGovernorRootsCreatedLevels)
$governorRootsFailure = $null
$governorRootsCleanupProblems = 0
try {
if ([string]::IsNullOrWhiteSpace($DotNetPath)) { $DotNetPath = (Get-Command dotnet.exe -ErrorAction Stop).Source }
$project = Join-Path $root 'tools\validation\AppSweepUi\AppSweepUi.csproj'
& $DotNetPath run --project $project --configuration Release | Tee-Object -Variable answer
if ($LASTEXITCODE -ne 0 -or -not (@($answer) -match '^Completed [1-9]\d* app sweep UI checks\.$')) { throw 'The app sweep UI checks did not pass' }
. (Join-Path $root 'tools\validation\Shared\RegistryRedirect.ps1')
$build = Join-Path $root ('tools\validation\AppSweepUi\bin\native-policy-' + [Guid]::NewGuid().ToString('N'))
$machineKeys = Get-RooIndustriesMachineKeySnapshot
$redirect = New-RooIndustriesRegistryRedirect 'Sweep'
$policyCode = $null
$dotNetRoot = $env:DOTNET_ROOT
try {
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT = $redirect.Key
    & $DotNetPath build $project --configuration Release --artifacts-path $build -p:GovernorTestHooks=true
    if ($LASTEXITCODE -ne 0) { throw 'The native process policy undo build did not pass' }
    if (-not $dotNetRoot) { $env:DOTNET_ROOT = Split-Path $DotNetPath -Parent }
    & (Join-Path $build 'bin\AppSweepUi\release\AppSweepUi.exe') native-policy-undo | Tee-Object -Variable policy
    $policyCode = $LASTEXITCODE
} finally {
    Remove-Item Env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT -ErrorAction SilentlyContinue
    $env:DOTNET_ROOT = $dotNetRoot
    Remove-RooIndustriesRegistryRedirect $redirect
    if (Test-Path -LiteralPath $build) { Remove-Item -LiteralPath $build -Recurse -Force }
}
if ((Get-RooIndustriesMachineKeySnapshot) -cne $machineKeys) { throw 'The native process policy undo checks changed the real GovernorRoots or SuspendedForMove keys' }
if ($policyCode -ne 0 -or -not (@($policy) -ceq 'PASS Every native process policy undo row holds')) { throw 'The native process policy undo checks did not pass' }
} catch {$governorRootsFailure = $_} finally {
    $governorRootsCleanupProblems=Get-RooIndustriesGovernorRootsCleanupProblemCount $createdGovernorRoots
    if($governorRootsCleanupProblems -gt 0){Write-Output ('FAIL GovernorRoots cleanup count='+$governorRootsCleanupProblems);if(-not $governorRootsFailure){throw 'GovernorRoots created-level cleanup failed.'}}
}
if($governorRootsFailure){throw $governorRootsFailure}
