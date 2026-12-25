param([string]$DotNetPath = $env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if ([string]::IsNullOrWhiteSpace($DotNetPath)) { $DotNetPath = (Get-Command dotnet.exe -ErrorAction Stop).Source }
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$createdGovernorRoots=@(Get-RooIndustriesGovernorRootsCreatedLevels)
$governorRootsFailure=$null
$governorRootsCleanupProblems=0
try {
$scenarios = 'A Windows settings Apply whose check for PowerShell fails keeps its saved choices, runs no apply and names the failed check',
    'home-reads share one tweak-recovery until 10 s after it ended, then read again',
    'home-reads share one tweak-status until 10 s after it ended, then read again',
    'changed-settings read is never the list Home gets'
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-bounds-' + [Guid]::NewGuid().ToString('N'))
try {
    Start-RooIndustriesFixtureGuard -Folders @($fixture)
    New-RooIndustriesFixtureFolder $fixture
    $output = Join-Path $fixture 'build'
    & $DotNetPath build (Join-Path $root 'tools\validation\ClientBoundary\ClientBoundary.csproj') --configuration Release -p:UseSharedCompilation=false --disable-build-servers -o $output
    if ($LASTEXITCODE -ne 0) { throw 'Client boundary build failed' }
    foreach ($scenario in $scenarios) {
        & $DotNetPath (Join-Path $output 'ClientBoundary.dll') $fixture '--bounds' $scenario | Tee-Object -Variable answer
        if ($LASTEXITCODE -ne 0 -or @($answer) -notcontains ('PASS ' + $scenario)) { throw ('The bounds scenario did not pass: ' + $scenario) }
    }
} finally {
    if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force }
}
} catch {$governorRootsFailure=$_} finally {
    $governorRootsCleanupProblems=Get-RooIndustriesGovernorRootsCleanupProblemCount $createdGovernorRoots
    if($governorRootsCleanupProblems -gt 0){Write-Output ('FAIL GovernorRoots cleanup count='+$governorRootsCleanupProblems);if(-not $governorRootsFailure){throw 'GovernorRoots created-level cleanup failed.'}}
}
if($governorRootsFailure){throw $governorRootsFailure}
