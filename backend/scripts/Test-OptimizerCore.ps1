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
$arguments=@('run','--project',(Join-Path $root 'tools\validation\OptimizerCore\OptimizerCore.csproj'),'--configuration','Release','-p:GovernorTestHooks=true')
if($Area -ne 'all'){$arguments+=@('--',('--'+$Area))+$Scenario}
$softwareKeys={@(Get-ChildItem 'HKCU:\Software' -Name|Where-Object {$_ -like 'RooIndustries*'})}
$keysBefore=& $softwareKeys
if($Evidence){
    New-Item -ItemType Directory -Force -Path (Split-Path $Evidence -Parent)|Out-Null
    & $DotNetPath @arguments 2>&1|Tee-Object -FilePath $Evidence
} else {& $DotNetPath @arguments}
$suiteExitCode=$LASTEXITCODE
if($Area -eq 'all'){
    $leftKeys=@(& $softwareKeys|Where-Object {$keysBefore -notcontains $_})
    $keyLine=if($leftKeys.Count){$suiteExitCode=1;'FAIL The checks left registry keys they created: '+($leftKeys -join ', ')}else{'PASS The checks remove every HKCU\Software\RooIndustries* key they created'}
    if($Evidence){Write-Output $keyLine|Tee-Object -FilePath $Evidence -Append}else{Write-Output $keyLine}
}
} catch {$governorRootsFailure=$_;$suiteExitCode=1} finally {
    $governorRootsCleanupProblems=Get-RooIndustriesGovernorRootsCleanupProblemCount $createdGovernorRoots
    if($governorRootsCleanupProblems -gt 0){if($Evidence){Write-Output ('FAIL GovernorRoots cleanup count='+$governorRootsCleanupProblems)|Tee-Object -FilePath $Evidence -Append}else{Write-Output ('FAIL GovernorRoots cleanup count='+$governorRootsCleanupProblems)};if($suiteExitCode -eq 0){$suiteExitCode=1}}
}
if($governorRootsFailure){throw $governorRootsFailure}
exit $suiteExitCode
