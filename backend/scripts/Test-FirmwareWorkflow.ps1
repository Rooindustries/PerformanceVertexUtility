param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$createdGovernorRoots=@(Get-RooIndustriesGovernorRootsCreatedLevels)
$governorRootsFailure=$null
$governorRootsCleanupProblems=0
try {
if([string]::IsNullOrWhiteSpace($DotNetPath)){$DotNetPath=(Get-Command dotnet.exe -ErrorAction Stop).Source}
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-firmware-cli-'+[guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($fixture)|Out-Null
try {
    $compiler=Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if(-not(Test-Path -LiteralPath $compiler)){throw "The CLI fixture requires the Windows .NET Framework C# compiler: $compiler"}
    & $compiler /nologo /target:exe /platform:x64 ('/out:'+(Join-Path $fixture 'SCEWIN64.exe')) (Join-Path $root 'tools\validation\fixtures\FirmwareHelperFixture.cs')
    if($LASTEXITCODE -ne 0){throw 'Could not compile the file-only firmware fixture'}
    [IO.File]::WriteAllText((Join-Path $fixture 'fixture-authority.txt'),'roo-industries-firmware-cli-fixture/v1')
    & $DotNetPath run --project (Join-Path $root 'tools\validation\OptimizerCore\OptimizerCore.csproj') --configuration Release -- --firmware
    if($LASTEXITCODE -ne 0){throw 'Firmware state checks failed'}
    & $DotNetPath run --project (Join-Path $root 'tools\validation\OptimizerCore\OptimizerCore.csproj') --configuration Release -- --firmware-verification
    if($LASTEXITCODE -ne 0){throw 'Firmware verification evidence checks failed'}
    & $DotNetPath run --project (Join-Path $root 'tools\validation\OptimizerCore\OptimizerCore.csproj') --configuration Release -- --firmware-authority
    if($LASTEXITCODE -ne 0){throw 'Firmware command authority checks failed'}
    & $DotNetPath run --project (Join-Path $root 'tools\validation\OptimizerCore\OptimizerCore.csproj') --configuration Release -- --firmware-provider $fixture
    if($LASTEXITCODE -ne 0){throw 'Firmware CLI adapter checks failed'}
    & $DotNetPath run --project (Join-Path $root 'tools\validation\OptimizerCore\OptimizerCore.csproj') --configuration Release -- --firmware-setup $fixture
    if($LASTEXITCODE -ne 0){throw 'Firmware automatic setup checks failed'}
} finally {Remove-Item -LiteralPath $fixture -Recurse -Force}
} catch {$governorRootsFailure=$_} finally {
    try {
        Remove-RooIndustriesGovernorRootsCreatedLevels $createdGovernorRoots
        foreach($level in $createdGovernorRoots){$key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($level);if($key){try{if(($key.ValueCount+$key.SubKeyCount) -gt 0){$governorRootsCleanupProblems++}}finally{$key.Dispose()}}}
    } catch {$governorRootsCleanupProblems=[Math]::Max(1,$governorRootsCleanupProblems)}
    if($governorRootsCleanupProblems -gt 0){Write-Output ('FAIL GovernorRoots cleanup count='+$governorRootsCleanupProblems);if(-not $governorRootsFailure){throw 'GovernorRoots created-level cleanup failed.'}}
}
if($governorRootsFailure){throw $governorRootsFailure}
