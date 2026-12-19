param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE,[ValidateSet('All','Fallback')][string]$Scenario='All',[string]$EvidencePath)
$ErrorActionPreference='Stop'
. (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'backend\scripts\Validation.Common.ps1')
$createdGovernorRoots=@(Get-RooIndustriesGovernorRootsCreatedLevels)
$governorRootsFailure=$null
$governorRootsCleanupProblems=0
try {
if([string]::IsNullOrWhiteSpace($DotNetPath)){$DotNetPath=(Get-Command dotnet.exe -ErrorAction Stop).Source}
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. (Join-Path $root 'tools\validation\Shared\RegistryRedirect.ps1')
$elevated=([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$machineKeys=if($elevated){Get-RooIndustriesMachineKeySnapshot}
$savedRegistryRoot=$env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT
$redirect=$null
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-tool-cli-'+[guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($fixture)|Out-Null
try {
    if($elevated){$redirect=New-RooIndustriesRegistryRedirect 'ToolLauncher';$env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$redirect.Key}
    $compiler=Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if(-not(Test-Path -LiteralPath $compiler)){throw "The CLI fixture requires the Windows .NET Framework C# compiler: $compiler"}
    & $compiler /nologo /target:exe /platform:x64 ('/out:'+(Join-Path $fixture 'SCEWIN64.exe')) (Join-Path $root 'tools\validation\fixtures\FirmwareHelperFixture.cs')
    if($LASTEXITCODE -ne 0){throw 'Could not compile the file-only firmware fixture'}
    & $compiler /nologo /target:winexe /platform:x64 ('/out:'+(Join-Path $fixture 'IntegrityProbe.exe')) (Join-Path $root 'tools\validation\fixtures\IntegrityProbe.cs')
    if($LASTEXITCODE -ne 0){throw 'Could not compile the token integrity probe'}
    [IO.File]::WriteAllText((Join-Path $fixture 'fixture-authority.txt'),'roo-industries-firmware-cli-fixture/v1')
    if($Scenario -eq 'Fallback'){$env:ROO_INDUSTRIES_TOOL_LAUNCHER_SCENARIO='fallback'}
    if($EvidencePath){$env:ROO_INDUSTRIES_TOOL_LAUNCHER_EVIDENCE=[IO.Path]::GetFullPath($EvidencePath)}
    & $DotNetPath run --project (Join-Path $root 'tools\validation\ToolLauncher\ToolLauncher.csproj') --configuration Release -p:GovernorTestHooks=true -- $fixture
    if($LASTEXITCODE -ne 0){throw 'Tool launcher checks failed'}
} finally {
    Remove-Item Env:ROO_INDUSTRIES_TOOL_LAUNCHER_SCENARIO,Env:ROO_INDUSTRIES_TOOL_LAUNCHER_EVIDENCE -ErrorAction SilentlyContinue
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$savedRegistryRoot
    try {Remove-RooIndustriesRegistryRedirect $redirect} finally {Remove-Item -LiteralPath $fixture -Recurse -Force}
}
if($elevated -and (Get-RooIndustriesMachineKeySnapshot) -cne $machineKeys){throw 'Tool launcher checks changed the real GovernorRoots or SuspendedForMove keys'}
} catch {$governorRootsFailure=$_} finally {
    $governorRootsCleanupProblems=Get-RooIndustriesGovernorRootsCleanupProblemCount $createdGovernorRoots
    if($governorRootsCleanupProblems -gt 0){Write-Output ('FAIL GovernorRoots cleanup count='+$governorRootsCleanupProblems);if(-not $governorRootsFailure){throw 'GovernorRoots created-level cleanup failed.'}}
}
if($governorRootsFailure){throw $governorRootsFailure}
