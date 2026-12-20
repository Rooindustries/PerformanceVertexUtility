param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE, [ValidateSet('','launch-profiles','session-recovery','cleanup-failure','recovery-completion','launch-profile-same-name','launch-preset-session')][string]$Mode='')
$ErrorActionPreference='Stop'
. (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'backend/scripts/Validation.Common.ps1')
$createdGovernorRoots=@(Get-RooIndustriesGovernorRootsCreatedLevels)
$governorRootsFailure=$null
$governorRootsCleanupProblems=0
try {
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
if(-not $DotNetPath){$candidate=Join-Path $env:USERPROFILE '.dotnet/dotnet.exe';$DotNetPath=if(Test-Path $candidate){$candidate}else{(Get-Command dotnet.exe -ErrorAction Stop).Source}}
. (Join-Path $root 'tools/validation/Shared/RegistryRedirect.ps1')
$hostOut=Join-Path $root 'backend/bin/optimizer'
$saved=@{GovernorTestHooks=$env:GovernorTestHooks;ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT;DOTNET_ROOT_X64=$env:DOTNET_ROOT_X64}
$machineKeys=Get-RooIndustriesMachineKeySnapshot
$redirect=New-RooIndustriesRegistryRedirect 'GameSession'
try{
    $env:GovernorTestHooks='true'
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$redirect.Key
    & $DotNetPath run --project (Join-Path $root 'tools/validation/ClientBoundary/ClientBoundary.csproj') -c Release -p:UseSharedCompilation=false -- $root --game-session-display
    if($LASTEXITCODE -ne 0){throw 'Game-session display checks failed'}
    & $DotNetPath run --project (Join-Path $root 'tools/validation/ClientBoundary/ClientBoundary.csproj') -c Release -p:UseSharedCompilation=false -- $root --launch-presets
    if($LASTEXITCODE -ne 0){throw 'Launch preset checks failed'}
    & (Join-Path $root 'backend/scripts/Build-OptimizerHost.ps1') -DotNetPath $DotNetPath
    if($LASTEXITCODE -ne 0){throw 'Session package build failed'}
    & $DotNetPath publish (Join-Path $root 'backend/native/Optimizer.Host/Optimizer.Host.csproj') -c Release -r win-x64 --self-contained true -o (Join-Path $root 'backend/bin/optimizer') -p:UseSharedCompilation=false
    if($LASTEXITCODE -ne 0){throw 'Release helper build failed'}
    & $DotNetPath publish (Join-Path $root 'tools/validation/ProtectedSessions/ProtectedSessions.csproj') -c Release -o (Join-Path $root 'tools/validation/ProtectedSessions/bin/publish') -p:UseSharedCompilation=false
    if($LASTEXITCODE -ne 0){throw 'GPU fixture build failed'}
    foreach($folder in @($hostOut,(Join-Path $hostOut 'session'))){Add-RooIndustriesRegistryRedirectFile $redirect $folder}
    $suite=if($Mode){'--'+$Mode}else{'--game-sessions'}
    $env:DOTNET_ROOT_X64=Split-Path (Get-Command $DotNetPath -ErrorAction Stop).Source -Parent
    & $DotNetPath run --project (Join-Path $root 'tools/validation/ClientBoundary/ClientBoundary.csproj') -c Release -p:UseSharedCompilation=false -- $root $suite
    if($LASTEXITCODE -ne 0){throw ('Game-session client checks failed: '+$suite)}
}
finally{
    foreach($name in $saved.Keys){[Environment]::SetEnvironmentVariable($name,$saved[$name])}
    Remove-RooIndustriesRegistryRedirect $redirect
    $keyRows=@(Compare-RooIndustriesMachineKeySnapshot $machineKeys (Get-RooIndustriesMachineKeySnapshot))
    if($keyRows.Count){throw ('The game-session checks changed the real GovernorRoots or SuspendedForMove keys: '+($keyRows -join '; '))}
}
} catch {$governorRootsFailure=$_} finally {
    $governorRootsCleanupProblems=Get-RooIndustriesGovernorRootsCleanupProblemCount $createdGovernorRoots
    if($governorRootsCleanupProblems -gt 0){Write-Output ('FAIL GovernorRoots cleanup count='+$governorRootsCleanupProblems);if(-not $governorRootsFailure){throw 'GovernorRoots created-level cleanup failed.'}}
}
if($governorRootsFailure){throw $governorRootsFailure}
