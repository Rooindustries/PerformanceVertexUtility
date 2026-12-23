param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
if(-not $DotNetPath){$DotNetPath=(Get-Command dotnet.exe -ErrorAction Stop).Source}
$output=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-game-session-display-'+[Guid]::NewGuid().ToString('N'))
try{
    & $DotNetPath build (Join-Path $root 'tools\validation\ClientBoundary\ClientBoundary.csproj') --configuration Release -p:GovernorTestHooks=true -p:UseSharedCompilation=false --disable-build-servers -o $output
    if($LASTEXITCODE -ne 0){throw 'Client boundary build failed'}
    & $DotNetPath (Join-Path $output 'ClientBoundary.dll') $root --game-session-display
    if($LASTEXITCODE -ne 0){throw 'Game-session display checks failed'}
    & $DotNetPath (Join-Path $output 'ClientBoundary.dll') $root --launch-presets
    if($LASTEXITCODE -ne 0){throw 'Launch preset checks failed'}
    & $DotNetPath (Join-Path $output 'ClientBoundary.dll') $output --bounds 'Task Scheduler lookup'
    if($LASTEXITCODE -ne 0){throw 'Saved boost lookup checks failed'}
}
finally{
    if(Test-Path -LiteralPath $output){Remove-Item -LiteralPath $output -Recurse -Force}
}
