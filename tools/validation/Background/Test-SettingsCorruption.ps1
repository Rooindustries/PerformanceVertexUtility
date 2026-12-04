param([Parameter(Mandatory)][string]$Source,[Parameter(Mandatory)][string]$OutRoot)
$ErrorActionPreference='Stop'
. (Join-Path $Source 'tools\validation\LoadTimes\CleanupOwnership.Common.ps1')
Assert-NoUnownedAppProcess
$directory=Join-Path $OutRoot 'settings-corruption';[IO.Directory]::CreateDirectory($directory)|Out-Null
$dotnet=Join-Path $env:USERPROFILE '.dotnet\dotnet.exe'
$probe=Join-Path $directory 'probe'
& $dotnet publish (Join-Path $Source 'tools\validation\ClientBoundary\ClientBoundary.csproj') -c Release -p:RooIndustriesTestHooks=true -p:UseSharedCompilation=false -r win-x64 --self-contained false -o $probe *> (Join-Path $directory 'probe-build.log')
if($LASTEXITCODE){throw 'Settings corruption probe build failed'}
& $dotnet (Join-Path $probe 'ClientBoundary.dll') --settings-corruption (Join-Path $directory 'result.json') *> (Join-Path $directory 'probe.log')
if($LASTEXITCODE){throw 'Settings corruption recovery failed'}
