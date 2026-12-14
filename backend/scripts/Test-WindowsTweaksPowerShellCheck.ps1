param([string]$DotNetPath = $env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if ([string]::IsNullOrWhiteSpace($DotNetPath)) { $DotNetPath = (Get-Command dotnet.exe -ErrorAction Stop).Source }
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$createdGovernorRoots=@(Get-RooIndustriesGovernorRootsCreatedLevels)
$governorRootsFailure=$null
$governorRootsCleanupProblems=0
try {
$scenario = 'A Windows settings Apply whose check for PowerShell fails keeps its saved choices, runs no apply and names the failed check'
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-bounds-' + [Guid]::NewGuid().ToString('N'))
try {
    Start-RooIndustriesFixtureGuard -Folders @($fixture)
    New-RooIndustriesFixtureFolder $fixture
    $output = Join-Path $fixture 'build'
    & $DotNetPath build (Join-Path $root 'tools\validation\ClientBoundary\ClientBoundary.csproj') --configuration Release -p:UseSharedCompilation=false --disable-build-servers -o $output
    if ($LASTEXITCODE -ne 0) { throw 'Client boundary build failed' }
    & $DotNetPath (Join-Path $output 'ClientBoundary.dll') $fixture '--bounds' $scenario | Tee-Object -Variable answer
    if ($LASTEXITCODE -ne 0 -or @($answer) -notcontains ('PASS ' + $scenario)) { throw ('The bounds scenario did not pass: ' + $scenario) }
} finally {
    if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force }
}
} catch {$governorRootsFailure=$_} finally {
    try {
        Remove-RooIndustriesGovernorRootsCreatedLevels $createdGovernorRoots
        foreach($level in $createdGovernorRoots){$key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($level);if($key){try{if(($key.ValueCount+$key.SubKeyCount) -gt 0){$governorRootsCleanupProblems++}}finally{$key.Dispose()}}}
    } catch {$governorRootsCleanupProblems=[Math]::Max(1,$governorRootsCleanupProblems)}
    if($governorRootsCleanupProblems -gt 0){Write-Output ('FAIL GovernorRoots cleanup count='+$governorRootsCleanupProblems);if(-not $governorRootsFailure){throw 'GovernorRoots created-level cleanup failed.'}}
}
if($governorRootsFailure){throw $governorRootsFailure}
