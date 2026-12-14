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
    try {
        Remove-RooIndustriesGovernorRootsCreatedLevels $createdGovernorRoots
        foreach($level in $createdGovernorRoots){$key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($level);if($key){try{if(($key.ValueCount+$key.SubKeyCount) -gt 0){$governorRootsCleanupProblems++}}finally{$key.Dispose()}}}
    } catch {$governorRootsCleanupProblems=[Math]::Max(1,$governorRootsCleanupProblems)}
    if($governorRootsCleanupProblems -gt 0){Write-Output ('FAIL GovernorRoots cleanup count='+$governorRootsCleanupProblems);if($global:LASTEXITCODE -eq 0){$global:LASTEXITCODE=1};if(-not $governorRootsFailure){throw 'GovernorRoots created-level cleanup failed.'}}
}
if($governorRootsFailure){throw $governorRootsFailure}
