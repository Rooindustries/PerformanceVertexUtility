param([string]$DotNetPath = $env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference = 'Stop'
Write-Host 'BIOS page: locate the project and dotnet'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if ([string]::IsNullOrWhiteSpace($DotNetPath)) { $DotNetPath = (Get-Command dotnet.exe -ErrorAction Stop).Source }
& (Join-Path $root 'tools\validation\AppSweepUi\Test-FirmwarePage.ps1') -DotNetPath $DotNetPath | Tee-Object -Variable answer
if (-not (@($answer) -match '^Completed [1-9]\d* BIOS page checks\.$')) { throw 'The BIOS page checks did not pass' }
