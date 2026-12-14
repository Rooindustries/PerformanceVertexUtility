param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE, [ValidateSet('','launch-profiles','session-recovery','cleanup-failure','recovery-completion','launch-profile-same-name','launch-preset-session')][string]$Mode='')
$ErrorActionPreference='Stop'
. (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'backend/scripts/Validation.Common.ps1')
$createdGovernorRoots=@(Get-RooIndustriesGovernorRootsCreatedLevels)
$governorRootsFailure=$null
$governorRootsCleanupProblems=0
try {
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
if(-not $DotNetPath){$candidate=Join-Path $env:USERPROFILE '.dotnet/dotnet.exe';$DotNetPath=if(Test-Path $candidate){$candidate}else{(Get-Command dotnet.exe -ErrorAction Stop).Source}}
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
$suite=if($Mode){'--'+$Mode}else{'--game-sessions'}
$previousRuntimeRoot=$env:DOTNET_ROOT_X64
try{
    $env:DOTNET_ROOT_X64=Split-Path (Get-Command $DotNetPath -ErrorAction Stop).Source -Parent
    & $DotNetPath run --project (Join-Path $root 'tools/validation/ClientBoundary/ClientBoundary.csproj') -c Release -p:UseSharedCompilation=false -- $root $suite
    if($LASTEXITCODE -ne 0){throw ('Game-session client checks failed: '+$suite)}
}
finally{$env:DOTNET_ROOT_X64=$previousRuntimeRoot}
} catch {$governorRootsFailure=$_} finally {
    try {
        Remove-RooIndustriesGovernorRootsCreatedLevels $createdGovernorRoots
        foreach($level in $createdGovernorRoots){$key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($level);if($key){try{if(($key.ValueCount+$key.SubKeyCount) -gt 0){$governorRootsCleanupProblems++}}finally{$key.Dispose()}}}
    } catch {$governorRootsCleanupProblems=[Math]::Max(1,$governorRootsCleanupProblems)}
    if($governorRootsCleanupProblems -gt 0){Write-Output ('FAIL GovernorRoots cleanup count='+$governorRootsCleanupProblems);if(-not $governorRootsFailure){throw 'GovernorRoots created-level cleanup failed.'}}
}
if($governorRootsFailure){throw $governorRootsFailure}
