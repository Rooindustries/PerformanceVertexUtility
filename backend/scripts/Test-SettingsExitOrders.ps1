param([string]$DotNetPath = $env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if (-not $DotNetPath) { $DotNetPath = (Get-Command dotnet.exe -ErrorAction Stop).Source }
$project = Join-Path $root 'tools\validation\ClientBoundary\ClientBoundary.csproj'
& $DotNetPath run --project $project -c Release -p:UseSharedCompilation=false -- --exit-orders
if ($LASTEXITCODE -ne 0) { throw 'A settings exit order lost a change, waited too long or reported wrongly.' }
