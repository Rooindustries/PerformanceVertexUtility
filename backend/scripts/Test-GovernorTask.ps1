param([string]$DotNetPath = $env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if ([string]::IsNullOrWhiteSpace($DotNetPath)) { $DotNetPath = (Get-Command dotnet.exe -ErrorAction Stop).Source }
if (-not [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'The governor task checks need an administrator shell' }
& (Join-Path $root 'tools\validation\AppSweepUi\Test-GovernorTask.ps1') -DotNetPath $DotNetPath | Tee-Object -Variable answer
if (-not (@($answer) -like 'Governor task checks passed for RooIndustriesOptimizationSuite.ProcessRules.?*')) { throw 'The governor task checks did not pass' }
