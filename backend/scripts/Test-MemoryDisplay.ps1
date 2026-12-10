param([string]$DotNetPath = $env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if ([string]::IsNullOrWhiteSpace($DotNetPath)) { $DotNetPath = (Get-Command dotnet.exe -ErrorAction Stop).Source }
& $DotNetPath run --project (Join-Path $root 'tools\validation\MemoryDisplay\MemoryDisplay.csproj') --configuration Release | Tee-Object -Variable answer
if ($LASTEXITCODE -ne 0 -or @($answer) -notcontains 'PASS Wrong field type stays unavailable') { throw 'The memory display checks did not pass' }
