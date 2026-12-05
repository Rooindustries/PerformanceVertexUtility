param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE,[ValidateSet('all','branding','data-folder','operation-files','files','registry','policies','discovery','path-spelling','cleanup','batch','cleanup-undo','governor-restore','firmware','control-reads','process-controls')][string]$Area='all',[string[]]$Scenario=@(),[string]$Evidence='')
$ErrorActionPreference='Stop'
if([string]::IsNullOrWhiteSpace($DotNetPath)){$DotNetPath=(Get-Command dotnet.exe -ErrorAction Stop).Source}
$env:DOTNET_ROOT=Split-Path $DotNetPath -Parent
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$arguments=@('run','--project',(Join-Path $root 'tools\validation\OptimizerCore\OptimizerCore.csproj'),'--configuration','Release')
$hooks=$Area -in 'all','data-folder','operation-files','governor-restore'
if($hooks){$arguments+='-p:GovernorTestHooks=true'}
if($Area -ne 'all'){$arguments+=@('--',('--'+$Area))+$Scenario}
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$markerKey='Software\RooIndustriesCoreFixture-'+[Guid]::NewGuid().ToString('N')
$savedEnvironment=Save-RooIndustriesEnvironment 'ROO_INDUSTRIES_TEST_REGISTRY_ROOT'
$ownedKey=$false
$ownedUserKey=$false
try {
    if($hooks){
        $ownedKey=New-RooIndustriesOwnedKey $markerKey
        $ownedUserKey=New-RooIndustriesOwnedKey $markerKey CurrentUser
        Start-RooIndustriesFixtureGuard -MachineKeys @($markerKey) -CurrentUserKeys @($markerKey)
        $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$markerKey
    }
    if($Evidence){
        New-Item -ItemType Directory -Force -Path (Split-Path $Evidence -Parent)|Out-Null
        & $DotNetPath @arguments 2>&1|Tee-Object -FilePath $Evidence
    } else {& $DotNetPath @arguments}
    $code=$LASTEXITCODE
} finally {
    Restore-RooIndustriesEnvironment $savedEnvironment
    if($ownedKey){[Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($markerKey,$false)}
    if($ownedUserKey){[Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($markerKey,$false)}
}
exit $code
