param([string]$DotNetPath = $env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$createdGovernorRoots = @(Get-RooIndustriesGovernorRootsCreatedLevels)
$governorRootsFailure = $null
$governorRootsCleanupProblems = 0
try {
if ([string]::IsNullOrWhiteSpace($DotNetPath)) { $DotNetPath = (Get-Command dotnet.exe -ErrorAction Stop).Source }
if (-not [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'The governor task checks need an administrator shell' }
& (Join-Path $root 'tools\validation\AppSweepUi\Test-GovernorTask.ps1') -DotNetPath $DotNetPath | Tee-Object -Variable answer
if (-not (@($answer) -like 'Governor task checks passed for RooIndustriesOptimizationSuite.ProcessRules.?*')) { throw 'The governor task checks did not pass' }
} catch {$governorRootsFailure = $_} finally {
    try {
        Remove-RooIndustriesGovernorRootsCreatedLevels $createdGovernorRoots
        foreach($level in $createdGovernorRoots){$key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($level);if($key){try{if(($key.ValueCount+$key.SubKeyCount) -gt 0){$governorRootsCleanupProblems++}}finally{$key.Dispose()}}}
    } catch {$governorRootsCleanupProblems=[Math]::Max(1,$governorRootsCleanupProblems)}
    if($governorRootsCleanupProblems -gt 0){Write-Output ('FAIL GovernorRoots cleanup count='+$governorRootsCleanupProblems);if($global:LASTEXITCODE -eq 0){$global:LASTEXITCODE=1};if(-not $governorRootsFailure){throw 'GovernorRoots created-level cleanup failed.'}}
}
if($governorRootsFailure){throw $governorRootsFailure}
