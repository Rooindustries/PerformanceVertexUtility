param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference='Stop'
Write-Host 'BIOS page: create the disposable CLI folder'
$root=Split-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) -Parent
. (Join-Path $root 'backend\scripts\Validation.Common.ps1')
$createdGovernorRoots=@(Get-RooIndustriesGovernorRootsCreatedLevels)
$governorRootsFailure=$null
$governorRootsCleanupProblems=0
try {
if([string]::IsNullOrWhiteSpace($DotNetPath)){$candidate=Join-Path $env:USERPROFILE '.dotnet\dotnet.exe';$DotNetPath=if(Test-Path $candidate){$candidate}else{(Get-Command dotnet.exe -ErrorAction Stop).Source}}
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-firmware-page-cli-'+[guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($fixture)|Out-Null
$failure=$null
try {
    Write-Host 'BIOS page: compile the file-only firmware helper'
    $compiler=Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if(-not(Test-Path -LiteralPath $compiler)){throw "The CLI fixture requires the Windows .NET Framework C# compiler: $compiler"}
    & $compiler /nologo /target:exe /platform:x64 ('/out:'+(Join-Path $fixture 'SCEWIN64.exe')) (Join-Path $root 'tools\validation\fixtures\FirmwareHelperFixture.cs')
    if($LASTEXITCODE -ne 0){throw 'Could not compile the file-only firmware fixture'}
    [IO.File]::WriteAllText((Join-Path $fixture 'fixture-authority.txt'),'roo-industries-firmware-cli-fixture/v1')
    Write-Host 'BIOS page: build and launch AppSweepUi'
    & $DotNetPath run --project (Join-Path $root 'tools\validation\AppSweepUi\AppSweepUi.csproj') --configuration Release -- firmware $fixture
    if($LASTEXITCODE -ne 0){throw 'BIOS page checks failed'}
} catch {$failure=$_}
Write-Host 'BIOS page: remove the CLI fixture'
try {Remove-Item -LiteralPath $fixture -Recurse -Force} catch {if(-not$failure){throw};throw ($failure.Exception.Message+' Later errors: '+$_.Exception.Message)}
if($failure){throw $failure}
} catch {$governorRootsFailure=$_} finally {
    try {
        Remove-RooIndustriesGovernorRootsCreatedLevels $createdGovernorRoots
        foreach($level in $createdGovernorRoots){$key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($level);if($key){try{if(($key.ValueCount+$key.SubKeyCount) -gt 0){$governorRootsCleanupProblems++}}finally{$key.Dispose()}}}
    } catch {$governorRootsCleanupProblems=[Math]::Max(1,$governorRootsCleanupProblems)}
    if($governorRootsCleanupProblems -gt 0){Write-Output ('FAIL GovernorRoots cleanup count='+$governorRootsCleanupProblems);if($global:LASTEXITCODE -eq 0){$global:LASTEXITCODE=1};if(-not $governorRootsFailure){throw 'GovernorRoots created-level cleanup failed.'}}
}
if($governorRootsFailure){throw $governorRootsFailure}
