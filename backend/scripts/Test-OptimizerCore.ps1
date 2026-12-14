param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE,[ValidateSet('all','branding','data-folder','operation-files','files','registry','policies','discovery','path-spelling','cleanup','batch','cleanup-undo','governor-restore','firmware','control-reads','process-controls','tree-delete')][string]$Area='all',[string[]]$Scenario=@(),[string]$Evidence='')
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$createdGovernorRoots=@(Get-RooIndustriesGovernorRootsCreatedLevels)
$governorRootsFailure=$null
$governorRootsCleanupProblems=0
$suiteExitCode=0
try {
if([string]::IsNullOrWhiteSpace($DotNetPath)){$DotNetPath=(Get-Command dotnet.exe -ErrorAction Stop).Source}
$env:DOTNET_ROOT=Split-Path $DotNetPath -Parent
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$arguments=@('run','--project',(Join-Path $root 'tools\validation\OptimizerCore\OptimizerCore.csproj'),'--configuration','Release')
if($Area -in 'all','data-folder','operation-files','policies','governor-restore','tree-delete'){$arguments+='-p:GovernorTestHooks=true'}
if($Area -ne 'all'){$arguments+=@('--',('--'+$Area))+$Scenario}
if($Evidence){
    New-Item -ItemType Directory -Force -Path (Split-Path $Evidence -Parent)|Out-Null
    & $DotNetPath @arguments 2>&1|Tee-Object -FilePath $Evidence
} else {& $DotNetPath @arguments}
$suiteExitCode=$LASTEXITCODE
} catch {$governorRootsFailure=$_;$suiteExitCode=1} finally {
    try {
        Remove-RooIndustriesGovernorRootsCreatedLevels $createdGovernorRoots
        foreach($level in $createdGovernorRoots){$key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($level);if($key){try{if(($key.ValueCount+$key.SubKeyCount) -gt 0){$governorRootsCleanupProblems++}}finally{$key.Dispose()}}}
    } catch {$governorRootsCleanupProblems=[Math]::Max(1,$governorRootsCleanupProblems)}
    if($governorRootsCleanupProblems -gt 0){Write-Output ('FAIL GovernorRoots cleanup count='+$governorRootsCleanupProblems);if($suiteExitCode -eq 0){$suiteExitCode=1}}
}
if($governorRootsFailure){throw $governorRootsFailure}
exit $suiteExitCode
